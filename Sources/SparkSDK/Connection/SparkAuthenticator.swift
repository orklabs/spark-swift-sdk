import Foundation
import CryptoKit
import GRPCCore
import GRPCProtobuf
import SwiftProtobuf
import Synchronization

actor SparkAuthenticator {
    private struct CachedToken {
        let token: String
        let expiresAt: Date
    }

    private var tokenCache: [String: CachedToken] = [:]
    /// The authentication in progress per operator and identity: concurrent callers share it
    /// instead of each running a challenge (the reference SDK's `authInflight`). It caches the
    /// session it gets and removes itself when it ends, whoever still waits for it.
    private var inFlight: [String: Task<CachedToken, any Swift.Error>] = [:]
    private static let refreshBuffer: TimeInterval = 60
    /// Challenge exchanges tried before authentication fails, as in the reference SDK.
    static let maxAttempts = 8
    /// The time all of an authentication's exchanges share, the reference SDK's
    /// `DEFAULT_AUTH_TIMEOUT_MS`: an operator that does not answer cannot hold every caller.
    static let defaultBudget: Duration = .seconds(10)
    /// Token expiry is the operators' time, so it is compared with their clock, not the device's.
    private let clock: ServerClock
    private let budget: Duration

    init(clock: ServerClock = ServerClock(), budget: Duration = defaultBudget) {
        self.clock = clock
        self.budget = budget
    }

    func getToken(
        connectionManager: GrpcConnectionManager,
        soAddress: String,
        signer: SparkSignerProtocol
    ) async throws -> String {
        let cacheKey = "\(soAddress):\(signer.identityPublicKey.hexString)"

        if let cached = tokenCache[cacheKey],
           cached.expiresAt > clock.now().addingTimeInterval(Self.refreshBuffer) {
            return cached.token
        }
        if let pending = inFlight[cacheKey] {
            return try await Self.value(of: pending).token
        }

        // Runs on this actor once `getToken` waits, so `inFlight` names it by then.
        let authentication = Task {
            defer { self.inFlight[cacheKey] = nil }
            let token = try await self.authenticate(connectionManager: connectionManager, soAddress: soAddress, signer: signer)
            self.tokenCache[cacheKey] = token
            return token
        }
        inFlight[cacheKey] = authentication
        return try await Self.value(of: authentication).token
    }

    /// The result of the shared `task` for one caller. The caller's cancellation — the deadline
    /// of the call it authenticates included — ends its own wait with `CancellationError`, never
    /// the task, which other callers may be waiting on. `Task.value` alone does not end on the
    /// waiter's cancellation, and grpc-swift waits for a call it cancels at its deadline to
    /// finish, so a call waiting for a session outlived its deadline until authentication ended.
    static func value<T: Sendable>(of task: Task<T, any Swift.Error>) async throws -> T {
        let first = FirstResult<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                first.wait(continuation)
                Task { first.finish(await task.result) }
            }
        } onCancel: {
            first.finish(.failure(CancellationError()))
        }
    }

    /// Forget this operator's cached session if it is still `token`. Called by
    /// `AuthRetryInterceptor` when the operator answers UNAUTHENTICATED: a token the server no
    /// longer honours stays "valid" by its own `expiresAt`, and reusing it would fail every call
    /// until then. Only the rejected token is dropped — a concurrent call may already have
    /// replaced it with a fresh one. Per operator and identity, like the official SDK's cache.
    func invalidate(soAddress: String, signer: SparkSignerProtocol, token: String) {
        let cacheKey = "\(soAddress):\(signer.identityPublicKey.hexString)"
        if tokenCache[cacheKey]?.token == token {
            tokenCache[cacheKey] = nil
        }
    }

    func getAuthMetadata(
        connectionManager: GrpcConnectionManager,
        soAddress: String,
        signer: SparkSignerProtocol
    ) async throws -> Metadata {
        let token = try await getToken(connectionManager: connectionManager, soAddress: soAddress, signer: signer)
        var metadata = Metadata()
        metadata.addString("Bearer \(token)", forKey: "authorization")
        return metadata
    }

    /// Up to `maxAttempts` challenge exchanges within one `budget`, as the reference SDK makes
    /// them: a fresh challenge at once when the last one expired or was already used (a lost
    /// answer), after 250 ms when the connection failed; any other failure ends authentication.
    /// Each call gets the time left as its deadline, and once it is spent authentication fails
    /// with DEADLINE_EXCEEDED, the last failure as its cause: a call grpc-swift ends at its
    /// deadline fails as an unexpected transport error.
    private func authenticate(
        connectionManager: GrpcConnectionManager,
        soAddress: String,
        signer: SparkSignerProtocol
    ) async throws -> CachedToken {
        let deadline = ContinuousClock.now.advanced(by: budget)
        var lastError: (any Swift.Error)?
        for _ in 0..<Self.maxAttempts {
            guard ContinuousClock.now < deadline else {
                throw RPCError(code: .deadlineExceeded, message: "no session token within \(budget)", cause: lastError)
            }
            do {
                return try await exchangeChallenge(
                    connectionManager: connectionManager, soAddress: soAddress, signer: signer, deadline: deadline
                )
            } catch let error as RPCError where Self.isStaleChallenge(error) {
                lastError = error
            } catch let error as RPCError where Self.isConnectionFailure(error) {
                lastError = error
                let pause = min(.milliseconds(250), ContinuousClock.now.duration(to: deadline))
                if pause > .zero {
                    try await Task.sleep(for: pause)
                }
            }
        }
        throw lastError ?? SparkError.authenticationFailed("authentication failed after \(Self.maxAttempts) attempts")
    }

    /// Call options whose deadline is `deadline`.
    static func callOptions(until deadline: ContinuousClock.Instant) -> CallOptions {
        var options = CallOptions.defaults
        options.timeout = max(.zero, ContinuousClock.now.duration(to: deadline))
        return options
    }

    /// The operator refused the challenge as expired or already used; a fresh one will do.
    static func isStaleChallenge(_ error: RPCError) -> Bool {
        error.code == .failedPrecondition
            && (error.message.contains("challenge expired") || error.message.contains("challenge reused"))
    }

    /// The exchange failed on the way rather than on its content.
    static func isConnectionFailure(_ error: RPCError) -> Bool {
        [.unavailable, .internalError, .unknown, .cancelled, .deadlineExceeded].contains(error.code)
    }

    private func exchangeChallenge(
        connectionManager: GrpcConnectionManager,
        soAddress: String,
        signer: SparkSignerProtocol,
        deadline: ContinuousClock.Instant
    ) async throws -> CachedToken {
        let authnClient = try await connectionManager.getAuthnClient(for: soAddress)

        // Step 1: Get challenge
        var challengeRequest = SparkAuthn_GetChallengeRequest()
        challengeRequest.publicKey = signer.identityPublicKey

        let challengeResponse = try await authnClient.get_challenge(
            request: ClientRequest(message: challengeRequest),
            options: Self.callOptions(until: deadline)
        )

        // Step 2: Sign the challenge
        let challengeData = try challengeResponse.protectedChallenge.challenge.serializedData()
        let challengeHash = Data(CryptoKit.SHA256.hash(data: challengeData))
        let signature = try signer.signWithIdentityKey(challengeHash)

        // Step 3: Verify and get token
        var verifyRequest = SparkAuthn_VerifyChallengeRequest()
        verifyRequest.protectedChallenge = challengeResponse.protectedChallenge
        verifyRequest.signature = signature
        verifyRequest.publicKey = signer.identityPublicKey

        let verifyResponse = try await authnClient.verify_challenge(
            request: ClientRequest(message: verifyRequest),
            options: Self.callOptions(until: deadline)
        )

        let expiresAt = Date(timeIntervalSince1970: TimeInterval(verifyResponse.expirationTimestamp))
        return CachedToken(token: verifyResponse.sessionToken, expiresAt: expiresAt)
    }
}

/// A continuation the first `finish` resumes; later ones are ignored. A `finish` that comes
/// before `wait` is kept for it.
final class FirstResult<T: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<T, any Swift.Error>?
        var early: Result<T, any Swift.Error>?
        var resumed = false
    }

    private let state = Mutex(State())

    func wait(_ continuation: CheckedContinuation<T, any Swift.Error>) {
        let early: Result<T, any Swift.Error>? = state.withLock { state in
            if let early = state.early {
                state.resumed = true
                return early
            }
            state.continuation = continuation
            return nil
        }
        if let early {
            continuation.resume(with: early)
        }
    }

    func finish(_ result: Result<T, any Swift.Error>) {
        let continuation: CheckedContinuation<T, any Swift.Error>? = state.withLock { state in
            guard !state.resumed else { return nil }
            guard let continuation = state.continuation else {
                if state.early == nil {
                    state.early = result
                }
                return nil
            }
            state.resumed = true
            state.continuation = nil
            return continuation
        }
        continuation?.resume(with: result)
    }
}
