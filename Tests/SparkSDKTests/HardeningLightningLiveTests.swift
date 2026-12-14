import Foundation
import GRPCCore
import Testing
@testable import SparkSDK

extension HardeningIntegrationTests {
    /// A send interrupted after its swap, then paid again under an id the SDK chooses, as an app
    /// that did not keep the first id would: the operators refuse the second swap, the SDK names
    /// the open send, and resuming it pays once. Pays 10 sats, plus the SSP's fee.
    @Test("A Lightning send retried under a new id names the open send, which pays once", .timeLimit(.minutes(5)))
    func lightningSendRetriedUnderNewId() async throws {
        let pair = try await Self.makePair()
        defer { Task { await pair.sender.close(); await pair.receiver.close() } }
        let amount: Int64 = 10
        let invoice = try await pair.receiver.createLightningInvoice(amountSats: amount, memo: "retry test")
        let maxFee = max(try await pair.sender.getLightningSendFeeEstimate(encodedInvoice: invoice.paymentRequest), 1) + 5
        guard pair.senderSpendable >= 2 * (amount + maxFee) + 5 else {
            Issue.record(Comment(rawValue: "sender needs \(2 * (amount + maxFee) + 5) spendable sats, has \(pair.senderSpendable)"))
            return
        }
        _ = try await pair.receiver.claimPendingTransfers()
        let receiverBefore = try await pair.receiver.getBalance().satsBalance
        let senderBefore = try await pair.sender.getBalance().satsBalance
        let payment = try LightningPayment(
            paymentRequest: invoice.paymentRequest, maxFeeSats: maxFee, amountSats: nil, network: .mainnet
        )

        // The first attempt ends after the swap, as when the SSP request fails.
        let transferId = UUID().uuidString.lowercased()
        let held = try await pair.sender.startLightningSend(payment, transferId: transferId)
        #expect(held.id == transferId)
        let availableBefore = try await pair.sender.getBalance().satsBalance.available

        let retry: Result<String, any Swift.Error>
        do {
            retry = .success(try await pair.sender.payLightningInvoice(paymentRequest: invoice.paymentRequest, maxFeeSats: maxFee))
        } catch {
            retry = .failure(error)
        }
        // Resumed whatever the retry did, so the leaves are not left locked.
        let requestId = try await pair.sender.payLightningInvoice(
            paymentRequest: invoice.paymentRequest, maxFeeSats: maxFee, transferId: transferId
        )
        switch retry {
        case .failure(SparkError.lightningSendIncomplete(let named, let reason)):
            print("[\(pair.senderLabel)] the retry named transfer \(named): \(reason)")
            #expect(named == transferId)
        case .failure(let error):
            Issue.record(Comment(rawValue: "the retry did not name the open send: \(error)"))
        case .success(let second):
            Issue.record(Comment(rawValue: "the retry paid, as \(second)"))
        }
        #expect(try await pair.sender.getBalance().satsBalance.available == availableBefore)
        print("[\(pair.senderLabel)] resumed transfer \(transferId) as \(requestId)")

        var receiverAfter = receiverBefore
        for _ in 0..<10 where receiverAfter.owned < receiverBefore.owned + amount {
            try await Task.sleep(for: .seconds(3))
            _ = try await pair.receiver.claimPendingTransfers()
            receiverAfter = try await pair.receiver.getBalance().satsBalance
        }
        #expect(receiverAfter.owned == receiverBefore.owned + amount)

        // Once paid, another attempt pays nothing: it names the send that paid, or stops before
        // any swap when the SSP will not quote a paid invoice.
        do {
            let again = try await pair.sender.payLightningInvoice(paymentRequest: invoice.paymentRequest, maxFeeSats: maxFee)
            Issue.record(Comment(rawValue: "the paid invoice was paid again, as \(again)"))
        } catch SparkError.lightningSendIncomplete(let named, _) {
            #expect(named == transferId)
            let resumed = try await pair.sender.payLightningInvoice(
                paymentRequest: invoice.paymentRequest, maxFeeSats: maxFee, transferId: named
            )
            #expect(resumed == requestId)
        } catch {
            print("[\(pair.senderLabel)] another attempt at the paid invoice stopped: \(error)")
            // A refused swap must name the send that paid.
            #expect((error as? RPCError)?.code != .alreadyExists)
        }
        let senderAfter = try await pair.sender.getBalance().satsBalance
        print("[\(pair.senderLabel)] owned \(senderBefore.owned) -> \(senderAfter.owned)")
        #expect(senderBefore.owned - senderAfter.owned <= amount + maxFee)
    }
}
