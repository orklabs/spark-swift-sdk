import Foundation

/// The time a Lightning send's asking runs on. Tests replace it.
protocol AskingClock: Sendable {
    var now: ContinuousClock.Instant { get }
    func sleep(for duration: Duration) async throws
}

struct SystemAskingClock: AskingClock {
    var now: ContinuousClock.Instant { .now }

    func sleep(for duration: Duration) async throws {
        try await Task.sleep(for: duration)
    }
}

/// How `payLightningInvoice` asks the SSP to pay from a swap the coordinator holds: again while
/// the SSP gives no answer, as the reference SDK asks since 0.17.0 (`requestLightningSendForSwap`).
///
/// The swap is committed by the time the SSP is asked, so a failed ask does not show the payment
/// failed: the SSP may have paid and lost its answer. It answers a repeat under the same transfer
/// id with the request it already holds, which makes asking again safe. Only an error the SSP
/// names is a refusal. A failed connection, an HTTP error status, an unnamed GraphQL error, an
/// answer without a request, a refused session and the SSP's own name for an outcome it cannot
/// read are no answer.
struct LightningSendAsking: Sendable {
    /// The asking `payLightningInvoice` does; tests bind a faster one.
    @TaskLocal static var current = LightningSendAsking()

    /// The pause before each ask after the first: six asks at most.
    var reaskDelays: [Duration] = [.milliseconds(500), .milliseconds(1_500), .seconds(4), .seconds(8), .seconds(10)]
    /// No ask starts this long after the first did. An ask has no deadline of its own, so one that
    /// hangs can outlast it.
    var noNewAskAfter: Duration = .seconds(30)
    var clock: any AskingClock = SystemAskingClock()

    /// The SSP's name for an error that leaves the payment's outcome unknown to it too.
    static let outcomeUnknownErrorName = "SparkLightningSendOutcomeUnknownException"

    /// Ask the SSP to pay from the swap held under `transferId` until `request` returns its
    /// answer, asking again while it returns nil or throws an error that is no answer.
    ///
    /// - Parameter sspFirstSeesTransfer: The SDK chose the transfer id for this call, so the SSP
    ///   cannot hold a request under it from before. Only then does a refusal of the first ask
    ///   show the payment was not made.
    /// - Throws: `SparkError.lightningSendRefused` when the SSP refused the first ask of an id it
    ///   cannot have seen; `SparkError.lightningSendIncomplete` on any other ending without an
    ///   answer.
    func ask<Answer: Sendable>(
        transferId: String,
        sspFirstSeesTransfer: Bool,
        _ request: (_ transferId: String) async throws -> Answer?
    ) async throws -> Answer {
        let startedAt = clock.now
        var asks = 0
        var lastFailure = "no answer"
        for attempt in 0...reaskDelays.count {
            if attempt > 0 {
                let delay = reaskDelays[attempt - 1]
                guard startedAt.duration(to: clock.now) + delay <= noNewAskAfter else { break }
                do {
                    try await clock.sleep(for: delay)
                } catch {
                    throw SparkError.lightningSendIncomplete(
                        transferId: transferId,
                        reason: "stopped before asking the SSP again (\(error)): \(asks) ask(s) drew no answer, "
                            + "the last \(lastFailure)"
                    )
                }
            }
            asks += 1
            do {
                if let answer = try await request(transferId) {
                    return answer
                }
                lastFailure = "an answer without a Lightning send request"
            } catch {
                guard let refusal = Self.refusalName(error) else {
                    lastFailure = String(describing: error)
                    continue
                }
                if attempt == 0 && sspFirstSeesTransfer {
                    throw SparkError.lightningSendRefused(transferId: transferId, reason: String(describing: error))
                }
                throw SparkError.lightningSendIncomplete(
                    transferId: transferId,
                    reason: "the SSP refused ask \(asks) with \(refusal), and may hold a request under the transfer id "
                        + "from before it"
                )
            }
        }
        throw SparkError.lightningSendIncomplete(
            transferId: transferId, reason: "\(asks) ask(s) of the SSP drew no answer, the last \(lastFailure)"
        )
    }

    /// The SSP's name for the refusal `error` carries, or nil when it is no answer: anything but a
    /// GraphQL error the SSP named, and the name for an outcome it cannot read.
    static func refusalName(_ error: any Swift.Error) -> String? {
        guard let graphQLError = error as? SspGraphQLError, let name = graphQLError.name,
              name != outcomeUnknownErrorName else {
            return nil
        }
        return name
    }
}
