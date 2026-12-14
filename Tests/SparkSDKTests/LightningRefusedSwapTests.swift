import Foundation
import Testing
import GRPCCore
@testable import SparkSDK

/// A preimage swap the operators refused, against a local operator stand-in: an earlier send the
/// refusal leaves open is reported in place of the refusal.
@Suite("Lightning send refused swap")
struct LightningRefusedSwapTests {
    typealias Resume = LightningResumeTests

    /// The id of the swap the tests submit, a fresh one the operators refuse.
    static let refusedId = "0199a8f0-0000-7000-8000-0000000000c1"
    static let duplicate = RPCError(
        code: .alreadyExists, message: "preimage request already exists for paymentHash"
    )

    /// How a refused swap of the regtest invoice under `refusedId` ended, against an operator
    /// that holds what `prepare` gives it, and the calls the operator got.
    static func refusedSwap(
        _ refusal: RPCError = duplicate,
        prepare: @Sendable (SparkWallet, FakeOperatorState, Data) async -> Void = { _, _, _ in }
    ) async throws -> (outcome: Result<Spark_Transfer, any Swift.Error>, methods: [String]) {
        let state = FakeOperatorState { _ in false }
        let paymentHash = try Bolt11Invoice.decode(try Resume.regtestInvoice()).paymentHash
        var request = Spark_InitiatePreimageSwapRequest()
        request.paymentHash = paymentHash
        request.transferRequest.transferID = refusedId
        let swap = request
        let outcome = try await withFakeOperator(state) { wallet in
            await state.failPreimageSwaps(with: refusal)
            await prepare(wallet, state, paymentHash)
            do {
                return Result<Spark_Transfer, any Swift.Error>.success(try await wallet.submitPreimageSwap(swap))
            } catch {
                return .failure(error)
            }
        }
        return (outcome, await state.methods)
    }

    static func refusal(_ outcome: Result<Spark_Transfer, any Swift.Error>) -> RPCError? {
        guard case .failure(let error) = outcome else { return nil }
        return error as? RPCError
    }

    @Test("A swap refused for this wallet's earlier send of the invoice reports that send's transfer id to resume",
          .timeLimit(.minutes(1)))
    func earlierSendOfInvoice() async throws {
        let (outcome, methods) = try await Self.refusedSwap { wallet, state, paymentHash in
            // A returned send of the invoice, and a held one under another id, are this wallet's.
            var returned = Resume.heldSend(
                identity: wallet.signer.identityPublicKey, ssp: wallet.config.sspIdentityPublicKey,
                paymentHash: paymentHash, totalValue: 250_002, transferId: "0199a8f0-0000-7000-8000-0000000000c2"
            )
            returned.status = .returned
            returned.transfer.status = .returned
            await state.hold(returned)
            await state.hold(Resume.heldSend(
                identity: wallet.signer.identityPublicKey, ssp: wallet.config.sspIdentityPublicKey,
                paymentHash: paymentHash, totalValue: 250_002, transferId: Resume.transferId.uppercased()
            ))
        }
        guard case .failure(SparkError.lightningSendIncomplete(let transferId, let reason)) = outcome else {
            Issue.record("expected the earlier send's id, got \(outcome)")
            return
        }
        #expect(transferId == Resume.transferId)
        #expect(reason.contains("earlier send"))
        #expect(methods == ["initiate_preimage_swap_v3", "query_htlc"])
    }

    @Test("A duplicate refusal stands when no send of the invoice from this wallet is held, or the lookup fails",
          .timeLimit(.minutes(1)))
    func refusalStands() async throws {
        // Another wallet's send of the same invoice holds its payment hash.
        let (otherWallet, otherMethods) = try await Self.refusedSwap { wallet, state, paymentHash in
            await state.hold(Resume.heldSend(
                identity: Data([0x02] + Array(repeating: 0x33, count: 32)), ssp: wallet.config.sspIdentityPublicKey,
                paymentHash: paymentHash, totalValue: 250_002
            ))
        }
        #expect(Self.refusal(otherWallet)?.code == .alreadyExists)
        #expect(otherMethods == ["initiate_preimage_swap_v3", "query_htlc"])
        // This wallet's only send of the invoice came back.
        let (returned, _) = try await Self.refusedSwap { wallet, state, paymentHash in
            var held = Resume.heldSend(
                identity: wallet.signer.identityPublicKey, ssp: wallet.config.sspIdentityPublicKey,
                paymentHash: paymentHash, totalValue: 250_002
            )
            held.transfer.status = .expired
            await state.hold(held)
        }
        #expect(Self.refusal(returned)?.code == .alreadyExists)
        let (lookupFailed, _) = try await Self.refusedSwap { wallet, state, paymentHash in
            await state.hold(Resume.heldSend(
                identity: wallet.signer.identityPublicKey, ssp: wallet.config.sspIdentityPublicKey,
                paymentHash: paymentHash, totalValue: 250_002
            ))
            await state.failHtlcQueries(with: RPCError(code: .internalError, message: "lookup failed"))
        }
        #expect(Self.refusal(lookupFailed)?.code == .alreadyExists)
    }

    @Test("Another refusal is not looked up", .timeLimit(.minutes(1)))
    func otherRefusals() async throws {
        let (outcome, methods) = try await Self.refusedSwap(
            RPCError(code: .failedPrecondition, message: "leaf is not available")
        ) { wallet, state, paymentHash in
            await state.hold(Resume.heldSend(
                identity: wallet.signer.identityPublicKey, ssp: wallet.config.sspIdentityPublicKey,
                paymentHash: paymentHash, totalValue: 250_002
            ))
        }
        #expect(Self.refusal(outcome)?.code == .failedPrecondition)
        #expect(methods == ["initiate_preimage_swap_v3"])
    }

    @Test("A refused swap under an id whose Spark send is open reports that send unknown, as the reference SDK does",
          .timeLimit(.minutes(1)))
    func openSparkSend() async throws {
        let (unresolved, _) = try await Self.refusedSwap { wallet, _, _ in
            wallet.sendAttempts.recordUnresolved(AttemptedSend(transferId: Self.refusedId))
        }
        guard case .failure(SparkError.sendOutcomeUnknown(let unresolvedId, _)) = unresolved else {
            Issue.record("expected the unresolved send to stay unknown, got \(unresolved)")
            return
        }
        #expect(unresolvedId == Self.refusedId)
        let (underWay, _) = try await Self.refusedSwap(
            RPCError(code: .failedPrecondition, message: "leaf is not available")
        ) { wallet, _, _ in
            #expect(wallet.sendAttempts.start(Self.refusedId))
        }
        guard case .failure(SparkError.sendOutcomeUnknown(let underWayId, _)) = underWay else {
            Issue.record("expected the send under way to stay unknown, got \(underWay)")
            return
        }
        #expect(underWayId == Self.refusedId)
    }
}
