import Foundation
import Testing
@testable import SparkSDK

/// The reference SDK's resolveRecoverableOutput tests (resolve-recoverable-output.test.ts). Its
/// malformed-index cases (-1, 1.5, NaN) have no Swift counterpart: the index is a UInt32.
@Suite("Recoverable output from the operators' record")
struct RecoverableOutputRecordTests {
    let fixtures: RecoveryFixtures
    let staleTx: RawTransaction
    let confirmedTx: RawTransaction
    let leaf: Spark_TreeNode
    let confirmed: Spark_TreeNode
    /// The leaf and its renewal chain: every generation pays the same key, so status is the only
    /// thing telling the one real output from the rest.
    let chain: [Spark_TreeNode]
    /// Two outputs under the leaf's key, so an override can name the one the search would not pick.
    let twoPayouts: Spark_TreeNode

    init() throws {
        let fixtures = try RecoveryFixtures()
        self.fixtures = fixtures
        staleTx = try fixtures.directTx(paying: fixtures.leafScript, 900, salt: 1)
        confirmedTx = try fixtures.directTx(paying: fixtures.leafScript, 800, salt: 2, leadingOutputs: 1)
        leaf = fixtures.node(
            "leaf", status: .watchtowerExited, directTx: try fixtures.directTx(paying: fixtures.leafScript, 700, salt: 3)
        )
        confirmed = fixtures.node("confirmed", directTx: confirmedTx)
        chain = RecoveryFixtures.chain(leaf, fixtures.node("stale", status: .splitted, directTx: staleTx), confirmed)
        twoPayouts = fixtures.node("twoPayouts", directTx: try RecoveryFixtures.transaction(
            spending: String(repeating: "ab", count: 31) + "05",
            paying: [(fixtures.leafScript, 600), (fixtures.leafScript, 500)]
        ))
    }

    @Test("picks the ON_CHAIN ancestor out of a renewal chain")
    func picksTheOnChainAncestor() throws {
        let result = try WatchtowerRecovery.resolveFromRecord(chain[0], nodes: chain)

        #expect(result == RecoverableOutput(txid: confirmedTx.txidHex, outputIndex: 1, output: confirmedTx.outputs[1]))
        #expect(result?.valueSats == 800)
    }

    @Test("does not pick the leaf's own transaction")
    func skipsTheLeafsOwnTransaction() throws {
        // The leaf's direct tx conflict-spends the very output being recovered.
        #expect(try WatchtowerRecovery.resolveFromRecord(leaf, nodes: [leaf]) == nil)
    }

    @Test("picks the nearest ON_CHAIN generation when several are confirmed")
    func picksTheNearestGeneration() throws {
        // Each generation's output is spent by the one below it: only the nearest is still there.
        let nearerTx = try fixtures.directTx(paying: fixtures.leafScript, 850, salt: 6)
        let generations = RecoveryFixtures.chain(leaf, fixtures.node("nearer", directTx: nearerTx), confirmed)

        // Farthest first: the response is a map and carries no order of its own.
        let result = try WatchtowerRecovery.resolveFromRecord(
            generations[0], nodes: [generations[0], generations[2], generations[1]]
        )

        #expect(result?.txid == nearerTx.txidHex)
        #expect(result?.valueSats == 850)
    }

    @Test("honours an explicitly named transaction regardless of status")
    func honoursANamedTransaction() throws {
        let result = try WatchtowerRecovery.resolveFromRecord(chain[0], nodes: chain, recoveryTxid: staleTx.txidHex)

        #expect(result?.txid == staleTx.txidHex)
        #expect(result?.valueSats == 900)
    }

    @Test("finds nothing for a txid that is not in the chain")
    func unknownTxid() throws {
        #expect(try WatchtowerRecovery.resolveFromRecord(chain[0], nodes: chain, recoveryTxid: String(repeating: "ff", count: 32)) == nil)
    }

    @Test("skips an ancestor whose output pays a different key")
    func skipsAnotherKeysOutput() throws {
        let sibling = fixtures.node("sibling", directTx: try fixtures.directTx(paying: fixtures.otherScript, 5000, salt: 4))
        let generations = RecoveryFixtures.chain(leaf, sibling)

        #expect(try WatchtowerRecovery.resolveFromRecord(generations[0], nodes: generations) == nil)
    }

    @Test("honours an output index override")
    func honoursAnOutputIndex() throws {
        let generations = RecoveryFixtures.chain(leaf, twoPayouts)

        // Index 0 is what the unaided search returns.
        let result = try WatchtowerRecovery.resolveFromRecord(generations[0], nodes: generations, outputIndex: 1)

        #expect(result?.outputIndex == 1)
        #expect(result?.valueSats == 500)
    }

    @Test("ignores an output index naming another key's output, or out of range")
    func ignoresAWrongOutputIndex() throws {
        // The operators make the same comparison, so honouring it would only buy a refusal.
        let generations = RecoveryFixtures.chain(leaf, confirmed)

        #expect(try WatchtowerRecovery.resolveFromRecord(generations[0], nodes: generations, outputIndex: 0) == nil)
        #expect(try WatchtowerRecovery.resolveFromRecord(generations[0], nodes: generations, outputIndex: 9) == nil)
    }
}

/// The reference SDK's resolveRecoverableOutputFromChain tests.
@Suite("Recoverable output from the chain")
struct RecoverableOutputChainTests {
    let fixtures: RecoveryFixtures
    /// The outpoint every node-hop transaction of the leaf's generation spends.
    let hop: String
    let leafDirectTx: RawTransaction
    let leafNodeTx: RawTransaction
    let rung: RawTransaction
    let ownLeaf: Spark_TreeNode

    init() throws {
        let fixtures = try RecoveryFixtures()
        self.fixtures = fixtures
        let parent = try RecoveryFixtures.transaction(
            spending: String(repeating: "cd", count: 32), paying: [(fixtures.leafScript, 1000)]
        )
        hop = "\(parent.txidHex):0"
        leafDirectTx = try fixtures.hopTx(spending: parent.txidHex, 955)
        leafNodeTx = try fixtures.hopTx(spending: parent.txidHex, 1000, sequence: 2000)
        rung = try fixtures.hopTx(spending: parent.txidHex, 889)
        ownLeaf = fixtures.node("leaf", directTx: leafDirectTx, nodeTx: leafNodeTx)
    }

    @Test("resolves the leaf's own confirmed rung from the chain")
    func resolvesTheOwnRung() async throws {
        let chain = FakeChain(spenders: [hop: rung.txidHex], transactions: [rung])

        let result = try await WatchtowerRecovery.resolveFromChain(ownLeaf, nodes: [ownLeaf], chain: chain)

        #expect(result == RecoverableOutput(txid: rung.txidHex, outputIndex: 0, output: rung.outputs[0]))
        #expect(await chain.asked == ["spender \(hop)", "hex \(rung.txidHex)"])
    }

    @Test("refuses the leaf's own exit through its direct or node transaction")
    func refusesTheOwnExit() async throws {
        // Either confirming leaves the leaf's refunds spendable, and the operators refuse both.
        for spender in [leafDirectTx, leafNodeTx] {
            let chain = FakeChain(spenders: [hop: spender.txidHex], transactions: [leafDirectTx, leafNodeTx])

            #expect(try await WatchtowerRecovery.resolveFromChain(ownLeaf, nodes: [ownLeaf], chain: chain) == nil)
        }
    }

    @Test("finds nothing while no spend of the outpoint has confirmed")
    func nothingConfirmed() async throws {
        #expect(try await WatchtowerRecovery.resolveFromChain(ownLeaf, nodes: [ownLeaf], chain: FakeChain()) == nil)
    }

    @Test("rejects a spender that is not a rung of the hop")
    func rejectsANonRung() async throws {
        let otherSequence = try fixtures.hopTx(
            spending: RecoveryFixtures.spentTxid(rung), 700, sequence: RecoveryFixtures.hopSequence + 1
        )
        let chain = FakeChain(spenders: [hop: otherSequence.txidHex], transactions: [otherSequence])

        #expect(try await WatchtowerRecovery.resolveFromChain(ownLeaf, nodes: [ownLeaf], chain: chain) == nil)
    }

    @Test("resolves the rung of an ancestor's exit instead of its direct transaction")
    func resolvesAnAncestorsRung() async throws {
        let nodes = try ancestorExit()
        let chain = FakeChain(spenders: [hop: rung.txidHex], transactions: [rung])

        let result = try await WatchtowerRecovery.resolveFromChain(nodes[0], nodes: nodes, chain: chain)

        #expect(result?.txid == rung.txidHex)
        #expect(result?.valueSats == 889)
    }

    @Test("still resolves an ancestor's confirmed direct transaction")
    func resolvesAnAncestorsDirectTransaction() async throws {
        let nodes = try ancestorExit()

        let result = try await WatchtowerRecovery.resolveFromChain(
            nodes[0], nodes: nodes, chain: FakeChain(spenders: [hop: leafDirectTx.txidHex])
        )

        #expect(result?.txid == leafDirectTx.txidHex)
        #expect(result?.valueSats == 955)
    }

    @Test("re-resolves a recovered leaf's own rung for a fee bump")
    func reResolvesARecoveredLeaf() async throws {
        var recovered = ownLeaf
        recovered.treenodeStatus = .watchtowerExitRecovered
        recovered.status = "WATCHTOWER_EXIT_RECOVERED"
        let chain = FakeChain(spenders: [hop: rung.txidHex], transactions: [rung])

        #expect(try await WatchtowerRecovery.resolveFromChain(recovered, nodes: [recovered], chain: chain)?.txid == rung.txidHex)
    }

    @Test("never resolves an ON_CHAIN leaf to an ancestor's output")
    func onChainLeafStaysWithItsOwnRung() async throws {
        // The operators accept an ON_CHAIN leaf's recovery only from its own rung.
        let ancestorTx = try fixtures.directTx(paying: fixtures.leafScript, 5000, salt: 7)
        let nodes = RecoveryFixtures.chain(ownLeaf, fixtures.node("ancestor", directTx: ancestorTx))
        let chain = FakeChain(spenders: ["\(RecoveryFixtures.spentTxid(ancestorTx)):0": ancestorTx.txidHex])

        #expect(try await WatchtowerRecovery.resolveFromChain(nodes[0], nodes: nodes, chain: chain) == nil)
        #expect(await chain.asked == ["spender \(hop)"])
    }

    @Test("honours an explicit recoveryTxid only when it is the confirmed rung")
    func namedTxidMustBeTheRung() async throws {
        let chain = FakeChain(spenders: [hop: rung.txidHex], transactions: [rung])

        let named = try await WatchtowerRecovery.resolveFromChain(
            ownLeaf, nodes: [ownLeaf], chain: chain, recoveryTxid: rung.txidHex
        )
        let other = try await WatchtowerRecovery.resolveFromChain(
            ownLeaf, nodes: [ownLeaf], chain: chain, recoveryTxid: leafDirectTx.txidHex
        )

        #expect(named?.txid == rung.txidHex)
        #expect(other == nil)
    }

    /// A watchtower-exited leaf under an ancestor whose node hop is the one `hop` names.
    private func ancestorExit() throws -> [Spark_TreeNode] {
        RecoveryFixtures.chain(
            fixtures.node("leaf", status: .watchtowerExited, directTx: try fixtures.directTx(paying: fixtures.leafScript, 700, salt: 9)),
            fixtures.node("ancestor", directTx: leafDirectTx, nodeTx: leafNodeTx)
        )
    }
}

/// The reference SDK's "wallet recovery over an explorer" fixtures.
struct ExplorerRecoveryFixtures {
    let fixtures: RecoveryFixtures
    let parentTxid: String
    let ownRung: RawTransaction
    let refund: Data
    /// An ON_CHAIN leaf that went on chain through its own rung.
    let rungLeaf: Spark_TreeNode
    let exitedTx: RawTransaction
    /// A watchtower-exited leaf and the ancestor whose exit stranded it.
    let exitedChain: [Spark_TreeNode]

    init() throws {
        let fixtures = try RecoveryFixtures()
        self.fixtures = fixtures
        parentTxid = try RecoveryFixtures.transaction(
            spending: String(repeating: "ef", count: 32), paying: [(fixtures.leafScript, 2000)]
        ).txidHex
        ownRung = try fixtures.hopTx(spending: parentTxid, 1800)
        refund = try fixtures.directTx(paying: fixtures.otherScript, 1, salt: 42).serialized(includeWitness: false)
        rungLeaf = fixtures.node(
            "rung-leaf",
            directTx: try fixtures.hopTx(spending: parentTxid, 1955),
            nodeTx: try fixtures.hopTx(spending: parentTxid, 2000, sequence: 2000),
            refundTx: refund
        )
        exitedTx = try fixtures.directTx(paying: fixtures.leafScript, 3000, salt: 43)
        exitedChain = RecoveryFixtures.chain(
            fixtures.node(
                "exited-leaf", status: .watchtowerExited,
                directTx: try fixtures.directTx(paying: fixtures.leafScript, 900, salt: 44), refundTx: refund
            ),
            fixtures.node("exited-ancestor", directTx: exitedTx)
        )
    }

    /// The display-order txid of the outpoint the exited ancestor's transaction spends.
    var exitedHop: String {
        RecoveryFixtures.spentTxid(exitedTx)
    }
}

@Suite("Recoverable output with fallback to the operators' record")
struct RecoverableOutputFallbackTests {
    let given: ExplorerRecoveryFixtures

    init() throws {
        given = try ExplorerRecoveryFixtures()
    }

    @Test("falls back to the operators' record when the explorer is down")
    func explorerDown() async throws {
        let result = try await WatchtowerRecovery.resolve(
            given.exitedChain[0], nodes: given.exitedChain, chain: FakeChain(failFor: [given.exitedHop])
        )

        #expect(result?.txid == given.exitedTx.txidHex)
        #expect(result?.valueSats == 3000)
    }

    @Test("falls back when the explorer has not seen the spend")
    func explorerUnaware() async throws {
        let result = try await WatchtowerRecovery.resolve(given.exitedChain[0], nodes: given.exitedChain, chain: FakeChain())

        #expect(result?.txid == given.exitedTx.txidHex)
    }

    @Test("does not mask an error that is not the explorer's")
    func keepsOtherErrors() async throws {
        await #expect(throws: BrokenChain.Bug.self) {
            _ = try await WatchtowerRecovery.resolve(given.exitedChain[0], nodes: given.exitedChain, chain: BrokenChain())
        }
    }

    @Test("never falls back for an ON_CHAIN leaf")
    func onChainLeafNeedsTheChain() async throws {
        await #expect(throws: ExplorerError.self) {
            _ = try await WatchtowerRecovery.resolve(
                given.rungLeaf, nodes: [given.rungLeaf], chain: FakeChain(failFor: [given.parentTxid])
            )
        }
    }

    @Test("re-signs a recovered leaf from the operators' record when the explorer is down")
    func recoveredLeafFallsBack() async throws {
        var recovered = given.exitedChain[0]
        recovered.treenodeStatus = .watchtowerExitRecovered
        recovered.status = "WATCHTOWER_EXIT_RECOVERED"

        let result = try await WatchtowerRecovery.resolve(
            recovered, nodes: [recovered, given.exitedChain[1]],
            chain: FakeChain(failFor: [given.exitedHop, given.parentTxid])
        )

        #expect(result?.txid == given.exitedTx.txidHex)
        #expect(result?.valueSats == 3000)
    }

    @Test("refuses a transaction that is not the one the explorer said spent")
    func refusesAnotherTransaction() async throws {
        let chain = FakeChain(spenders: ["\(given.parentTxid):0": given.ownRung.txidHex])
        await chain.serve(try given.fixtures.hopTx(spending: given.parentTxid, 1700), as: given.ownRung.txidHex)

        await #expect(throws: ExplorerError.self) {
            _ = try await WatchtowerRecovery.resolveFromChain(given.rungLeaf, nodes: [given.rungLeaf], chain: chain)
        }
    }
}

@Suite("Watchtower-exited leaf listing")
struct WatchtowerListingTests {
    let given: ExplorerRecoveryFixtures

    init() throws {
        given = try ExplorerRecoveryFixtures()
    }

    @Test("lists an own-rung exit and a watchtower exit, and skips a normal exit")
    func listsStrandedLeaves() async throws {
        let fixtures = given.fixtures
        // Its own node hop went on chain at a sequence no rung shares: its refunds finish it.
        let rawExitLeaf = fixtures.node(
            "raw-exit-leaf",
            directTx: try fixtures.hopTx(spending: given.parentTxid, 1955, sequence: 1949),
            nodeTx: try fixtures.hopTx(spending: given.parentTxid, 2000, sequence: 1999),
            refundTx: given.refund
        )
        let foreign = fixtures.node("foreign", directTx: given.exitedTx, refundTx: given.refund, owner: fixtures.leafKey)
        let nodes = [given.rungLeaf, rawExitLeaf] + given.exitedChain + [foreign]
        let chain = FakeChain(spenders: ["\(given.parentTxid):0": given.ownRung.txidHex], transactions: [given.ownRung])

        let leaves = WatchtowerRecovery.strandedLeaves(in: nodes, identity: fixtures.otherKey)
        let listed = try await WatchtowerRecovery.list(leaves: leaves, nodes: nodes, chain: chain)

        #expect(leaves.map(\.id) == ["exited-leaf", "raw-exit-leaf", "rung-leaf"])
        #expect(listed == [
            WatchtowerExitedLeaf(
                leafId: "exited-leaf", status: .watchtowerExited, valueSats: 1000,
                recovery: .init(txid: given.exitedTx.txidHex, outputIndex: 0, valueSats: 3000)
            ),
            WatchtowerExitedLeaf(
                leafId: "rung-leaf", status: .onChain, valueSats: 1000,
                recovery: .init(txid: given.ownRung.txidHex, outputIndex: 0, valueSats: 1800)
            ),
        ])
    }

    @Test("keeps only the wallet's leaves in the statuses asked for")
    func keepsOnlyStrandedStatuses() throws {
        let fixtures = given.fixtures
        let available = fixtures.node("available", status: .available, refundTx: given.refund)
        let splitParent = fixtures.node("split-parent", status: .splitted, refundTx: given.refund)
        let nodes = [available, splitParent] + given.exitedChain

        #expect(WatchtowerRecovery.strandedLeaves(in: nodes, identity: fixtures.otherKey).map(\.id) == ["exited-leaf"])
    }

    @Test("looks up an outpoint shared by several leaves only once")
    func sharesLookups() async throws {
        var sibling = given.rungLeaf
        sibling.id = "rung-sibling"
        let nodes = [given.rungLeaf, sibling]
        let chain = FakeChain(spenders: ["\(given.parentTxid):0": given.ownRung.txidHex], transactions: [given.ownRung])

        let listed = try await WatchtowerRecovery.list(
            leaves: WatchtowerRecovery.strandedLeaves(in: nodes, identity: given.fixtures.otherKey), nodes: nodes, chain: chain
        )

        #expect(listed.map(\.leafId) == ["rung-leaf", "rung-sibling"])
        #expect(await chain.asked == ["spender \(given.parentTxid):0", "hex \(given.ownRung.txidHex)"])
    }

    @Test("keeps listing when the explorer fails for one ON_CHAIN leaf")
    func survivesAnExplorerFailure() async throws {
        let nodes = [given.rungLeaf] + given.exitedChain

        let listed = try await WatchtowerRecovery.list(
            leaves: WatchtowerRecovery.strandedLeaves(in: nodes, identity: given.fixtures.otherKey),
            nodes: nodes, chain: FakeChain(failFor: [given.parentTxid])
        )

        #expect(listed.map(\.leafId) == ["exited-leaf"])
    }
}

@Suite("Watchtower recovery pieces")
struct WatchtowerRecoveryPiecesTests {
    @Test("the statement names the action, the upper-case network, the leaf and the sighash")
    func statementBytes() {
        let sighash = Data(repeating: 7, count: 32)

        let statement = WatchtowerRecovery.statement(network: "MAINNET", leafId: "leaf-1", sighash: sighash)

        #expect(statement == Data("recover_watchtower_exited_leafMAINNETleaf-1".utf8) + sighash)
    }

    @Test("a parent cycle ends the walk up the generations")
    func generationsSurviveACycle() throws {
        let fixtures = try RecoveryFixtures()
        var leaf = fixtures.node("leaf")
        var parent = fixtures.node("parent")
        leaf.parentNodeID = "parent"
        parent.parentNodeID = "leaf"

        #expect(WatchtowerRecovery.generations(from: leaf, in: [leaf, parent]).map(\.id) == ["leaf", "parent"])
    }

    @Test("a node's status is read from the string field when the enum is unset")
    func statusFallsBackToTheString() throws {
        var node = try RecoveryFixtures().node("leaf")
        node.treenodeStatus = .creating
        node.status = "WATCHTOWER_EXIT_RECOVERED"

        #expect(WatchtowerRecovery.status(of: node) == .watchtowerExitRecovered)
    }
}

/// The reference SDK's esploraRecoveryChainSource tests, against an in-process explorer.
@Suite("Esplora recovery chain source")
struct EsploraRecoveryChainSourceTests {
    static let spender = String(repeating: "aa", count: 32)
    static let output = String(repeating: "bb", count: 32)

    /// A source on a host of its own, answering with `reply`.
    static func source(_ reply: @escaping StubExplorer.Reply) -> (EsploraRecoveryChainSource, host: String) {
        let host = "explorer-\(UUID().uuidString.lowercased()).test"
        return (EsploraRecoveryChainSource(baseURL: "https://\(host)/api", session: StubExplorer.session(host: host, reply: reply)), host)
    }

    @Test("returns the confirmed spender, in lower case")
    func confirmedSpender() async throws {
        let (source, host) = Self.source { _ in
            .success((200, #"{"spent":true,"txid":"\#(Self.spender.uppercased())","status":{"confirmed":true}}"#))
        }

        #expect(try await source.confirmedSpender(txid: Self.output, vout: 1) == Self.spender)
        #expect(StubExplorer.requests(to: host) == ["https://\(host)/api/tx/\(Self.output)/outspend/1"])
    }

    @Test("returns nothing for an unconfirmed spend, an unspent output or an unknown output", arguments: [
        (200, #"{"spent":true,"txid":"\#(spender)","status":{"confirmed":false}}"#),
        (200, #"{"spent":false}"#),
        (404, "{}"),
    ])
    func noSpender(status: Int, body: String) async throws {
        let (source, _) = Self.source { _ in .success((status, body)) }

        #expect(try await source.confirmedSpender(txid: Self.output, vout: 0) == nil)
    }

    @Test("reports an explorer error for a failed or unusable answer", arguments: [
        (500, ""), (200, "not json"), (200, "null"), (200, "42"),
        // A spender that is not a txid would otherwise go into the next request's path.
        (200, #"{"spent":true,"txid":"aa","status":{"confirmed":true}}"#),
        (200, #"{"spent":true,"txid":"../../\#(String(repeating: "a", count: 58))","status":{"confirmed":true}}"#),
    ])
    func explorerErrors(status: Int, body: String) async throws {
        let (source, _) = Self.source { _ in .success((status, body)) }

        await #expect(throws: ExplorerError.self) {
            _ = try await source.confirmedSpender(txid: Self.output, vout: 0)
        }
    }

    @Test("reports a network failure as an explorer error")
    func networkFailure() async throws {
        let (source, _) = Self.source { _ in .failure(URLError(.cannotConnectToHost)) }

        await #expect(throws: ExplorerError.self) {
            _ = try await source.confirmedSpender(txid: Self.output, vout: 0)
        }
    }

    @Test("fetches transaction hex, and reports a missing transaction")
    func transactionHex() async throws {
        let (source, _) = Self.source { url in
            url.path().hasSuffix("/tx/\(Self.spender)/hex") ? .success((200, "0200\n")) : .success((404, ""))
        }

        #expect(try await source.transactionHex(txid: Self.spender) == "0200")
        await #expect(throws: ExplorerError.self) {
            _ = try await source.transactionHex(txid: Self.output)
        }
    }

    @Test("gives up on an explorer that never answers within 10 s")
    func timesOut() {
        let configuration = EsploraRecoveryChainSource.defaultSession.configuration

        #expect(configuration.timeoutIntervalForRequest == 10)
        #expect(configuration.timeoutIntervalForResource == 10)
    }
}
