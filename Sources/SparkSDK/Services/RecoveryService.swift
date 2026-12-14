import Foundation
import GRPCCore
import SwiftProtobuf

/// A leaf currently owned by the wallet, with its full TreeNode encoded for
/// offline use (raw node tx, pre-signed refund txs, verifying key, parent id).
public struct SparkRecoveryLeaf: Codable, Sendable {
    public let id: String
    public let status: String
    public let valueSats: Int64
    /// Hex of the protobuf-serialized TreeNode (`TreeNode.encode().finish()` bytes).
    public let treeNodeHex: String

    /// Whether the leaf's exit has begun on chain: its own node transaction confirmed
    /// (`ON_CHAIN`), or an ancestor's (`PARENT_EXITED`). Such a leaf is no longer in the wallet's
    /// balance, but its exit chain still works, so the snapshot keeps it: broadcasting its
    /// remaining transactions gets its sats to the wallet's key.
    public var isExitStarted: Bool {
        SparkWallet.exitStartedLeafStatuses.contains(status)
    }
}

/// An ancestor node on the path from a leaf to its tree root.
public struct SparkRecoveryNode: Codable, Sendable {
    public let id: String
    public let treeNodeHex: String
}

/// Everything besides the seed needed to unilaterally exit the wallet's funds
/// while Spark operators are offline. Leaves cannot be re-discovered from the
/// seed once operators are down, so this snapshot must be captured while they
/// are online and refreshed whenever the leaf set changes.
public struct SparkRecoverySnapshot: Codable, Sendable {
    /// "MAINNET" or "REGTEST"
    public let network: String
    public let identityPublicKeyHex: String
    public let leaves: [SparkRecoveryLeaf]
    public let nodes: [SparkRecoveryNode]

    /// Every leaf's value, those whose exit has started (`SparkRecoveryLeaf.isExitStarted`)
    /// included.
    public var totalLeafSats: Int64 { leaves.reduce(0) { $0 + $1.valueSats } }
}

extension SparkWallet {
    /// Statuses of the leaves whose exit has begun on chain but can still be finished with their
    /// pre-signed transactions (`SparkRecoveryLeaf.isExitStarted`). A watchtower-exited leaf is
    /// not one of them: its sats wait in an output only the operators can help sweep.
    static let exitStartedLeafStatuses: Set<String> = ["ON_CHAIN", "PARENT_EXITED"]

    /// query_nodes with include_parents returns every leaf's full ancestor
    /// chain in ONE message, and long-lived wallets exceed the transport's
    /// 4 MiB default cap (seen live: 6.9 MB → resourceExhausted). Raise both
    /// size limits for the recovery queries only.
    static var recoveryCallOptions: CallOptions {
        var options = CallOptions.defaults
        options.maxRequestMessageBytes = 128 * 1024 * 1024
        options.maxResponseMessageBytes = 128 * 1024 * 1024
        return options
    }

    /// Fetch the wallet's leaves plus the complete ancestor chain of every leaf.
    ///
    /// The bulk include-parents query can omit nodes (notably legacy tree roots),
    /// so referenced-but-missing parents are re-fetched by node id until every
    /// chain terminates at a root. Throws if a chain still cannot be completed —
    /// callers must NOT persist a snapshot from a failed call over a previous
    /// good one, because an incomplete snapshot is useless for a unilateral exit.
    public func getRecoverySnapshot() async throws -> SparkRecoverySnapshot {
        let client = try await getCoordinatorClient()

        var request = Spark_QueryNodesRequest()
        request.ownerIdentityPubkey = signer.identityPublicKey
        request.includeParents = true
        request.network = config.networkProto
        var all = try await queryAllNodes(request, options: Self.recoveryCallOptions)

        // Repair pass: fetch any parent referenced by a node in the map but not
        // present in it. Bounded so a coordinator that keeps returning nothing
        // can't loop us forever; no-progress also exits. Best-effort here — the
        // build step is the arbiter of whether the chains that MATTER are whole.
        var missing = Self.missingParentIds(in: all)
        var attempts = 0
        while !missing.isEmpty, attempts < 10 {
            attempts += 1
            let countBefore = all.count
            let sortedMissing = missing.sorted()
            for start in stride(from: 0, to: sortedMissing.count, by: 100) {
                var repairRequest = Spark_QueryNodesRequest()
                repairRequest.nodeIds = Spark_TreeNodeIds.with {
                    $0.nodeIds = Array(sortedMissing[start..<min(start + 100, sortedMissing.count)])
                }
                repairRequest.includeParents = true

                let repairResponse = try await client.query_nodes(
                    request: try await makeAuthenticatedRequest(message: repairRequest),
                    options: Self.recoveryCallOptions
                )
                for (id, node) in repairResponse.nodes { all[id] = node }
            }
            guard all.count > countBefore else { break }
            missing = Self.missingParentIds(in: all)
        }

        return try Self.buildRecoverySnapshot(
            from: all,
            identityPublicKey: signer.identityPublicKey,
            network: config.networkGraphQL
        )
    }

    /// Parent ids referenced by nodes in the map but absent from it.
    static func missingParentIds(in all: [String: Spark_TreeNode]) -> Set<String> {
        var missing = Set<String>()
        for node in all.values where node.hasParentNodeID && !node.parentNodeID.isEmpty {
            if all[node.parentNodeID] == nil { missing.insert(node.parentNodeID) }
        }
        return missing
    }

    /// Pure classification of a complete node map into snapshot leaves + ancestors.
    /// A leaf is a node we own, in a spendable or locked status or one whose exit has started on
    /// chain, that no other node claims as parent. Ancestors are PRUNED to the union of the current leaves'
    /// parent chains — the owner query also returns historical nodes (old splits,
    /// spent intermediates) that no exit package will ever use, and keeping them
    /// bloats the bundle severalfold. Throws if a needed chain has a hole.
    static func buildRecoverySnapshot(
        from all: [String: Spark_TreeNode],
        identityPublicKey: Data,
        network: String
    ) throws -> SparkRecoverySnapshot {
        // The wallet's leaves, RETURNED ones included (owned, and spendable once renewed), those
        // locked by an in-flight operation, and those whose exit has started on chain: dropping
        // them lost the pre-signed transactions that finish their exit.
        let ownedStatuses = Set([
            "AVAILABLE", returnedLeafStatus, "TRANSFER_LOCKED", "SPLIT_LOCKED", "AGGREGATE_LOCK", "RENEW_LOCKED"
        ]).union(exitStartedLeafStatuses)
        let referencedAsParent = Set(
            all.values.filter { $0.hasParentNodeID && !$0.parentNodeID.isEmpty }.map(\.parentNodeID)
        )

        var leaves: [SparkRecoveryLeaf] = []
        var leafIds: [String] = []
        for (id, node) in all {
            let isLeaf = node.ownerIdentityPublicKey == identityPublicKey
                && ownedStatuses.contains(node.status)
                && !referencedAsParent.contains(id)
            guard isLeaf else { continue }
            leaves.append(SparkRecoveryLeaf(
                id: id,
                status: node.status,
                valueSats: Int64(reportedSats: node.value),
                treeNodeHex: try node.serializedData().hexString
            ))
            leafIds.append(id)
        }

        // Walk each leaf's chain to its root, collecting exactly the ancestors
        // an exit package needs. A hole in a needed chain makes the snapshot
        // useless for that leaf — refuse to produce one (callers then keep
        // their previous good file).
        var neededIds = Set<String>()
        for leafId in leafIds {
            var cursor = all[leafId]
            while let node = cursor, node.hasParentNodeID, !node.parentNodeID.isEmpty {
                let parentId = node.parentNodeID
                guard let parent = all[parentId] else {
                    throw SparkError.invalidResponse(
                        "Recovery snapshot incomplete: missing ancestor \(parentId) above leaf \(leafId)"
                    )
                }
                guard neededIds.insert(parentId).inserted else { break }  // chain already walked
                cursor = parent
            }
        }

        var nodes: [SparkRecoveryNode] = []
        for id in neededIds.sorted() {
            guard let node = all[id] else {
                throw SparkError.invalidResponse("Recovery snapshot incomplete: missing ancestor \(id)")
            }
            nodes.append(SparkRecoveryNode(id: id, treeNodeHex: try node.serializedData().hexString))
        }

        // Deterministic ordering so identical wallet state yields identical bytes.
        leaves.sort { $0.id < $1.id }

        return SparkRecoverySnapshot(
            network: network,
            identityPublicKeyHex: identityPublicKey.hexString,
            leaves: leaves,
            nodes: nodes
        )
    }
}
