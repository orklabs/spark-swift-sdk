import Foundation
import Synchronization

/// Token transfers sent with an idempotency key, so a retry with the key resends the same
/// transaction rather than building another.
///
/// The operators recognise the same transaction again. They answer a repeated key from their
/// idempotency records (kept 24 hours). Without the record, V3's `broadcast_transaction` answers
/// with the transaction stored under the partial transaction's hash, and V2's `start_transaction`
/// answers from the stored transaction while it is started, where `commit_transaction` of a
/// finalized transfer reports it finalized. A rebuilt transaction would differ in its client
/// timestamp, and in its outputs while the first transaction's outputs are spent or locked
/// (`TokenOutputLocks`), so it could not match what the operators answer for the key. Resending
/// never makes a second transfer: an attempt whose transaction expired unsent fails again, and a
/// new key starts a new transfer.
final class TokenTransferAttempts: Sendable {
    /// What a transfer asked for: a retry with the key must ask for the same.
    struct Request: Equatable, Sendable {
        let tokenIdentifier: Data
        let amount: UInt128
        let receiverIdentityPublicKey: Data
    }

    struct Attempt: Sendable {
        let request: Request
        /// The transaction, as first built.
        let transaction: TokenTransactionDraft
        /// The outputs it spends.
        let spentOutputs: [SparkToken_OutputWithPreviousTransactionData]
        /// Acquisition token from `TokenOutputLocks` (0 when unowned).
        let lockOwner: UInt64

        init(
            request: Request,
            transaction: TokenTransactionDraft,
            spentOutputs: [SparkToken_OutputWithPreviousTransactionData],
            lockOwner: UInt64 = 0
        ) {
            self.request = request
            self.transaction = transaction
            self.spentOutputs = spentOutputs
            self.lockOwner = lockOwner
        }
    }

    /// How many keys are remembered; the oldest is forgotten first.
    static let capacity = 1_000

    private struct State {
        var attempts: [String: Attempt] = [:]
        /// Keys, oldest first.
        var order: [String] = []
        /// Concurrent calls for the same idempotency key share one build instead of racing.
        var inFlight: [String: (request: Request, task: Task<Attempt, any Swift.Error>)] = [:]
    }
    private let state = Mutex(State())

    func attempt(for key: String) -> Attempt? {
        state.withLock { $0.attempts[key] }
    }

    func remember(_ attempt: Attempt, for key: String) {
        state.withLock { state in
            Self.store(attempt, for: key, in: &state)
        }
    }

    /// Atomically returns an earlier attempt, coalesces with an in-flight build for `key`, or
    /// starts a single build and remembers it on success. Concurrent callers using `key` for a
    /// different `request` are refused with `SparkError.invalidArgument`.
    func resolve(
        key: String,
        request: Request,
        build: @escaping @Sendable () async throws -> Attempt
    ) async throws -> Attempt {
        enum Resolution {
            case existing(Attempt)
            case mismatch
            case wait(Task<Attempt, any Swift.Error>)
        }
        let resolution: Resolution = state.withLock { state in
            if let earlier = state.attempts[key] {
                return earlier.request == request ? .existing(earlier) : .mismatch
            }
            if let pending = state.inFlight[key] {
                return pending.request == request ? .wait(pending.task) : .mismatch
            }
            let task = Task<Attempt, any Swift.Error> {
                do {
                    let attempt = try await build()
                    self.finish(key: key, attempt: attempt)
                    return attempt
                } catch {
                    self.finish(key: key, attempt: nil)
                    throw error
                }
            }
            state.inFlight[key] = (request, task)
            return .wait(task)
        }
        switch resolution {
        case .existing(let attempt):
            return attempt
        case .mismatch:
            throw SparkError.invalidArgument("idempotency key \(key) was used for a different token transfer")
        case .wait(let task):
            return try await SparkAuthenticator.value(of: task)
        }
    }

    private func finish(key: String, attempt: Attempt?) {
        state.withLock { state in
            state.inFlight[key] = nil
            if let attempt {
                Self.store(attempt, for: key, in: &state)
            }
        }
    }

    private static func store(_ attempt: Attempt, for key: String, in state: inout State) {
        if state.attempts.updateValue(attempt, forKey: key) == nil {
            state.order.append(key)
        }
        while state.order.count > Self.capacity {
            state.attempts[state.order.removeFirst()] = nil
        }
    }
}
