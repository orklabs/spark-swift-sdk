import Foundation
internal import SparkFrostBindings

/// Bitcoin Core's dust threshold for the P2TR outputs the direct transaction chain pays to:
/// 3000 sat/kvB over a 110 vB spend. `IsDust` is a strict `<`, so an output of exactly 330 relays.
let sparkDustLimitSats: UInt64 = 330

/// The one parent amount the flat fee would leave below the dust limit (1024 − 955 = 69).
private let feeCappedAmountSats: UInt64 = 1024

extension SparkWallet {
    /// The fee the direct ("watchtower") transaction chain deducts from a parent output of
    /// `amount`: the reference SDK's `feeForAmount` (TS 0.12.0), which the operators accept.
    /// It is the flat 955-sat fee, except:
    /// - nothing when the amount cannot cover it, so the output keeps the whole amount;
    /// - 694 for exactly 1024 sats, so the output lands on the 330-sat dust limit. The flat fee
    ///   would pay out 69 sats, which no node relays, and the leaf would lose its on-chain
    ///   defence against a holder of an older signed state.
    ///
    /// Consolidation splits balances into power-of-two leaves, so 1024-sat leaves are routine.
    static func directFee(forAmount amount: UInt64) -> UInt64 {
        if amount == feeCappedAmountSats {
            return feeCappedAmountSats - sparkDustLimitSats
        }
        return amount > sparkDefaultFeeSats ? sparkDefaultFeeSats : 0
    }

    /// `constructNodeTxPair`, charging the direct node transaction the fee for the parent output
    /// it spends.
    static func nodeTxPair(
        parentTx: Data,
        vout: UInt32,
        address: String,
        sequence: UInt32,
        directSequence: UInt32
    ) throws -> NodeTxPairResult {
        let amount = try RawTransaction.parse(parentTx, context: "parent tx").output(at: vout).value
        return try constructNodeTxPair(
            parentTx: parentTx, vout: vout, address: address,
            sequence: sequence, directSequence: directSequence,
            feeSats: directFee(forAmount: amount)
        )
    }

    /// `constructRefundTxTrio` spending output 0 of the node transactions at the given refund
    /// sequences, with each direct refund charged the fee for the output it spends. The binding applies one fee to the whole
    /// trio, and the direct node transaction's output already had a fee deducted, so it can owe
    /// a different one: a 1979-sat leaf's direct refund spends 1024 sats. That refund then comes
    /// from a second call, as in the reference SDK's `createRefundTxs`.
    static func refundTxTrio(
        cpfpNodeTx: Data,
        directNodeTx: Data?,
        receivingPubkey: Data,
        network: String,
        sequences: (cpfp: UInt32, direct: UInt32)
    ) throws -> RefundTxTrioResult {
        let cpfpAmount = try RawTransaction.parse(cpfpNodeTx, context: "node tx").output(at: 0).value
        let cpfpFee = directFee(forAmount: cpfpAmount)
        let trio = try constructRefundTxTrio(
            cpfpNodeTx: cpfpNodeTx, directNodeTx: directNodeTx, vout: 0,
            receivingPubkey: receivingPubkey, network: network,
            sequence: sequences.cpfp, directSequence: sequences.direct,
            feeSats: cpfpFee
        )
        guard let directNodeTx else { return trio }
        let directAmount = try RawTransaction.parse(directNodeTx, context: "direct node tx").output(at: 0).value
        let directRefundFee = directFee(forAmount: directAmount)
        guard directRefundFee != cpfpFee else { return trio }
        let directTrio = try constructRefundTxTrio(
            cpfpNodeTx: cpfpNodeTx, directNodeTx: directNodeTx, vout: 0,
            receivingPubkey: receivingPubkey, network: network,
            sequence: sequences.cpfp, directSequence: sequences.direct,
            feeSats: directRefundFee
        )
        return RefundTxTrioResult(
            cpfpRefund: trio.cpfpRefund,
            directRefund: directTrio.directRefund,
            directFromCpfpRefund: trio.directFromCpfpRefund
        )
    }
}
