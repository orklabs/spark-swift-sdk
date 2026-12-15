import Foundation
import Synchronization

/// Token outputs the wallet has picked for a transaction that may still be in flight, kept as the
/// reference SDK's `TokenOutputManager` keeps them. The operators report an output of a started
/// transaction as AVAILABLE until that transaction is signed, and of two transactions spending
/// one output they keep only one (the earlier client timestamp), so two sends from one wallet
/// must not pick the same outputs.
///
/// A lock ends after `expiry` or once the operators report the output PENDING_OUTBOUND. The expiry
/// is 30 s, the default of the reference SDK's `TokenOutputManager`; its wallets configure 20 s.
/// The longer lock only keeps a failed send's outputs out of the next pick a little longer. A
/// failed send does not release its outputs early: the operators may already hold its transaction.
final class TokenOutputLocks: Sendable {
    typealias Output = SparkToken_OutputWithPreviousTransactionData

    private struct State {
        var locks: [String: (lockedAt: ContinuousClock.Instant, ownerToken: UInt64)] = [:]
        var nextOwnerToken: UInt64 = 0
    }

    let expiry: Duration
    /// When each locked output (`key(_:)`) was picked, along with the acquisition's owner token.
    private let state = Mutex(State())

    init(expiry: Duration = .seconds(30)) {
        self.expiry = expiry
    }

    /// Picks with `select` among the `outputs` that can be spent (available and not locked) and
    /// locks the picked ones. Picking and locking happen under one lock, so concurrent sends
    /// never pick the same output.
    func acquire(_ outputs: [Output], select: ([Output]) throws -> [Output]) throws -> [Output] {
        try acquireWithOwner(outputs, select: select).outputs
    }

    /// Picks with `select` among spendable outputs, locks them under a unique `ownerToken`,
    /// and returns both the selected outputs and the token needed to release them early.
    func acquireWithOwner(
        _ outputs: [Output],
        select: ([Output]) throws -> [Output]
    ) throws -> (outputs: [Output], ownerToken: UInt64) {
        try state.withLock { state in
            let now = ContinuousClock.now
            state.locks = state.locks.filter { now - $0.value.lockedAt < expiry }
            // Pending on the operators: their status covers it from here.
            for output in outputs where output.output.hasStatus && output.output.status == .pendingOutbound {
                state.locks[Self.key(output)] = nil
            }
            let spendable = outputs.filter { Self.isAvailable($0) && state.locks[Self.key($0)] == nil }
            let selected = try select(spendable)
            state.nextOwnerToken &+= 1
            if state.nextOwnerToken == 0 { state.nextOwnerToken = 1 }
            let token = state.nextOwnerToken
            for output in selected {
                state.locks[Self.key(output)] = (now, token)
            }
            return (selected, token)
        }
    }

    /// Release locks for `outputs` owned by `ownerToken` when a send failed or was cancelled
    /// *before* any RPC reached the coordinator. Entries whose lock expired and was re-acquired
    /// by another send are left intact. Never call this once `broadcast_transaction` has been dispatched.
    func release(_ outputs: [Output], ownerToken: UInt64) {
        guard !outputs.isEmpty, ownerToken != 0 else { return }
        state.withLock { state in
            for output in outputs {
                let key = Self.key(output)
                if state.locks[key]?.ownerToken == ownerToken {
                    state.locks[key] = nil
                }
            }
        }
    }

    /// Whether the operators report `output` spendable: AVAILABLE, or no status at all.
    /// PENDING_OUTBOUND outputs belong to a signed transaction that has not finalized.
    static func isAvailable(_ output: Output) -> Bool {
        !output.output.hasStatus || output.output.status == .available
    }

    /// The token transaction output that `output` is: previous transaction hash and vout.
    static func key(_ output: Output) -> String {
        "\(output.previousTransactionHash.hexString):\(output.previousTransactionVout)"
    }
}
