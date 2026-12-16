import Foundation
import SparkFrostBindings
import Testing
@testable import SparkSDK

/// `withdrawAll` holds `spendLock` from its claim of what has arrived to the exit, and a claim is
/// followed by a renewal of the claimed leaves, which `spendLock` covers too. The lock is not
/// re-entrant: in 0.4.0 the renewal asked for it again, so a payment that arrived after the quote
/// left `withdrawAll` waiting for itself, with nothing sent and every later send waiting behind it.
@Suite("Withdraw-all with payments arriving")
struct WithdrawAllClaimTests {
    private static let payoutAddress = "bcrt1qw508d6qejxtdg4y5r3zarvary0c5xw7kygt080"
    private static let feeSats: UInt64 = 7

    private let signer: SparkSigner
    private let sender: KeyDerivation

    init() throws {
        signer = try SparkSigner(
            mnemonic: "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about",
            account: 0
        )
        sender = try KeyDerivation(
            mnemonic: "legal winner thank year wave sausage worth useful legal winner thank yellow",
            account: 0
        )
    }

    // MARK: - A payment on its way to the wallet

    private func tx(spending outpoint: (txid: Data, vout: UInt32), timelock: UInt32, paying outputs: [UInt64]) throws -> Data {
        let script = Data([0x51, 0x20]) + (try getTaprootPubkey(verifyingPubkey: signer.identityPublicKey)).dropFirst()
        return RawTransaction(
            version: 3,
            inputs: [RawTransaction.Input(
                previousTxid: outpoint.txid, previousIndex: outpoint.vout, sequence: (1 << 30) | timelock
            )],
            outputs: outputs.map { RawTransaction.Output(value: $0, scriptPubKey: script) },
            locktime: 0, hasWitnessSerialization: false
        ).serialized(includeWitness: true)
    }

    /// The node the leaves of `values` hang from, one output each.
    private func parentNode(of values: [UInt64]) throws -> Spark_TreeNode {
        var parent = Spark_TreeNode()
        parent.id = "parent"
        parent.status = "SPLITTED"
        parent.nodeTx = try tx(spending: (Data(repeating: 0xCD, count: 32), 0), timelock: 0, paying: values)
        return parent
    }

    /// A payment of one leaf, output `vout` of `parent`, as the operators list it before it is
    /// claimed. Its refund timelock is down to 100, so it must be renewed before it can move on.
    private func payment(_ id: String, leaf leafID: String, vout: UInt32, of parent: Spark_TreeNode) throws -> Spark_Transfer {
        let parentTx = try RawTransaction.parse(parent.nodeTx)
        let value = parentTx.outputs[Int(vout)].value
        var node = Spark_TreeNode()
        node.id = leafID
        node.treeID = "tree"
        node.value = value
        node.parentNodeID = parent.id
        node.vout = vout
        node.verifyingPublicKey = signer.identityPublicKey
        node.nodeTx = try tx(spending: (parentTx.txid, vout), timelock: 2000, paying: [value])
        node.refundTx = try tx(spending: (try RawTransaction.parse(node.nodeTx).txid, 0), timelock: 100, paying: [value])

        let secretCipher = try encryptEcies(msg: Data(repeating: 0x42, count: 32), publicKey: signer.identityPublicKey)
        let digest = TransferLeafVerifier.payloadHash(leafId: leafID, transferId: id, secretCipher: secretCipher)
        var payment = FakeOperator.storedTransfer(
            id: id, sender: sender.identityPublicKey, leaves: [(leafID, signer.identityPublicKey)], status: .senderKeyTweaked
        )
        payment.leaves[0].leaf = node
        payment.leaves[0].secretCipher = secretCipher
        payment.leaves[0].signature = try sender.signCompactECDSA(messageHash: digest, with: sender.identityPrivateKey)
        payment.leaves[0].intermediateRefundTx = node.refundTx
        return payment
    }

    // MARK: - What the SSP answers

    private static let feeQuote = StubSsp.Reply.json("""
        {"data": {"coop_exit_fee_estimates": {"speed_fast": {
            "user_fee": {"original_value": 3, "original_unit": "SATOSHI"},
            "l1_broadcast_fee": {"original_value": 4, "original_unit": "SATOSHI"}
        }}}}
        """)

    /// An exit of `leafCount` leaves that pays `payoutSats` to the payout address.
    private static func exit(payoutSats: UInt64, leafCount: Int) throws -> StubSsp.Reply {
        let sspScript = Data([0x00, 0x14]) + Data(repeating: 0x99, count: 20)
        let payoutScript = try BitcoinAddress.scriptPubKey(for: payoutAddress, network: .regtest)
        let exit = RawTransaction(
            version: 2,
            inputs: [RawTransaction.Input(previousTxid: Data(repeating: 0xAB, count: 32), previousIndex: 0)],
            outputs: [
                RawTransaction.Output(value: 50_000, scriptPubKey: sspScript),
                RawTransaction.Output(value: payoutSats, scriptPubKey: payoutScript),
            ],
            locktime: 0, hasWitnessSerialization: true
        )
        let connector = RawTransaction(
            version: 2,
            inputs: [RawTransaction.Input(previousTxid: exit.txid, previousIndex: 0)],
            outputs: Array(repeating: RawTransaction.Output(value: 330, scriptPubKey: sspScript), count: leafCount + 1),
            locktime: 0, hasWitnessSerialization: false
        )
        return .json("""
            {"data": {"request_coop_exit": {"request": {
                "raw_coop_exit_transaction": "\(exit.serialized(includeWitness: true).hexString)",
                "raw_connector_transaction": "\(connector.serialized(includeWitness: true).hexString)",
                "coop_exit_txid": "\(exit.txidHex)"
            }}}}
            """)
    }

    private static let exitCompleted = StubSsp.Reply.json(#"{"data": {"complete_coop_exit": {"request": {"id": "exit"}}}}"#)

    // MARK: - Against an operator

    @Test("A payment that arrives after the quote is claimed, renewed and leaves with the rest", .timeLimit(.minutes(1)))
    func arrivalAfterTheQuote() async throws {
        let parent = try parentNode(of: [5_000, 3_000])
        let coordinator = FakeOperatorState { _ in false }
        await coordinator.setNodes([parent])
        await coordinator.setPendingTransfers([
            try payment("0190a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b", leaf: "quoted", vout: 0, of: parent),
        ])
        let late = try payment("0190a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5c", leaf: "late", vout: 1, of: parent)

        let payoutSats = 8_000 - Self.feeSats
        let ssp = StubSsp.endpoint(host: "withdraw-all-claim.test", replies: [
            Self.feeQuote, Self.feeQuote, try Self.exit(payoutSats: payoutSats, leafCount: 2), Self.exitCompleted,
        ])
        try await withFakeOperators([coordinator, FakeOperatorState { _ in false }], ssp: ssp) { wallet in
            let quote = try await wallet.quoteWithdrawAll(onChainAddress: Self.payoutAddress)
            #expect(quote.spendableSats == 5_000)
            #expect(quote.leafCount == 1)

            await coordinator.setPendingTransfers([late])
            let result = try await wallet.withdrawAll(onChainAddress: Self.payoutAddress)
            #expect(result.sentSats == 8_000)
            #expect(result.payoutSats == Int64(payoutSats))
            #expect(result.unrenewedSats == 0)
            #expect(result.unclaimedSats == 0)

            // Nothing is left, and the locks are free for the next call.
            #expect(try await wallet.getSpendableLeaves().isEmpty)
            #expect(try await wallet.claimAllPendingTransfers() == 0)
        }

        #expect(await coordinator.renewals.map(\.request.leafID) == ["quoted", "late"])
        let exits = await coordinator.cooperativeExits
        #expect(exits.count == 1)
        #expect(exits.first?.transfer.transferPackage.leavesToSend.map(\.leafID).sorted() == ["late", "quoted"])
    }
}
