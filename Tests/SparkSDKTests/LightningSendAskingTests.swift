import Foundation
import Testing
import GRPCCore
import Synchronization
@testable import SparkSDK

/// A clock that moves only when slept on or told to.
final class ManualAskingClock: AskingClock {
    private let start = ContinuousClock.now
    private let elapsed = Mutex<Duration>(.zero)
    private let pauses = Mutex<[Duration]>([])

    var now: ContinuousClock.Instant {
        start + elapsed.withLock { $0 }
    }

    func sleep(for duration: Duration) async throws {
        pauses.withLock { $0.append(duration) }
        advance(by: duration)
    }

    func advance(by duration: Duration) {
        elapsed.withLock { $0 += duration }
    }

    /// Every pause slept, in order.
    var slept: [Duration] {
        pauses.withLock { $0 }
    }
}

/// The clock of a cancelled task: every pause throws.
struct CancelledAskingClock: AskingClock {
    var now: ContinuousClock.Instant { .now }

    func sleep(for duration: Duration) async throws {
        throw CancellationError()
    }
}

/// How a Lightning send ended, for the tests to read.
enum LightningSendEnding {
    static func refused(_ outcome: Result<String, any Swift.Error>) -> (transferId: String, reason: String)? {
        guard case .failure(let error) = outcome,
              case let SparkError.lightningSendRefused(transferId, reason)? = error as? SparkError else {
            return nil
        }
        return (transferId, reason)
    }

    static func incomplete(_ outcome: Result<String, any Swift.Error>) -> (transferId: String, reason: String)? {
        guard case .failure(let error) = outcome,
              case let SparkError.lightningSendIncomplete(transferId, reason)? = error as? SparkError else {
            return nil
        }
        return (transferId, reason)
    }
}

/// The asking itself, on a clock the tests move: the reference SDK's `lightning-send-unanswered`
/// cases (0.17.0), with scripted asks in place of the SSP.
@Suite("Asking the SSP for a Lightning send")
struct LightningSendAskingTests {
    static let transferId = LightningResumeTests.transferId
    static let refusal = SspGraphQLError(messages: "refused", name: "InvalidInputException")

    /// What one scripted ask does.
    indirect enum Ask: Sendable {
        case answer
        case nothing
        case fail(any Swift.Error)
        /// The ask, after the clock moved on by the duration.
        case after(Duration, Ask)
    }

    /// The asking against `script`, one entry an ask and the last one repeating: how it ended,
    /// and the transfer id of every ask.
    static func ask(
        _ script: [Ask], sspFirstSeesTransfer: Bool = true, clock: any AskingClock = ManualAskingClock()
    ) async -> (outcome: Result<String, any Swift.Error>, asked: [String]) {
        var asking = LightningSendAsking()
        asking.clock = clock
        var asked: [String] = []
        do {
            let answer = try await asking.ask(transferId: transferId, sspFirstSeesTransfer: sspFirstSeesTransfer) { id in
                let step = script[min(asked.count, script.count - 1)]
                asked.append(id)
                return try perform(step, clock: clock)
            }
            return (.success(answer), asked)
        } catch {
            return (.failure(error), asked)
        }
    }

    static func perform(_ step: Ask, clock: any AskingClock) throws -> String? {
        switch step {
        case .answer:
            return "request"
        case .nothing:
            return nil
        case .fail(let error):
            throw error
        case let .after(duration, ask):
            (clock as? ManualAskingClock)?.advance(by: duration)
            return try perform(ask, clock: clock)
        }
    }

    @Test("An ask that drew no answer is asked again under the same transfer id, and the answer returned")
    func asksAgainUntilAnswered() async throws {
        let unanswered: [(String, Ask)] = [
            ("an answer without a request", .nothing),
            ("an unnamed GraphQL error", .fail(SspGraphQLError(messages: "Something went wrong.", name: nil))),
            ("the SSP's name for an unknown outcome",
             .fail(SspGraphQLError(messages: "unknown", name: LightningSendAsking.outcomeUnknownErrorName))),
            ("an HTTP error status", .fail(SparkError.graphqlError("HTTP 500"))),
            ("a lost connection", .fail(URLError(.networkConnectionLost))),
            ("a failed sign-in", .fail(SparkError.authenticationFailed("Invalid challenge response"))),
        ]
        for (label, first) in unanswered {
            let clock = ManualAskingClock()
            let (outcome, asked) = await Self.ask([first, .answer], clock: clock)
            #expect(try outcome.get() == "request", Comment(rawValue: label))
            #expect(asked == [Self.transferId, Self.transferId], Comment(rawValue: label))
            #expect(clock.slept == [.milliseconds(500)], Comment(rawValue: label))
        }
    }

    @Test("A refusal of the first ask of an id the SDK chose reports the payment refused, after one ask")
    func refusedFirstAsk() async throws {
        let (outcome, asked) = await Self.ask([.fail(Self.refusal), .answer])
        let refused = try #require(LightningSendEnding.refused(outcome))
        #expect(refused.transferId == Self.transferId)
        #expect(refused.reason.contains("InvalidInputException"))
        #expect(asked.count == 1)
    }

    @Test("A refusal of a caller's id, or after an ask that drew no answer, leaves the outcome unknown")
    func refusalsLeftUnknown() async throws {
        // The SSP may hold a request under the caller's id from an earlier payment.
        let (callers, callersAsked) = await Self.ask([.fail(Self.refusal), .answer], sspFirstSeesTransfer: false)
        let incomplete = try #require(LightningSendEnding.incomplete(callers))
        #expect(incomplete.transferId == Self.transferId)
        #expect(incomplete.reason.contains("InvalidInputException"))
        #expect(callersAsked.count == 1)
        // The unanswered ask may have gone through.
        let (late, lateAsked) = await Self.ask([.nothing, .fail(Self.refusal), .answer])
        #expect(LightningSendEnding.incomplete(late) != nil)
        #expect(lateAsked.count == 2)
    }

    @Test("An SSP that never answers is asked six times, with the reference SDK's pauses, then the outcome is unknown")
    func neverAnswered() async throws {
        let clock = ManualAskingClock()
        let (outcome, asked) = await Self.ask([.fail(URLError(.networkConnectionLost))], clock: clock)
        let incomplete = try #require(LightningSendEnding.incomplete(outcome))
        #expect(incomplete.reason.contains("6 ask(s)"))
        #expect(asked == Array(repeating: Self.transferId, count: 6))
        #expect(clock.slept == [.milliseconds(500), .milliseconds(1_500), .seconds(4), .seconds(8), .seconds(10)])
    }

    @Test("No ask starts 30 s after the first: a 40 s ask is the only one, and asks of 5 s fit four")
    func askingWindow() async {
        let slowClock = ManualAskingClock()
        let (slow, slowAsked) = await Self.ask([.after(.seconds(40), .nothing)], clock: slowClock)
        #expect(LightningSendEnding.incomplete(slow) != nil)
        #expect(slowAsked.count == 1)
        #expect(slowClock.slept.isEmpty)

        let clock = ManualAskingClock()
        let (outcome, asked) = await Self.ask([.after(.seconds(5), .nothing)], clock: clock)
        #expect(LightningSendEnding.incomplete(outcome) != nil)
        #expect(asked.count == 4)
        #expect(clock.slept == [.milliseconds(500), .milliseconds(1_500), .seconds(4)])
    }

    @Test("A send cancelled while it waits to ask again reports the outcome unknown at once")
    func cancelledWhileWaiting() async throws {
        let (outcome, asked) = await Self.ask([.nothing], clock: CancelledAskingClock())
        let incomplete = try #require(LightningSendEnding.incomplete(outcome))
        #expect(incomplete.reason.contains("stopped"))
        #expect(asked.count == 1)
    }

    @Test("Only a GraphQL error the SSP named is a refusal, and not its name for an unknown outcome")
    func refusalNames() {
        #expect(LightningSendAsking.refusalName(Self.refusal) == "InvalidInputException")
        #expect(LightningSendAsking.refusalName(SspGraphQLError(messages: "x", name: nil)) == nil)
        #expect(LightningSendAsking.refusalName(
            SspGraphQLError(messages: "x", name: LightningSendAsking.outcomeUnknownErrorName)
        ) == nil)
        #expect(LightningSendAsking.refusalName(SparkError.graphqlError("refused")) == nil)
        #expect(LightningSendAsking.refusalName(URLError(.badServerResponse)) == nil)
    }
}

/// One delivery of a call to a stub SSP.
@Suite("SSP single delivery")
struct SspSingleDeliveryTests {
    final class Tally: Sendable {
        private let count = Mutex(0)

        func add() {
            count.withLock { $0 += 1 }
        }

        var value: Int {
            count.withLock { $0 }
        }
    }

    /// How one delivery went: the error it ended with, the sessions dropped, the calls the stub got.
    struct Delivery {
        let error: (any Swift.Error)?
        let dropped: Int
        let calls: Int
    }

    /// One delivery to a stub answering `reply`.
    static func deliver(_ reply: StubSsp.Reply) async -> Delivery {
        let host = "\(UUID().uuidString.lowercased()).ssp.test"
        let endpoint = StubSsp.endpoint(host: host, replies: [reply, .empty])
        let dropped = Tally()
        let client = SspGraphQLClient(
            session: endpoint.session, sspURL: endpoint.url, getToken: { "token" }, invalidateToken: { _ in dropped.add() }
        )
        var failure: (any Swift.Error)?
        do {
            _ = try await client.executeOnce(
                query: GraphQLMutations.requestLightningSend, variables: ["user_outbound_transfer_external_id": "t"]
            )
        } catch {
            failure = error
        }
        return Delivery(error: failure, dropped: dropped.value, calls: StubSsp.askedTransferIds(host).count)
    }

    @Test("An HTTP 502 or a lost connection is not sent again: the SSP may have run the call")
    func notSentAgain() async {
        for reply in [StubSsp.Reply.httpStatus(502), .httpStatus(503), .connectionLost] {
            let delivery = await Self.deliver(reply)
            #expect(delivery.error != nil, Comment(rawValue: "\(reply)"))
            #expect(LightningSendAsking.refusalName(delivery.error ?? URLError(.unknown)) == nil, Comment(rawValue: "\(reply)"))
            #expect(delivery.calls == 1, Comment(rawValue: "\(reply)"))
            #expect(delivery.dropped == 0, Comment(rawValue: "\(reply)"))
        }
    }

    @Test("A GraphQL error keeps the name the SSP gave its first error")
    func namedErrors() async {
        let named = await Self.deliver(.graphQLError(message: "refused", name: "InvalidInputException")).error
        #expect((named as? SspGraphQLError)?.name == "InvalidInputException")
        #expect((named as? SspGraphQLError)?.messages == "refused")
        let unnamed = await Self.deliver(.graphQLError(message: "Something went wrong.", name: nil)).error
        #expect(unnamed is SspGraphQLError)
        #expect((unnamed as? SspGraphQLError)?.name == nil)
    }

    @Test("A refused session is dropped and the call not sent again, and is no refusal whatever its name")
    func refusedSession() async {
        let replies: [StubSsp.Reply] = [
            .httpStatus(401), .httpStatus(403), .graphQLError(message: "Unauthorized", name: "SparkUnauthorizedException"),
        ]
        for reply in replies {
            let delivery = await Self.deliver(reply)
            #expect(delivery.error is SparkError, Comment(rawValue: "\(reply)"))
            #expect(delivery.dropped == 1, Comment(rawValue: "\(reply)"))
            #expect(delivery.calls == 1, Comment(rawValue: "\(reply)"))
        }
    }
}

/// A wallet's Lightning send request against a stub SSP: the reference SDK's
/// `lightning-send-unanswered` cases (0.17.0), from the swap the coordinator holds onwards.
@Suite("Lightning send against a stub SSP")
struct LightningSendStubSspTests {
    static let transferId = LightningResumeTests.transferId
    static let refusal = StubSsp.Reply.graphQLError(message: "refused", name: "InvalidInputException")

    /// How a request went: how it ended, the transfer id of every ask, and the sign-ins.
    struct Run {
        let outcome: Result<String, any Swift.Error>
        let asked: [String]
        let signIns: Int
    }

    /// A wallet's request for the regtest invoice's payment, against a stub answering `replies`.
    static func requestSend(
        _ replies: [StubSsp.Reply], sspFirstSeesTransfer: Bool = true, refusedSignIns: Int = 0
    ) async throws -> Run {
        let host = "\(UUID().uuidString.lowercased()).ssp.test"
        let endpoint = StubSsp.endpoint(host: host, replies: replies, refusedSignIns: refusedSignIns)
        let config = SparkConfig(
            network: .regtest,
            signingOperators: [SigningOperatorConfig(
                address: "http://127.0.0.1:1", identifier: FakeOperator.operatorIdentifier,
                identityPublicKeyHex: "03dfbdff4b6332c220f8fa2ba8ed496c698ceada563fa01b67d9983bfc5c95e763"
            )],
            sspURL: endpoint.url,
            sspIdentityPublicKeyHex: "022bf283544b16c0622daecb79422007d167eca6ce9f0c98c0c49833b1f7170bfe"
        )
        let wallet = SparkWallet(
            config: config,
            signer: try SparkSigner(
                mnemonic: "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about",
                account: 0
            ),
            sspSession: endpoint.session
        )
        let payment = try LightningPayment(
            paymentRequest: try LightningResumeTests.regtestInvoice(), maxFeeSats: 5, amountSats: nil, network: .regtest
        )
        let outcome: Result<String, any Swift.Error>
        do {
            outcome = .success(try await LightningSendAsking.$current.withValue(.immediate) {
                try await wallet.requestLightningSend(
                    payment, transferId: transferId, sspFirstSeesTransfer: sspFirstSeesTransfer
                )
            })
        } catch {
            outcome = .failure(error)
        }
        await wallet.close()
        return Run(outcome: outcome, asked: StubSsp.askedTransferIds(host), signIns: StubSsp.signIns(host))
    }

    @Test("Asks again after an SSP failure that is no answer, and returns the request the SSP holds")
    func asksAgain() async throws {
        let held = StubSsp.Reply.held(invoice: try LightningResumeTests.regtestInvoice())
        let unanswered: [(String, StubSsp.Reply)] = [
            ("an internal SSP error", .graphQLError(message: "Something went wrong.", name: nil)),
            ("an HTTP error status", .httpStatus(500)),
            ("an empty answer", .empty),
            ("the SSP saying it cannot read the outcome",
             .graphQLError(message: "unknown", name: LightningSendAsking.outcomeUnknownErrorName)),
            ("a lost connection", .connectionLost),
        ]
        for (label, first) in unanswered {
            let run = try await Self.requestSend([first, held])
            #expect((try? run.outcome.get()) == "request", Comment(rawValue: label))
            #expect(run.asked == [Self.transferId, Self.transferId], Comment(rawValue: label))
        }
    }

    @Test("Each ask is sent once: a 502 is not sent again, so a refusal after it leaves the outcome unknown")
    func eachAskSentOnce() async throws {
        let run = try await Self.requestSend([.httpStatus(502), Self.refusal])
        #expect(LightningSendEnding.incomplete(run.outcome) != nil)
        #expect(run.asked.count == 2)
    }

    @Test("Asks again under a new session when the SSP refused one, or when signing in failed")
    func sessions() async throws {
        let held = StubSsp.Reply.held(invoice: try LightningResumeTests.regtestInvoice())
        let expired = try await Self.requestSend([.httpStatus(401), held])
        #expect((try? expired.outcome.get()) == "request")
        #expect(expired.asked.count == 2)
        #expect(expired.signIns == 2)
        // The SSP names the failed sign-in, which says nothing about the payment.
        let failed = try await Self.requestSend([held], refusedSignIns: 1)
        #expect((try? failed.outcome.get()) == "request")
        #expect(failed.asked.count == 1)
        #expect(failed.signIns == 2)
    }

    @Test("A refusal under an id the SDK chose is the SSP not paying; under the caller's id, or late, it is unknown")
    func refusals() async throws {
        let chosen = try await Self.requestSend([Self.refusal])
        let refused = try #require(LightningSendEnding.refused(chosen.outcome))
        #expect(refused.transferId == Self.transferId)
        #expect(refused.reason.contains("InvalidInputException"))
        #expect(chosen.asked.count == 1)

        let callers = try await Self.requestSend([Self.refusal], sspFirstSeesTransfer: false)
        #expect(LightningSendEnding.incomplete(callers.outcome)?.transferId == Self.transferId)
        #expect(callers.asked.count == 1)

        let late = StubSsp.Reply.graphQLError(message: "exists", name: "SparkRequestAlreadyExistException")
        let afterUnanswered = try await Self.requestSend([.httpStatus(500), late])
        #expect(LightningSendEnding.incomplete(afterUnanswered.outcome) != nil)
        #expect(afterUnanswered.asked.count == 2)
    }

    @Test("An SSP that keeps failing to answer is asked six times, then the outcome is unknown")
    func neverAnswers() async throws {
        let run = try await Self.requestSend([.connectionLost])
        #expect(LightningSendEnding.incomplete(run.outcome)?.transferId == Self.transferId)
        #expect(run.asked == Array(repeating: Self.transferId, count: 6))
    }

    @Test("The request the SSP holds must be a send of this invoice that it does not report unpaid, and is not asked for again")
    func heldRequestChecked() async throws {
        let invoice = try LightningResumeTests.regtestInvoice()
        let other = try await Self.requestSend([.held(invoice: Bolt11InvoiceTests.coffee2500u)])
        #expect(LightningSendEnding.incomplete(other.outcome)?.reason.contains("another invoice") == true)
        #expect(other.asked.count == 1)
        let failed = try await Self.requestSend([.held(invoice: invoice, status: "LIGHTNING_PAYMENT_FAILED")])
        #expect(LightningSendEnding.incomplete(failed.outcome)?.reason.contains("not paid") == true)
        #expect(failed.asked.count == 1)
    }
}

/// Resuming a held Lightning send against a fake operator and a stub SSP.
@Suite("Lightning send resume against a stub SSP")
struct LightningResumeStubSspTests {
    typealias Resume = LightningResumeTests

    /// How a resume went: how it ended, the transfer id of every ask, and the operator's calls.
    struct Run {
        let outcome: Result<String, any Swift.Error>
        let asked: [String]
        let methods: [String]
    }

    /// Pays the regtest invoice under `Resume.transferId`, which the operator holds a swap under,
    /// against a stub answering `replies`; the operator's lookup fails if `lookupFails`.
    static func resume(_ replies: [StubSsp.Reply], lookupFails: Bool = false) async throws -> Run {
        let state = FakeOperatorState { _ in false }
        let invoice = try Resume.regtestInvoice()
        let paymentHash = try Bolt11Invoice.decode(invoice).paymentHash
        let host = "\(UUID().uuidString.lowercased()).ssp.test"
        let outcome = try await withFakeOperator(state, ssp: StubSsp.endpoint(host: host, replies: replies)) { wallet in
            await state.hold(Resume.heldSend(
                identity: wallet.signer.identityPublicKey, ssp: wallet.config.sspIdentityPublicKey,
                paymentHash: paymentHash, totalValue: 250_002
            ))
            if lookupFails {
                await state.failHtlcQueries(with: RPCError(code: .failedPrecondition, message: "lookup failed"))
            }
            do {
                return Result<String, any Swift.Error>.success(try await wallet.payLightningInvoice(
                    paymentRequest: invoice, maxFeeSats: 5, transferId: Resume.transferId
                ))
            } catch {
                return .failure(error)
            }
        }
        return Run(outcome: outcome, asked: StubSsp.askedTransferIds(host), methods: await state.methods)
    }

    @Test("Resuming asks the SSP again until it answers, without swapping again", .timeLimit(.minutes(1)))
    func asksAgain() async throws {
        let held = StubSsp.Reply.held(invoice: try Resume.regtestInvoice())
        let run = try await Self.resume([.graphQLError(message: "Something went wrong.", name: nil), held])
        #expect((try? run.outcome.get()) == "request")
        #expect(run.asked == [Resume.transferId, Resume.transferId])
        #expect(run.methods == ["query_htlc"])
    }

    @Test("A resumed send the SSP refuses is left unknown: it may hold the request from before", .timeLimit(.minutes(1)))
    func refusedResume() async throws {
        let run = try await Self.resume([LightningSendStubSspTests.refusal])
        #expect(LightningSendEnding.incomplete(run.outcome)?.transferId == Resume.transferId)
        #expect(run.asked.count == 1)
    }

    @Test("A resume whose lookup fails reports the send incomplete under its id, asking the SSP nothing",
          .timeLimit(.minutes(1)))
    func lookupFails() async throws {
        let run = try await Self.resume([.held(invoice: try Resume.regtestInvoice())], lookupFails: true)
        #expect(LightningSendEnding.incomplete(run.outcome)?.transferId == Resume.transferId)
        #expect(run.asked.isEmpty)
        #expect(run.methods == ["query_htlc"])
    }
}
