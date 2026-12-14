import Foundation
import SparkFrostBindings
import Testing
@testable import SparkSDK

/// A leaf from an outbound Lightning send that was returned (status RETURNED, 16). The wallet owns
/// it, but the HTLC refund signed for that send stays valid, so the leaf cannot move until it is
/// renewed: above a refund timelock of 300 only by re-signing its refunds one interval lower (the
/// decrement arm of `renew_leaf`), at or below 300 through the ordinary renewals. The SDK queried
/// AVAILABLE leaves only, so these sats dropped out of the balance, `withdrawAll` and the recovery
/// snapshot, and nothing could free them.
@Suite("RETURNED leaves")
struct ReturnedLeafTests {
    private static let mnemonic =
        "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
    private let signer: SparkSigner
    private let verifyingKey: Data
    private let otherKey: Data

    init() throws {
        signer = try SparkSigner(mnemonic: Self.mnemonic, account: 0)
        verifyingKey = signer.identityPublicKey
        otherKey = try signer.deriveLeafSigningKeyPair("sibling").publicKey
    }

    private func p2tr(_ key: Data) throws -> Data {
        Data([0x51, 0x20]) + (try getTaprootPubkey(verifyingPubkey: key)).dropFirst()
    }

    private func leafKey(_ id: String) throws -> Data {
        try signer.deriveLeafSigningKeyPair(id).publicKey
    }

    private func tx(spending outpoint: (txid: Data, vout: UInt32), sequence: UInt32, outputs: [RawTransaction.Output]) -> Data {
        RawTransaction(
            version: 3,
            inputs: [RawTransaction.Input(previousTxid: outpoint.txid, previousIndex: outpoint.vout, sequence: sequence)],
            outputs: outputs,
            locktime: 0, hasWitnessSerialization: false
        ).serialized(includeWitness: true)
    }

    private func txid(_ rawTx: Data) throws -> Data {
        try RawTransaction.parse(rawTx).txid
    }

    /// A 5,000-sat leaf owned by the wallet, with a node transaction at 2000, its direct node
    /// transaction, and all three refunds; `refundTimelock` is the CPFP refund's.
    private func leafNode(_ id: String, status: String, refundTimelock: UInt32) throws -> Spark_TreeNode {
        var node = Spark_TreeNode()
        node.id = id
        node.treeID = "tree"
        node.value = 5_000
        node.status = status
        node.ownerIdentityPublicKey = signer.identityPublicKey
        node.verifyingPublicKey = verifyingKey
        let parentOutpoint = (txid: Data(repeating: 0xAB, count: 32), vout: UInt32(0))
        node.nodeTx = tx(spending: parentOutpoint, sequence: (1 << 30) | 2000,
                         outputs: [RawTransaction.Output(value: 5_000, scriptPubKey: try p2tr(verifyingKey))])
        node.directTx = tx(spending: parentOutpoint, sequence: (1 << 30) | 2050,
                           outputs: [RawTransaction.Output(value: 4_045, scriptPubKey: try p2tr(verifyingKey))])
        let ownRefund = [RawTransaction.Output(value: 4_045, scriptPubKey: try p2tr(try leafKey(id)))]
        node.refundTx = tx(spending: (try txid(node.nodeTx), 0), sequence: (1 << 30) | refundTimelock, outputs: ownRefund)
        node.directRefundTx = tx(spending: (try txid(node.directTx), 0), sequence: (1 << 30) | (refundTimelock + 50),
                                 outputs: ownRefund)
        node.directFromCpfpRefundTx = tx(spending: (try txid(node.nodeTx), 0), sequence: (1 << 30) | (refundTimelock + 50),
                                         outputs: ownRefund)
        return node
    }

    private func leaf(_ id: String, status: String, refundTimelock: UInt32) throws -> SparkLeaf {
        let node = try leafNode(id, status: status, refundTimelock: refundTimelock)
        return SparkLeaf(id: id, treeID: node.treeID, valueSats: 5_000, status: status, node: node)
    }

    // MARK: - Classification

    @Test("A RETURNED leaf is renewable from 100 up, frozen below, and never spendable before its renewal")
    func flags() throws {
        for timelock: UInt32 in [100, 199, 250, 300, 301, 2000] {
            let returned = try leaf("r", status: "RETURNED", refundTimelock: timelock)
            #expect(!returned.isSpendable, "\(timelock)")
            #expect(returned.isRenewable, "\(timelock)")
            #expect(!returned.isFrozen, "\(timelock)")
        }
        let frozen = try leaf("f", status: "RETURNED", refundTimelock: 99)
        #expect(frozen.isFrozen)
        #expect(!frozen.isRenewable)
        #expect(!frozen.isSpendable)
        // AVAILABLE leaves keep their flags.
        let healthy = try leaf("a", status: "AVAILABLE", refundTimelock: 2000)
        #expect(healthy.isSpendable)
        #expect(!healthy.isRenewable)
        let returned = try leaf("r", status: "RETURNED", refundTimelock: 2000)
        #expect(SparkWallet.movableLeaves([returned, healthy]).map(\.id) == ["a"])
    }

    @Test("Every RETURNED leaf from 100 up is a renewal candidate; one below 100 is stuck")
    func candidates() throws {
        let leaves = [
            try leaf("r2000", status: "RETURNED", refundTimelock: 2000),
            try leaf("r300", status: "RETURNED", refundTimelock: 300),
            try leaf("r99", status: "RETURNED", refundTimelock: 99),
            try leaf("a2000", status: "AVAILABLE", refundTimelock: 2000),
            try leaf("a150", status: "AVAILABLE", refundTimelock: 150),
            try leaf("a50", status: "AVAILABLE", refundTimelock: 50),
        ]
        let (renewable, stuck) = SparkWallet.renewalCandidates(leaves)
        #expect(renewable.map(\.id) == ["r2000", "r300", "a150"])
        #expect(stuck.map(\.id) == ["r99", "a50"])
    }

    @Test("A RETURNED leaf above the operators' threshold of 300 is renewed by the refund decrement")
    func decrementThreshold() throws {
        #expect(SparkWallet.decrementsRefund(try leaf("r", status: "RETURNED", refundTimelock: 2000)))
        #expect(SparkWallet.decrementsRefund(try leaf("r", status: "RETURNED", refundTimelock: 301)))
        // At or below 300 the operators refuse the decrement and take the ordinary renewals.
        #expect(!SparkWallet.decrementsRefund(try leaf("r", status: "RETURNED", refundTimelock: 300)))
        #expect(!SparkWallet.decrementsRefund(try leaf("r", status: "RETURNED", refundTimelock: 150)))
        #expect(!SparkWallet.decrementsRefund(try leaf("a", status: "AVAILABLE", refundTimelock: 2000)))
        #expect(!SparkWallet.decrementsRefund(try leaf("a", status: "AVAILABLE", refundTimelock: 150)))
    }

    @Test("RETURNED leaves count in the balance: available from 100 up, frozen below")
    func balance() throws {
        var returned = try leafNode("returned", status: "RETURNED", refundTimelock: 2000)
        returned.value = 4_096
        var frozen = try leafNode("frozen", status: "RETURNED", refundTimelock: 50)
        frozen.value = 8
        var available = try leafNode("available", status: "AVAILABLE", refundTimelock: 2000)
        available.value = 1_024
        var locked = try leafNode("locked", status: "TRANSFER_LOCKED", refundTimelock: 2000)
        locked.value = 512
        let summary = SparkWallet.summarizeNodes(
            ["returned": returned, "frozen": frozen, "available": available, "locked": locked]
        )
        #expect(summary.available == 4_096 + 1_024)
        #expect(summary.frozen == 8)
        #expect(Set(summary.leaves.map(\.id)) == ["returned", "frozen", "available"])
    }

    @Test("The recovery snapshot keeps RETURNED leaves")
    func snapshot() throws {
        let returned = try leafNode("returned", status: "RETURNED", refundTimelock: 2000)
        let available = try leafNode("available", status: "AVAILABLE", refundTimelock: 2000)
        let snapshot = try SparkWallet.buildRecoverySnapshot(
            from: ["returned": returned, "available": available],
            identityPublicKey: signer.identityPublicKey,
            network: "MAINNET"
        )
        #expect(snapshot.leaves.map(\.id) == ["available", "returned"])
        #expect(snapshot.leaves.map(\.status) == ["AVAILABLE", "RETURNED"])
    }

    // MARK: - The refund decrement

    @Test("The decrement re-signs all three refunds one interval lower, to the leaf's key")
    func decrementedRefunds() throws {
        let node = try leafNode("r", status: "RETURNED", refundTimelock: 2000)
        let key = try leafKey("r")
        let refunds = try SparkWallet.decrementedRefunds(node: node, signingPublicKey: key, network: "mainnet")

        let cpfp = try RawTransaction.parse(refunds.cpfp.tx)
        #expect(cpfp.inputs[0].sequence == (1 << 30) | 1900)
        #expect(cpfp.inputs[0].previousTxid == (try txid(node.nodeTx)))
        #expect(cpfp.inputs[0].previousIndex == 0)
        #expect(cpfp.outputs[0].scriptPubKey == (try p2tr(key)))
        #expect(cpfp.outputs[0].value == 5_000)

        let direct = try RawTransaction.parse(try #require(refunds.direct).tx)
        #expect(direct.inputs[0].sequence == (1 << 30) | 1950)
        #expect(direct.inputs[0].previousTxid == (try txid(node.directTx)))
        #expect(direct.outputs[0].scriptPubKey == (try p2tr(key)))
        #expect(direct.outputs[0].value == 4_045 - 955)

        let directFromCpfp = try RawTransaction.parse(try #require(refunds.directFromCpfp).tx)
        #expect(directFromCpfp.inputs[0].sequence == (1 << 30) | 1950)
        #expect(directFromCpfp.inputs[0].previousTxid == (try txid(node.nodeTx)))
        #expect(directFromCpfp.outputs[0].value == 5_000 - 955)

        for refund in [refunds.cpfp, try #require(refunds.direct), try #require(refunds.directFromCpfp)] {
            #expect(refund.sighash.count == 32)
        }
    }

    @Test("A refund timelock off the interval is rounded down before the decrement, as the reference SDK does")
    func nonAlignedTimelock() throws {
        // transaction-construction.test.ts: "normalizes a non-aligned sequence before decrementing".
        let node = try leafNode("r", status: "RETURNED", refundTimelock: 550)
        let refunds = try SparkWallet.decrementedRefunds(node: node, signingPublicKey: try leafKey("r"), network: "mainnet")
        #expect(try RawTransaction.parse(refunds.cpfp.tx).inputs[0].sequence == (1 << 30) | 400)
        #expect(try RawTransaction.parse(try #require(refunds.direct).tx).inputs[0].sequence == (1 << 30) | 450)
    }

    @Test("The decrement signs a direct refund only for a leaf that holds one, as the operators require")
    func onlyHeldRefunds() throws {
        let key = try leafKey("r")
        var bare = try leafNode("r", status: "RETURNED", refundTimelock: 2000)
        bare.directRefundTx = Data()
        bare.directFromCpfpRefundTx = Data()
        let bareRefunds = try SparkWallet.decrementedRefunds(node: bare, signingPublicKey: key, network: "mainnet")
        #expect(bareRefunds.direct == nil)
        #expect(bareRefunds.directFromCpfp == nil)

        // A direct refund needs the direct node transaction it spends.
        var noDirectNode = try leafNode("r", status: "RETURNED", refundTimelock: 2000)
        noDirectNode.directTx = Data()
        let noDirectNodeRefunds = try SparkWallet.decrementedRefunds(node: noDirectNode, signingPublicKey: key, network: "mainnet")
        #expect(noDirectNodeRefunds.direct == nil)
        #expect(noDirectNodeRefunds.directFromCpfp != nil)

        // The operators reject a direct refund for a zero-timelock node.
        var zeroNode = try leafNode("r", status: "RETURNED", refundTimelock: 2000)
        zeroNode.nodeTx = tx(spending: (Data(repeating: 0xAB, count: 32), 0), sequence: 1 << 30,
                             outputs: [RawTransaction.Output(value: 5_000, scriptPubKey: try p2tr(verifyingKey))])
        let zeroNodeRefunds = try SparkWallet.decrementedRefunds(node: zeroNode, signingPublicKey: key, network: "mainnet")
        #expect(zeroNodeRefunds.direct == nil)
    }

    @Test("A renewal counts only when the operators answer the arm it asked for, with the renewed node")
    func renewalAnswer() {
        let withNode = Spark_TreeNode.with { $0.id = "leaf" }
        var request = Spark_RenewLeafRequest()
        request.decrementRefundTimelockSigningJob = Spark_DecrementRefundTimelockSigningJob()
        #expect(SparkWallet.renewal(request, isAnsweredBy: .decrementRefundTimelockResult(.with { $0.node = withNode })))
        #expect(!SparkWallet.renewal(request, isAnsweredBy: .decrementRefundTimelockResult(Spark_DecrementRefundTimelockResult())))
        #expect(!SparkWallet.renewal(request, isAnsweredBy: .renewRefundTimelockResult(.with { $0.node = withNode })))

        request.renewRefundTimelockSigningJob = Spark_RenewRefundTimelockSigningJob()
        #expect(SparkWallet.renewal(request, isAnsweredBy: .renewRefundTimelockResult(.with { $0.node = withNode })))
        #expect(!SparkWallet.renewal(request, isAnsweredBy: .renewRefundTimelockResult(Spark_RenewRefundTimelockResult())))
        request.renewNodeTimelockSigningJob = Spark_RenewNodeTimelockSigningJob()
        #expect(SparkWallet.renewal(request, isAnsweredBy: .renewNodeTimelockResult(.with { $0.node = withNode })))
        #expect(!SparkWallet.renewal(request, isAnsweredBy: .renewNodeZeroTimelockResult(.with { $0.node = withNode })))
        request.renewNodeZeroTimelockSigningJob = Spark_RenewNodeZeroTimelockSigningJob()
        #expect(SparkWallet.renewal(request, isAnsweredBy: .renewNodeZeroTimelockResult(.with { $0.node = withNode })))
        #expect(!SparkWallet.renewal(Spark_RenewLeafRequest(), isAnsweredBy: .renewNodeZeroTimelockResult(.with { $0.node = withNode })))
    }

    // MARK: - Against an operator

    @Test("Spend paths renew RETURNED leaves: the decrement above 300, the ordinary renewal at or below it")
    func renewsThroughTheOperator() async throws {
        var high = try leafNode("returned-high", status: "RETURNED", refundTimelock: 2000)
        // The decrement keeps the node transactions, so it must not fetch this parent.
        high.parentNodeID = "parent-of-high"

        var parent = Spark_TreeNode()
        parent.id = "parent"
        parent.status = "SPLITTED"
        parent.nodeTx = tx(spending: (Data(repeating: 0xCD, count: 32), 0), sequence: 1 << 30, outputs: [
            RawTransaction.Output(value: 3_000, scriptPubKey: try p2tr(otherKey)),
            RawTransaction.Output(value: 5_000, scriptPubKey: try p2tr(verifyingKey)),
        ])
        var low = try leafNode("returned-low", status: "RETURNED", refundTimelock: 250)
        low.parentNodeID = parent.id
        low.vout = 1
        let healthy = try leafNode("healthy", status: "AVAILABLE", refundTimelock: 2000)

        let state = FakeOperatorState { _ in false }
        await state.setNodes([high, parent, low, healthy])
        let (balance, spendable) = try await withFakeOperator(state) { wallet in
            let balance = try await wallet.getBalance().satsBalance
            let spendable = try await wallet.getSpendableLeaves()
            return (balance, spendable)
        }

        // Before the renewal the RETURNED sats are in the balance, as spendable once renewed.
        #expect(balance.available == 15_000)
        #expect(balance.frozen == 0)
        #expect(Set(spendable.map(\.id)) == ["returned-high", "returned-low", "healthy"])
        #expect(spendable.allSatisfy { $0.status == "AVAILABLE" })

        let nodeQueries = await state.nodeQueries
        let ownerQueries = nodeQueries.filter { !$0.ownerIdentityPubkey.isEmpty }
        #expect(!ownerQueries.isEmpty)
        #expect(ownerQueries.allSatisfy { $0.statuses == [.available, .returned] })
        #expect(nodeQueries.filter { $0.ownerIdentityPubkey.isEmpty }.map(\.nodeIds.nodeIds) == [["parent"]])

        let renewals = await state.renewals
        #expect(renewals.count == 2)
        let decrement = try #require(renewals.first { $0.request.leafID == "returned-high" })
        #expect(decrement.idempotencyKey == (try RawTransaction.parse(high.refundTx).txidHex))
        guard case .decrementRefundTimelockSigningJob(let job)? = decrement.request.signingJobs else {
            Issue.record("returned-high was renewed with \(String(describing: decrement.request.signingJobs))")
            return
        }
        #expect(try RawTransaction.parse(job.refundTxSigningJob.rawTx).inputs[0].sequence == (1 << 30) | 1900)
        #expect(try RawTransaction.parse(job.directRefundTxSigningJob.rawTx).inputs[0].sequence == (1 << 30) | 1950)
        #expect(try RawTransaction.parse(job.directFromCpfpRefundTxSigningJob.rawTx).inputs[0].sequence == (1 << 30) | 1950)
        for signed in [job.refundTxSigningJob, job.directRefundTxSigningJob, job.directFromCpfpRefundTxSigningJob] {
            #expect(signed.signingPublicKey == (try leafKey("returned-high")))
            #expect(!signed.userSignature.isEmpty)
        }

        let ordinary = try #require(renewals.first { $0.request.leafID == "returned-low" })
        #expect(ordinary.idempotencyKey == (try RawTransaction.parse(low.refundTx).txidHex))
        guard case .renewRefundTimelockSigningJob(let renewJob)? = ordinary.request.signingJobs else {
            Issue.record("returned-low was renewed with \(String(describing: ordinary.request.signingJobs))")
            return
        }
        #expect(try RawTransaction.parse(renewJob.refundTxSigningJob.rawTx).inputs[0].sequence & 0xFFFF == 2000)

        // One operator commitment per signed transaction: three refunds for the decrement; the node
        // pair and three refunds for the refund renewal.
        var commitmentCounts: [String: UInt32] = [:]
        let commitmentRequests = await state.commitmentRequests
        for request in commitmentRequests {
            commitmentCounts[request.nodeIds.joined(separator: ",")] = request.count
        }
        #expect(commitmentCounts == ["returned-high": 3, "returned-low": 5])
    }
}
