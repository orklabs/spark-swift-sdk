import Foundation
import CryptoKit

actor SspAuthenticator {
    private struct CachedToken {
        let token: String
        let expiresAt: Date
    }

    private var tokenCache: [String: CachedToken] = [:]
    /// Concurrent SSP sign-ins share one in-flight challenge exchange instead of racing.
    private var inFlight: [String: Task<CachedToken, any Swift.Error>] = [:]
    private static let refreshBuffer: TimeInterval = 60
    private let clock: ServerClock
    private let allowsPlaintext: Bool

    init(clock: ServerClock = ServerClock(), allowsPlaintext: Bool = false) {
        self.clock = clock
        self.allowsPlaintext = allowsPlaintext
    }

    func getToken(
        session: URLSession,
        sspURL: String,
        signer: SparkSignerProtocol
    ) async throws -> String {
        let cacheKey = "ssp:\(signer.identityPublicKey.hexString)"

        if let cached = tokenCache[cacheKey],
           cached.expiresAt > clock.now().addingTimeInterval(Self.refreshBuffer) {
            return cached.token
        }
        if let pending = inFlight[cacheKey] {
            return try await SparkAuthenticator.value(of: pending).token
        }

        let authentication = Task {
            defer { self.inFlight[cacheKey] = nil }
            let token = try await self.authenticate(session: session, sspURL: sspURL, signer: signer)
            self.tokenCache[cacheKey] = token
            return token
        }
        inFlight[cacheKey] = authentication
        return try await SparkAuthenticator.value(of: authentication).token
    }

    /// Forget the cached session if it is still `token`. `SspGraphQLClient` calls this when the
    /// SSP rejects the token before its `valid_until` (rotation, restart): the next `getToken`
    /// authenticates afresh without evicting a newer token a concurrent caller already obtained.
    func invalidate(signer: SparkSignerProtocol, token: String) {
        let cacheKey = "ssp:\(signer.identityPublicKey.hexString)"
        if tokenCache[cacheKey]?.token == token {
            tokenCache[cacheKey] = nil
        }
    }

    private func authenticate(
        session: URLSession,
        sspURL: String,
        signer: SparkSignerProtocol
    ) async throws -> CachedToken {
        let identityPubKeyHex = signer.identityPublicKey.hexString

        // Step 1: Get challenge
        let challengeResult = try await executeGraphQL(
            session: session,
            url: sspURL,
            token: nil,
            query: GraphQLMutations.getChallenge,
            variables: ["public_key": identityPubKeyHex],
            allowsPlaintext: allowsPlaintext
        )

        guard let getChallenge = challengeResult["get_challenge"] as? [String: Any],
              let protectedChallenge = getChallenge["protected_challenge"] as? String else {
            throw SparkError.authenticationFailed("Invalid challenge response")
        }

        // Step 2: Sign the challenge (base64url encoded)
        guard let challengeBytes = decodeBase64URL(protectedChallenge) else {
            throw SparkError.authenticationFailed("Invalid base64url challenge")
        }
        let challengeHash = Data(SHA256.hash(data: challengeBytes))
        let signature = try signer.signWithIdentityKey(challengeHash)
        let signatureBase64 = signature.base64EncodedString()

        // Step 3: Verify and get token
        let verifyResult = try await executeGraphQL(
            session: session,
            url: sspURL,
            token: nil,
            query: GraphQLMutations.verifyChallenge,
            variables: [
                "protected_challenge": protectedChallenge,
                "signature": signatureBase64,
                "identity_public_key": identityPubKeyHex,
            ],
            allowsPlaintext: allowsPlaintext
        )

        guard let verifyChallenge = verifyResult["verify_challenge"] as? [String: Any],
              let sessionToken = verifyChallenge["session_token"] as? String,
              let validUntil = verifyChallenge["valid_until"] as? String else {
            throw SparkError.authenticationFailed("Invalid verify response")
        }

        let expiresAt = parseISO8601Date(validUntil) ?? clock.now().addingTimeInterval(3600)
        return CachedToken(token: sessionToken, expiresAt: expiresAt)
    }
}
