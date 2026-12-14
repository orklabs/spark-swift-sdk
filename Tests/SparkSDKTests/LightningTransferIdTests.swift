import Foundation
import Testing
@testable import SparkSDK

/// The deprecated `idempotencyKey` overload of `payLightningInvoice`, reached through a protocol
/// requirement so the tests that exercise it build without deprecation warnings.
protocol DeprecatedLightningPay: Sendable {
    func payLightningInvoice(
        paymentRequest: String, maxFeeSats: Int64, amountSats: Int64?, idempotencyKey: String?, transferId: String?
    ) async throws -> String
}

extension SparkWallet: DeprecatedLightningPay {}

/// A Lightning send known by its transfer id alone: the preimage swap and the SSP request are
/// keyed by it, and a deprecated idempotency key stands for one derived from it.
@Suite("Lightning send transfer id")
struct LightningTransferIdTests {
    typealias Resume = LightningResumeTests

    @Test("Name-based UUIDs follow RFC 9562 version 5: the DNS namespace and www.example.com")
    func uuidV5() throws {
        let dns = try #require(UUID(uuidString: "6ba7b810-9dad-11d1-80b4-00c04fd430c8"))
        let uuid = LightningValidator.uuidV5(namespace: dns, name: Data("www.example.com".utf8))
        #expect(uuid.uuidString.lowercased() == "2ed6657d-e927-568b-95e1-2665a8aea6a2")
    }

    @Test("A deprecated idempotency key stands for one transfer id per key and wallet")
    func idempotencyKeyTransferIds() throws {
        let walletA = Data([0x02] + Array(repeating: 0x11, count: 32))
        let walletB = Data([0x02] + Array(repeating: 0x12, count: 32))
        let id = try LightningValidator.transferId(forIdempotencyKey: "order-42", identityPublicKey: walletA)
        // Pinned, computed apart from the SDK: a change would move every key's payment to a new id.
        #expect(id == "14f0eb22-b30d-556d-8c31-95bcb10adc8e")
        #expect(try LightningValidator.transferId(forIdempotencyKey: "order-42", identityPublicKey: walletA) == id)
        #expect(try LightningValidator.transferId(forIdempotencyKey: "order-43", identityPublicKey: walletA) != id)
        #expect(try LightningValidator.transferId(forIdempotencyKey: "order-42", identityPublicKey: walletB) != id)
        // Already in the form the SDK sends, and not the nil UUID.
        #expect(try LightningValidator.normalizeTransferId(id) == id)
        #expect(throws: SparkError.self) {
            _ = try LightningValidator.transferId(forIdempotencyKey: "", identityPublicKey: walletA)
        }
    }

    @Test("A preimage swap must be answered with the transfer it was sent under", .timeLimit(.minutes(1)))
    func preimageSwapAnswer() async throws {
        let state = FakeOperatorState { _ in false }
        var request = Spark_InitiatePreimageSwapRequest()
        request.transferRequest.transferID = Resume.transferId
        try await withFakeOperator(state) { wallet in
            var answer = Spark_Transfer()
            answer.id = Resume.transferId
            await state.answerPreimageSwaps(with: answer)
            #expect(try await wallet.submitPreimageSwap(request).id == Resume.transferId)
            for other in ["0199a8f0-0000-7000-8000-000000000002", ""] {
                answer.id = other
                await state.answerPreimageSwaps(with: answer)
                do {
                    _ = try await wallet.submitPreimageSwap(request)
                    Issue.record("a swap answered with transfer '\(other)' was taken for \(Resume.transferId)")
                } catch SparkError.lightningSendIncomplete(let transferId, _) {
                    #expect(transferId == Resume.transferId)
                }
            }
        }
        // Every swap is keyed by its transfer id.
        #expect(await state.preimageSwapIdempotencyKeys == Array(repeating: Resume.transferId, count: 3))
    }

    @Test("A deprecated idempotency key resumes the payment made under it, and is refused for another invoice",
          .timeLimit(.minutes(1)))
    func idempotencyKeyIsTransferId() async throws {
        let state = FakeOperatorState { _ in false }
        let invoice = try Resume.regtestInvoice()
        let paymentHash = try Bolt11Invoice.decode(invoice).paymentHash
        try await withFakeOperator(state) { wallet in
            let deprecated: any DeprecatedLightningPay = wallet
            let identity = wallet.signer.identityPublicKey
            let ssp = wallet.config.sspIdentityPublicKey
            let thisInvoiceId = try LightningValidator.transferId(forIdempotencyKey: "order-1", identityPublicKey: identity)
            let otherInvoiceId = try LightningValidator.transferId(forIdempotencyKey: "order-2", identityPublicKey: identity)
            await state.hold(Resume.heldSend(
                identity: identity, ssp: ssp, paymentHash: paymentHash, totalValue: 250_002, transferId: thisInvoiceId
            ))
            await state.hold(Resume.heldSend(
                identity: identity, ssp: ssp, paymentHash: Data(repeating: 0xAB, count: 32),
                totalValue: 250_002, transferId: otherInvoiceId
            ))
            // The key's payment is resumed under its id; the SSP stand-in is unreachable.
            do {
                _ = try await deprecated.payLightningInvoice(
                    paymentRequest: invoice, maxFeeSats: 5, amountSats: nil, idempotencyKey: "order-1", transferId: nil
                )
                Issue.record("the SSP stand-in is unreachable, so the send cannot complete")
            } catch SparkError.lightningSendIncomplete(let transferId, _) {
                #expect(transferId == thisInvoiceId)
            }
            // A key whose payment was for another invoice is refused before anything is locked.
            do {
                _ = try await deprecated.payLightningInvoice(
                    paymentRequest: invoice, maxFeeSats: 5, amountSats: nil, idempotencyKey: "order-2", transferId: nil
                )
                Issue.record("a key reused for another invoice was paid under")
            } catch SparkError.invalidArgument(let reason) {
                #expect(reason.contains("another invoice"))
            }
            // A key and a transfer id together are refused before any call.
            do {
                _ = try await deprecated.payLightningInvoice(
                    paymentRequest: invoice, maxFeeSats: 5, amountSats: nil, idempotencyKey: "order-1", transferId: Resume.transferId
                )
                Issue.record("a key and a transfer id were taken together")
            } catch SparkError.invalidArgument(let reason) {
                #expect(reason.contains("not both"))
            }
        }
        #expect(await state.methods == ["query_htlc", "query_htlc"])
    }
}
