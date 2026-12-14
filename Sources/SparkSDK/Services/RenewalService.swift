import Foundation
import GRPCCore
internal import SparkFrostBindings
import SwiftProtobuf

/// Fresh refund txs are minted with this timelock (matches JS INITIAL_TIMELOCK).
private let renewalInitialSequence: UInt32 = 2000
/// Renew when the refund timelock drops below this — prevents it going under
/// 100 after the next transfer, which would freeze the leaf and interfere
/// with watchtowers (matches JS doesTxnNeedRenewed).
let renewalThreshold: UInt32 = 200
/// The operators' own renewal threshold, which decides how a RETURNED leaf is renewed: above
/// this refund timelock only by re-signing its refunds one interval lower (the decrement arm);
/// at or below it they refuse the decrement and take the ordinary renewals (the reference SDK's
/// `OPERATOR_RENEW_TIMELOCK_THRESHOLD`).
let returnedLeafDecrementThreshold: UInt32 = 300
/// The status of a leaf whose outbound Lightning send was returned. The wallet still owns it,
/// but the HTLC refund signed for that send stays valid, so the leaf cannot move until a renewal
/// re-signs its refunds below that one.
let returnedLeafStatus = "RETURNED"

/// Outcome of a renewal sweep. Renewals are per-leaf and best-effort: one
/// failing leaf never aborts the rest.
public struct SparkLeafRenewal: Sendable {
    public let checked: Int
    public let renewed: Int
    /// "leafId: error" for each leaf that could not be renewed.
    public let failures: [String]
}

extension SparkLeaf {
    /// Remaining refund-tx timelock in blocks. Below 200 the leaf must be renewed before it can
    /// move; below 100 the coordinator will not renew it either (frozen).
    public var refundTimelockBlocks: UInt32 {
        // Unparseable refund tx → 0 ("exhausted"): never spent, renewal attempted and its
        // failure reported per leaf instead of crashing the caller.
        ((try? SparkWallet.parseSequenceFromRawTx(Data(node.refundTx))) ?? 0) & 0xFFFF
    }

    /// Whether the leaf can be transferred, paid or exited right now without a renewal: it is not
    /// RETURNED, and its refund timelock, rounded down to the 100-block interval, is above the
    /// floor the coordinator enforces — at least 200. Leaves at 100…199 and RETURNED leaves are
    /// renewable (`isRenewable`); `getSpendableLeaves()` renews them first.
    public var isSpendable: Bool {
        !isReturned && SparkWallet.isTransferableRefundTimelock(refundTimelockBlocks)
    }

    /// Whether the coordinator will renew this leaf's timelocks: a refund timelock in [100, 200),
    /// or a RETURNED leaf (from a returned Lightning send) at 100 or above. A leaf below 100 is
    /// frozen: only a unilateral exit can recover it.
    public var isRenewable: Bool {
        refundTimelockBlocks >= sparkTimeLockInterval && (isReturned || refundTimelockBlocks < renewalThreshold)
    }

    /// Whether the leaf came back from an outbound Lightning send that was returned (status
    /// RETURNED). The wallet owns it, but it cannot move until a renewal re-signs its refunds
    /// below the HTLC refund that send left behind.
    var isReturned: Bool {
        status == returnedLeafStatus
    }

    /// Whether the leaf is frozen: its refund timelock is below 100, the minimum the coordinator
    /// renews, and it is too low to move, so only a unilateral on-chain exit can recover it. A
    /// leaf at exactly 100 is renewable, not frozen. Leaves only get here through SDKs that
    /// decremented timelocks without renewing.
    public var isFrozen: Bool {
        refundTimelockBlocks < sparkTimeLockInterval
    }
}

extension SparkWallet {
    /// Renew every leaf whose refund timelock has run low (< 200 blocks), and every RETURNED leaf.
    /// Spark leaves age: each transfer decrements the refund timelock by 100
    /// and at the floor the coordinator refuses to move them — sends, swaps,
    /// and withdrawals of those sats all fail until renewal. A RETURNED leaf, from a Lightning
    /// send that was returned, cannot move at all until it is renewed. The TS SDK renews
    /// automatically during operations; this is the Swift equivalent, ported
    /// from its leaf-manager/transfer flows.
    ///
    /// Four protocol variants, chosen per leaf like the TS SDK does (`decrementsRefund`,
    /// `renewalVariant`):
    /// - a RETURNED leaf whose refund timelock is above 300 → decrement_refund_timelock (re-signs
    ///   its refunds one interval lower, below the returned send's HTLC refund; node txs unchanged)
    /// - node timelock == 0, or a final node sequence → renew_node_zero_timelock (L1-deposit roots)
    /// - node timelock < 200 → renew_node_timelock (splices in a zero-timelock
    ///   "split node", resets node+refund to 2000)
    /// - otherwise → renew_refund_timelock (decrements node by 100, resets
    ///   refund to 2000)
    public func renewExhaustedLeaves() async throws -> SparkLeafRenewal {
        try await spendLock.run {
            try await self.renewExhaustedLeavesLocked()
        }
    }

    /// Unlocked renewal pass for callers already holding `spendLock`.
    func renewExhaustedLeavesLocked() async throws -> SparkLeafRenewal {
        try await renewLeaves(try await getLeaves())
    }

    /// Renew the renewable leaves among `leaves` (`SparkLeaf.isRenewable`) and report the ones
    /// below the renewal minimum as failures. Each renewal is independent: one failing leaf never
    /// stops the others.
    func renewLeaves(_ leaves: [SparkLeaf]) async throws -> SparkLeafRenewal {
        let (needing, stuck) = Self.renewalCandidates(leaves)
        // The coordinator refuses to renew a leaf whose refund timelock is already below one
        // interval (100 blocks); report those without a round trip.
        var failures = stuck.map {
            "\($0.id): refund timelock \($0.refundTimelockBlocks) is below the coordinator's renewal minimum of \(sparkTimeLockInterval); only a unilateral exit can recover it"
        }
        guard !needing.isEmpty else {
            return SparkLeafRenewal(checked: leaves.count, renewed: 0, failures: failures)
        }

        // Parents provide the prev-out context for the new node txs; a refund decrement keeps
        // the leaf's node txs and needs none.
        let client = try await getCoordinatorClient()
        let parentIds = Set(needing.compactMap { leaf -> String? in
            guard !Self.decrementsRefund(leaf), leaf.node.hasParentNodeID, !leaf.node.parentNodeID.isEmpty else {
                return nil
            }
            return leaf.node.parentNodeID
        })
        var parents: [String: Spark_TreeNode] = [:]
        let sortedParentIds = parentIds.sorted()
        for start in stride(from: 0, to: sortedParentIds.count, by: 100) {
            var request = Spark_QueryNodesRequest()
            request.nodeIds = Spark_TreeNodeIds.with {
                $0.nodeIds = Array(sortedParentIds[start..<min(start + 100, sortedParentIds.count)])
            }
            let response = try await client.query_nodes(
                request: try await makeAuthenticatedRequest(message: request)
            )
            for (id, node) in response.nodes { parents[id] = node }
        }

        var renewed = 0
        for leaf in needing {
            do {
                if Self.decrementsRefund(leaf) {
                    try await decrementRefundTimelock(leaf.node)
                } else {
                    try await renewLeaf(leaf.node, parents: parents)
                }
                renewed += 1
            } catch {
                failures.append("\(leaf.id): \(error)")
            }
        }
        return SparkLeafRenewal(checked: leaves.count, renewed: renewed, failures: failures)
    }

    /// Split leaves into those the coordinator will renew (`SparkLeaf.isRenewable`: refund
    /// timelock in [100, 200), or RETURNED at 100 or above) and those it will not (below 100),
    /// which only a unilateral exit can recover. Healthy AVAILABLE leaves are in neither.
    static func renewalCandidates(_ leaves: [SparkLeaf]) -> (renewable: [SparkLeaf], stuck: [SparkLeaf]) {
        var renewable: [SparkLeaf] = []
        var stuck: [SparkLeaf] = []
        for leaf in leaves {
            if leaf.isRenewable {
                renewable.append(leaf)
            } else if leaf.isFrozen {
                stuck.append(leaf)
            }
        }
        return (renewable, stuck)
    }

    /// Whether a leaf is renewed by the refund decrement: a RETURNED leaf whose refund timelock is
    /// above the operators' threshold (300). At or below it a RETURNED leaf takes the ordinary
    /// variants (`renewalVariant`), as the reference SDK's `checkRenewLeaves` does.
    static func decrementsRefund(_ leaf: SparkLeaf) -> Bool {
        leaf.isReturned && leaf.refundTimelockBlocks > returnedLeafDecrementThreshold
    }

    enum RenewalVariant: Equatable {
        case zeroTimelock
        case nodeTimelock
        case refundTimelock
    }

    /// The renewal the coordinator accepts for a leaf, from its node transaction's sequence:
    /// zero-timelock renewal for a node timelock of 0 or a final (timelock-disabled, bit 31)
    /// sequence — a legacy deposit root's, which cannot be decremented
    /// (`validateRenewZeroTimelock`) — node renewal below 200, refund renewal otherwise.
    static func renewalVariant(nodeSequence: UInt32) -> RenewalVariant {
        let timelockDisabled = nodeSequence & (1 << 31) != 0
        let nodeTimelock = nodeSequence & 0xFFFF
        if nodeTimelock == 0 || timelockDisabled {
            return .zeroTimelock
        }
        return nodeTimelock < renewalThreshold ? .nodeTimelock : .refundTimelock
    }

    private func renewLeaf(_ node: Spark_TreeNode, parents: [String: Spark_TreeNode]) async throws {
        let variant = Self.renewalVariant(nodeSequence: try Self.parseSequenceFromRawTx(Data(node.nodeTx)))
        if variant == .zeroTimelock {
            try await renewZeroTimelockNode(node)
            return
        }
        guard node.hasParentNodeID, let parent = parents[node.parentNodeID] else {
            throw SparkError.invalidResponse("Parent node \(node.parentNodeID) not found for leaf \(node.id)")
        }
        if variant == .nodeTimelock {
            try await renewNodeTimelock(node, parent: parent)
        } else {
            try await renewRefundTimelock(node, parent: parent)
        }
    }

    // MARK: - Variants

    /// Refund-only renewal: new node tx with timelock −100, fresh refunds at 2000.
    private func renewRefundTimelock(_ node: Spark_TreeNode, parent: Spark_TreeNode) async throws {
        let context = try RenewalContext(node: node, signer: signer)
        let txs = try Self.refundRenewalTransactions(
            node: node, parent: parent, signingPublicKey: context.signingPublicKey, config: config
        )

        // Order defines which SO commitment each job consumes.
        var specs = [
            RenewalSigningSpec(slot: "node", tx: txs.node.cpfp),
            RenewalSigningSpec(slot: "directNode", tx: txs.node.direct),
            RenewalSigningSpec(slot: "cpfp", tx: txs.refunds.cpfpRefund),
        ]
        if let direct = txs.refunds.directRefund {
            specs.append(RenewalSigningSpec(slot: "direct", tx: direct))
        }
        specs.append(RenewalSigningSpec(slot: "directFromCpfp", tx: txs.refunds.directFromCpfpRefund))

        let jobs = try await signRenewalJobs(specs, context: context)

        var renewJob = Spark_RenewRefundTimelockSigningJob()
        renewJob.nodeTxSigningJob = try Self.requireRenewalJob("node", in: jobs, leafId: node.id)
        renewJob.refundTxSigningJob = try Self.requireRenewalJob("cpfp", in: jobs, leafId: node.id)
        renewJob.directNodeTxSigningJob = try Self.requireRenewalJob("directNode", in: jobs, leafId: node.id)
        if let direct = jobs["direct"] { renewJob.directRefundTxSigningJob = direct }
        renewJob.directFromCpfpRefundTxSigningJob = try Self.requireRenewalJob("directFromCpfp", in: jobs, leafId: node.id)

        var request = Spark_RenewLeafRequest()
        request.leafID = node.id
        request.renewRefundTimelockSigningJob = renewJob
        try await submitRenewal(request, renewing: node)
    }

    /// Full node renewal: zero-timelock "split node" spliced above a fresh
    /// node tx at 2000, refunds reset to 2000.
    private func renewNodeTimelock(_ node: Spark_TreeNode, parent: Spark_TreeNode) async throws {
        let context = try RenewalContext(node: node, signer: signer)
        let txs = try Self.nodeRenewalTransactions(
            node: node, parent: parent, signingPublicKey: context.signingPublicKey, config: config
        )
        guard let split = txs.split else {
            throw SparkError.invalidResponse("Node renewal for leaf \(node.id) built no split node")
        }

        var specs = [
            RenewalSigningSpec(slot: "split", tx: split.cpfp),
            RenewalSigningSpec(slot: "directSplit", tx: split.direct),
            RenewalSigningSpec(slot: "node", tx: txs.node.cpfp),
            RenewalSigningSpec(slot: "directNode", tx: txs.node.direct),
            RenewalSigningSpec(slot: "cpfp", tx: txs.refunds.cpfpRefund),
        ]
        if let direct = txs.refunds.directRefund {
            specs.append(RenewalSigningSpec(slot: "direct", tx: direct))
        }
        specs.append(RenewalSigningSpec(slot: "directFromCpfp", tx: txs.refunds.directFromCpfpRefund))

        let jobs = try await signRenewalJobs(specs, context: context)

        var renewJob = Spark_RenewNodeTimelockSigningJob()
        renewJob.splitNodeTxSigningJob = try Self.requireRenewalJob("split", in: jobs, leafId: node.id)
        renewJob.splitNodeDirectTxSigningJob = try Self.requireRenewalJob("directSplit", in: jobs, leafId: node.id)
        renewJob.nodeTxSigningJob = try Self.requireRenewalJob("node", in: jobs, leafId: node.id)
        renewJob.refundTxSigningJob = try Self.requireRenewalJob("cpfp", in: jobs, leafId: node.id)
        renewJob.directNodeTxSigningJob = try Self.requireRenewalJob("directNode", in: jobs, leafId: node.id)
        if let direct = jobs["direct"] { renewJob.directRefundTxSigningJob = direct }
        renewJob.directFromCpfpRefundTxSigningJob = try Self.requireRenewalJob("directFromCpfp", in: jobs, leafId: node.id)

        var request = Spark_RenewLeafRequest()
        request.leafID = node.id
        request.renewNodeTimelockSigningJob = renewJob
        try await submitRenewal(request, renewing: node)
    }

    /// Zero-node renewal: the node tx is at timelock 0 (L1-deposit roots) —
    /// appends another zero-timelock node and resets the refunds.
    private func renewZeroTimelockNode(_ node: Spark_TreeNode) async throws {
        let context = try RenewalContext(node: node, signer: signer)
        let txs = try Self.zeroTimelockRenewalTransactions(
            node: node, signingPublicKey: context.signingPublicKey, config: config
        )

        let specs = [
            RenewalSigningSpec(slot: "node", tx: txs.node.cpfp),
            RenewalSigningSpec(slot: "directNode", tx: txs.node.direct),
            RenewalSigningSpec(slot: "cpfp", tx: txs.refunds.cpfpRefund),
            RenewalSigningSpec(slot: "directFromCpfp", tx: txs.refunds.directFromCpfpRefund),
        ]

        let jobs = try await signRenewalJobs(specs, context: context)

        var renewJob = Spark_RenewNodeZeroTimelockSigningJob()
        renewJob.nodeTxSigningJob = try Self.requireRenewalJob("node", in: jobs, leafId: node.id)
        renewJob.refundTxSigningJob = try Self.requireRenewalJob("cpfp", in: jobs, leafId: node.id)
        renewJob.directNodeTxSigningJob = try Self.requireRenewalJob("directNode", in: jobs, leafId: node.id)
        renewJob.directFromCpfpRefundTxSigningJob = try Self.requireRenewalJob("directFromCpfp", in: jobs, leafId: node.id)

        var request = Spark_RenewLeafRequest()
        request.leafID = node.id
        request.renewNodeZeroTimelockSigningJob = renewJob
        try await submitRenewal(request, renewing: node)
    }

    /// Refund decrement, for a RETURNED leaf above the operators' threshold: its refunds re-signed
    /// to the wallet's own key one interval below the current refund, which puts them below the
    /// HTLC refund the returned Lightning send left behind. The node transactions stay as they are.
    private func decrementRefundTimelock(_ node: Spark_TreeNode) async throws {
        let context = try RenewalContext(node: node, signer: signer)
        let refunds = try Self.decrementedRefunds(
            node: node, signingPublicKey: context.signingPublicKey, network: config.networkString
        )

        var specs = [RenewalSigningSpec(slot: "cpfp", tx: refunds.cpfp)]
        if let direct = refunds.direct {
            specs.append(RenewalSigningSpec(slot: "direct", tx: direct))
        }
        if let directFromCpfp = refunds.directFromCpfp {
            specs.append(RenewalSigningSpec(slot: "directFromCpfp", tx: directFromCpfp))
        }

        let jobs = try await signRenewalJobs(specs, context: context)
        guard let cpfpJob = jobs["cpfp"] else {
            throw SparkError.invalidResponse("Refund decrement for leaf \(node.id) signed no refund")
        }

        var decrementJob = Spark_DecrementRefundTimelockSigningJob()
        decrementJob.refundTxSigningJob = cpfpJob
        if let direct = jobs["direct"] { decrementJob.directRefundTxSigningJob = direct }
        if let directFromCpfp = jobs["directFromCpfp"] { decrementJob.directFromCpfpRefundTxSigningJob = directFromCpfp }

        var request = Spark_RenewLeafRequest()
        request.leafID = node.id
        request.decrementRefundTimelockSigningJob = decrementJob
        try await submitRenewal(request, renewing: node)
    }

    // MARK: - Renewal transactions (what the operators rebuild, renew_leaf_handler.go)

    struct RenewalTransactions {
        /// The split node (node renewal only).
        var split: NodeTxPairResult?
        let node: NodeTxPairResult
        let refunds: RefundTxTrioResult
    }

    /// The P2TR address a leaf's node transaction pays: the leaf's verifying key with the BIP-86
    /// key-path tweak (`P2TRScriptFromPubKey(leaf.VerifyingPubkey)` on the operators).
    static func leafNodeAddress(verifyingKey: Data, network: SparkNetwork) throws -> String {
        let tweaked = try getTaprootPubkey(verifyingPubkey: verifyingKey)
        guard tweaked.count == 33 else {
            throw SparkError.invalidResponse("Unexpected taproot key length \(tweaked.count)")
        }
        return try BitcoinAddress.p2trAddress(scriptPubKey: Data([0x51, 0x20]) + tweaked.dropFirst(), network: network)
    }

    /// Refund renewal: a new node transaction spending the parent's output `node.vout` at the
    /// node timelock minus 100, paying the leaf's node address, and fresh refunds at 2000.
    static func refundRenewalTransactions(
        node: Spark_TreeNode,
        parent: Spark_TreeNode,
        signingPublicKey: Data,
        config: SparkConfig
    ) throws -> RenewalTransactions {
        let nodeSequence = try parseSequenceFromRawTx(Data(node.nodeTx))
        let bit30 = nodeSequence & (1 << 30)
        let nodeTimelock = nodeSequence & 0xFFFF
        guard nodeTimelock >= sparkTimeLockInterval else {
            throw SparkError.leafTimelockExhausted("Node timelock \(nodeTimelock) too low for refund renewal")
        }
        let newNodeSequence = bit30 | (nodeTimelock - sparkTimeLockInterval)
        let nodePair = try nodeTxPair(
            parentTx: Data(parent.nodeTx), vout: node.vout,
            address: try leafNodeAddress(verifyingKey: Data(node.verifyingPublicKey), network: config.network),
            sequence: newNodeSequence,
            directSequence: newNodeSequence + sparkDirectTimelockOffset
        )
        return RenewalTransactions(
            split: nil,
            node: nodePair,
            refunds: try initialRefunds(nodePair: nodePair, signingPublicKey: signingPublicKey, config: config)
        )
    }

    /// Node renewal: a zero-timelock split node spending the parent's output `node.vout`, a new
    /// node transaction at 2000 spending it, both paying the leaf's node address, and fresh
    /// refunds at 2000.
    static func nodeRenewalTransactions(
        node: Spark_TreeNode,
        parent: Spark_TreeNode,
        signingPublicKey: Data,
        config: SparkConfig
    ) throws -> RenewalTransactions {
        let address = try leafNodeAddress(verifyingKey: Data(node.verifyingPublicKey), network: config.network)
        let splitPair = try nodeTxPair(
            parentTx: Data(parent.nodeTx), vout: node.vout, address: address,
            sequence: 0,
            directSequence: sparkDirectTimelockOffset
        )
        let nodePair = try nodeTxPair(
            parentTx: splitPair.cpfp.tx, vout: 0, address: address,
            sequence: renewalInitialSequence,
            directSequence: renewalInitialSequence + sparkDirectTimelockOffset
        )
        return RenewalTransactions(
            split: splitPair,
            node: nodePair,
            refunds: try initialRefunds(nodePair: nodePair, signingPublicKey: signingPublicKey, config: config)
        )
    }

    /// Zero-timelock renewal: another zero-timelock node spending the leaf's own node
    /// transaction (output 0), and fresh refunds at 2000 without a direct refund.
    static func zeroTimelockRenewalTransactions(
        node: Spark_TreeNode,
        signingPublicKey: Data,
        config: SparkConfig
    ) throws -> RenewalTransactions {
        let nodePair = try nodeTxPair(
            parentTx: Data(node.nodeTx), vout: 0,
            address: try leafNodeAddress(verifyingKey: Data(node.verifyingPublicKey), network: config.network),
            sequence: 0,
            directSequence: sparkDirectTimelockOffset
        )
        // Zero-timelock node → no direct node context for the refunds.
        let refunds = try refundTxTrio(
            cpfpNodeTx: nodePair.cpfp.tx,
            directNodeTx: nil,
            receivingPubkey: signingPublicKey,
            network: config.networkString,
            sequences: (cpfp: renewalInitialSequence, direct: renewalInitialSequence + sparkDirectTimelockOffset)
        )
        return RenewalTransactions(split: nil, node: nodePair, refunds: refunds)
    }

    /// The refunds a RETURNED leaf's refund decrement signs.
    struct DecrementedRefunds {
        let cpfp: TransactionResult
        let direct: TransactionResult?
        let directFromCpfp: TransactionResult?
    }

    /// The refunds of a refund decrement, as the reference SDK builds them
    /// (`createDecrementRefundSigningJobs`): spending the leaf's own node transactions at the next
    /// sequences (`computeNextSequences`: the refund timelock rounded down to the interval, minus
    /// 100, and the direct refunds 50 above), paying the leaf's signing key. The operators require
    /// each direct job exactly when the leaf holds that refund: the direct refund comes only with a
    /// leaf that has one and a direct node transaction (never for a zero-timelock node), and the
    /// direct-from-CPFP refund only with a leaf that has one.
    static func decrementedRefunds(node: Spark_TreeNode, signingPublicKey: Data, network: String) throws -> DecrementedRefunds {
        let directNodeTx = node.directRefundTx.isEmpty ? nil : try directNodeTxForRefund(node)
        let refunds = try refundTxTrio(
            cpfpNodeTx: Data(node.nodeTx),
            directNodeTx: directNodeTx,
            receivingPubkey: signingPublicKey,
            network: network,
            sequences: try computeNextSequences(from: Data(node.refundTx))
        )
        return DecrementedRefunds(
            cpfp: refunds.cpfpRefund,
            direct: directNodeTx == nil ? nil : refunds.directRefund,
            directFromCpfp: node.directFromCpfpRefundTx.isEmpty ? nil : refunds.directFromCpfpRefund
        )
    }

    /// Refunds at the initial timelock (2000) spending a renewed node pair.
    private static func initialRefunds(
        nodePair: NodeTxPairResult,
        signingPublicKey: Data,
        config: SparkConfig
    ) throws -> RefundTxTrioResult {
        try refundTxTrio(
            cpfpNodeTx: nodePair.cpfp.tx,
            directNodeTx: nodePair.direct.tx,
            receivingPubkey: signingPublicKey,
            network: config.networkString,
            sequences: (cpfp: renewalInitialSequence, direct: renewalInitialSequence + sparkDirectTimelockOffset)
        )
    }

    // MARK: - Shared plumbing

    private struct RenewalContext {
        let leafId: String
        let signingKey: Data
        let signingPublicKey: Data
        let verifyingKey: Data

        init(node: Spark_TreeNode, signer: SparkSignerProtocol) throws {
            leafId = node.id
            signingKey = try signer.deriveLeafSigningKey(node.id)
            signingPublicKey = try getPublicKeyBytes(privateKeyBytes: signingKey, compressed: true)
            verifyingKey = Data(node.verifyingPublicKey)
        }
    }

    /// One transaction of a renewal to FROST-sign, and the slot of the request its job fills.
    struct RenewalSigningSpec {
        let slot: String
        let tx: TransactionResult
    }

    /// Fetch one SO commitment per job (indexed by position) and FROST-sign.
    private func signRenewalJobs(
        _ specs: [RenewalSigningSpec],
        context: RenewalContext
    ) async throws -> [String: Spark_UserSignedTxSigningJob] {
        let client = try await getCoordinatorClient()
        var commitmentsRequest = Spark_GetSigningCommitmentsRequest()
        commitmentsRequest.nodeIds = [context.leafId]
        commitmentsRequest.count = UInt32(specs.count)
        let commitmentsResponse = try await client.get_signing_commitments(
            request: try await makeAuthenticatedRequest(message: commitmentsRequest)
        )
        let allCommitments = commitmentsResponse.signingCommitments
        guard allCommitments.count >= specs.count else {
            throw SparkError.invalidResponse(
                "Got \(allCommitments.count) signing commitments, need \(specs.count)"
            )
        }

        var jobs: [String: Spark_UserSignedTxSigningJob] = [:]
        for (index, spec) in specs.enumerated() {
            jobs[spec.slot] = try FrostSigningHelper.buildSigningJob(
                leafID: context.leafId,
                signingKey: context.signingKey,
                verifyingKey: context.verifyingKey,
                rawTx: spec.tx.tx,
                sighash: spec.tx.sighash,
                soCommitments: allCommitments[index].signingNonceCommitments
            )
        }
        return jobs
    }

    /// Submits a renewal under the idempotency key `renewalIdempotencyKey(for:)`, so the transport's
    /// retry of a renewal the operators already applied gets their answer instead of failing.
    private func submitRenewal(_ request: Spark_RenewLeafRequest, renewing node: Spark_TreeNode) async throws {
        let client = try await getCoordinatorClient()
        let response = try await client.renew_leaf(
            request: ClientRequest(
                message: request,
                metadata: metadataWithIdempotencyKey(
                    try Self.renewalIdempotencyKey(for: node),
                    base: try await getAuthMetadata(for: config.coordinatorAddress)
                )
            )
        )
        guard let result = response.renewResult, Self.renewal(request, isAnsweredBy: result) else {
            throw SparkError.invalidResponse(
                "renew_leaf answered leaf \(node.id) with no renewed node for the renewal it asked for"
            )
        }
    }

    /// Whether `result` answers the renewal `request` asked for and carries the renewed node, as
    /// the reference SDK requires of every renewal before it uses the leaf again.
    static func renewal(_ request: Spark_RenewLeafRequest, isAnsweredBy result: Spark_RenewLeafResponse.OneOf_RenewResult) -> Bool {
        switch (request.signingJobs, result) {
        case (.renewRefundTimelockSigningJob?, .renewRefundTimelockResult(let answer)):
            return answer.hasNode
        case (.renewNodeTimelockSigningJob?, .renewNodeTimelockResult(let answer)):
            return answer.hasNode
        case (.renewNodeZeroTimelockSigningJob?, .renewNodeZeroTimelockResult(let answer)):
            return answer.hasNode
        case (.decrementRefundTimelockSigningJob?, .decrementRefundTimelockResult(let answer)):
            return answer.hasNode
        default:
            return false
        }
    }

    /// A leaf renewal's idempotency key: the txid of the refund transaction being replaced, as the
    /// reference SDK keys all three renewal variants. It changes with every renewal, so it names
    /// exactly one.
    static func renewalIdempotencyKey(for node: Spark_TreeNode) throws -> String {
        try RawTransaction.parse(node.refundTx, context: "refund tx").txidHex
    }

    private static func requireRenewalJob(
        _ slot: String,
        in jobs: [String: Spark_UserSignedTxSigningJob],
        leafId: String
    ) throws -> Spark_UserSignedTxSigningJob {
        guard let job = jobs[slot] else {
            throw SparkError.invalidResponse("Renewal for leaf \(leafId) missing signing job '\(slot)'")
        }
        return job
    }
}
