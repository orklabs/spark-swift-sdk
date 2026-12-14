import Foundation

public enum SparkError: Swift.Error, LocalizedError, Sendable {
    case keyDerivationFailed
    case insufficientBalance(need: Int64, have: Int64)
    case authenticationFailed(String)
    case grpcError(String)
    case graphqlError(String)
    case invalidResponse(String)
    case frostSigningFailed(String)
    case notImplemented(String)
    case insufficientTokenBalance(token: String, need: String, have: String)
    case tokenValidationFailed(String)
    case leafTimelockExhausted(String)
    /// A caller-supplied argument is invalid (non-positive amount, bad key, ...).
    case invalidArgument(String)
    /// Transaction bytes from an operator, the SSP, or a block explorer could not be parsed.
    case malformedTransaction(String)
    /// A Bitcoin address is malformed, belongs to another network, or is a silent payment address,
    /// which the SDK cannot pay.
    case invalidAddress(String)
    /// A BOLT-11 invoice is malformed or belongs to another network.
    case invalidInvoice(String)
    /// A BIP-39 mnemonic failed wordlist or checksum validation.
    case invalidMnemonic(String)
    /// A response from the SSP or a coordinator failed client-side validation. Nothing was signed.
    case untrustedResponse(String)
    /// A quoted fee exceeds the limit the caller allowed.
    case feeExceedsLimit(feeSats: Int64, maxFeeSats: Int64)
    /// The coordinator may hold leaves for a lightning payment: it locked them but the SSP
    /// request failed, the SSP answered with a send of another invoice or reported this one
    /// unpaid, or the preimage swap failed in a way that leaves its outcome unknown.
    /// Retry `payLightningInvoice` with the same invoice and `transferId` to resume, or reconcile
    /// via `getTransferFromSsp`. Paying again under a new transfer id can pay twice.
    case lightningSendIncomplete(transferId: String, reason: String)
    /// The SSP refused to pay a Lightning invoice after the coordinator took the send's swap. It
    /// saw the transfer id for the first time in the one call it refused, so the invoice was almost
    /// certainly not paid. The swap's leaves stay with the operators until it comes back, and
    /// `SparkWallet.resolveSendOutcome(transferId:)` reports `.notSent` then: pay again only after
    /// that, under a new transfer id. `reason` is the SSP's name for the refusal and its message.
    case lightningSendRefused(transferId: String, reason: String)
    /// A Spark send failed after its start call went out, and the operators cannot yet show
    /// whether it committed: it may still complete. Resolve it with
    /// `SparkWallet.resolveSendOutcome(transferId:)` before paying again, over Spark or any other
    /// rail, or send the same payment again under the same `transferId`, which the operators
    /// commit at most once. `reason` is the send's own error, kept out of the description.
    case sendOutcomeUnknown(transferId: String, reason: String)
    /// A committed send already holds the transfer id: `transfer`, from an earlier send under the
    /// id or another request reusing it. Check that transfer before paying again, over Spark or
    /// any other rail.
    case transferIdInUse(transferId: String, transfer: SparkTransfer)

    public var errorDescription: String? {
        switch self {
        case .keyDerivationFailed:
            return "Key derivation failed"
        case .insufficientBalance(let need, let have):
            return "Insufficient balance: need \(need) sats, have \(have) sats"
        case .authenticationFailed(let msg):
            return "Authentication failed: \(msg)"
        case .grpcError(let msg):
            return "gRPC error: \(msg)"
        case .graphqlError(let msg):
            return "GraphQL error: \(msg)"
        case .invalidResponse(let msg):
            return "Invalid response: \(msg)"
        case .frostSigningFailed(let msg):
            return "FROST signing failed: \(msg)"
        case .notImplemented(let msg):
            return "Not implemented: \(msg)"
        case .insufficientTokenBalance(let token, let need, let have):
            return "Insufficient token balance for \(token): need \(need), have \(have)"
        case .tokenValidationFailed(let msg):
            return "Token validation failed: \(msg)"
        case .leafTimelockExhausted(let msg):
            return msg
        case .invalidArgument(let msg):
            return "Invalid argument: \(msg)"
        case .malformedTransaction(let msg):
            return "Malformed transaction: \(msg)"
        case .invalidAddress(let msg):
            return "Invalid address: \(msg)"
        case .invalidInvoice(let msg):
            return "Invalid invoice: \(msg)"
        case .invalidMnemonic(let msg):
            return "Invalid mnemonic: \(msg)"
        case .untrustedResponse(let msg):
            return "Response failed validation: \(msg)"
        case .feeExceedsLimit(let fee, let max):
            return "Quoted fee of \(fee) sats exceeds the allowed maximum of \(max) sats"
        case .lightningSendIncomplete(let transferId, let reason):
            return "Lightning send incomplete for transfer \(transferId): \(reason)"
        case .lightningSendRefused(let transferId, let reason):
            return "The SSP refused the Lightning payment of transfer \(transferId) (\(reason)). The invoice was almost "
                + "certainly not paid; its swap is held until the operators return it"
        case .sendOutcomeUnknown(let transferId, _):
            return "Send outcome unknown for transfer \(transferId). Resolve it with SparkWallet.resolveSendOutcome "
                + "before paying again, over Spark or any other rail, since it may still complete"
        case .transferIdInUse(let transferId, _):
            return "Transfer id \(transferId) is already used by a committed send. Check that transfer before "
                + "paying again, over Spark or any other rail"
        }
    }
}
