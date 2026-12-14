import Foundation
import Synchronization

/// The wallet's Spark sends under way, and those whose outcome stayed unknown, by transfer id.
///
/// Kept in memory only, as the reference SDK keeps them: after a restart a lookup can check only
/// a stored transfer's sender, so a reused id reads as whichever request holds it.
final class SendAttempts: Sendable {
    /// How many unresolved sends are remembered; the oldest is forgotten first.
    static let capacity = 1_000

    private struct State {
        var underWay: Set<String> = []
        var unresolved: [String: AttemptedSend] = [:]
        /// Unresolved ids, oldest first.
        var order: [String] = []
    }
    private let state = Mutex(State())

    /// Marks a send under `transferId` as under way. False when one already is: one send at a time
    /// under an id keeps what the caller is told about the id clear.
    func start(_ transferId: String) -> Bool {
        state.withLock { $0.underWay.insert(transferId).inserted }
    }

    func finish(_ transferId: String) {
        state.withLock { _ = $0.underWay.remove(transferId) }
    }

    func isUnderWay(_ transferId: String) -> Bool {
        state.withLock { $0.underWay.contains(transferId) }
    }

    /// Remembers a send whose outcome stayed unknown, as later lookups check it: without the
    /// refusal its own lookup may have counted.
    func recordUnresolved(_ attempt: AttemptedSend) {
        state.withLock { state in
            if state.unresolved.updateValue(attempt.withoutRefusal, forKey: attempt.transferId) == nil {
                state.order.append(attempt.transferId)
            }
            while state.order.count > Self.capacity {
                state.unresolved[state.order.removeFirst()] = nil
            }
        }
    }

    func unresolvedAttempt(_ transferId: String) -> AttemptedSend? {
        state.withLock { $0.unresolved[transferId] }
    }

    /// Forgets a send once what became of it is settled.
    func settle(_ transferId: String) {
        state.withLock { state in
            if state.unresolved.removeValue(forKey: transferId) != nil {
                state.order.removeAll { $0 == transferId }
            }
        }
    }
}
