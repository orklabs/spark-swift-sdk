import Foundation
import Testing
@testable import SparkSDK

private func makeNode(
    id: String,
    parent: String? = nil,
    owner: Data,
    status: String,
    value: UInt64 = 1000,
    refundTx: Data = Data([0xbe, 0xef])
) -> Spark_TreeNode {
    var node = Spark_TreeNode()
    node.id = id
    node.treeID = "tree-1"
    node.value = value
    if let parent { node.parentNodeID = parent }
    node.nodeTx = Data([0xde, 0xad])
    node.refundTx = refundTx
    node.ownerIdentityPublicKey = owner
    node.status = status
    return node
}

@Test("Recovery snapshot classifies leaves vs ancestors and round-trips hex")
func recoverySnapshotClassification() throws {
    let me = Data(repeating: 0x02, count: 33)
    // root -> mid -> leaf chain, plus an unrelated available leaf
    let root = makeNode(id: "root", owner: me, status: "SPLITTED")
    let mid = makeNode(id: "mid", parent: "root", owner: me, status: "SPLITTED")
    let leaf = makeNode(id: "leaf", parent: "mid", owner: me, status: "AVAILABLE", value: 5000)
    let lockedLeaf = makeNode(id: "locked", parent: "root", owner: me, status: "TRANSFER_LOCKED", value: 250)

    let all = ["root": root, "mid": mid, "leaf": leaf, "locked": lockedLeaf]
    #expect(SparkWallet.missingParentIds(in: all).isEmpty)

    let snapshot = try SparkWallet.buildRecoverySnapshot(
        from: all, identityPublicKey: me, network: "MAINNET"
    )

    #expect(snapshot.network == "MAINNET")
    #expect(snapshot.leaves.map(\.id) == ["leaf", "locked"])
    #expect(snapshot.nodes.map(\.id) == ["mid", "root"])
    #expect(snapshot.totalLeafSats == 5250)

    // Hex must decode back to an identical TreeNode carrying the refund tx.
    let leafHex = snapshot.leaves.first { $0.id == "leaf" }!.treeNodeHex
    let decoded = try Spark_TreeNode(serializedBytes: Data(hexString: leafHex)!)
    #expect(decoded == leaf)
    #expect(!decoded.refundTx.isEmpty)
}

@Test("Missing parents are detected so the repair pass can re-fetch them")
func missingParentDetection() {
    let me = Data(repeating: 0x02, count: 33)
    // Leaf references a parent the bulk query omitted (legacy-root gotcha).
    let leaf = makeNode(id: "leaf", parent: "ghost-root", owner: me, status: "AVAILABLE")
    #expect(SparkWallet.missingParentIds(in: ["leaf": leaf]) == ["ghost-root"])
}

@Test("Nodes owned by someone else never classify as leaves, and unneeded nodes are pruned")
func foreignNodesArePruned() throws {
    let me = Data(repeating: 0x02, count: 33)
    let them = Data(repeating: 0x03, count: 33)
    let foreign = makeNode(id: "foreign", owner: them, status: "AVAILABLE")

    let snapshot = try SparkWallet.buildRecoverySnapshot(
        from: ["foreign": foreign], identityPublicKey: me, network: "MAINNET"
    )
    #expect(snapshot.leaves.isEmpty)
    #expect(snapshot.nodes.isEmpty)
}

@Test("Historical nodes off the current leaves' chains are pruned from the bundle")
func historicalNodesArePruned() throws {
    let me = Data(repeating: 0x02, count: 33)
    let root = makeNode(id: "root", owner: me, status: "SPLITTED")
    let leaf = makeNode(id: "leaf", parent: "root", owner: me, status: "AVAILABLE")
    // Old split intermediate under the same root whose sats moved on long ago:
    // it is nobody's parent and not owned-status, so no exit package needs it.
    let stale = makeNode(id: "stale", parent: "root", owner: me, status: "SPLITTED")
    // A whole disconnected historical tree.
    let oldRoot = makeNode(id: "old-root", owner: me, status: "SPLITTED")

    let snapshot = try SparkWallet.buildRecoverySnapshot(
        from: ["root": root, "leaf": leaf, "stale": stale, "old-root": oldRoot],
        identityPublicKey: me, network: "MAINNET"
    )
    #expect(snapshot.leaves.map(\.id) == ["leaf"])
    #expect(snapshot.nodes.map(\.id) == ["root"])
}

@Test("A hole in a needed chain throws instead of producing a broken bundle")
func brokenNeededChainThrows() {
    let me = Data(repeating: 0x02, count: 33)
    let leaf = makeNode(id: "leaf", parent: "ghost", owner: me, status: "AVAILABLE")
    #expect(throws: SparkError.self) {
        _ = try SparkWallet.buildRecoverySnapshot(
            from: ["leaf": leaf], identityPublicKey: me, network: "MAINNET"
        )
    }
}

@Test("Leaves whose exit has started on chain stay in the snapshot, flagged; exited ones do not")
func exitStartedLeaves() throws {
    let me = Data(repeating: 0x02, count: 33)
    let root = makeNode(id: "root", owner: me, status: "SPLITTED")
    // An intermediate node went on chain; the leaf under it can still exit.
    let mid = makeNode(id: "mid", parent: "root", owner: me, status: "ON_CHAIN")
    let child = makeNode(id: "child", parent: "mid", owner: me, status: "PARENT_EXITED", value: 400)
    let onChain = makeNode(id: "on-chain", parent: "root", owner: me, status: "ON_CHAIN", value: 300)
    let available = makeNode(id: "available", parent: "root", owner: me, status: "AVAILABLE", value: 200)
    // Finished exits, and watchtower exits only the operators can help sweep.
    let gone = [
        makeNode(id: "exited", parent: "root", owner: me, status: "EXITED"),
        makeNode(id: "watched", parent: "root", owner: me, status: "WATCHTOWER_EXITED"),
        makeNode(id: "recovered", parent: "root", owner: me, status: "WATCHTOWER_EXIT_RECOVERED"),
    ]
    var all = ["root": root, "mid": mid, "child": child, "on-chain": onChain, "available": available]
    for node in gone { all[node.id] = node }

    let snapshot = try SparkWallet.buildRecoverySnapshot(from: all, identityPublicKey: me, network: "MAINNET")
    #expect(snapshot.leaves.map(\.id) == ["available", "child", "on-chain"])
    #expect(snapshot.leaves.filter(\.isExitStarted).map(\.id) == ["child", "on-chain"])
    #expect(snapshot.nodes.map(\.id) == ["mid", "root"])
    #expect(snapshot.totalLeafSats == 900)

    // The flag is derived, so the bundle format does not change.
    let encoded = try JSONEncoder().encode(snapshot)
    #expect(String(bytes: encoded, encoding: .utf8)?.contains("isExitStarted") == false)
    let decoded = try JSONDecoder().decode(SparkRecoverySnapshot.self, from: encoded)
    #expect(decoded.leaves.filter(\.isExitStarted).map(\.id) == ["child", "on-chain"])
}
