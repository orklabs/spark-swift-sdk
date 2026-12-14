import Foundation
import CryptoKit
import GRPCCore
import GRPCNIOTransportHTTP2
internal import SparkFrostBindings

/// A leaf a watchtower exit cut off from its exit path, as `SparkWallet.getWatchtowerExitedLeaves()`
/// lists it.
///
/// An exit on chain, such as another owner's in a shared tree, spent an output the leaf's own
/// transactions build on, so none of its pre-signed transactions can confirm. Its sats are not
/// lost: they sit in an on-chain output that the wallet's key and the operators' can spend only
/// together. `SparkWallet.recoverWatchtowerExitedLeaf` co-signs a transaction sweeping it.
public struct WatchtowerExitedLeaf: Sendable, Equatable {
    public enum Status: String, Sendable {
        /// An ancestor's transaction confirmed on chain, and the leaf's sats wait in one of its
        /// outputs.
        case watchtowerExited = "WATCHTOWER_EXITED"
        /// The operators co-signed a recovery. They never see its broadcast, so the leaf stays
        /// listed: check the chain to know whether the recovery confirmed. Recovering it again
        /// at a higher fee replaces one that confirms too slowly.
        case watchtowerExitRecovered = "WATCHTOWER_EXIT_RECOVERED"
        /// The leaf went on chain through a fee-ladder rung of its own node hop, a transaction
        /// that no pre-signed refund spends.
        case onChain = "ON_CHAIN"
    }

    /// The on-chain output a recovery spends.
    public struct Recovery: Sendable, Equatable {
        public let txid: String
        public let outputIndex: UInt32
        /// What a recovery pays out from, before its fee. The output predates the leaf's last
        /// renewals, so it can differ from the leaf's value.
        public let valueSats: UInt64
    }

    public let leafId: String
    public let status: Status
    /// The leaf's recorded value.
    public let valueSats: Int64
    /// The output to spend, nil when none could be resolved.
    public let recovery: Recovery?
}

/// The confirmed on-chain output a watchtower-exited leaf can still spend.
struct RecoverableOutput: Equatable, Sendable {
    /// Display-order hex.
    let txid: String
    let outputIndex: UInt32
    let output: RawTransaction.Output

    var valueSats: UInt64 { output.value }
}

/// The one chain fact a recovery needs that the operators do not return: which transaction spent
/// an output. A node hop's fee-ladder rungs are signed and held by the operators, so the wallet
/// learns which one confirmed only from the chain.
protocol RecoveryChainSource: Sendable {
    /// Display-order txid of the confirmed transaction spending `txid:vout`, or nil when none has
    /// confirmed.
    func confirmedSpender(txid: String, vout: UInt32) async throws -> String?
    func transactionHex(txid: String) async throws -> String
}

/// A block explorer that failed, or answered something unusable. A recovery then falls back to the
/// operators' record, except for an ON_CHAIN leaf, which only the chain can resolve.
struct ExplorerError: Swift.Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}

/// The reference SDK's `esploraRecoveryChainSource`, on the explorer the wallet already uses.
struct EsploraRecoveryChainSource: RecoveryChainSource {
    let baseURL: String
    var session: URLSession = Self.defaultSession

    /// Every request ends within 10 s, as in the reference SDK: a listing must not hang on an
    /// explorer that never answers.
    static let defaultSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 10
        return URLSession(configuration: configuration)
    }()

    func confirmedSpender(txid: String, vout: UInt32) async throws -> String? {
        guard let body = try await get("/tx/\(txid)/outspend/\(vout)") else {
            return nil
        }
        return try Self.spender(fromOutspend: body, of: "\(txid):\(vout)")
    }

    func transactionHex(txid: String) async throws -> String {
        guard let body = try await get("/tx/\(txid)/hex") else {
            throw ExplorerError("the block explorer has no transaction \(txid)")
        }
        guard let text = String(data: body, encoding: .utf8) else {
            throw ExplorerError("the block explorer's transaction \(txid) is not text")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The confirmed spender an Esplora `outspend` answer names, nil when the output is unspent or
    /// its spend unconfirmed.
    static func spender(fromOutspend body: Data, of outpoint: String) throws -> String? {
        let outspend: EsploraOutspend
        do {
            outspend = try JSONDecoder().decode(EsploraOutspend.self, from: body)
        } catch {
            throw ExplorerError("the block explorer returned a malformed outspend for \(outpoint)")
        }
        guard outspend.spent == true, outspend.status?.confirmed == true, let spender = outspend.txid else {
            return nil
        }
        guard let normalized = normalizedTxid(spender) else {
            throw ExplorerError("the block explorer named a malformed spender of \(outpoint)")
        }
        return normalized
    }

    /// `txid` in lower case, or nil unless it is 64 ASCII hex characters: it goes into a URL path.
    static func normalizedTxid(_ txid: String) -> String? {
        let bytes = Array(txid.utf8)
        let isHexDigit = { (byte: UInt8) in (0x30...0x39).contains(byte) || (0x41...0x46).contains(byte) || (0x61...0x66).contains(byte) }
        guard bytes.count == 64, bytes.allSatisfy(isHexDigit) else {
            return nil
        }
        return txid.lowercased()
    }

    /// The body of a GET, or nil for a 404.
    private func get(_ path: String) async throws -> Data? {
        guard let url = URL(string: baseURL + path) else {
            throw ExplorerError("cannot build a block explorer URL for \(path)")
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(from: url)
        } catch {
            throw ExplorerError("block explorer request \(path) failed: \(error.localizedDescription)")
        }
        guard let status = (response as? HTTPURLResponse)?.statusCode else {
            throw ExplorerError("block explorer request \(path) got no HTTP response")
        }
        if status == 404 {
            return nil
        }
        guard status == 200 else {
            throw ExplorerError("block explorer request \(path) failed with status \(status)")
        }
        return data
    }
}

/// An Esplora `GET /tx/:txid/outspend/:vout` answer.
private struct EsploraOutspend: Decodable {
    struct Status: Decodable {
        let confirmed: Bool?
    }

    let spent: Bool?
    let txid: String?
    let status: Status?
}

/// Answers each lookup once, however many leaves ask: leaves of one subtree share their ancestors'
/// outpoints.
actor SharedRecoveryLookups: RecoveryChainSource {
    private let base: any RecoveryChainSource
    private var spenders: [String: Task<String?, any Swift.Error>] = [:]
    private var transactions: [String: Task<String, any Swift.Error>] = [:]

    init(_ base: any RecoveryChainSource) {
        self.base = base
    }

    func confirmedSpender(txid: String, vout: UInt32) async throws -> String? {
        let key = "\(txid):\(vout)"
        if let pending = spenders[key] {
            return try await pending.value
        }
        let base = base
        let pending = Task { try await base.confirmedSpender(txid: txid, vout: vout) }
        spenders[key] = pending
        return try await pending.value
    }

    func transactionHex(txid: String) async throws -> String {
        if let pending = transactions[txid] {
            return try await pending.value
        }
        let base = base
        let pending = Task { try await base.transactionHex(txid: txid) }
        transactions[txid] = pending
        return try await pending.value
    }
}

/// Finds and spends the output a watchtower-exited leaf can still spend. A port of the reference
/// SDK's recovery (0.17.0), whose reasoning the comments keep.
enum WatchtowerRecovery {
    /// The statuses `getWatchtowerExitedLeaves` lists.
    static let listedStatuses: [Spark_TreeNodeStatus] = [.watchtowerExited, .watchtowerExitRecovered, .onChain]

    /// The size a one-input, one-output transaction is priced at, as in the reference SDK and
    /// `refundStaticDeposit`. It is also the fewest sats a recovery pays: below that the
    /// transaction signs, then fails at relay.
    static let estimatedVbytes: UInt64 = 194
    static let maxSatsPerVbyte: UInt64 = 150

    /// How many leaves are looked up on the explorer at once.
    static let lookupConcurrency = 8

    /// A node's status: `treenode_status` when set. Its zero value is also what an operator that
    /// leaves it unset sends, so the older string field is read then.
    static func status(of node: Spark_TreeNode) -> Spark_TreeNodeStatus {
        if node.treenodeStatus != .creating {
            return node.treenodeStatus
        }
        return statusNames[node.status] ?? .creating
    }

    private static let statusNames: [String: Spark_TreeNodeStatus] = [
        "AVAILABLE": .available, "FROZEN_BY_ISSUER": .frozenByIssuer, "TRANSFER_LOCKED": .transferLocked,
        "SPLIT_LOCKED": .splitLocked, "SPLITTED": .splitted, "AGGREGATED": .aggregated, "ON_CHAIN": .onChain,
        "AGGREGATE_LOCK": .aggregateLock, "EXITED": .exited, "RENEW_LOCKED": .renewLocked,
        "UNAVAILABLE": .unavailable, "PARENT_EXITED": .parentExited, "CONSOLIDATED": .consolidated,
        "WATCHTOWER_EXITED": .watchtowerExited, "WATCHTOWER_EXIT_RECOVERED": .watchtowerExitRecovered,
        "RETURNED": .returned,
    ]

    /// The script a leaf's outputs pay: P2TR of its verifying key, the wallet's and the operators'
    /// combined key. Renewal copies that key forward unchanged, so an older generation's
    /// transaction pays the same script, while a sibling subtree's never does.
    static func leafScript(verifyingKey: Data) throws -> Data {
        let tweaked = try getTaprootPubkey(verifyingPubkey: verifyingKey)
        guard tweaked.count == 33 else {
            throw SparkError.invalidResponse("Unexpected taproot key length \(tweaked.count)")
        }
        return Data([0x51, 0x20]) + tweaked.dropFirst()
    }

    /// The leaf and its ancestors, nearest generation first. Order is load bearing: each renewal
    /// generation's direct transaction spends the one above and pays the same key, so successive
    /// watchtower broadcasts leave several of them ON_CHAIN at once, with only the nearest one's
    /// output still unspent. Nodes are consumed as visited, so a parent cycle cannot spin.
    static func generations(from leaf: Spark_TreeNode, in nodes: [Spark_TreeNode]) -> [Spark_TreeNode] {
        var remaining = Dictionary(nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var generations: [Spark_TreeNode] = []
        var current: Spark_TreeNode? = leaf
        while let node = current {
            generations.append(node)
            remaining[node.id] = nil
            current = node.hasParentNodeID && !node.parentNodeID.isEmpty ? remaining[node.parentNodeID] : nil
        }
        return generations
    }

    /// The output of `tx` paying `leafScript`: `outputIndex`, or else the first one paying it.
    /// An explicit index is re-checked rather than trusted: the operators make the same
    /// comparison, so honouring a wrong one only buys a remote refusal.
    static func recoverableOutput(
        of tx: RawTransaction, txid: String, leafScript: Data, outputIndex: UInt32?
    ) -> RecoverableOutput? {
        let found = tx.outputs.firstIndex { $0.scriptPubKey == leafScript }.map { UInt32($0) }
        guard let index = outputIndex ?? found, index < UInt32(tx.outputs.count) else {
            return nil
        }
        let output = tx.outputs[Int(index)]
        guard output.scriptPubKey == leafScript else {
            return nil
        }
        return RecoverableOutput(txid: txid, outputIndex: index, output: output)
    }

    /// The recoverable output, from the operators' record alone: `nodes` is the leaf and its
    /// ancestors, as `query_nodes` with parents returns them.
    ///
    /// Without `recoveryTxid` the source is chosen by ON_CHAIN status, the gate the operators apply,
    /// so the SDK cannot pick a transaction they would then refuse. That also excludes the leaf's
    /// own direct transaction, which conflict-spends the very output being recovered. A named
    /// transaction is taken at its word: the operators check its status themselves, and trusting
    /// the caller keeps a stale record from blocking a recovery.
    static func resolveFromRecord(
        _ leaf: Spark_TreeNode, nodes: [Spark_TreeNode], recoveryTxid: String? = nil, outputIndex: UInt32? = nil
    ) throws -> RecoverableOutput? {
        let script = try leafScript(verifyingKey: leaf.verifyingPublicKey)
        for node in generations(from: leaf, in: nodes) where !node.directTx.isEmpty {
            if recoveryTxid == nil && status(of: node) != .onChain {
                continue
            }
            let tx = try RawTransaction.parse(node.directTx, context: "direct tx of node \(node.id)")
            let txid = tx.txidHex
            if let recoveryTxid, txid != recoveryTxid {
                continue
            }
            if let recoverable = recoverableOutput(of: tx, txid: txid, leafScript: script, outputIndex: outputIndex) {
                return recoverable
            }
        }
        return nil
    }

    /// The recoverable output, reading from the chain which node-hop transaction of each ON_CHAIN
    /// generation confirmed: its direct transaction, or one of its fee-ladder rungs, which spend
    /// the same outpoint with the same sequence and pay the same key at a different fee.
    ///
    /// The leaf's own generation is recoverable only through a rung. Its direct or node
    /// transaction confirming leaves its refunds spendable, and the operators refuse both.
    static func resolveFromChain(
        _ leaf: Spark_TreeNode,
        nodes: [Spark_TreeNode],
        chain: any RecoveryChainSource,
        recoveryTxid: String? = nil,
        outputIndex: UInt32? = nil
    ) async throws -> RecoverableOutput? {
        let script = try leafScript(verifyingKey: leaf.verifyingPublicKey)
        let leafOnChain = status(of: leaf) == .onChain
        for node in generations(from: leaf, in: nodes) {
            let own = node.id == leaf.id
            // The operators accept an ON_CHAIN leaf's recovery only from its own rung.
            if leafOnChain && !own {
                break
            }
            if node.directTx.isEmpty {
                continue
            }
            // A recovered leaf stays its own source, so a fee bump re-resolves it.
            let nodeStatus = status(of: node)
            let eligible = nodeStatus == .onChain || (own && nodeStatus == .watchtowerExitRecovered)
            if recoveryTxid == nil && !eligible {
                continue
            }
            guard let exitTx = try await confirmedHop(of: node, own: own, chain: chain) else {
                continue
            }
            let txid = exitTx.txidHex
            if let recoveryTxid, txid != recoveryTxid {
                continue
            }
            if let recoverable = recoverableOutput(of: exitTx, txid: txid, leafScript: script, outputIndex: outputIndex) {
                return recoverable
            }
        }
        return nil
    }

    /// The transaction that confirmed on `node`'s hop, when it is one a recovery can spend from:
    /// its direct transaction (not for the leaf's own hop), or a rung of it.
    private static func confirmedHop(
        of node: Spark_TreeNode, own: Bool, chain: any RecoveryChainSource
    ) async throws -> RawTransaction? {
        let directTx = try RawTransaction.parse(node.directTx, context: "direct tx of node \(node.id)")
        guard let hop = directTx.inputs.first else {
            return nil
        }
        guard let spender = try await chain.confirmedSpender(
            txid: Data(hop.previousTxid.reversed()).hexString, vout: hop.previousIndex
        ) else {
            return nil
        }
        if spender == directTx.txidHex {
            return own ? nil : directTx
        }
        if !node.nodeTx.isEmpty, spender == (try RawTransaction.parse(node.nodeTx, context: "node tx of node \(node.id)")).txidHex {
            return nil
        }
        let candidate = try parseExplorerTransaction(try await chain.transactionHex(txid: spender), txid: spender)
        return isNodeHopRung(candidate, of: directTx) ? candidate : nil
    }

    /// A transaction the explorer returned for `txid`, checked to hash to it.
    static func parseExplorerTransaction(_ hex: String, txid: String) throws -> RawTransaction {
        guard let bytes = Data(hexString: hex), !bytes.isEmpty,
              let tx = try? RawTransaction.parse(bytes, context: "explorer transaction \(txid)") else {
            throw ExplorerError("the block explorer returned an unparseable transaction for \(txid)")
        }
        guard tx.txidHex == txid else {
            throw ExplorerError("the block explorer returned a different transaction for \(txid)")
        }
        return tx
    }

    /// Whether `tx` is a fee-ladder rung of `directTx`'s hop: one input, spending the same
    /// outpoint with the same sequence.
    static func isNodeHopRung(_ tx: RawTransaction, of directTx: RawTransaction) -> Bool {
        guard tx.inputs.count == 1, let rungInput = tx.inputs.first, let directInput = directTx.inputs.first else {
            return false
        }
        return rungInput.previousTxid == directInput.previousTxid
            && rungInput.previousIndex == directInput.previousIndex
            && rungInput.sequence == directInput.sequence
    }

    /// The recoverable output: from the chain, and else from the operators' record, except for an
    /// ON_CHAIN leaf, which only its own rung on the chain can resolve.
    static func resolve(
        _ leaf: Spark_TreeNode,
        nodes: [Spark_TreeNode],
        chain: any RecoveryChainSource,
        recoveryTxid: String? = nil,
        outputIndex: UInt32? = nil
    ) async throws -> RecoverableOutput? {
        let ownRungOnly = status(of: leaf) == .onChain
        var fromChain: RecoverableOutput?
        do {
            fromChain = try await resolveFromChain(
                leaf, nodes: nodes, chain: chain, recoveryTxid: recoveryTxid, outputIndex: outputIndex
            )
        } catch let error as ExplorerError {
            if ownRungOnly {
                throw error
            }
        }
        if fromChain != nil || ownRungOnly {
            return fromChain
        }
        return try resolveFromRecord(leaf, nodes: nodes, recoveryTxid: recoveryTxid, outputIndex: outputIndex)
    }

    /// The wallet's stranded leaves among `nodes`, the answer to an owner query with parents, by
    /// id. The answer mixes the wallet's nodes with the ancestors fetched for them. Only a leaf
    /// carries a refund transaction, which excludes the renewal split nodes that keep a stale owner
    /// key, and a deposit root comes back with its owner masked. An ancestor fetched alongside is
    /// not stranded itself, so only the statuses asked for are kept.
    static func strandedLeaves(in nodes: [Spark_TreeNode], identity: Data) -> [Spark_TreeNode] {
        let listed = Set(listedStatuses)
        return nodes.filter {
            !$0.refundTx.isEmpty && $0.ownerIdentityPublicKey == identity && listed.contains(status(of: $0))
        }.sorted { $0.id < $1.id }
    }

    /// One entry per stranded leaf, in the order given. An ON_CHAIN leaf whose own rung did not
    /// confirm is a plain exit, which its pre-signed transactions finish, so it is not listed.
    static func list(
        leaves: [Spark_TreeNode], nodes: [Spark_TreeNode], chain: any RecoveryChainSource
    ) async throws -> [WatchtowerExitedLeaf] {
        let shared = SharedRecoveryLookups(chain)
        var listed: [WatchtowerExitedLeaf] = []
        for start in stride(from: 0, to: leaves.count, by: lookupConcurrency) {
            let batch = Array(leaves[start..<min(start + lookupConcurrency, leaves.count)])
            let entries = try await withThrowingTaskGroup(of: (Int, WatchtowerExitedLeaf?).self) { group in
                for (index, leaf) in batch.enumerated() {
                    group.addTask { (index, try await listing(leaf, nodes: nodes, chain: shared)) }
                }
                var byIndex: [Int: WatchtowerExitedLeaf] = [:]
                for try await (index, entry) in group {
                    byIndex[index] = entry
                }
                return batch.indices.compactMap { byIndex[$0] }
            }
            listed += entries
        }
        return listed
    }

    private static func listing(
        _ leaf: Spark_TreeNode, nodes: [Spark_TreeNode], chain: any RecoveryChainSource
    ) async throws -> WatchtowerExitedLeaf? {
        let leafStatus = status(of: leaf)
        let onChain = leafStatus == .onChain
        var recoverable: RecoverableOutput?
        do {
            recoverable = try await resolve(leaf, nodes: nodes, chain: chain)
        } catch is ExplorerError {
            if onChain {
                return nil
            }
        }
        if onChain && recoverable == nil {
            return nil
        }
        return WatchtowerExitedLeaf(
            leafId: leaf.id,
            status: onChain ? .onChain : leafStatus == .watchtowerExitRecovered ? .watchtowerExitRecovered : .watchtowerExited,
            valueSats: Int64(reportedSats: leaf.value),
            recovery: recoverable.map {
                WatchtowerExitedLeaf.Recovery(txid: $0.txid, outputIndex: $0.outputIndex, valueSats: $0.valueSats)
            }
        )
    }

    /// What the identity key signs, hashed, to authorise one recovery transaction. The channel
    /// reaching the other operators carries no session, so this is the only evidence of intent
    /// they can check, and the sighash in it keeps an earlier authorisation from being replayed
    /// onto a new transaction.
    static func statement(network: String, leafId: String, sighash: Data) -> Data {
        var statement = Data("recover_watchtower_exited_leaf".utf8)
        statement.append(Data(network.utf8))
        statement.append(Data(leafId.utf8))
        statement.append(sighash)
        return statement
    }
}

extension SparkWallet {
    /// Lists the leaves a watchtower exit cut off from their exit path.
    ///
    /// They are in neither the balance nor `getLeaves()`: a leaf stops being AVAILABLE once an
    /// ancestor's watchtower transaction confirms, so without this there is no way to learn that
    /// it needs recovering. The value is not lost. It sits in an on-chain output that the wallet's
    /// key and the operators' can spend only together, and `recovery` names that output, ready
    /// for `recoverWatchtowerExitedLeaf`.
    ///
    /// Recovered leaves stay listed: the operators never see the broadcast, so nothing retires an
    /// entry once its transaction confirms. Check the chain, not this list, to know whether a
    /// recovery landed. Which transaction confirmed is read from the block explorer, and from the
    /// operators' record when the explorer cannot tell.
    public func getWatchtowerExitedLeaves() async throws -> [WatchtowerExitedLeaf] {
        let baseURL = try config.validatedExplorerBaseURL()
        return try await watchtowerExitedLeaves(chain: EsploraRecoveryChainSource(baseURL: baseURL))
    }

    func watchtowerExitedLeaves(chain: any RecoveryChainSource) async throws -> [WatchtowerExitedLeaf] {
        var request = Spark_QueryNodesRequest()
        request.ownerIdentityPubkey = signer.identityPublicKey
        request.includeParents = true
        request.network = config.networkProto
        request.statuses = WatchtowerRecovery.listedStatuses
        let nodes = Array(try await queryAllNodes(request, options: Self.recoveryCallOptions).values)
        let leaves = WatchtowerRecovery.strandedLeaves(in: nodes, identity: signer.identityPublicKey)
        return try await WatchtowerRecovery.list(leaves: leaves, nodes: nodes, chain: chain)
    }

    /// Co-signs a transaction sweeping the on-chain output a watchtower exit left one of the
    /// wallet's leaves in. Returns the signed transaction's hex, ready to broadcast.
    ///
    /// No pre-signed transaction reaches that output, so the operators sign afresh, and retire
    /// the leaf in the same call. To replace a recovery that confirms too slowly, recover again
    /// at a higher fee: every recovery spends the same output, so at most one can confirm.
    ///
    /// - Parameters:
    ///   - leafId: A leaf `getWatchtowerExitedLeaves()` lists.
    ///   - recoveryTxid: The confirmed transaction holding the output. By default, the one the
    ///     operators recorded as confirmed, which is the one they accept.
    ///   - outputIndex: Which output of it. By default, the one paying the leaf's key.
    ///   - destinationAddress: Where the recovered sats go.
    ///   - satsPerVbyte: Fee rate, 1 to 150. The transaction is priced at 194 vbytes.
    public func recoverWatchtowerExitedLeaf(
        leafId: String,
        recoveryTxid: String? = nil,
        outputIndex: UInt32? = nil,
        destinationAddress: String,
        satsPerVbyte: UInt64
    ) async throws -> String {
        let baseURL = try config.validatedExplorerBaseURL()
        return try await recoverWatchtowerExitedLeaf(
            leafId: leafId, recoveryTxid: recoveryTxid, outputIndex: outputIndex,
            destinationAddress: destinationAddress, satsPerVbyte: satsPerVbyte,
            chain: EsploraRecoveryChainSource(baseURL: baseURL)
        )
    }

    /// Recovers a watchtower-exited leaf and broadcasts the transaction. Returns its txid.
    public func recoverAndBroadcastWatchtowerExitedLeaf(
        leafId: String,
        recoveryTxid: String? = nil,
        outputIndex: UInt32? = nil,
        destinationAddress: String,
        satsPerVbyte: UInt64
    ) async throws -> String {
        try await broadcastTransaction(try await recoverWatchtowerExitedLeaf(
            leafId: leafId, recoveryTxid: recoveryTxid, outputIndex: outputIndex,
            destinationAddress: destinationAddress, satsPerVbyte: satsPerVbyte
        ))
    }

    // The public method's parameters, and the chain source that tests replace.
    // swiftlint:disable:next function_parameter_count
    func recoverWatchtowerExitedLeaf(
        leafId: String,
        recoveryTxid: String?,
        outputIndex: UInt32?,
        destinationAddress: String,
        satsPerVbyte: UInt64,
        chain: any RecoveryChainSource
    ) async throws -> String {
        guard (1...WatchtowerRecovery.maxSatsPerVbyte).contains(satsPerVbyte) else {
            throw SparkError.invalidArgument("satsPerVbyte must be between 1 and 150, got \(satsPerVbyte)")
        }
        let destination = try BitcoinAddress.scriptPubKey(for: destinationAddress, network: config.network)
        let namedTxid = try recoveryTxid.map { try DepositOutpoint.normalizedTxid($0) }
        let fee = satsPerVbyte * WatchtowerRecovery.estimatedVbytes

        // The ancestor chain carries the transaction being spent, so no explorer is needed for it.
        let client = try await getCoordinatorClient()
        var query = Spark_QueryNodesRequest()
        query.nodeIds = Spark_TreeNodeIds.with { $0.nodeIds = [leafId] }
        query.includeParents = true
        query.network = config.networkProto
        let nodes = try await client.query_nodes(
            request: try await makeAuthenticatedRequest(message: query), options: Self.recoveryCallOptions
        ).nodes
        guard let leaf = nodes[leafId] else {
            throw SparkError.invalidArgument("leaf \(leafId) not found")
        }

        let recoverable: RecoverableOutput?
        do {
            recoverable = try await WatchtowerRecovery.resolve(
                leaf, nodes: Array(nodes.values), chain: chain, recoveryTxid: namedTxid, outputIndex: outputIndex
            )
        } catch let error as ExplorerError {
            throw SparkError.invalidResponse("could not read the leaf's exit from the block explorer: \(error)")
        }
        guard let recoverable else {
            throw SparkError.invalidArgument(namedTxid == nil
                ? "no confirmed transaction holds a recoverable output for leaf \(leafId)"
                : "recoveryTxid is not a confirmed transaction holding leaf \(leafId)'s output")
        }
        guard recoverable.valueSats > fee else {
            throw SparkError.invalidArgument("a fee of \(fee) sats leaves nothing of the \(recoverable.valueSats)-sat output")
        }
        let rawTx = RawTransaction(
            version: 3,
            inputs: [RawTransaction.Input(
                previousTxid: try Self.txidBytes(fromDisplayHex: recoverable.txid), previousIndex: recoverable.outputIndex
            )],
            outputs: [RawTransaction.Output(value: recoverable.valueSats - fee, scriptPubKey: destination)],
            locktime: 0,
            hasWitnessSerialization: false
        ).serialized(includeWitness: false)
        let signature = try await cosignRecovery(leaf, rawTx: rawTx, spending: recoverable.output, client: client)
        return try Self.addWitnessToTx(rawTx, witness: signature).hexString
    }

    /// The operators' and the wallet's FROST signature over the recovery transaction `rawTx`,
    /// which spends `output` with the leaf's key.
    private func cosignRecovery(
        _ leaf: Spark_TreeNode,
        rawTx: Data,
        spending output: RawTransaction.Output,
        client: Spark_SparkService.Client<HTTP2ClientTransport.Posix>
    ) async throws -> Data {
        let leafKeys = try signer.deriveLeafSigningKeyPair(leaf.id)
        // A leaf the operators record under another signing key cannot be co-signed with this one.
        if !leaf.ownerSigningPublicKey.isEmpty && leaf.ownerSigningPublicKey != leafKeys.publicKey {
            throw SparkError.untrustedResponse("the operators record another signing key for leaf \(leaf.id)")
        }
        let sighash = try computeMultiInputSighashUniffi(
            tx: rawTx, inputIndex: 0, prevOutScripts: [output.scriptPubKey], prevOutValues: [output.value]
        )
        let statement = WatchtowerRecovery.statement(network: config.networkGraphQL, leafId: leaf.id, sighash: sighash)
        let nonce = try frostNonce(keyPackage: KeyPackage(
            secretKey: leafKeys.privateKey, publicKey: leafKeys.publicKey, verifyingKey: leaf.verifyingPublicKey
        ))
        var request = Spark_RecoverWatchtowerExitedLeafRequest()
        request.leafID = leaf.id
        request.recoveryTxSigningJob = Spark_SigningJob.with {
            $0.rawTx = rawTx
            $0.signingPublicKey = leafKeys.publicKey
            $0.signingNonceCommitment = Common_SigningCommitment.with {
                $0.hiding = nonce.commitment.hiding
                $0.binding = nonce.commitment.binding
            }
        }
        request.userSignature = try signer.signWithIdentityKey(Data(CryptoKit.SHA256.hash(data: statement)))
        let response = try await client.recover_watchtower_exited_leaf(
            request: try await makeAuthenticatedRequest(message: request)
        )

        // The output pays the leaf's verifying key; a signature under any other key cannot spend it.
        guard response.verifyingKey == leaf.verifyingPublicKey else {
            throw SparkError.untrustedResponse("the operators signed leaf \(leaf.id)'s recovery under another verifying key")
        }
        let result = response.recoveryTxSigningResult
        var commitments: [String: SigningCommitment] = [:]
        for (operatorID, commitment) in result.signingNonceCommitments {
            commitments[operatorID] = SigningCommitment(hiding: commitment.hiding, binding: commitment.binding)
        }
        let selfSignature = try signFrost(
            msg: sighash,
            keyPackage: KeyPackage(secretKey: leafKeys.privateKey, publicKey: leafKeys.publicKey, verifyingKey: response.verifyingKey),
            nonce: nonce.nonce,
            selfCommitment: nonce.commitment,
            statechainCommitments: commitments,
            adaptorPublicKey: nil
        )
        return try aggregateFrost(
            msg: sighash,
            statechainCommitments: commitments,
            selfCommitment: nonce.commitment,
            statechainSignatures: result.signatureShares,
            selfSignature: selfSignature,
            statechainPublicKeys: result.publicKeys,
            selfPublicKey: leafKeys.publicKey,
            verifyingKey: response.verifyingKey,
            adaptorPublicKey: nil
        )
    }
}
