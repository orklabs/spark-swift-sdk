import Foundation

public struct SatsBalance: Sendable {
    /// Satoshis the wallet can send: AVAILABLE and RETURNED leaves whose refund timelock is at
    /// least 100. Leaves at 100…199, and RETURNED leaves (from an outbound Lightning send that
    /// was returned), are renewed by every spend path before they are selected (the coordinator
    /// will not move them otherwise), as the reference SDK does.
    public let available: Int64
    /// All satoshis the wallet owns: available + frozen + locked. Locked sats are held by an
    /// in-flight operation that can still come back: an outgoing transfer, Lightning payment or
    /// cooperative exit before the operators apply the sender's key tweak (a cooperative exit
    /// until its transaction confirms), a swap the wallet started, and its counter-transfer until
    /// claimed. Sent sats leave `owned` once the sender's key tweak is applied, even before the
    /// receiver claims them.
    public let owned: Int64
    /// Pending inbound transfers not yet claimed
    public let incoming: Int64
    /// Satoshis in AVAILABLE or RETURNED leaves whose refund timelock is below 100 (`SparkLeaf.isFrozen`).
    /// The coordinator will neither move nor renew them; only a unilateral on-chain exit can
    /// recover them. A leaf at exactly 100 is renewable and counts as available.
    public let frozen: Int64

    /// Satoshis held by an in-flight transfer, swap or exit the wallet still owns (see `owned`).
    public var locked: Int64 { max(0, owned - available - frozen) }
}

public struct WalletBalance: Sendable {
    @available(*, deprecated, message: "Use satsBalance.available instead")
    public var balance: Int64 { satsBalance.available }
    public let satsBalance: SatsBalance
    public let tokenBalances: [TokenBalance]
    public let leaves: [SparkLeaf]
}

public struct SparkLeaf: Sendable {
    public let id: String
    public let treeID: String
    public let valueSats: Int64
    public let status: String
    // Internal: the raw proto node for use within the SDK
    let node: Spark_TreeNode
}

public struct SparkTransfer: Sendable {
    public let id: String
    public let senderIdentityPublicKey: String
    public let receiverIdentityPublicKey: String
    /// The whole transfer's value across every receiver, never this wallet's share alone.
    @available(*, deprecated, message: "The whole transfer across every receiver; use valueReceivedSats or valueSentSats")
    public var totalValueSats: Int64 { wholeTransferSats }
    /// What this wallet received in the transfer: the value of the leaves the transfer assigns to
    /// one of its receiver edges. Zero when it is not a receiver. A multi-receiver transfer that
    /// pays this wallet 1 sat and someone else 9,999 reports 1 here.
    public let valueReceivedSats: Int64
    /// What this wallet sent in the transfer: the value of the leaves the transfer takes from one
    /// of its sender edges. Zero when it is not a sender.
    public let valueSentSats: Int64
    /// The network the transfer is on; nil for a network the SDK does not support.
    public let network: SparkNetwork?
    public let status: String
    public let type: String
    public let createdAt: Date
    /// The Spark invoice this transfer pays, if any (e.g. lightning payments).
    public let sparkInvoice: String?
    /// The whole transfer's value across every receiver, as the operator reported it.
    let wholeTransferSats: Int64
}

extension SparkTransfer {
    /// The transfer as an operator reported it, seen by the wallet whose identity key is
    /// `identityPublicKey`: what it received and sent are the values of its own leaves, as the
    /// reference SDK computes them (`valueReceivedByWallet`, `valueSentByWallet`).
    init(_ transfer: Spark_Transfer, wallet identityPublicKey: Data) {
        self.init(
            id: transfer.id,
            senderIdentityPublicKey: Data(transfer.senderIdentityPublicKey).hexString,
            receiverIdentityPublicKey: Data(transfer.receiverIdentityPublicKey).hexString,
            valueReceivedSats: TransferLeafVerifier.sats(
                TransferLeafVerifier.leaves(of: transfer, attributedTo: identityPublicKey, side: .receiver)
            ),
            valueSentSats: TransferLeafVerifier.sats(
                TransferLeafVerifier.leaves(of: transfer, attributedTo: identityPublicKey, side: .sender)
            ),
            network: SparkNetwork(transfer.network),
            status: "\(transfer.status)",
            type: "\(transfer.type)",
            createdAt: transfer.createdTime.date,
            sparkInvoice: transfer.sparkInvoice.isEmpty ? nil : transfer.sparkInvoice,
            wholeTransferSats: Int64(reportedSats: transfer.totalValue)
        )
    }
}

public struct DepositAddress: Sendable {
    public let address: String
    public let leafId: String
    public let userPublicKey: Data
    public let verifyingKey: Data
}

public struct StaticDepositAddress: Sendable {
    public let address: String
    public let verifyingKey: Data
}

public struct LightningInvoice: Sendable {
    public let paymentRequest: String
    public let paymentHash: String
    public let amountSats: Int64
    public let expiresAt: Date
}

public struct FeeQuote: Sendable {
    public let feeSats: Int64
    public let feeRateSatsPerVbyte: Int64
}

/// What `withdrawAll` would do right now. Produced by `quoteWithdrawAll` after pending inbound
/// transfers were claimed and renewable leaves renewed.
public struct WithdrawAllQuote: Sendable, Equatable {
    /// Sats that would be handed to the SSP: every spendable leaf.
    public let spendableSats: Int64
    /// The SSP's fee quote (fast exit) for those leaves. Zero when there is nothing to send.
    public let quotedFeeSats: Int64
    /// Sats in frozen leaves (refund timelock below 100). They stay behind; only a unilateral
    /// exit moves them.
    public let frozenSats: Int64
    /// Sats in leaves that need a renewal (refund timelock 100…199, or RETURNED by a Lightning
    /// send) the operators did not complete. They stay behind this time; a later attempt can
    /// renew and move them.
    public let unrenewedSats: Int64
    /// Sats in leaves locked by an in-flight swap or exit. Withdraw again once they settle.
    public let lockedSats: Int64
    /// Inbound sats that are still unclaimed after the claim attempt.
    public let incomingSats: Int64
    /// Number of leaves that would be exited.
    public let leafCount: Int

    /// What the destination would receive if the SSP charges exactly its quote.
    public var estimatedPayoutSats: Int64 { spendableSats - quotedFeeSats }
    /// Share of the wallet's own sats (spendable + frozen) that cannot leave off-chain, 0...1.
    public var frozenFraction: Double {
        let total = spendableSats + frozenSats
        return total > 0 ? Double(frozenSats) / Double(total) : 0
    }
    /// Whether the quoted fee leaves anything to pay out.
    public var coversFee: Bool { spendableSats > quotedFeeSats && quotedFeeSats >= 0 }
}

/// Outcome of `withdrawAll`.
public struct WithdrawAllResult: Sendable, Equatable {
    /// L1 transaction id of the cooperative exit.
    public let txid: String
    /// Sats handed to the SSP: every spendable sat at drain time.
    public let sentSats: Int64
    /// Sats the verified exit transaction pays to the destination.
    public let payoutSats: Int64
    /// Sats left in frozen leaves (refund timelock below 100); only a unilateral exit can
    /// recover them.
    public let frozenSats: Int64
    /// Sats left in leaves whose renewal the operators did not complete; a later drain can move
    /// them.
    public let unrenewedSats: Int64
    /// Sats left in leaves locked by an in-flight operation.
    public let lockedSats: Int64
    /// Inbound sats that could not be claimed before the drain.
    public let unclaimedSats: Int64

    /// SSP fee actually taken.
    public var feeSats: Int64 { sentSats - payoutSats }
}

public struct UnusedDepositAddress: Sendable {
    public let address: String
    public let leafId: String
    public let userSigningPublicKey: Data
    public let verifyingPublicKey: Data
}

/// The SSP's signed quote for claiming one static deposit output: the sats it will credit.
public struct DepositFeeEstimate: Sendable {
    public let creditAmountSats: Int64
    public let quoteSignature: String

    public init(creditAmountSats: Int64, quoteSignature: String) {
        self.creditAmountSats = creditAmountSats
        self.quoteSignature = quoteSignature
    }
}

public struct DepositUtxo: Sendable {
    public let txid: String
    public let vout: UInt32
}

public struct WalletSettings: Sendable {
    public let privateEnabled: Bool
    public let ownerIdentityPublicKey: String
    /// The identity public key granted read-only access to this wallet with
    /// `SparkWallet.setViewerIdentityPublicKey(_:)`, in lower-case hex; nil when none is.
    public let viewerIdentityPublicKey: String?
}

// MARK: - Token Types

/// Metadata about a token type.
public struct TokenMetadata: Sendable {
    public let tokenIdentifier: Bech32mTokenIdentifier
    public let rawTokenIdentifier: Data
    public let issuerPublicKey: Data
    public let tokenName: String
    public let tokenTicker: String
    public let decimals: UInt32
    public let maxSupply: Data  // 16-byte uint128 big-endian
    public let isFreezable: Bool
    public let extraMetadata: Data?
}

/// Token balance info for a single token type.
public struct TokenBalance: Sendable {
    public let tokenMetadata: TokenMetadata
    public let ownedBalance: UInt128
    public let availableToSendBalance: UInt128
}

/// A token output (TTXO) with its previous transaction reference.
public struct TokenOutputInfo: Sendable {
    public let id: String?
    public let ownerPublicKey: Data
    public let tokenIdentifier: Data
    public let tokenAmount: UInt128
    public let previousTransactionHash: Data
    public let previousTransactionVout: UInt32
    public let status: String
}

/// Result of creating a new token.
public struct TokenCreationResult: Sendable {
    public let transactionHash: String
    public let tokenIdentifier: Bech32mTokenIdentifier?
}

/// Selection strategy for token outputs.
public enum TokenOutputSelectionStrategy: Sendable {
    case smallFirst
    case largeFirst
}

/// Result of a token transfer.
public struct TokenTransferResult: Sendable {
    public let transactionHash: String
}

// MARK: - UInt128 helpers

/// Decode a 16-byte big-endian buffer to UInt128.
public func decodeUInt128(_ data: Data) -> UInt128 {
    guard data.count == 16 else { return 0 }
    var result: UInt128 = 0
    for byte in data {
        result = (result << 8) | UInt128(byte)
    }
    return result
}

/// Encode a UInt128 to 16-byte big-endian buffer.
public func encodeUInt128(_ value: UInt128) -> Data {
    var data = Data(count: 16)
    var v = value
    for i in stride(from: 15, through: 0, by: -1) {
        data[i] = UInt8(v & 0xFF)
        v >>= 8
    }
    return data
}

// MARK: - SSP Transfer Types

/// A transfer with its associated SSP user request (the higher-level operation).
public struct TransferWithUserRequest: Sendable {
    public let sparkId: String
    public let totalAmountSats: Int64?
    public let userRequest: UserRequest?
}

/// The SSP-side operation associated with a transfer.
public enum UserRequest: Sendable {
    case lightningReceive(LightningReceiveInfo)
    case lightningSend(LightningSendInfo)
    case coopExit(CoopExitInfo)
    case leavesSwap(LeavesSwapInfo)
    case claimStaticDeposit(ClaimStaticDepositInfo)
    case unknown(String)
}

public struct LightningReceiveInfo: Sendable {
    public let id: String
    public let status: String
    public let encodedInvoice: String?
    public let paymentHash: String?
    public let amountSats: Int64?
    public let memo: String?
    public let paymentPreimage: String?
}

public struct LightningSendInfo: Sendable {
    public let id: String
    public let status: String
    public let encodedInvoice: String?
    public let feeSats: Int64?
    public let idempotencyKey: String?
    public let paymentPreimage: String?
}

public struct CoopExitInfo: Sendable {
    public let id: String
    public let status: String
    public let coopExitTxid: String?
}

public struct LeavesSwapInfo: Sendable {
    public let id: String
    public let status: String
}

public struct ClaimStaticDepositInfo: Sendable {
    public let id: String
    public let status: String
    public let transactionId: String?
    public let outputIndex: Int?
}

public enum SparkEvent: Sendable {
    /// The event stream connected.
    case connected
    /// A payment to this wallet arrived and the wallet claimed it; `valueReceivedSats` is what it
    /// received. One the stream cannot claim yet is not reported; it stays pending, and on every
    /// connection the stream claims and reports the payments that arrived or stayed pending
    /// while it was down. Not reported: the counter-transfers of the wallet's own swaps and
    /// transfers to itself, which the operation that made them claims, and payments on another
    /// network than the wallet's.
    case transferReceived(SparkTransfer)
    /// An outgoing transfer changed status — initiated, awaiting or applied the sender's key
    /// tweak, or returned — so one transfer is reported several times; `status` says which.
    case transferSent(SparkTransfer)
    /// A deposit's leaf became available.
    case depositConfirmed(treeID: String)
    /// The event stream failed, or the operator ended it; it subscribes again after `retryIn`.
    /// `attempt` counts the attempts since the stream was last connected.
    case reconnecting(attempt: Int, retryIn: Duration, reason: String)
}
