import Foundation
import Testing
@testable import SparkSDK

/// What a transfer was worth to this wallet: the leaves it attributes to the wallet's own
/// participant edges, as the reference SDK computes `valueReceivedByWallet` and
/// `valueSentByWallet` (vectors from its `wallet-transfer-mapping.test.ts`). `totalValue` is the
/// whole transfer across every receiver, so a multi-receiver transfer paying this wallet 1 sat
/// and someone else 9,999 used to read "received 10,000".
@Suite("Transfer values")
struct TransferValueTests {
    private static func key(_ byte: UInt8) -> Data {
        Data([0x02] + Array(repeating: byte, count: 32))
    }
    private let alice = key(0xAA)
    private let bob = key(0xBB)
    private let ssp = key(0xCC)
    private let stranger = key(0xEE)

    private struct Leaf {
        let value: UInt64
        var sender = ""
        var receiver = ""
    }

    private func transfer(
        senders: [(id: String, key: Data)] = [],
        receivers: [(id: String, key: Data)] = [],
        leaves: [Leaf],
        totalValue: UInt64 = 0
    ) -> Spark_Transfer {
        var transfer = Spark_Transfer()
        transfer.id = "transfer"
        transfer.totalValue = totalValue
        transfer.senders = senders.map { edge in Spark_TransferSender.with { $0.id = edge.id; $0.identityPublicKey = edge.key } }
        transfer.receivers = receivers.map { edge in Spark_TransferReceiver.with { $0.id = edge.id; $0.identityPublicKey = edge.key } }
        transfer.leaves = leaves.enumerated().map { index, leaf in
            Spark_TransferLeaf.with {
                $0.leaf.id = "leaf-\(index)"
                $0.leaf.value = leaf.value
                $0.transferSenderID = leaf.sender
                $0.transferReceiverID = leaf.receiver
            }
        }
        return transfer
    }

    /// Alice sends 1,000 to the SSP, which pays Bob 500 and returns 400 to Alice as change.
    private func roundTrip() -> Spark_Transfer {
        transfer(
            senders: [("sid-alice", alice), ("sid-ssp", ssp)],
            receivers: [("rid-ssp", ssp), ("rid-bob", bob), ("rid-alice", alice)],
            leaves: [
                Leaf(value: 1_000, sender: "sid-alice", receiver: "rid-ssp"),
                Leaf(value: 500, sender: "sid-ssp", receiver: "rid-bob"),
                Leaf(value: 400, sender: "sid-ssp", receiver: "rid-alice"),
            ],
            totalValue: 1_000
        )
    }

    private func values(_ transfer: Spark_Transfer, for wallet: Data) -> [Int64] {
        let mapped = SparkTransfer(transfer, wallet: wallet)
        return [mapped.valueReceivedSats, mapped.valueSentSats]
    }

    @Test("Each participant sees what it received and sent, never the whole transfer")
    func participants() {
        #expect(values(roundTrip(), for: alice) == [400, 1_000])
        #expect(values(roundTrip(), for: bob) == [500, 0])
        #expect(values(roundTrip(), for: ssp) == [1_000, 900])
        #expect(values(roundTrip(), for: stranger) == [0, 0])
        #expect(SparkTransfer(roundTrip(), wallet: alice).wholeTransferSats == 1_000)
    }

    @Test("An ordinary one-to-one send and a self-send")
    func oneToOne() {
        let send = transfer(senders: [("sid-alice", alice)], receivers: [("rid-bob", bob)],
                            leaves: [Leaf(value: 1_000, sender: "sid-alice", receiver: "rid-bob")])
        #expect(values(send, for: alice) == [0, 1_000])
        #expect(values(send, for: bob) == [1_000, 0])
        let selfSend = transfer(senders: [("sid-alice", alice)], receivers: [("rid-alice", alice)],
                                leaves: [Leaf(value: 500, sender: "sid-alice", receiver: "rid-alice")])
        #expect(values(selfSend, for: alice) == [500, 500])
    }

    @Test("Only leaves naming one of the wallet's edges count; every such edge does")
    func attribution() {
        // A single receiver is partitioned by its edge id rather than summing every leaf.
        let mixed = transfer(receivers: [("rid-bob", bob)],
                             leaves: [Leaf(value: 100, receiver: "rid-bob"), Leaf(value: 800, receiver: "rid-other")])
        #expect(values(mixed, for: bob) == [100, 0])
        // An unattributed leaf next to a foreign-attributed one is not the wallet's.
        let partial = transfer(receivers: [("rid-alice", alice)],
                               leaves: [Leaf(value: 100, receiver: "rid-alice"), Leaf(value: 50),
                                        Leaf(value: 900, receiver: "rid-other")])
        #expect(values(partial, for: alice) == [100, 0])
        // A wallet holding two edges on one side gets both.
        let twoEdges = transfer(receivers: [("rid-a", alice), ("rid-b", alice)],
                                leaves: [Leaf(value: 100, receiver: "rid-a"), Leaf(value: 200, receiver: "rid-b")])
        #expect(values(twoEdges, for: alice) == [300, 0])
    }

    @Test("A transfer that attributes nothing to the wallet reports nothing")
    func unattributed() {
        // No participant edges at all.
        #expect(values(transfer(leaves: [Leaf(value: 700), Leaf(value: 300)], totalValue: 1_000), for: alice) == [0, 0])
        // Edges, but leaves without attribution.
        let bare = transfer(senders: [("sid-alice", alice)], receivers: [("rid-bob", bob)], leaves: [Leaf(value: 1_000)])
        #expect(values(bare, for: alice) == [0, 0])
        #expect(values(bare, for: bob) == [0, 0])
        // An edge without an id would otherwise match every leaf whose edge id is unset.
        let emptyEdgeId = transfer(receivers: [("", bob), ("rid-ssp", ssp)], leaves: [Leaf(value: 900)])
        #expect(values(emptyEdgeId, for: bob) == [0, 0])
        // A receiver the transfer assigns no leaves to.
        let nothingForBob = transfer(senders: [("sid-alice", alice)], receivers: [("rid-ssp", ssp), ("rid-bob", bob)],
                                     leaves: [Leaf(value: 1_000, sender: "sid-alice", receiver: "rid-ssp")])
        #expect(values(nothingForBob, for: bob) == [0, 0])
    }

    @Test("The transfer's network is reported, and nil for one the SDK does not support")
    func network() {
        var transfer = roundTrip()
        transfer.network = .mainnet
        #expect(SparkTransfer(transfer, wallet: alice).network == .mainnet)
        transfer.network = .regtest
        #expect(SparkTransfer(transfer, wallet: alice).network == .regtest)
        transfer.network = .signet
        #expect(SparkTransfer(transfer, wallet: alice).network == nil)
        transfer.network = .unspecified
        #expect(SparkTransfer(transfer, wallet: alice).network == nil)
    }

    @Test("A pending transfer on another network is refused, never claimed", .timeLimit(.minutes(1)))
    func pendingOnAnotherNetwork() async throws {
        let state = FakeOperatorState { _ in false }
        let claim = try await withFakeOperator(state) { wallet in
            var pending = transfer(senders: [("sid", bob)], receivers: [("rid", wallet.signer.identityPublicKey)],
                                   leaves: [Leaf(value: 1_000, sender: "sid", receiver: "rid")])
            pending.id = "0199a8f0-0000-7000-8000-0000000000aa"
            pending.status = .senderKeyTweaked
            pending.network = .mainnet
            pending.senderIdentityPublicKey = bob
            pending.receiverIdentityPublicKey = wallet.signer.identityPublicKey
            await state.setPendingTransfers([pending])
            return try await wallet.claimPendingTransfers()
        }
        #expect(claim.claimedTransferIds.isEmpty)
        let failure = try #require(claim.failures.first)
        #expect(failure.transferId == "0199a8f0-0000-7000-8000-0000000000aa")
        guard case SparkError.untrustedResponse(let message) = failure.error else {
            Issue.record("expected untrustedResponse, got \(failure.error)")
            return
        }
        #expect(message.contains("network"))
        // Refused before any claim RPC.
        #expect(await state.methods == ["query_pending_transfers"])
    }
}
