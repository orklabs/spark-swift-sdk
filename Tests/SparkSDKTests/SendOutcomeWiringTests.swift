import Foundation
import SparkFrostBindings
import Testing
import GRPCCore
@testable import SparkSDK

/// A Spark send whose start call fails, through the real transport, interceptors and lookup, against
/// operator stand-ins: what goes out again, what is looked up, and what the caller is told.
@Suite("Send outcome against operators")
struct SendOutcomeWiringTests {
    private static let mnemonic =
        "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
    private static let callerID = "018f47f2-1c2d-7abc-8def-0123456789ab"
    private static let unavailableLeaf = RPCError(
        code: .failedPrecondition, message: "leaf leaf-1 is not available to transfer"
    )

    private let signer: SparkSigner
    private let receiver: Data

    init() throws {
        signer = try SparkSigner(mnemonic: Self.mnemonic, account: 0)
        receiver = try SendOutcomeTests.publicKey(0x03)
    }

    // MARK: - A leaf the wallet can send

    private func p2tr(_ key: Data) throws -> Data {
        Data([0x51, 0x20]) + (try getTaprootPubkey(verifyingPubkey: key)).dropFirst()
    }

    private func tx(spending outpoint: (txid: Data, vout: UInt32), sequence: UInt32, outputs: [RawTransaction.Output]) -> Data {
        RawTransaction(
            version: 3,
            inputs: [RawTransaction.Input(previousTxid: outpoint.txid, previousIndex: outpoint.vout, sequence: sequence)],
            outputs: outputs,
            locktime: 0, hasWitnessSerialization: false
        ).serialized(includeWitness: true)
    }

    /// An AVAILABLE 5,000-sat leaf owned by the wallet, with its node, direct and refund
    /// transactions.
    private func leafNode(_ id: String = "leaf-1") throws -> Spark_TreeNode {
        let verifyingKey = signer.identityPublicKey
        var node = Spark_TreeNode()
        node.id = id
        node.treeID = "tree"
        node.value = 5_000
        node.status = "AVAILABLE"
        node.ownerIdentityPublicKey = signer.identityPublicKey
        node.verifyingPublicKey = verifyingKey
        let parentOutpoint = (txid: Data(repeating: 0xAB, count: 32), vout: UInt32(0))
        node.nodeTx = tx(spending: parentOutpoint, sequence: (1 << 30) | 2000,
                         outputs: [RawTransaction.Output(value: 5_000, scriptPubKey: try p2tr(verifyingKey))])
        node.directTx = tx(spending: parentOutpoint, sequence: (1 << 30) | 2050,
                           outputs: [RawTransaction.Output(value: 4_045, scriptPubKey: try p2tr(verifyingKey))])
        let ownRefund = [RawTransaction.Output(
            value: 4_045, scriptPubKey: try p2tr(try signer.deriveLeafSigningKeyPair(id).publicKey)
        )]
        node.refundTx = tx(spending: (try RawTransaction.parse(node.nodeTx).txid, 0), sequence: (1 << 30) | 2000, outputs: ownRefund)
        node.directRefundTx = tx(spending: (try RawTransaction.parse(node.directTx).txid, 0), sequence: (1 << 30) | 2050,
                                 outputs: ownRefund)
        node.directFromCpfpRefundTx = tx(spending: (try RawTransaction.parse(node.nodeTx).txid, 0), sequence: (1 << 30) | 2050,
                                         outputs: ownRefund)
        return node
    }

    /// A coordinator stand-in holding one sendable leaf, whose start calls do what `script` says.
    private func operatorState(_ script: [FakeOperatorState.StartTransfer]) async throws -> FakeOperatorState {
        let state = FakeOperatorState { _ in false }
        await state.setNodes([try leafNode()])
        await state.setStartTransfer(script)
        return state
    }

    /// Runs `body` against a wallet whose coordinator is `coordinator`, with one participant that
    /// holds no transfer: a send's key tweak needs two operators.
    private func withSendingWallet<T: Sendable>(
        _ coordinator: FakeOperatorState,
        participant: FakeOperatorState = FakeOperatorState { _ in false },
        _ body: (SparkWallet) async throws -> T
    ) async throws -> T {
        try await withFakeOperators([coordinator, participant], body)
    }

    private func send(_ wallet: SparkWallet, transferId: String? = nil) async throws -> SparkTransfer {
        try await wallet.send(receiverIdentityPublicKey: receiver, amountSats: 5_000, transferId: transferId)
    }

    /// The id a send reported unknown, or nil when it ended otherwise.
    private func unknownID(_ wallet: SparkWallet, transferId: String? = nil) async -> String? {
        do {
            _ = try await send(wallet, transferId: transferId)
        } catch SparkError.sendOutcomeUnknown(let id, _) {
            return id
        } catch {
            Issue.record("the send failed with \(error), not an unknown outcome")
            return nil
        }
        Issue.record("the send succeeded")
        return nil
    }

    // MARK: - One operator

    @Test("A send whose answer was lost after it committed returns the committed transfer")
    func committedAnswerLost() async throws {
        let state = try await operatorState([.commitThenFail(RPCError(code: .internalError, message: "stream reset"))])
        let transfer = try await withSendingWallet(state) { wallet in try await send(wallet) }

        let requests = await state.startTransferRequests
        #expect(requests.count == 1)
        #expect(transfer.id == requests.first?.transferID)
        #expect(transfer.id == transfer.id.lowercased() && UUID(uuidString: transfer.id) != nil)
        #expect(await state.methods.contains("query_transfers_by_id"))
    }

    @Test("A refusal for an unavailable leaf that left no row resends once, under the same id")
    func refusedLeafResends() async throws {
        let state = try await operatorState([.fail(Self.unavailableLeaf), .commit])
        let transfer = try await withSendingWallet(state) { wallet in try await send(wallet) }

        let requests = await state.startTransferRequests
        #expect(requests.count == 2)
        #expect(requests.map(\.transferID) == [transfer.id, transfer.id])
    }

    @Test("A refusal answering a copy the transport sent again proves nothing: unknown, and no resend")
    func refusalAfterTransportResend() async throws {
        let state = try await operatorState([
            .fail(RPCError(code: .unavailable, message: "connection closed")), .fail(Self.unavailableLeaf),
        ])
        let (id, resolved) = try await withSendingWallet(state) { wallet in
            let id = try #require(await unknownID(wallet))
            return (id, try await wallet.resolveSendOutcome(transferId: id))
        }

        // The transport's first attempt and its retry, and nothing the SDK sent again itself.
        let requests = await state.startTransferRequests
        #expect(requests.map(\.transferID) == [id, id])
        guard case .unknown = resolved else {
            Issue.record("resolved as \(resolved)")
            return
        }
    }

    @Test("A send with no answer is unknown; a retry under its id settles it, and resolving then finds it")
    func unknownThenRetried() async throws {
        let state = try await operatorState([.fail(RPCError(code: .internalError, message: "stream reset"))])
        try await withSendingWallet(state) { wallet in
            let id = try #require(await unknownID(wallet))
            guard case .unknown = try await wallet.resolveSendOutcome(transferId: id) else {
                Issue.record("an unanswered send resolved as something other than unknown")
                return
            }

            await state.setStartTransfer([.commit])
            let transfer = try await send(wallet, transferId: id.uppercased())
            #expect(transfer.id == id)
            guard case .committed(let committed) = try await wallet.resolveSendOutcome(transferId: id) else {
                Issue.record("the committed retry did not resolve as committed")
                return
            }
            #expect(committed.id == id)
        }
        let ids = await state.startTransferRequests.map(\.transferID)
        #expect(ids.count == 2 && Set(ids).count == 1)
    }

    @Test("A retry under an unresolved id that cannot go out is reported unknown again")
    func earlierSendStaysOpen() async throws {
        let state = try await operatorState([.fail(RPCError(code: .internalError, message: "stream reset"))])
        try await withSendingWallet(state) { wallet in
            let id = try #require(await unknownID(wallet))
            // Nothing left to select: the retry fails before its start call.
            await state.setNodes([])
            #expect(await unknownID(wallet, transferId: id) == id)
            // Under a fresh id the same failure is the selection's own.
            do {
                _ = try await send(wallet)
                Issue.record("a send with no leaves succeeded")
            } catch SparkError.sendOutcomeUnknown {
                Issue.record("a send that never went out was reported unknown")
            } catch {}
        }
        #expect(await state.startTransferRequests.count == 1)
    }

    @Test("A send under an id an earlier committed send holds reports the id in use, with that transfer")
    func idInUse() async throws {
        let state = try await operatorState([.fail(RPCError(code: .alreadyExists, message: "transfer already exists"))])
        await state.know(FakeOperator.storedTransfer(
            id: Self.callerID, sender: signer.identityPublicKey, leaves: [("earlier-leaf", receiver)], status: .completed
        ))
        try await withSendingWallet(state) { wallet in
            do {
                _ = try await send(wallet, transferId: Self.callerID)
                Issue.record("the send succeeded")
            } catch SparkError.transferIdInUse(let id, let transfer) {
                #expect(id == Self.callerID)
                #expect(transfer.id == Self.callerID)
            }
        }
    }

    @Test("A start call no copy of which got past authentication is reported as is, without a lookup")
    func failedBeforeDispatch() async throws {
        let refusal = RPCError(code: .permissionDenied, message: "identity not allowed")
        let state = try await operatorState([.refuseToken(thenVerificationsFail: [refusal]), .commit])
        let participant = FakeOperatorState { _ in false }
        try await withSendingWallet(state, participant: participant) { wallet in
            do {
                _ = try await send(wallet)
                Issue.record("the send succeeded")
            } catch let error as RPCError {
                #expect(error.code == .permissionDenied)
            }
        }
        #expect(await state.startTransferRequests.count == 1)
        #expect(!(await state.methods.contains("query_transfers_by_id")))
        #expect(!(await participant.methods.contains("query_transfers_by_id")))
    }

    @Test("A transfer id must be a UUID other than nil, and goes out lower-cased")
    func transferIDs() async throws {
        let state = try await operatorState([.commit])
        try await withSendingWallet(state) { wallet in
            for invalid in ["not-a-uuid", "00000000-0000-0000-0000-000000000000"] {
                await #expect(throws: SparkError.self) { _ = try await send(wallet, transferId: invalid) }
            }
            #expect(await state.methods.isEmpty)
            let transfer = try await send(wallet, transferId: Self.callerID.uppercased())
            #expect(transfer.id == Self.callerID)
        }
        #expect(await state.startTransferRequests.map(\.transferID) == [Self.callerID])
    }

    // MARK: - A coordinator and two participants

    /// A `grpc-timeout` header's duration.
    private static func duration(ofTimeout header: String) -> Duration? {
        guard let unit = header.last, let value = Int64(header.dropLast()) else {
            return nil
        }
        switch unit {
        case "H": return .seconds(value * 3_600)
        case "M": return .seconds(value * 60)
        case "S": return .seconds(value)
        case "m": return .milliseconds(value)
        case "u": return .microseconds(value)
        case "n": return .nanoseconds(value)
        default: return nil
        }
    }

    @Test("The lookup asks each operator once, the participants only about ids the coordinator lacks, each within its deadline")
    func lookupAsksEachOnce() async throws {
        let otherID = "018f47f2-1c2d-7abc-8def-0123456789ac"
        let states = (0..<3).map { _ in FakeOperatorState { _ in false } }
        await states[0].know(FakeOperator.storedTransfer(
            id: Self.callerID, sender: signer.identityPublicKey, leaves: [("leaf-1", receiver)], status: .senderKeyTweaked
        ))
        let views = try await withFakeOperators(states) { wallet in
            await wallet.lookupSendViews([Self.callerID, otherID], callTimeout: .seconds(5))
        }

        #expect(await states[0].transferQueries.map(\.ids) == [[Self.callerID, otherID]])
        #expect(await states[1].transferQueries.map(\.ids) == [[otherID]])
        #expect(await states[2].transferQueries.map(\.ids) == [[otherID]])
        guard case .present(let transfer)? = views[Self.callerID]?.coordinator else {
            Issue.record("the coordinator's transfer is missing")
            return
        }
        #expect(transfer.id == Self.callerID)
        #expect(views[Self.callerID]?.participants.isEmpty == true)
        guard case .absent? = views[otherID]?.coordinator, let participants = views[otherID]?.participants,
              participants.count == 2, participants.allSatisfy({ if case .absent = $0 { true } else { false } }) else {
            Issue.record("the other id reads as \(String(describing: views[otherID]))")
            return
        }
        // Each call carries the lookup's own deadline, not the transport's 60 s default.
        for state in states {
            for query in await state.transferQueries {
                let timeout = try #require(query.timeout.flatMap(Self.duration(ofTimeout:)))
                #expect(timeout <= .seconds(5))
            }
        }
    }

    @Test("A coordinator that does not answer in time still leaves time to ask the participants")
    func silentCoordinator() async throws {
        let states = (0..<3).map { _ in FakeOperatorState { _ in false } }
        await states[0].setTransferQueryDelay(.seconds(10))
        let committed = FakeOperator.storedTransfer(
            id: Self.callerID, sender: signer.identityPublicKey, leaves: [("leaf-1", receiver)], status: .senderKeyTweaked
        )
        await states[1].know(committed)
        await states[2].know(committed)
        let lookup = FailedSendLookup(attempts: 1, delay: .zero, overallTimeout: .seconds(5), callTimeout: .milliseconds(800))
        let attempt = AttemptedSend(transferId: Self.callerID, leafReceivers: ["leaf-1": receiver])
        let started = ContinuousClock.now
        let outcome = try await withFakeOperators(states) { wallet in
            await wallet.outcomeOfFailedSend(attempt, lookup: lookup)
        }
        guard case .committed(let transfer) = outcome else {
            Issue.record("resolved as \(outcome)")
            return
        }
        #expect(transfer.id == Self.callerID)
        #expect(ContinuousClock.now - started < .seconds(5))
    }
}
