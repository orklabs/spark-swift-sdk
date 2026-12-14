<h1 align="center">SparkSDK</h1>

<p align="center">
  A Swift SDK for the <a href="https://spark.money">Spark</a> protocol — self-custodial Bitcoin
  wallets powered by threshold FROST signing.
</p>

<p align="center">
  <a href="https://github.com/orklabs/spark-swift-sdk/actions/workflows/ci.yml"><img src="https://github.com/orklabs/spark-swift-sdk/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="https://swift.org"><img src="https://img.shields.io/badge/Swift-6.0-orange.svg" alt="Swift 6.0"></a>
  <a href="https://swiftpackageindex.com/orklabs/spark-swift-sdk"><img src="https://img.shields.io/badge/SPM-compatible-brightgreen.svg" alt="SPM"></a>
  <img src="https://img.shields.io/badge/platforms-iOS%2018%20%7C%20macOS%2015-lightgrey.svg" alt="Platforms">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue.svg" alt="License"></a>
  <a href="https://github.com/orklabs/spark-swift-sdk/releases"><img src="https://img.shields.io/github/v/release/orklabs/spark-swift-sdk?include_prereleases&sort=semver" alt="Latest release"></a>
</p>

> ⚠️ **Self-custody warning.** SparkSDK manages cryptographic keys that control real Bitcoin.
> Mistakes — losing a mnemonic, leaking it, calling APIs without understanding the consequences
> — can result in permanent, irrecoverable loss of funds. Read [SECURITY.md](SECURITY.md) and
> the threat model before shipping this in production.

---

## Table of Contents

- [Features](#features)
- [Requirements](#requirements)
- [Installation](#installation)
- [Quick Start](#quick-start)
- [Usage](#usage)
  - [Creating a wallet](#creating-a-wallet)
  - [Deposits](#deposits)
  - [Lightning](#lightning)
  - [Spark transfers](#spark-transfers)
  - [Withdrawals](#withdrawals)
  - [Tokens](#tokens)
  - [Events & history](#events--history)
- [Networks](#networks)
- [Architecture](#architecture)
- [Error handling](#error-handling)
- [Concurrency](#concurrency)
- [Security model](#security-model)
- [Testing](#testing)
- [Contributing](#contributing)
- [License](#license)

---

## Features

- **Deposits** — one-time and reusable static taproot (P2TR) deposit addresses, with UTXO
  enumeration and claim flows.
- **Lightning** — create BOLT-11 invoices, pay invoices, fee estimation, LNURL-pay support.
- **Spark transfers** — send and receive between Spark wallets with sub-second finality.
- **Withdrawals** — cooperative exit to any on-chain Bitcoin address.
- **Watchtower recovery** — find the leaves a watchtower exit stranded and sweep them back on
  chain.
- **Tokens** — create, mint, transfer, and query Spark token balances.
- **Swaps** — denominate leaves via the SSP swap service.
- **Events** — async stream of incoming transfers and deposit confirmations.
- **History** — paginated query of inbound and outbound transfers.
- **Privacy controls** — toggle transaction visibility, and grant one viewer key read-only
  access.
- **Webhooks** — have the SSP call your server when a Lightning payment, a withdrawal or a
  static deposit claim finishes.
- **Modern Swift** — `async/await`, `Sendable`, typed errors, Swift 6 strict concurrency.

## Requirements

| | Minimum |
|---|---|
| Swift  | 6.1  |
| Xcode  | 16.4 |
| iOS    | 18.0 |
| macOS  | 15.0 |

## Installation

### Swift Package Manager

In Xcode: `File ▸ Add Package Dependencies…` and paste:

```
https://github.com/orklabs/spark-swift-sdk.git
```

Or in `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/orklabs/spark-swift-sdk.git", from: "0.3.2"),
],
targets: [
    .target(
        name: "MyApp",
        dependencies: [
            .product(name: "SparkSDK", package: "spark-swift-sdk"),
        ]
    ),
]
```

The SDK ships with a precompiled `spark_frostFFI.xcframework` for iOS device, iOS simulator
(arm64 + x86_64), and macOS (arm64 + x86_64). No additional setup is required.

CocoaPods and Carthage are not currently supported.

## Quick Start

```swift
import SparkSDK

// 1. Create a wallet from a BIP-39 mnemonic
let wallet = try SparkWallet(mnemonic: "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about")
await wallet.start()
defer { Task { await wallet.close() } }

// 2. Receive — generate a deposit address or a lightning invoice
let deposit = try await wallet.getStaticDepositAddress()
print("On-chain BTC ➜ \(deposit.address)")

let invoice = try await wallet.createLightningInvoice(amountSats: 1_000)
print("Lightning ➜ \(invoice.paymentRequest)")

// 3. Send — to another Spark wallet, on-chain, or over lightning
let balance = try await wallet.getBalance()
print("Available: \(balance.satsBalance.available) sats")

let transfer = try await wallet.send(
    receiverSparkAddress: "spark1...",
    amountSats: 500
)
```

## Usage

### Creating a wallet

```swift
// From a BIP-39 mnemonic (the most common case). The phrase is validated against the
// English wordlist and its checksum; a typo throws `SparkError.invalidMnemonic` instead of
// silently opening a different, empty wallet.
let wallet = try SparkWallet(mnemonic: "...", account: 0)

// Phrases known to be non-standard can skip validation.
let legacy = try SparkWallet(mnemonic: "...", validateMnemonic: false)

// From a raw 32-byte account key (advanced — bring-your-own-derivation)
let wallet = try SparkWallet(config: .init(network: .mainnet), accountKey: keyData)

// With a custom signer (e.g. hardware-backed, secure enclave)
let wallet = try SparkWallet(config: .init(network: .mainnet), signer: mySigner)

await wallet.start()
```

### Deposits

```swift
// Static (reusable) deposit address — preferred for most apps
let staticDeposit = try await wallet.getStaticDepositAddress()
let utxos = try await wallet.getUtxosForDepositAddress(address: staticDeposit.address)

// Once a UTXO confirms on-chain, claim it into your Spark balance — only if the SSP's fee is
// at most `maxFee` (nil otherwise); the checked quote is the one claimed
let transferId = try await wallet.claimStaticDepositWithMaxFee(
    transactionId: utxo.txid, maxFee: 1_000, outputIndex: utxo.vout
)
// Or check the SSP's quote yourself and claim exactly that credit
let quote = try await wallet.getDepositFeeEstimate(transactionId: utxo.txid, outputIndex: utxo.vout)
let claimId = try await wallet.claimStaticDeposit(transactionId: utxo.txid, outputIndex: utxo.vout, quote: quote)

// One-time deposit addresses: the SDK locates the output that pays one of your unused
// deposit addresses (pass `vout:` to insist on a specific output).
try await wallet.claimDeposit(txID: txid)
```

### Lightning

```swift
// Receive
let invoice = try await wallet.createLightningInvoice(amountSats: 1_000, memo: "Coffee")

// Send
let fee = try await wallet.getLightningSendFeeEstimate(encodedInvoice: "lnbc...")
// `maxFeeSats` is required: the SSP's fee estimate is refused if it is above the cap.
let paymentId = try await wallet.payLightningInvoice(paymentRequest: "lnbc...", maxFeeSats: fee)

// Amountless invoices need an amount; invoices for another network are refused.
let zeroAmountPaymentId = try await wallet.payLightningInvoice(
    paymentRequest: "lnbc1...", maxFeeSats: 20, amountSats: 1_000
)

// The transfer id is the payment's identity: the coordinator holds the swap under it and the
// SSP its request. On `SparkError.lightningSendIncomplete` call again with the same invoice
// and `transferId`. The SDK finds the transfer the coordinator already holds and has the SSP
// pay from it — no leaves are selected or locked again, and a send that already went through
// returns its request id instead of paying twice. (`idempotencyKey` is deprecated: it now
// stands for a transfer id derived from it.) The SDK itself asks the SSP again for up to 30 s
// while it gives no answer. Paying an invoice this wallet is already paying throws
// `lightningSendIncomplete` with the earlier send's transfer id: resume that one.
let transferId = UUID().uuidString
let resumable = try await wallet.payLightningInvoice(
    paymentRequest: "lnbc...", maxFeeSats: fee, transferId: transferId
)
```

### Spark transfers

```swift
// Pubkey form (33-byte compressed secp256k1 key)
let transfer = try await wallet.send(
    receiverIdentityPublicKey: Data(hexString: "02abcd...")!,
    amountSats: 500
)

// Spark address form (bech32m, must be for the wallet's network)
let transfer = try await wallet.send(
    receiverSparkAddress: "spark1...",
    amountSats: 500
)

// A send can commit after its call failed. A failed send asks every operator first, and throws
// `sendOutcomeUnknown` when they cannot tell yet: never pay again then, over any rail. Send the
// same payment again under the same transferId (the operators commit an id at most once), or
// resolve it.
let transferId = UUID().uuidString
do {
    let transfer = try await wallet.send(receiverSparkAddress: "spark1...", amountSats: 500, transferId: transferId)
} catch SparkError.sendOutcomeUnknown(let id, _) {
    switch try await wallet.resolveSendOutcome(transferId: id) {
    case .committed(let transfer): break      // paid
    case .notSent: break                      // safe to pay again
    case .idInUse(let transfer): break        // another committed send holds the id: check it
    case .unknown: break                      // still open: ask again later, or retry under `id`
    }
}

// Receive side: claim every pending inbound transfer. Claims run one at a time per wallet, and
// a transfer that cannot be claimed is reported without blocking the others.
let claim = try await wallet.claimPendingTransfers()
// claim.claimedTransferIds, claim.failures (transferId + error; retried on the next pass)
```

### Withdrawals

```swift
// Exactly `amountSats` leaves the wallet; the SSP's fee is deducted from it. Leaves are
// swapped to matching denominations first, so a partial withdrawal never overshoots.
let txid = try await wallet.withdraw(
    onChainAddress: "bc1q...",
    amountSats: 10_000,
    maxFeeSats: 500        // optional: refuse if the SSP quotes more (default: the quote itself)
)
```

Before anything is signed the SDK verifies the SSP's response: the exit transaction must
hash to the reported txid, pay `onChainAddress` at least `amountSats - fee`, and the connector
transaction must spend it. A response that fails throws `SparkError.untrustedResponse` and no
leaves are handed over. Destination addresses may be P2PKH, P2SH, P2WPKH, P2WSH or P2TR and
must belong to the wallet's network.

To send everything, use `withdrawAll`. It claims pending transfers, renews what the operators
will renew, exits every spendable leaf, and tells you what stayed behind:

```swift
let quote = try await wallet.quoteWithdrawAll(onChainAddress: "bc1q...")
// quote.spendableSats, quote.quotedFeeSats, quote.frozenSats, quote.unrenewedSats, quote.frozenFraction
let result = try await wallet.withdrawAll(onChainAddress: "bc1q...", maxFeeSats: quote.quotedFeeSats)
// result.txid, result.payoutSats, result.feeSats, result.frozenSats, result.unrenewedSats
```

The exited leaves stay transfer-locked, and therefore in `satsBalance.owned`, until the exit
transaction confirms on-chain; `satsBalance.available` drops immediately. `satsBalance.frozen`
reports sats in leaves whose refund timelock is below 100 blocks, which the operators will
neither move nor renew and which only a unilateral exit can recover. Leaves at 100–199 blocks
are renewable: they count as available, every spend path renews them first, and a drain reports
any the operators did not renew as `unrenewedSats`.

#### Leaves stranded by a watchtower exit

When a watchtower puts an ancestor's transaction on chain, the leaves under it leave the balance:
none of their pre-signed transactions can confirm any more. Their sats sit in an on-chain output
that the wallet and the operators can spend only together. List them and sweep them back:

```swift
for leaf in try await wallet.getWatchtowerExitedLeaves() where leaf.recovery != nil {
    // leaf.recovery?.valueSats is what the sweep pays out from, before its fee.
    let txid = try await wallet.recoverAndBroadcastWatchtowerExitedLeaf(
        leafId: leaf.leafId,
        destinationAddress: "bc1q...",
        satsPerVbyte: 5        // 1 to 150; the transaction is priced at 194 vB
    )
    print("swept \(leaf.leafId) in \(txid)")
}
```

Recovered leaves stay listed, as `.watchtowerExitRecovered`: the operators never see the
broadcast, so check the chain to know whether a sweep confirmed. To replace one that confirms
too slowly, recover it again at a higher fee; every sweep spends the same output.

### Tokens

```swift
let token = try await wallet.createToken(
    tokenName: "Acme",
    tokenTicker: "ACME",
    decimals: 6,
    maxSupply: 1_000_000,
    isFreezable: false
)
if let tokenIdentifier = token.tokenIdentifier {
    try await wallet.mintTokens(tokenIdentifier: tokenIdentifier, tokenAmount: 1_000)
}
let balances = try await wallet.getTokenBalances()
```

Token transactions use the operators' V3 format, as the reference SDK does: one
`broadcast_transaction` call, signed over the protohash of the partial transaction.
`SparkConfig(tokenTransactionVersion: .v2)` keeps the older two-step flow while the operators
accept it.

### Events & history

```swift
// Events until you stop iterating or close the wallet. The stream reconnects by itself
// (1 s doubling to 15 s, `.reconnecting` before each wait), claims pending transfers on every
// connection, and claims each incoming payment before reporting it as `.transferReceived`.
let events = try await wallet.subscribeToEvents()
for await event in events {
    switch event {
    case .transferReceived(let transfer): print("received \(transfer.totalValueSats) sats")
    case .reconnecting(let attempt, let retryIn, let reason): print("retry #\(attempt) in \(retryIn): \(reason)")
    case .connected, .transferSent, .depositConfirmed: break
    }
}

// History, 20 at a time: Spark transfers, Lightning payments, withdrawals and deposit claims
let page = try await wallet.getTransfers(direction: .both, limit: 20, offset: 0)
```

### Privacy and viewer keys

```swift
// Hide the wallet's balance and transfers from public endpoints.
_ = try await wallet.setPrivacyEnabled(true)

// Let one other key read them anyway, e.g. a backend that reads with the reference SDK's
// SparkReadonlyClient.createWithViewerKey. A new grant replaces the last; privacy stays on.
// The operators accept any key: one the viewer does not authenticate as reads a balance of 0.
// Derive it from the viewer's mnemonic (account 1 on mainnet, 0 on regtest, unless given):
let viewerKey = try SparkWallet.viewerIdentityPublicKey(mnemonic: viewerMnemonic, network: .mainnet)
let settings = try await wallet.setViewerIdentityPublicKey(viewerKey)
print(settings.viewerIdentityPublicKey ?? "none")
_ = try await wallet.clearViewerIdentityPublicKey()
```

### Webhooks

```swift
// The SSP calls an https URL when a flow finishes, signing each call with HMAC-SHA256 under the
// secret (16 characters at least). It keeps at most 5 webhooks a wallet and silently deletes
// the oldest for a sixth, and every copy is called for each event: register only a missing one.
let hookURL = URL(string: "https://api.example.com/spark-webhook")!
let hooks = try await wallet.listWebhooks()
if !hooks.contains(where: { $0.url == hookURL.absoluteString }) {
    // Sent once: after an error, list again to see whether it was made.
    _ = try await wallet.registerWebhook(
        url: hookURL, secret: webhookSecret, eventTypes: [.lightningReceiveFinished, .staticDepositFinished]
    )
}

// Stop the calls.
for hook in try await wallet.listWebhooks() where hook.url == hookURL.absoluteString {
    _ = try await wallet.deleteWebhook(id: hook.id)
}
```

## Networks

```swift
let mainnet = SparkConfig(network: .mainnet)
// Regtest on the hosted operators and SSP. One-time deposit claims and static-deposit refunds
// fetch transactions from a local explorer at http://localhost:3000.
let regtest = SparkConfig(network: .regtest)

// Custom operators / SSP: a custom SSP needs its identity key too
let custom = SparkConfig(
    network: .mainnet,
    signingOperators: [...],
    sspURL: "https://ssp.example/graphql",
    sspIdentityPublicKeyHex: "02..."
)
```

## Architecture

```
                  ┌─────────────────────────────────────┐
                  │              SparkWallet            │
                  └─────────────────────────────────────┘
                                    │
              ┌─────────────────────┼─────────────────────┐
              ▼                     ▼                     ▼
    ┌──────────────────┐  ┌──────────────────┐  ┌──────────────────┐
    │ Spark operators  │  │   SSP GraphQL    │  │ FROST signer     │
    │ (gRPC over HTTP/2)│  │  (HTTP/JSON)    │  │ (Rust, in-proc)  │
    └──────────────────┘  └──────────────────┘  └──────────────────┘
```

| File | Responsibility |
|---|---|
| `SparkWallet.swift`         | Public entry point, lifecycle, identity key |
| `SparkConfig.swift`         | Network / operator / SSP configuration |
| `SparkError.swift`          | Typed error enum |
| `SparkSigner.swift`         | Identity-key signing |
| `KeyDerivation.swift`       | BIP-39 / BIP-32 derivation |
| `Connection/`               | gRPC + GraphQL transport, auth |
| `Services/Balance*`         | Balance queries, leaf management |
| `Services/Transfer*`        | Spark-to-Spark transfers, claim, query |
| `Services/Lightning*`       | BOLT-11 invoice + payment |
| `Services/Deposit*`, `Address*` | One-time and static deposit addresses |
| `Services/Withdrawal*`      | Cooperative on-chain exits |
| `Services/Token*`           | Token create / mint / transfer / query |
| `Services/Swap*`            | SSP-mediated leaf denomination |
| `Services/Event*`           | Real-time event streaming |
| `Services/Settings*`        | Privacy mode, wallet settings |
| `Services/Frost*`, `KeyTweak*` | FROST round helpers |
| `Models/`                   | Public data types (`Sendable`) |
| `Proto/`, `Frost/`          | Generated bindings (do not edit) |

## Error handling

All public APIs throw `SparkError` — a typed enum with `LocalizedError` descriptions:

```swift
do {
    _ = try await wallet.payLightningInvoice(paymentRequest: "lnbc...")
} catch let error as SparkError {
    switch error {
    case .insufficientBalance(let need, let have):
        // show user-friendly message
    case .authenticationFailed(let reason):
        // re-auth flow
    case .feeExceedsLimit(let fee, let max):
        // the SSP quoted more than the caller allows — nothing was signed
    case .untrustedResponse(let reason):
        // an SSP / coordinator response failed client-side verification — nothing was signed
    case .lightningSendIncomplete(let transferId, let reason):
        // the coordinator holds the leaves; retry with the same transferId or reconcile via getTransferFromSsp
    case .lightningSendRefused(let transferId, let reason):
        // the SSP refused to pay: almost certainly unpaid, but pay again only once
        // resolveSendOutcome(transferId:) reports .notSent, under a new transferId
    case .sendOutcomeUnknown(let transferId, let reason):
        // a Spark send may still complete: never pay again; retry under transferId or call resolveSendOutcome
    case .transferIdInUse(let transferId, let transfer):
        // a committed send already holds transferId: check `transfer` before paying again
    case .invalidInvoice, .invalidAddress, .invalidMnemonic, .invalidArgument:
        // caller input problems
    case .grpcError, .graphqlError, .frostSigningFailed, .malformedTransaction:
        // transport / protocol failures
    default:
        // log and surface
    }
}
```

## Concurrency

- Every public type is `Sendable` and safe to share across actors.
- All I/O methods are `async throws`.
- The SDK requires no `MainActor` hops; call from any actor.
- Long-lived gRPC connections are managed inside a private actor; `start()` opens them and
  `close()` drains them. `close()` also ends the wallet's event streams, and new ones are refused
  until the next `start()`: an app that closes the wallet in the background calls `start()` and
  then `subscribeToEvents()` when it returns.

## Security model

This is a self-custody wallet SDK. **Read [SECURITY.md](SECURITY.md) before shipping.**

Highlights:

- The host process is trusted — the SDK does not defend against a compromised app.
- The SSP and the coordinator are **not** trusted blindly: withdrawals verify the exit
  transaction before signing, inbound transfers verify the sender's signature before claiming,
  token commits verify the coordinator's final transaction, created invoices are checked against
  the requested hash and amount, and fees are capped by the caller.
- Mnemonic and account-key storage is the **app's responsibility**. Use Keychain on Apple
  platforms.
- The bundled `spark_frostFFI.xcframework` is a binary — see CONTRIBUTING.md for
  reproducibility / verification guidance.
- The SDK has not yet undergone a third-party audit.

To report a vulnerability, do **not** open a public issue. Use private vulnerability
reporting on this repo or email `gm@orklabs.com`.

## Testing

```bash
swift test                                         # unit tests only, when no .env is present
SPARK_TEST_DOTENV=/dev/null swift test             # force unit tests only, even with a .env
```

Integration tests connect to live Spark mainnet and require funded wallets configured via
`.env` (see [`.env.example`](.env.example)). They are not run in CI. **Note:** once a `.env`
with wallet mnemonics exists at the repo root, a plain `swift test` enables the integration
suites and moves real sats; point `SPARK_TEST_DOTENV` at an empty file to keep a run local.

```bash
cp .env.example .env
# edit .env with funded mnemonics — NEVER commit
swift test --filter IntegrationTests
```

## Contributing

PRs welcome! See [CONTRIBUTING.md](CONTRIBUTING.md) for the dev setup, proto regeneration,
xcframework rebuild, coding standards, and the release process. Please read the
[Code of Conduct](CODE_OF_CONDUCT.md) before contributing.

## License

[MIT](LICENSE) © OrkLabs
