import Foundation
import SparkFrostBindings
import Testing
@testable import SparkSDK

/// The fee of the direct ("watchtower") transaction chain, pinned to the reference SDK's vectors
/// (`transaction-fee.test.ts`, and the "createRefundTxsForLightning fee cap" cases of
/// `htlc-transactions.test.ts`). The fee is the flat 955 sats, nothing when the amount cannot
/// cover it, and 694 for exactly 1024 sats. The flat fee would leave that one amount a 69-sat
/// direct output, which no node relays; the capped fee puts it on the 330-sat dust limit.
@Suite("Direct-chain fee")
struct DirectFeeTests {
    private let config = SparkConfig(network: .mainnet)
    private let receiver: Data
    private let sender: Data
    private let verifyingKey: Data

    init() throws {
        let signer = try SparkSigner(
            mnemonic: "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about", account: 0
        )
        receiver = signer.identityPublicKey
        sender = try signer.deriveLeafSigningKeyPair("sender").publicKey
        verifyingKey = try signer.deriveLeafSigningKeyPair("leaf").publicKey
    }

    /// What the direct chain pays out of a parent output, written out with literals rather than
    /// derived from `directFee`, as in the reference SDK's test.
    private static func expectedPayout(_ amount: UInt64) -> UInt64 {
        if amount == 1024 { return 330 }
        return amount > 955 ? amount - 955 : amount
    }

    private func p2tr(_ key: Data) throws -> Data {
        Data([0x51, 0x20]) + (try getTaprootPubkey(verifyingPubkey: key)).dropFirst()
    }

    private func tx(timelock: UInt32, values: [UInt64], tag: UInt8 = 0x11) throws -> Data {
        RawTransaction(
            version: 3,
            inputs: [RawTransaction.Input(previousTxid: Data(repeating: tag, count: 32), previousIndex: 0, sequence: (1 << 30) | timelock)],
            outputs: try values.map { RawTransaction.Output(value: $0, scriptPubKey: try p2tr(verifyingKey)) },
            locktime: 0, hasWitnessSerialization: false
        ).serialized(includeWitness: true)
    }

    private func payout(_ rawTx: Data) throws -> UInt64 {
        try RawTransaction.parse(rawTx).outputs[0].value
    }

    /// A leaf's node outputs and the payouts expected of its three refunds.
    private struct RefundCase {
        let value: UInt64
        let directValue: UInt64
        let cpfpRefund: UInt64
        let directFromCpfpRefund: UInt64
        let directRefund: UInt64
    }

    /// A leaf whose CPFP node transaction holds `value` and whose direct node transaction holds
    /// `directValue`, with a refund at timelock 2000.
    private func leaf(value: UInt64, directValue: UInt64) throws -> Spark_TreeNode {
        var node = Spark_TreeNode()
        node.id = "leaf"
        node.verifyingPublicKey = verifyingKey
        node.nodeTx = try tx(timelock: 1000, values: [value])
        node.directTx = try tx(timelock: 1050, values: [directValue], tag: 0x33)
        node.refundTx = try tx(timelock: 2000, values: [value], tag: 0x22)
        return node
    }

    @Test("The fee is the flat 955 sats, nothing below it, and 694 for exactly 1024 sats")
    func feeForAmount() {
        #expect(SparkWallet.directFee(forAmount: 1024) == 694)
        #expect(1024 - SparkWallet.directFee(forAmount: 1024) == sparkDustLimitSats)
        let payouts: [(UInt64, UInt64)] = [
            (1024, 330), (1023, 68), (1025, 70), (955, 955), (956, 1), (330, 330), (0, 0), (2048, 1093), (100_000, 99_045),
        ]
        for (amount, expected) in payouts {
            #expect(amount - SparkWallet.directFee(forAmount: amount) == expected, "amount \(amount)")
        }
        for amount in UInt64(0)...4096 {
            #expect(amount - SparkWallet.directFee(forAmount: amount) == Self.expectedPayout(amount), "amount \(amount)")
        }
    }

    @Test("A node pair's direct transaction pays the parent output less its fee; the CPFP one pays it whole")
    func nodePair() throws {
        let address = try SparkWallet.leafNodeAddress(verifyingKey: verifyingKey, network: .mainnet)
        for amount: UInt64 in [900, 955, 956, 1023, 1024, 1025, 1979, 100_000] {
            // Our output sits at vout 1, behind a sibling, as after a split.
            let parent = try tx(timelock: 0, values: [3_000, amount])
            let pair = try SparkWallet.nodeTxPair(parentTx: parent, vout: 1, address: address, sequence: 1900, directSequence: 1950)
            #expect(try payout(pair.cpfp.tx) == amount, "amount \(amount)")
            #expect(try payout(pair.direct.tx) == Self.expectedPayout(amount), "amount \(amount)")
        }
    }

    @Test("Each direct refund is charged the fee for the output it spends")
    func refundTrio() throws {
        let cases = [
            RefundCase(value: 1024, directValue: 330, cpfpRefund: 1024, directFromCpfpRefund: 330, directRefund: 330),
            // The direct node output is 1024, so the direct refund needs the capped fee while the
            // direct-from-CPFP refund pays the flat one: two different fees in one trio.
            RefundCase(value: 1979, directValue: 1024, cpfpRefund: 1979, directFromCpfpRefund: 1024, directRefund: 330),
            RefundCase(value: 100_000, directValue: 99_045, cpfpRefund: 100_000, directFromCpfpRefund: 99_045, directRefund: 98_090),
            // A leaf made before the cap keeps its 69-sat direct node output; only the
            // direct-from-CPFP refund improves.
            RefundCase(value: 1024, directValue: 69, cpfpRefund: 1024, directFromCpfpRefund: 330, directRefund: 69),
        ]
        for expected in cases {
            let node = try leaf(value: expected.value, directValue: expected.directValue)
            let (cpfp, direct) = try SparkWallet.computeNextSequences(from: Data(node.refundTx))
            let trio = try SparkWallet.leafRefundTrio(
                node: node, receivingPubkey: receiver, network: "mainnet", sequence: cpfp, directSequence: direct
            )
            let label = Comment(rawValue: "leaf \(expected.value), direct node \(expected.directValue)")
            #expect(try payout(trio.cpfpRefund.tx) == expected.cpfpRefund, label)
            #expect(try payout(trio.directFromCpfpRefund.tx) == expected.directFromCpfpRefund, label)
            let directTx = try #require(trio.directRefund, label)
            #expect(try payout(directTx.tx) == expected.directRefund, label)
            // The second binding call must not change the other refunds' sequences.
            #expect(try RawTransaction.parse(directTx.tx).inputs[0].sequence == direct)
            #expect(try RawTransaction.parse(directTx.tx).inputs[0].previousTxid == (try RawTransaction.parse(node.directTx).txid))
        }
    }

    @Test("A renewed 1024-sat leaf keeps its direct transactions on the dust limit")
    func renewal() throws {
        var parent = Spark_TreeNode()
        parent.id = "parent"
        parent.nodeTx = try tx(timelock: 0, values: [3_000, 1024])
        var node = try leaf(value: 1024, directValue: 69)
        node.parentNodeID = parent.id
        node.vout = 1
        node.nodeTx = try tx(timelock: 150, values: [1024])
        let signingPublicKey = sender

        let renewed = try SparkWallet.nodeRenewalTransactions(
            node: node, parent: parent, signingPublicKey: signingPublicKey, config: config
        )
        let split = try #require(renewed.split)
        #expect(try payout(split.cpfp.tx) == 1024)
        #expect(try payout(split.direct.tx) == 330)
        #expect(try payout(renewed.node.cpfp.tx) == 1024)
        #expect(try payout(renewed.node.direct.tx) == 330)
        #expect(try payout(renewed.refunds.cpfpRefund.tx) == 1024)
        #expect(try payout(renewed.refunds.directFromCpfpRefund.tx) == 330)
        #expect(try payout(try #require(renewed.refunds.directRefund).tx) == 330)

        let refundRenewed = try SparkWallet.refundRenewalTransactions(
            node: node, parent: parent, signingPublicKey: signingPublicKey, config: config
        )
        #expect(try payout(refundRenewed.node.direct.tx) == 330)
        #expect(try payout(refundRenewed.refunds.directFromCpfpRefund.tx) == 330)
    }

    @Test("A Lightning send's HTLC refunds keep a 1024-sat leaf on the dust limit")
    func lightningHtlcRefunds() throws {
        // The reference SDK's two cases.
        let cases = [
            RefundCase(value: 1024, directValue: 330, cpfpRefund: 1024, directFromCpfpRefund: 330, directRefund: 330),
            RefundCase(value: 100_000, directValue: 99_045, cpfpRefund: 100_000, directFromCpfpRefund: 99_045, directRefund: 98_090),
        ]
        for expected in cases {
            let refunds = try SparkWallet.lightningHtlcRefunds(
                node: try leaf(value: expected.value, directValue: expected.directValue),
                paymentHash: Data(repeating: 0x5A, count: 32),
                receiverPubKey: receiver, senderIdentityPubKey: sender,
                network: "mainnet"
            )
            let label = Comment(rawValue: "leaf \(expected.value)")
            #expect(try payout(refunds.cpfpRefund.tx) == expected.cpfpRefund, label)
            #expect(try payout(refunds.directFromCpfpRefund.tx) == expected.directFromCpfpRefund, label)
            #expect(try payout(try #require(refunds.directRefund).tx) == expected.directRefund, label)
        }
    }
}
