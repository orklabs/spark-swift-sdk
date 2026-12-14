import Foundation
import Synchronization
import Testing
@testable import SparkSDK

/// The reference SDK's resolve-recoverable-output.test.ts fixtures: two keys, and nodes and
/// transactions built the way its tests build them.
struct RecoveryFixtures {
    static let hopSequence: UInt32 = 850

    let leafKey: Data
    let otherKey: Data
    /// What every transaction of the leaf's chain pays.
    let leafScript: Data
    let otherScript: Data

    init() throws {
        leafKey = try #require(Data(hexString: "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"))
        otherKey = try #require(Data(hexString: "02c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5"))
        leafScript = try WatchtowerRecovery.leafScript(verifyingKey: leafKey)
        otherScript = try WatchtowerRecovery.leafScript(verifyingKey: otherKey)
    }

    /// A transaction spending `previous:index`, a display-order txid, and paying `outputs`.
    static func transaction(
        spending previous: String,
        index: UInt32 = 0,
        sequence: UInt32 = 0xFFFF_FFFF,
        version: UInt32 = 2,
        paying outputs: [(script: Data, sats: UInt64)]
    ) throws -> RawTransaction {
        RawTransaction(
            version: version,
            inputs: [RawTransaction.Input(
                previousTxid: try SparkWallet.txidBytes(fromDisplayHex: previous), previousIndex: index, sequence: sequence
            )],
            outputs: outputs.map { RawTransaction.Output(value: $0.sats, scriptPubKey: $0.script) },
            locktime: 0,
            hasWitnessSerialization: false
        )
    }

    /// A node transaction paying `script`. `salt` only varies the input, so each fixture gets its
    /// own txid, as a renewal chain's near-identical transactions do.
    func directTx(paying script: Data, _ sats: UInt64, salt: UInt8, leadingOutputs: Int = 0) throws -> RawTransaction {
        let leading = Array(repeating: (script: otherScript, sats: UInt64(1000)), count: leadingOutputs)
        return try Self.transaction(
            spending: String(repeating: "ab", count: 31) + String(format: "%02x", salt),
            paying: leading + [(script, sats)]
        )
    }

    /// A transaction of the node hop spending `parent:0`: the direct transaction, the node
    /// transaction or a fee-ladder rung, told apart by sequence and amount.
    func hopTx(spending parent: String, _ sats: UInt64, sequence: UInt32 = Self.hopSequence) throws -> RawTransaction {
        try Self.transaction(spending: parent, sequence: sequence, version: 3, paying: [(leafScript, sats)])
    }

    /// A node as the operators return one: 1000 sats under the leaf key, owned by `otherKey`
    /// unless `owner` says otherwise.
    func node(
        _ id: String,
        status: Spark_TreeNodeStatus = .onChain,
        directTx: RawTransaction? = nil,
        nodeTx: RawTransaction? = nil,
        refundTx: Data = Data(),
        owner: Data? = nil
    ) -> Spark_TreeNode {
        var node = Spark_TreeNode()
        node.id = id
        node.treeID = "tree"
        node.value = 1000
        node.verifyingPublicKey = leafKey
        node.ownerIdentityPublicKey = owner ?? otherKey
        node.ownerSigningPublicKey = otherKey
        node.treenodeStatus = status
        node.status = Self.statusNames[status] ?? ""
        node.network = .regtest
        node.directTx = directTx?.serialized(includeWitness: false) ?? Data()
        node.nodeTx = nodeTx?.serialized(includeWitness: false) ?? Data()
        node.refundTx = refundTx
        return node
    }

    private static let statusNames: [Spark_TreeNodeStatus: String] = [
        .available: "AVAILABLE", .splitted: "SPLITTED", .onChain: "ON_CHAIN",
        .watchtowerExited: "WATCHTOWER_EXITED", .watchtowerExitRecovered: "WATCHTOWER_EXIT_RECOVERED",
    ]

    /// `generations`, nearest first, each the child of the one after it.
    static func chain(_ generations: Spark_TreeNode...) -> [Spark_TreeNode] {
        generations.indices.map { index in
            var node = generations[index]
            if index + 1 < generations.count {
                node.parentNodeID = generations[index + 1].id
            }
            return node
        }
    }

    /// The display-order txid `tx`'s first input spends.
    static func spentTxid(_ tx: RawTransaction) -> String {
        Data((tx.inputs.first?.previousTxid ?? Data()).reversed()).hexString
    }
}

/// A chain answering from fixed tables and recording each lookup. A txid in `failFor` fails like
/// an explorer that is down.
actor FakeChain: RecoveryChainSource {
    private let spenders: [String: String]
    private var hexes: [String: String]
    private let failFor: Set<String>
    private(set) var asked: [String] = []

    init(spenders: [String: String] = [:], transactions: [RawTransaction] = [], failFor: Set<String> = []) {
        self.spenders = spenders
        self.hexes = Dictionary(
            transactions.map { ($0.txidHex, $0.serialized(includeWitness: false).hexString) },
            uniquingKeysWith: { first, _ in first }
        )
        self.failFor = failFor
    }

    /// Answers `txid` with `tx`, whatever `tx` hashes to.
    func serve(_ tx: RawTransaction, as txid: String) {
        hexes[txid] = tx.serialized(includeWitness: false).hexString
    }

    func confirmedSpender(txid: String, vout: UInt32) async throws -> String? {
        asked.append("spender \(txid):\(vout)")
        if failFor.contains(txid) {
            throw ExplorerError("explorer down")
        }
        return spenders["\(txid):\(vout)"]
    }

    func transactionHex(txid: String) async throws -> String {
        asked.append("hex \(txid)")
        guard let hex = hexes[txid] else {
            throw ExplorerError("no transaction \(txid)")
        }
        return hex
    }
}

/// A chain whose every lookup fails with a bug rather than an explorer error.
struct BrokenChain: RecoveryChainSource {
    struct Bug: Swift.Error {}

    func confirmedSpender(txid: String, vout: UInt32) async throws -> String? {
        throw Bug()
    }

    func transactionHex(txid: String) async throws -> String {
        throw Bug()
    }
}

/// An explorer served in-process: each test registers its replies under a host of its own, so
/// tests running in parallel never see each other's.
final class StubExplorer: URLProtocol, @unchecked Sendable {
    typealias Reply = @Sendable (URL) -> Result<(status: Int, body: String), any Swift.Error>

    private static let replies = Mutex<[String: Reply]>([:])
    private static let requested = Mutex<[String: [String]]>([:])

    /// A session whose requests to `https://<host>` get `reply`'s answers.
    static func session(host: String, reply: @escaping Reply) -> URLSession {
        replies.withLock { $0[host] = reply }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubExplorer.self]
        return URLSession(configuration: configuration)
    }

    /// The URLs requested from `host`, in order.
    static func requests(to host: String) -> [String] {
        requested.withLock { $0[host] ?? [] }
    }

    override static func canInit(with request: URLRequest) -> Bool {
        true
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url, let host = url.host(),
              let reply = Self.replies.withLock({ $0[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        Self.requested.withLock { $0[host, default: []].append(url.absoluteString) }
        switch reply(url) {
        case let .success(answer):
            guard let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: nil) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(answer.body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        case let .failure(error):
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
