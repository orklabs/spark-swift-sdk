# Changelog

All notable changes to SparkSDK are documented here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this
project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

While the SDK is in `0.x`, the public API is considered unstable and minor releases may
contain breaking changes. Each breaking change will be documented under "Changed" with a
migration note.

---

## [Unreleased]

Nothing yet.

---

## [0.4.1] — 2026-12-16

### Fixed
- `withdrawAll(onChainAddress:maxFeeSats:)` no longer waits for itself forever when there is a
  payment to claim, such as one that arrives after the quote. Since 0.4.0 it holds `spendLock`
  while it claims, and the renewal that follows a claim asked for that lock again. The call never
  returned, and every later spend on the wallet waited behind it. No exit had been signed or
  requested by then. The payment is now claimed, renewed and withdrawn with the rest.

---

## [0.4.0] — 2026-12-14

### Security
- **FROST adaptor signing v2 (`adaptor_v2`):** Leaf swaps (`SwapService`) now pass `adaptorV2: true`
  to `signFrost` and `aggregateFrost` and set `AdaptorPublicKeyPackage.adaptor_v2 = true`, binding
  the adaptor public key into FROST signature shares as `@buildonspark/spark-sdk@0.17.0` does.
  `Frameworks/spark_frostFFI.xcframework` and `Sources/SparkFrostBindings/spark_frost.swift` were
  rebuilt from pinned `buildonspark/spark@467d3893` with
  `scripts/patches/spark-frost-adaptor-v2.patch` (`lightsparkdev/frost@0248c4be`) and
  `--remap-path-prefix` / `-ffile-prefix-map` so no local builder paths are embedded. `ci.yml` and
  `release.yml` verify the binary SHA-256 table in `Frameworks/PROVENANCE.md`.
- Hardened cryptography, input validation, and transport checks:
  - `subtractPrivateKeys` now returns `0` when `a == b` and rejects out-of-range or malformed
    scalars; `KeyDerivation` enforces strict BIP-32 scalar bounds (`IL < n`, child key `!= 0`);
    `ByteReader` rejects non-canonical Bitcoin CompactSize encodings.
  - `claimTransfer` fails closed (`untrustedResponse`) on malformed decrypted `secretCipher` keys
    and wrong-network transfers.
  - Cooperative exit validation enforces connector input `previousIndex` bounds and
    `!= payoutVout` while preserving txid byte-order tolerance (`RawTransaction.txidMatches`).
  - Plaintext `http://` is refused on `.mainnet` for SSP endpoints and custom `explorerBaseURL`
    block explorer endpoints (`broadcastTransaction`, `fetchRawTransaction`, Watchtower recovery).
  - Split UniFFI bindings into a dedicated `SparkFrostBindings` target with secret-safe
    `CustomDebugStringConvertible` / `CustomReflectable` redaction (`FrostRedaction.swift`).
- Concurrency and lifecycle hardening:
  - `renewExhaustedLeaves()`, post-claim leaf renewals, `consolidateLeaves()`, and
    `requestLeavesSwap()` serialize against spends on `spendLock`; `AsyncSerialLock` wakes cancelled
    waiters without stalling the queue.
  - `SspAuthenticator` coalesces concurrent challenge/sign-in exchanges and only invalidates the
    specific rejected token; `TokenTransferAttempts` coalesces concurrent same-key transfer builds.
  - `TokenOutputLocks` releases acquired outputs (checked against the acquisition owner token so an
    expired send cannot unlock outputs later re-acquired by another send) immediately if a
    non-idempotent token send fails or is cancelled *before* `broadcast_transaction` is dispatched
    (preserving the 30 s lock once the RPC is in flight).
  - Queried static deposit addresses reject incomplete `proofOfPossession` payloads, and
    `staticDepositVout` matches the deposit output first and verifies only the matched static
    address so an unrelated archived static address cannot block claims, quotes, or refunds.
  - Token output selection handles >1,000 outputs without dropping larger outputs, checks
    `UInt128` addition for overflow, sorts spent outputs deterministically, and reports the actual
    token identifier in `insufficientTokenBalance`.
- A Spark send whose start call fails is no longer reported failed while it may have committed.
  The call can commit on the operators and still fail on its way back (a reset stream, a
  timeout, a lost answer). `send` then threw the call's error, which invites paying again. A
  failed send now asks every operator what became of its transfer id before it reports
  anything, as the reference SDK does since 0.16.0:
  - Committed: `send` returns the transfer.
  - Can never commit (the coordinator shows it rolled back, every participant holds a row that
    refuses it, another sender's transfer holds the id, or the operators refused the request
    itself and two reads find it on no participant): `send` throws its own error.
  - The operators cannot tell yet: `send` throws `SparkError.sendOutcomeUnknown(transferId:reason:)`.
    Resolve it with `resolveSendOutcome(transferId:)` before paying again, over Spark or any
    other rail, or send the same payment again under the same `transferId`: the operators commit
    an id at most once.
  - Refused for an unavailable leaf with no row on any operator: the send goes out once more
    under the same id, from leaves read afresh. A late copy of the refused call could still
    commit once the leaf is free, and the two cannot both commit.

  The transport still retries `start_transfer_v2` on UNAVAILABLE, CANCELLED and UNAUTHENTICATED,
  so stale pooled connections keep healing. Each attempt is now recorded, and a refusal that
  answers a copy the transport sent again counts for nothing, since an earlier copy may have
  committed. The lookup is authenticated, as an anonymous one does not see a private wallet's
  transfers, and bounded: three reads 400 ms apart, 5 s a call, 15 s in all.
- A Lightning send is known by its transfer id alone, as in the reference SDK since 0.10.0. The
  coordinator's preimage swap is keyed by it, and the SSP is asked under it
  (`user_outbound_transfer_external_id`) on every call. Before, an `idempotencyKey` stood in for
  the id on both calls. A key reused for another invoice could then lock leaves the SSP would
  never pay from: the SSP answered the key with the earlier payment, so every resume under the
  key was refused, and the leaves stayed locked until the swap expired.
- The coordinator's answer to a preimage swap must name the transfer the swap was sent under.
  Another id, or none, throws `lightningSendIncomplete` with the requested id, which the
  coordinator may hold.
- A Lightning send asks the SSP again while it gives no answer, as the reference SDK does since
  0.17.0. The swap is committed by the time the SSP is asked, so one failed request used to
  leave the leaves locked under the transfer id until the app resumed the send. The SDK now asks
  up to six times within 30 s, pausing 0.5, 1.5, 4, 8 and 10 s, each time under the same transfer
  id, which the SSP answers with the request it already holds. Each ask goes out once: the SSP
  client no longer resends it on HTTP 502, 503 or 504 or a lost connection, since the SSP may
  have run the first copy. Only an error the SSP names is a refusal. A lost connection, an HTTP
  error status, an unnamed error, an empty answer, a refused session, and the SSP's own
  `SparkLightningSendOutcomeUnknownException`, are asked again.
- A Lightning send that resumes under a `transferId` throws `lightningSendIncomplete` when the
  lookup of the swap held under it fails, instead of the lookup's error: the id may name a
  swap the coordinator holds.
- Paying an invoice this wallet is already paying reports the earlier send. The operators
  refuse a second swap of an invoice (`ALREADY_EXISTS`) while one they have not returned holds
  its payment hash, and the SDK passed the refusal on as if nothing were under way, though the
  earlier send may have paid the invoice and holds its leaves. It now looks up this wallet's
  send of the invoice and throws `lightningSendIncomplete` with its transfer id, to resume. A
  refusal stands when the send is another wallet's, or none is found.
- A Lightning swap refused under a `transferId` whose Spark send is still under way or
  unresolved throws `sendOutcomeUnknown`, as the reference SDK does, so the caller keeps the id
  rather than paying again under a new one.

### Added
- `SparkError.lightningSendRefused(transferId:reason:)`: the SSP refused the first ask under a
  transfer id the SDK chose, so the invoice was almost certainly not paid. Its swap stays with
  the operators until it comes back, and `resolveSendOutcome(transferId:)` reports `.notSent`
  then. A refusal of a caller's `transferId`, of a resumed send, or of a later ask stays
  `lightningSendIncomplete`: the SSP may hold a request under the id from before.
- `send(receiverIdentityPublicKey:amountSats:transferId:)` and
  `send(receiverSparkAddress:amountSats:transferId:)`: the send's id, a UUID other than nil,
  sent lower-cased. One is chosen when it is nil. Retry a send whose outcome is unknown under
  the same id. A send already committed under it throws
  `SparkError.transferIdInUse(transferId:transfer:)` with that transfer.
- `resolveSendOutcome(transferId:) -> SendOutcome`: `.committed`, `.idInUse`, `.notSent` or
  `.unknown`, read from every operator. Unlike `getTransfer(id:)`, which asks only the
  coordinator, it tells a send that unwound from one still in flight. The wallet remembers what
  an unresolved send carried in memory only. After a restart only the sender can be checked, so
  a reused id reads as whichever request holds it.
- Recovery of leaves stranded by a watchtower exit, as in the reference SDK since 0.10.0. When a
  watchtower puts an ancestor's transaction on chain, the leaves under it stop being AVAILABLE:
  they drop out of the balance and `getLeaves()`, and none of their pre-signed transactions can
  confirm any more. Their sats wait in an on-chain output the wallet and the operators can spend
  only together.
  - `getWatchtowerExitedLeaves()` lists them, each with the output a recovery spends.
  - `recoverWatchtowerExitedLeaf(leafId:recoveryTxid:outputIndex:destinationAddress:satsPerVbyte:)`
    has the operators co-sign a transaction sweeping that output to `destinationAddress`, and
    returns it signed; `recoverAndBroadcastWatchtowerExitedLeaf` also broadcasts it. Fee rates
    run from 1 to 150 sat/vB on 194 vB. To replace a recovery that confirms too slowly, recover
    again at a higher fee: every recovery spends the same output, so only one can confirm.

  Which transaction confirmed is read from the block explorer, since the operators do not
  record which fee-ladder rung of a node hop went on chain, and from the operators' record when
  the explorer cannot tell. A leaf that went on chain through its own rung, which no pre-signed
  refund spends, is listed too; only the chain can resolve it.
- Viewer keys, as in the reference SDK since 0.12.0: a wallet can grant one identity public key
  read-only access to its balance and transfers, which stays readable with privacy enabled.
  - `setViewerIdentityPublicKey(_:)` grants it, replacing any earlier grant, and
    `clearViewerIdentityPublicKey()` revokes it. Neither changes the privacy setting. A key that
    is not a compressed secp256k1 point as 66 hex digits is refused before anything is sent.
    Settings that do not then show the change throw `invalidResponse`, as an operator that
    ignores the field would otherwise report a grant that never took.
  - `WalletSettings.viewerIdentityPublicKey` reports the active grant.
  - `SparkWallet.viewerIdentityPublicKey(mnemonic:network:account:)` and
    `viewerIdentityPublicKey(seed:network:account:)` give the key to grant for a viewer's
    mnemonic or seed: the HD identity key at `m/8797555'/account'/0'`, with the account 1 on
    mainnet and 0 on regtest unless given. The operators accept any key, and a viewer whose key
    was derived otherwise reads a balance of zero rather than an error.

  The viewer reads with the reference SDK's `SparkReadonlyClient.createWithViewerKey`; this SDK
  has no read-only client.
- Wallet webhooks, as in the reference SDK since 0.7.2: the SSP calls a URL when a Lightning
  receive or send, a withdrawal or a static deposit claim finishes, signing each call with
  HMAC-SHA256 under the webhook's secret.
  - `registerWebhook(url:secret:eventTypes:)` returns the webhook's id. The URL must be https
    with no user name or password, the secret at least 16 characters, and one event type at
    least, all checked before anything is sent. The secret is scrubbed from any error.
  - The registration is sent once: unlike other SSP calls, it is not sent again after an
    HTTP 502, 503 or 504 or a lost connection, since a copy whose answer was lost would make a
    second webhook. A refused session is still sent again under a fresh one.
  - `listWebhooks()` and `deleteWebhook(id:)`. `SparkWalletWebhookEventType` keeps event types
    the SSP adds later.

  The SSP keeps at most 5 webhooks a wallet and silently deletes the oldest for a sixth, and
  registering again does not replace a webhook for the same URL: list first, and register only
  a missing one.

### Changed
- **Breaking:** `SparkError` has three new cases, `.sendOutcomeUnknown`, `.transferIdInUse` and
  `.lightningSendRefused`. Migration: exhaustive `switch`es over `SparkError` must handle them.
  Never pay again on any of them at once: resolve the first, check the transfer the second
  carries, and wait for `resolveSendOutcome` to report the third's swap `.notSent`.
- **Breaking:** the `send` methods take a `transferId` parameter. It defaults to nil, so calls
  compile unchanged. References to the methods as functions must name it, and code compiled
  against 0.3 must be rebuilt.
- A failed Spark send can take up to 15 s longer to report, while the operators are asked.
  A second send under an id whose send is still under way throws `.sendOutcomeUnknown` at once.
- A Lightning send the SSP does not answer can take up to 30 s longer to report, while it is
  asked again.

### Deprecated
- `payLightningInvoice(paymentRequest:maxFeeSats:amountSats:idempotencyKey:transferId:)`. Pass
  `transferId`. The key now stands for a transfer id derived from it and the wallet's identity
  key: reusing it resumes the payment made under it, and reusing it for another invoice is
  refused before anything is locked. A key and a `transferId` together are refused. A send
  started under a key before 0.4.0 resumes under the transfer id its `lightningSendIncomplete`
  reported. Calls compile unchanged; code compiled against 0.3 must be rebuilt.

### Fixed
- `SspRetry` continues to retry transient TLS handshake failures (`.secureConnectionFailed`) while
  never retrying certificate validation failures.
- Event stream deposit notifications tolerate an `UNSPECIFIED` operator network field in addition
  to the wallet's network.
- Leaf swaps rely on `claimTransfer`'s existing signature and network verification instead of a
  post-commit counter-transfer check that could report an error after leaves had already swapped.

---

## [0.3.2] — 2026-12-13

### Security
- The event stream reports only payments the wallet holds. It reported `.transferReceived`
  whatever happened to the payment's claim:
  - A payment on another network than the wallet's counted as received. The operators serve
    regtest and mainnet under the same identity keys, so anyone could send a mainnet wallet's
    key free regtest sats and produce a convincing "received" event. Such payments are now
    ignored, and `claimPendingTransfers()` refuses one with `SparkError.untrustedResponse`, as the
    reference SDK does since 0.15.0.
  - A payment the stream could not claim was reported anyway. It is now reported once claimed;
    one that stays pending is reported by the claim pass of the stream's next connection.
- A received transfer's amount is the wallet's own. `.transferReceived` carried only the whole
  transfer's value (`totalValueSats`), so a multi-receiver transfer that paid this wallet 1 sat
  and someone else 9,999 read "received 10,000". `SparkTransfer.valueReceivedSats` is what the
  wallet received. Balances were not affected.
- `dump(wallet)`, `String(reflecting:)` and loggers built on `Mirror` no longer print the
  wallet's keys. They walk stored properties, and `Data` under 64 bytes reflects its bytes, so
  dumping a `SparkWallet` or `SparkSigner` printed every derived private key and chain code, the
  account key included. A wallet and a signer now reflect and print as their identity public key
  only, as the reference SDK serialises them since 0.17.0. `KeyPackage`, `SigningNonce`,
  `AdaptorSignatureResult` and the secret-share results show only their public parts.

### Added
- `SparkTransfer.valueReceivedSats` and `valueSentSats`: what this wallet received and sent in a
  transfer, from the leaves the transfer assigns to its own participant edges, as the reference
  SDK's `valueReceivedByWallet` and `valueSentByWallet` since 0.12.0. `SparkTransfer.network`:
  the transfer's network.

### Changed
- Token transactions configured with `TokenTransactionVersion.v2` are refused with
  `SparkError.invalidArgument` before any output is fetched, locked or signed. The operators no
  longer serve `start_transaction` and `commit_transaction`, as the reference SDK has said since
  0.14.0. `.v3`, the default, is unaffected. `.v2` will be removed in 0.4.0.
- The protocol code is generated from the reference SDK 0.17.0's protos, up from the
  `buildonspark/spark` mirror's of August 2026. The mirror stopped syncing, so `Protos/` now
  holds the descriptor set the `@buildonspark/spark-sdk` npm package ships, and
  `scripts/vendor-protos.sh` regenerates the code from it. The new definitions include the
  RETURNED leaf status and its renewal, delegated spenders, fee-bump ladders and adaptor-v2
  swaps. No existing field changed; the RPCs that went are ones the SDK never called. No
  behaviour change on its own.

### Deprecated
- `SparkTransfer.totalValueSats`: the whole transfer across every receiver, never this wallet's
  share alone. Use `valueReceivedSats` or `valueSentSats`.

### Fixed
- A 1024-sat leaf's direct ("watchtower") transactions now pay out 330 sats, the dust limit,
  instead of 69. The direct transaction chain deducted a flat 955 sats from every output, which
  left that one amount below the dust limit, where no node relays the transaction, so the leaf
  had no on-chain defence against a holder of an older signed state. The fee is now 694 sats for
  exactly 1024 sats, as in the reference SDK since 0.12.0; it stays 955 sats above 955 and is
  nothing below. Consolidation splits balances into power-of-two leaves, so 1024-sat leaves are
  common. Existing leaves keep their direct transactions until a transfer, claim or renewal
  rebuilds them.
- Leaves from a returned Lightning send no longer vanish. The operators give such a leaf the
  status RETURNED: it still belongs to the wallet, but it cannot move until it is renewed,
  because the HTLC refund signed for the send stays valid. The SDK only asked for AVAILABLE
  leaves, so these sats dropped out of `getBalance()`, `getLeaves()`, `withdrawAll` and the
  recovery snapshot, and nothing could free them. Now:
  - they count in the balance, as `available`, or as `frozen` below a refund timelock of 100;
  - `getLeaves()` lists them, with `SparkLeaf.isSpendable` false and `isRenewable` true until
    they are renewed;
  - the recovery snapshot keeps them;
  - every spend path renews them first, as the reference SDK does since 0.13.0. Above a refund
    timelock of 300 it uses the new refund-decrement arm of `renew_leaf`, which re-signs the
    refunds one interval lower; at 300 or below, the ordinary renewals.

  A renewal now counts only when the operators answer the arm it asked for and return the
  renewed node.
- `payLightningInvoice` no longer returns as paid a send the SSP did not make. It returned the
  id of whatever request the SSP answered with, but:
  - the SSP answers a transfer id or idempotency key it already knows with the request it holds,
    whatever invoice the call named. A key reused for another invoice returned the earlier send's
    request id, and the new invoice was never paid while its swap stayed held;
  - a request the SSP reports unpaid (`LIGHTNING_PAYMENT_FAILED`,
    `USER_TRANSFER_VALIDATION_FAILED`, or the return of the swap that follows) passed for a
    payment.

  Both now throw `SparkError.lightningSendIncomplete` with the transfer id, as the reference SDK
  checks the request's invoice. A payment reported failed can still settle, rarely, so resume
  under that transfer id rather than paying again under a new one.
- Listing token outputs can no longer loop forever. It followed the coordinator's next-page
  cursor for as long as there was one, so a coordinator that repeated a cursor hung
  `getTokenBalances()` and with it `getBalance()`, and every listing made one more call than it
  needed. It now pages only while the coordinator reports a next page, as the reference SDK does
  since 0.16.0, and throws `SparkError.invalidResponse` on a repeated cursor or past 1,000 pages
  (100,000 outputs).
- Operator connections are pinged every 30 s, idle ones too, and closed when a ping goes
  unanswered for 10 s, as the reference SDK does since 0.16.0. Without pings, a connection that
  died silently — after a Wi-Fi to cellular switch, or one a NAT or load balancer dropped — was
  found out only by each call's 60 s deadline, and the event stream, which has none, could hang
  on it after a reconnect.
- Authenticating with an operator takes at most 10 s, and a caller can stop waiting for it.
  Callers share one authentication per operator, which made up to 8 challenge exchanges of up to
  60 s each, and a caller waited for it whatever happened to its own task:
  - all exchanges now share one 10 s budget, as in the reference SDK since 0.12.0. Each call gets
    the time left, and a spent budget fails with DEADLINE_EXCEEDED;
  - a cancelled caller stops waiting at once with `CancellationError`, and the authentication
    goes on for the callers still waiting, which get its session. Before, cancelling a caller,
    such as a SwiftUI `.task`, did not end its wait. A call waiting for a session also ran past
    its own 60 s deadline, because grpc-swift waits for a call it cancels to finish.
- Payments from a delegated spender (Spark Pull) can be claimed. Their leaves are signed by the
  spender, not the sender, and the SDK checked them against the sender's key only, so such a
  payment failed every claim pass while it still showed as incoming. The leaves are now checked
  against the transfer's spender key when it names one, as the reference SDK does since 0.17.0.
  As the protocol notes, nothing in such a transfer ties the spender to the sender, so the check
  then authenticates the spender the operator names.
- The recovery snapshot keeps leaves whose exit has started on chain. When a leaf's own node
  transaction confirms (`ON_CHAIN`), or an ancestor's (`PARENT_EXITED`) — after another owner's
  unilateral exit in a shared tree, for instance — the leaf leaves the balance, and
  `getRecoverySnapshot()` dropped it too, together with the pre-signed transactions that finish
  its exit, so the snapshot total simply shrank. Such leaves are now kept and flagged by
  `SparkRecoveryLeaf.isExitStarted`. The flag is computed, so the snapshot's JSON is unchanged.
  Watchtower-exited leaves stay out: only the operators can help sweep them.
- `querySparkInvoices` refuses an invoice for another network, or one that does not decode, with
  `SparkError.invalidAddress` before asking the coordinator, as the reference SDK does since
  0.15.0. It forwarded every string, and the answer could describe a payment this wallet cannot
  hold.
- A BIP-352 silent payment address (`sp1q…`) is refused with a message that names it, wherever a
  Bitcoin address is taken, instead of a bare "not a valid Base58Check address". Paying one takes
  a proof from the SSP that the SDK does not check yet. The error is still
  `SparkError.invalidAddress`.
- `getWithdrawalFeeEstimate` checks the destination address, as `withdraw` does, before asking the
  SSP. It forwarded any string.
- `payLightningInvoice` refuses the nil UUID as `transferId` with `SparkError.invalidArgument`, as
  the reference SDK does: the operators do not send under it.
- `SparkSigner.deriveStaticDepositKey` refuses an index outside 0…2^31-1 with
  `SparkError.invalidArgument`. A negative index, or one past `UInt32`, trapped, and one from 2^31
  up derived the key of the index 2^31 lower. The SDK itself only uses index 0.

---

## [0.3.1] — 2026-09-27

### Fixed
- `start()` accepts event streams again after `close()`. Since 0.3.0 `close()` ends the wallet's
  event streams and refuses new ones, and nothing lifted that, so an app that cycles the wallet
  around backgrounding as `close()` documents (`close()` in the background, `start()` then
  `subscribeToEvents()` on return) got `SparkError.invalidArgument` from its second foreground on
  and saw no events until it built a new `SparkWallet`. `close()` now refuses new streams only
  until the next `start()`.

---

## [0.3.0] — 2026-09-27

### Security
- Token commits check the coordinator's final transaction as the reference SDK does. It must
  carry the wallet's client timestamp (to the millisecond, which the transaction hash covers)
  and keyshare info naming the configured operators. The keyshare checks used to be skipped when
  the coordinator left the info out, and the timestamp was not compared.
- A custom `sspURL` no longer sends the SSP's side of Lightning payments, leaf swaps and
  cooperative exits to Lightspark's SSP key. The SSP identity key was fixed per network whatever
  `sspURL` said, so those transfers named Lightspark's SSP while another SSP was asked to act on
  them. The key now comes with the SSP (`sspIdentityPublicKeyHex`), as in the reference SDK; the
  default applies only to the default SSP, and without one those operations throw before any
  leaf moves.
- On mainnet, operators are reached over TLS only: an `http://` operator address (or any scheme
  but `https`) is refused, where it silently got a plaintext connection that carried session
  tokens and signing material. Regtest still allows `http://` for local operators.
- Deposit addresses are verified before they are returned, as the reference SDK does. The SDK
  handed out whatever address and verifying key the coordinator sent, so a coordinator — or
  anyone impersonating it — could substitute an address it alone controls, and a static address
  is reused for every deposit. `getDepositAddress` and `getStaticDepositAddress` now check the
  operators' proof of possession, every operator's signature over the address (the
  coordinator's too for static addresses) against the configured keys, and that the address pays
  the verifying key, and throw `SparkError.untrustedResponse` otherwise.
- `createLightningInvoice` refuses an SSP-created invoice that carries a Spark fallback — a
  Spark identity in the sentinel route hint (`f42400f424000001`) or a Spark invoice in a
  version-31 fallback field — which the wallet never asks for. A malicious SSP could otherwise
  name its own identity there, and payers that prefer paying over Spark would pay the SSP instead
  of this wallet. `Bolt11Invoice` decodes both forms as the reference SDK does.

### Added
- `SparkConfig(tokenTransactionVersion:)` and `TokenTransactionVersion`: `.v3` by default, and `.v2`
  for the older two-step flow while the operators accept it.
- `SparkConfig(sspIdentityPublicKeyHex:)` and `SparkConfig.defaultSspURL`: the identity key of a
  custom SSP.
- `claimStaticDeposit(transactionId:outputIndex:quote:)`: claims a static deposit for exactly the
  credit of a quote from `getDepositFeeEstimate`, as the reference SDK's `claimStaticDeposit`
  does. `DepositFeeEstimate` has a public initializer.
- `claimPendingTransfers()`: claims every pending inbound transfer and returns the claimed
  transfer ids plus the transfers that could not be claimed, with their errors.
- `SparkLeaf.isFrozen`, and `unrenewedSats` on `WithdrawAllQuote` and `WithdrawAllResult`:
  renewable sats a drain leaves behind because the operators did not renew them.

### Changed
- Token transactions (`transferTokens`, `burnTokens`, `mintTokens`, `createToken`) use the
  operators' V3 format by default, as the reference SDK has since 0.5.1; the operators are moving
  to require it. A V3 transaction is one `broadcast_transaction` call, signed over the protohash
  of the partial transaction, which already binds its inputs, outputs and amounts. Its outputs
  carry the network's withdraw bond and locktime, and it stays valid for 180 s. The SDK checks
  that the final transaction the operators answer with is the one it signed, and returns that
  transaction's protohash. On mainnet the operators hold each transaction under the hash the
  SDK returns. `SparkConfig(tokenTransactionVersion: .v2)` keeps the two-step V2 flow.
- `getTransfer(id:)` and the SDK's own lookups by transfer id use the operators' by-id query
  (`query_transfers_by_id`), as the reference SDK does since 0.9.0, instead of filtering
  `query_all_transfers`. It returns the whole transfer and takes the id in any case.
- The protos are re-vendored from `buildonspark/spark` at `0b3a32a` (2026-08-24; they dated from
  May) and the Swift code regenerated. They carry the event-stream heartbeat, typed leaf
  signatures, transfer receivers, `query_transfers_by_id`, watchtower tree-node statuses and
  invoice statuses 5–7 that the next changes use, and no longer have the reserved legacy
  `InitiatePreimageSwapRequest.transfer` and `StorePreimageShareV2Request.user_signature` fields.
- Static-deposit calls take `outputIndex: UInt32? = nil`: without an index,
  `getDepositFeeEstimate`, `claimStaticDeposit`, `claimStaticDepositWithMaxFee`,
  `refundStaticDeposit` and `refundAndBroadcastStaticDeposit` use the output that pays the
  wallet's static deposit address, as the reference SDK does, instead of output 0. Calls that pass
  an index are unchanged.
- `claimStaticDeposit(transactionId:outputIndex:)` is deprecated: it signs whatever credit the SSP
  quotes. Use `claimStaticDepositWithMaxFee` or the `quote:` variant.
- **Breaking:** `subscribeToEvents()` streams until the caller stops iterating or the wallet is
  closed: it reconnects by itself and reports `SparkEvent.reconnecting(attempt:retryIn:reason:)`
  before each wait, and it claims incoming payments itself (see Fixed). It throws only when the
  wallet is already closed. Migration: exhaustive `switch`es over `SparkEvent` must handle
  `.reconnecting`, and a loop that resubscribed after the stream ended can simply keep iterating.
- `SatsBalance.owned` and `locked` follow the reference SDK: available + frozen + leaves an
  in-flight operation still holds for the wallet (outgoing transfers, Lightning payments and
  cooperative exits before the operators apply the sender's key tweak, swaps the wallet started
  and their counter-transfers until claimed). Sent sats leave `owned` as soon as the transfer is
  committed instead of when the receiver claims it, and `getBalance`/`getLeaves` query only
  AVAILABLE nodes.

### Fixed
- `getTransfers()` lists only the transfers a user makes, as the reference SDK does: Spark
  transfers, Lightning payments, cooperative exits and static deposit claims. It asked the
  operators for every type, leaf-swap legs included, which appeared as sends and receives. On
  mainnet, for a wallet with a long history, that query took 17 s to over a minute and failed at
  the SDK's 60 s deadline; filtered, it answers in under a second. A lookup by `ids` still
  returns those transfers whatever their type. The README's history example called a
  `getTransferHistory` that does not exist; it now uses `getTransfers`.
- Token transaction hashes order invoice attachments as the operators and the reference SDK do:
  by each invoice's id (its 16 UUID bytes), not by the invoice string. The two orders can
  differ, and then the hash did not match the operators' (the reference SDK's known-answer
  vector failed). An attachment that is not a Spark invoice is refused, as the operators refuse it.
  The SDK does not attach invoices yet, so no transaction was affected.
- `transferTokens(idempotencyKey:)` makes a retry safe. A retry built a new transaction, but the
  operators answer a key with the first transaction, so the SDK refused the answer: seen on
  mainnet as "final token transaction rejected: input 0 changed", after the first transfer had
  gone through. The wallet now remembers each key's transaction and resends it unchanged. A retry
  after the transfer went through returns its hash again, and a retry after a failure completes
  the transfer if it can still be sent. A key used for another token, amount or receiver is
  refused with `SparkError.invalidArgument`.
- `createToken` checks the name and ticker as the operators and the reference SDK do. Names
  must be 3–20 UTF-8 bytes and tickers 3–6, both in Unicode normalization form C. It accepted 1–2
  bytes and did not check normalization. The operators refused those tokens with only INTERNAL
  "Something went wrong."; the SDK now says which rule failed.
- Token sends (`transferTokens`, `burnTokens`) no longer collide. A send could pick any output the
  operators returned. That included outputs of a signed transaction that had not finalized
  (PENDING_OUTBOUND), which the operators refuse to spend again. Two concurrent sends from one
  wallet picked the same outputs, and one of them failed (seen on mainnet as INTERNAL "Something
  went wrong."). As in the reference SDK, a send now picks only AVAILABLE outputs, and
  locks the ones it picks for 30 s, or until the operators report them pending. A failed send
  keeps its lock, since the operators may already hold its transaction.
- Anyone can send a wallet tokens, and unwanted ones could break its balance. Token metadata was
  asked for in one query, and the operators refuse more than 500 tokens per query, so
  `getTokenBalances()` failed for a wallet holding more than 500 kinds of token. It now asks 500
  at a time. `getBalance()` also failed whenever token balances could not be read, taking the
  sats balance with it. Its `tokenBalances` are now best effort (empty on failure), and
  `getTokenBalances()` still throws the error. The reference SDK does neither: it sends every
  identifier in one query and fails `getBalance()` with the tokens.
- The regtest preset (`SparkConfig(network: .regtest)`) can be used: it named operators on
  localhost with empty identity keys, which nothing could talk to. It now uses the hosted
  operators under their keys, as the reference SDK's REGTEST preset does. The block explorer for
  regtest is still http://localhost:3000.
- SSP requests are retried as in the reference SDK: up to 5 more attempts, 1 s doubling to 10 s,
  on HTTP 502, 503 and 504 and on a lost or failed connection (not on a timeout or cancellation).
  A single attempt failed fee quotes, invoices and Lightning payments on any transient SSP or
  network hiccup.
- Authentication is shared and retried as in the reference SDK. Concurrent calls each ran their
  own challenge — `getBalance` alone started three — and the transport retried `verify_challenge`
  with a challenge the operator may already have consumed, which fails as "challenge reused".
  Callers now share one authentication per operator, the token service is not retried by the
  transport, and up to 8 challenge exchanges are made: a fresh challenge at once when one expired
  or was already used, after 250 ms when the connection failed.
- The SDK keeps time by the operators' clock, as the reference SDK does. Session-token expiry
  (the operators' time) was compared with the device clock, so a device clock running ahead
  re-authenticated on every call once the skew passed the token lifetime, and one running behind
  kept using expired tokens; token transactions were stamped with the device clock, which the
  operators refuse outside the transaction's validity window. The operators' clock is now
  estimated from the `date` and `x-processing-time-ms` headers of their answers and advanced on the
  monotonic clock.
- Leaf renewals carry an idempotency key, the txid of the refund transaction being replaced, as
  in the reference SDK. The transport retries `renew_leaf` on UNAVAILABLE, and a retry of a
  renewal the operators had already applied failed, reporting a renewed leaf as not renewed.
- Responses over 4 MiB no longer fail. gRPC's 4 MiB default applied, so a large answer (the
  reference SDK has seen ~5 MB `start_transfer_v2` responses) failed with RESOURCE_EXHAUSTED, and
  the balance, leaf list and recovery snapshot asked for all of a wallet's nodes in one response.
  As in the reference SDK, messages up to 20 MB are accepted and node queries are paged at the
  operators' 100 per page.
- A multi-receiver transfer can be claimed by every receiver. The operators record only the
  first (lowest-key) receiver in `receiver_identity_public_key` but deliver the transfer to all of
  them; the SDK refused it unless this wallet was that first receiver, so it stayed pending for
  good. As in the reference SDK, the transfer is narrowed to this wallet's receiver edge and its
  leaves before it is verified and claimed, it counts as claimed once this wallet's own leg is
  complete, and `SatsBalance.incoming` counts only this wallet's leaves of it.
- Transfers whose leaves carry a scheme-tagged sender signature can be claimed. The current
  protocol lets a leaf carry either the legacy ECDSA signature or a typed one (ECDSA in strict DER,
  or BIP-340 Schnorr, which the operators emit for Schnorr MPC senders); the SDK read only the
  legacy field, refused every typed signature, and such a transfer stayed pending. Signatures are
  now verified by their scheme, as the reference SDK's `verifyTypedSignature` does, and an
  unspecified or unknown scheme is refused.
- The event stream notices a dead connection. After a network change a subscription can stay
  open without delivering anything, so payments went unseen until the app resubscribed. The
  operators now send a heartbeat every 5 s; as in the reference SDK, once a subscription has sent
  one, 15 s of silence (outside handling an event) drops it and the stream resubscribes, while a
  coordinator that sends no heartbeats is never timed out.
- Fetching a deposit transaction from the block explorer no longer traps on a malformed txid or a
  reply that is not UTF-8: the txid must be 64 hex characters (any case) and the reply hex, or
  the call throws.
- `claimStaticDepositWithMaxFee` claims the quote it checked. It compared one SSP quote with
  `maxFee`, then fetched a second quote and signed that one unchecked, so the SSP could credit
  less than the checked amount; the deposit value it compared against also came from the block
  explorer without checking that the transaction hashes to the txid. Claims now take txids in any
  case (the operators and the SSP use the lower-case form).
- `refundStaticDeposit` and `refundAndBroadcastStaticDeposit` work. Three defects each stopped
  every refund: the unsigned spend transaction was serialised with the segwit marker and an empty
  witness, which the signing library refuses to parse ("witness flag set but no witnesses
  present") and the operators would not have matched against the transaction they rebuild; the
  deposit's txid went to the operators in internal byte order, while they look deposits up in
  display order; and the refund statement ended with the sighash as 64 hex characters instead of
  its 32 raw bytes, which the operators verify. The refund now matches the reference SDK and the
  operators' checks byte for byte, takes the txid in any case, and checks that the block
  explorer's transaction hashes to it.
- The event stream no longer dies silently, as in the reference SDK's background stream. Any
  error, or the operator ending the subscription (a network change, a deploy), finished the
  `AsyncStream` as if it were a normal end, it never reconnected, and payments that arrived in
  the meantime waited until something else claimed them. It now resubscribes forever — 1 s
  doubling to 15 s between attempts — claims the wallet's pending transfers on every connection
  and reports those payments as `.transferReceived`, and claims each payment that arrives while
  connected before reporting it. `close()` stops the wallet's streams; before, a live stream
  kept the old connection open.
- The event stream no longer reports the counter-transfer of the wallet's own swap as a received
  payment, as the reference SDK does. Every send that needed change, withdrawal, Lightning
  payment and consolidation showed up as incoming money, and an app that claims on
  `.transferReceived` raced the swap's own claim. Self-transfers are not reported as received
  either, and a deposit is reported once its leaf is available. `.transferSent` is documented as
  what it is: every status change of an outgoing transfer.
- A transfer or leaf value of 2^63 sats or more from an operator — or an output value that large
  from the block explorer — no longer crashes the app. `Int64(value)` trapped on it in the event
  stream, transfer history, send results, balances, recovery and static deposits, so a hostile or
  corrupt coordinator could crash the app every time the event stream started. Reported amounts
  are now capped at the bitcoin supply, which also keeps sums of them from overflowing.
- `send(receiverSparkAddress:)` and `transferTokens` refuse Spark invoices with
  `SparkError.invalidAddress`, as the reference SDK does. A Spark invoice is a Spark address
  whose payload also carries an amount, expiry, sender restriction and the payee's signature; the
  SDK read only the identity key at the front, so a pasted invoice paid the payee's key whatever
  it said, without linking the transfer to it — the payee saw it unpaid and the payer might pay
  again. Addresses are now decoded whole, as the reference SDK decodes them, the identity key must
  be a valid curve point, and `transferTokens` checks the receiver before fetching outputs.
  Paying Spark invoices (`fulfillSparkInvoice`) is not supported yet.
- `payLightningInvoice` offers the SSP its fee estimate as is, as the reference SDK does. A 1-sat
  floor turned an estimate of 0 into a 1-sat fee and refused the README's
  `maxFeeSats: estimate` pattern with `feeExceedsLimit`.
- `payLightningInvoice` sends on the invoice it validated. An invoice pasted with surrounding
  whitespace or in upper case passed the SDK's checks, but the raw string went to the SSP, which
  refused it ("not a valid Lightning Network invoice"). The trimmed, lower-case form now goes to
  the SSP and into the preimage swap, as the reference SDK lower-cases the invoice first; a
  mixed-case string is still refused.
- BOLT-11 invoices without a payment secret (`s` field) are refused, as BOLT-11 readers must
  and the reference SDK does. They were accepted for payment, and an SSP-created invoice without
  one passed the receive checks.
- A Lightning send whose preimage swap fails without a clear refusal — a connection lost after
  the request went out, a deadline, a cancelled task, an internal error — throws
  `lightningSendIncomplete` with the transfer id. The coordinator may have committed such a swap
  and locked the leaves, and the error carried no id to resume with, so they stayed locked until
  the transfer expired. A swap the operators refused before committing (invalid argument,
  unavailable leaf, lock conflict, …) still throws its own error.
- Resuming a Lightning send no longer selects leaves again. A retry with the `transferId` from
  `lightningSendIncomplete` re-ran leaf selection before the coordinator's idempotent swap, but
  the first attempt's leaves were locked by then, so the retry failed with `insufficientBalance`
  whenever the rest of the wallet could not cover the payment a second time, or swapped for
  change it never used. The SDK now asks the coordinator for the send it holds under that id
  (`query_htlc`), checks that it is this wallet's HTLC to the SSP for this invoice, neither
  returned nor expired, with at most `maxFeeSats` beyond the amount, and has the SSP pay from
  it. The SSP answers a repeated request for a transfer with the request it already has, so a
  send that went through returns its request id instead of paying twice.
- A Lightning send's preimage swap always carries an idempotency key — the caller's
  `idempotencyKey`, else the transfer id — as the reference SDK's does. Without either argument
  it carried none, so when the coordinator committed the swap but its answer was lost, the
  transport's retry was refused as a second transfer and the caller never learnt the transfer id;
  and a first attempt without a key that ended in `lightningSendIncomplete` could not be resumed
  with the reported transfer id. Either way the leaves stayed locked until the transfer expired.
- SSP fee amounts are read in the unit the SSP reports. The Lightning fee estimate was always
  divided by 1000 as if it were in millisatoshi, and the cooperative-exit fees were taken as
  sats; an estimate reported in another unit would have been misread, capped against the wrong
  number and, for Lightning, underpaid after the leaves were locked. `original_unit` is now read
  (SATOSHI, MILLISATOSHI rounded up) and any other unit is refused, as the reference SDK does
  for the Lightning estimate.
- Lightning preimage shares go to the operator that validates them. Share `i` went to the `i`-th
  configured operator, but each operator validates the share at its own index (encoded in its
  identifier), so a configuration listing operators in another order made every invoice creation
  fail. Shares are now matched by index, as the reference SDK does.
- Lightning receives no longer sign the preimage-share request with the identity key. The
  current protocol reserves `user_signature` on `store_preimage_share_v2` and the operators never
  read it; the reference SDK dropped it in 0.6.5.
- Lightning sends no longer sign plain refunds over to the SSP. The SDK still filled the legacy
  `transfer` field of `initiate_preimage_swap_v3`, with an extra signing round and the user's
  signature shares on non-HTLC refunds paying the SSP. The operators build the swap from
  `transfer_request` alone and the current protocol reserves the field; the reference SDK stopped
  sending it in 0.9.0. A Lightning send now makes one signing round fewer.
- Amountless Lightning invoices can be paid. The SSP's `request_lightning_send` needs
  `amount_sats` for an invoice without an amount (and only then), and the SDK never sent it,
  although it had already quoted the fee for the caller's amount and locked the leaves with the
  operators — the leaves then stayed locked until the transfer expired.
- Legacy deposit-root leaves whose node transaction has a final (timelock-disabled) sequence can
  be renewed. The operators renew them like zero-timelock nodes; the SDK read the final sequence
  as timelock 65535, went looking for a parent the root does not have, and failed.
- Claimed leaves and swap outputs in the renewal range are renewed, as the reference SDK does.
  A transfer from a leaf at 200 delivers it at 100; the claim now renews such leaves right away
  (best effort). A send or withdrawal that swapped for change filtered the SSP's new leaves by
  spendability and threw when they arrived at 100…199, although the swap had already gone
  through; it now renews them before selecting, and consolidation renews between rounds.
- Leaves hanging off any output but the first of their parent can be renewed. Refund and node
  renewals spent parent output 0 and paid that output's script, while the operators rebuild the
  renewal from the parent's output at the leaf's `vout`, paying P2TR of the leaf's verifying key,
  and compare byte for byte — so such a leaf could never be renewed and, once its timelock ran
  down, looked frozen. (The reference SDK has the same bug.)
- `SatsBalance.incoming` no longer counts a swap's counter-transfer, which `locked` already
  counts, so every swap (a send that needs change, a withdrawal, a Lightning payment,
  consolidation) briefly reported the same sats twice. Incoming now sums the leaves of every page
  of pending inbound transfers, as the reference SDK does, instead of the first page's transfer
  totals, and leaves a self-transfer's leaves to `locked`.
- `SatsBalance.owned` and `locked` no longer grow permanently with every node-level renewal. A
  node or zero-timelock renewal leaves a SPLIT_LOCKED split node that keeps the owner key and the
  leaf's full value (`renew_leaf_handler.go`), and the balance counted every SPLIT_LOCKED node
  as owned, so `locked` (and `WithdrawAllQuote.lockedSats`) reported sats that never settle.
- `SatsBalance.frozen` counts only leaves the operators will not renew: a refund timelock below
  100. A leaf at exactly 100 — what a transfer from a leaf at 200 routinely leaves the receiver
  — was reported frozen, although the coordinator renews refund timelocks from 100 up; frozen
  figures (analytics, debug screens, the `withdrawAll` quote) therefore overstated what only a
  unilateral exit can recover. Leaves at 100–199 now count as available, as in the reference
  SDK, because every spend path renews them first; any the operators decline to renew during a
  drain are reported as `unrenewedSats` instead of vanishing from the quote.
- Leaves whose refund timelock is not a multiple of 100 can be spent again, and leaves at 101–199
  blocks are no longer selected without a renewal. The next refund timelock was the current one
  minus 100; the operators require the current one rounded down to the 100-block interval, minus
  100 (a leaf at 740 needs 600, not 640), and refuse any leaf whose rounded timelock is 100 or
  less. Such leaves counted as spendable but made every send, swap and cooperative exit that used
  them fail — one of them failed a whole `withdrawAll`. `SparkLeaf.isSpendable` now means a
  rounded refund timelock above 100 (at least 200). Lightning HTLC refunds keep their unrounded
  offsets, which is how the operators rebuild them.
- Leaves on a zero-timelock node can be sent and claimed again. Send and claim built a direct
  refund whenever the node carried a direct transaction, and the operators reject a direct refund
  for a zero node ("zero nodes must not have a direct refund tx") — the shape zero-timelock
  renewal leaves behind, a timelock-0 node transaction together with a direct one. Such a leaf
  could not be sent, and an inbound transfer carrying one could never be claimed. Send, claim and
  cooperative exit now share one refund builder with the reference SDK's `isZeroNode` rule
  (Lightning HTLC refunds keep their own rule, which the operators check separately).
- One pending transfer the SDK cannot claim no longer blocks every other incoming payment.
  `claimAllPendingTransfers` stopped at the first failure and read a single page, and the
  operators store a transfer's per-leaf sender signatures without verifying them, so anyone could
  plant a transfer that the SDK (rightly) refuses and stall all claims behind it. Claims now
  follow the reference SDK's claim pass: pages of 25 until the pending set is drained, only
  claimable statuses, failures recorded and skipped, and claims serialised per wallet so a claim
  pass, a swap's counter-transfer claim and `withdrawAll` no longer race each other. A transfer
  the operators already recorded as claimed by this wallet (ALREADY_EXISTS) counts as claimed.
  `claimAllPendingTransfers` still returns the number claimed.
- An operator rejecting a session token no longer crashes the app. The auth interceptor replayed
  the call on the same HTTP/2 stream, which swift-nio treats as a fatal error ("allows only a
  single AsyncIterator to be created"). It fired whenever the event subscription, or any call
  the operator refused without response headers, was answered UNAUTHENTICATED — for example on
  a device whose clock runs more than a minute behind. The interceptor now drops the rejected
  token and the transport's retry policy re-issues the call on a new stream with a fresh one,
  as the official SDK's auth middleware does.

---

## [0.2.1] — 2026-09-07

### Added
- `SatsBalance.locked`: sats held by an in-flight transfer, swap, renewal or exit
  (`owned - available - frozen`), the figure `WithdrawAllQuote.lockedSats` and
  `WithdrawAllResult.lockedSats` already reported.

### Changed
- Internal cleanup of the 0.2.0 hardening work, with no behaviour change: removed the unused
  greedy leaf selector and invoice rounding helper, shared the claim/renew/quote prelude between
  `quoteWithdrawAll` and `withdrawAll`, replaced dictionary force-unwraps in Spark address and
  key-tweak handling with a switch and index-paired shares, reduced `Bech32m` to a thin
  bech32m-only layer over `Bech32`, and made invoice creation use the configured signing
  threshold instead of recomputing it.

### Fixed
- README quick start showed the removed `send(receiverIdentityPublicKey:)` call; it now uses
  `send(receiverSparkAddress:)`.
- Stale comments: the `withdraw` leaf-selection note referred to a `withdraw_all` step that no
  longer exists, and the refund-timelock doc said floor leaves could move "until renewed" when
  the coordinator will not renew them either.

---

## [0.2.0] — 2026-09-07

### Security
- `withdraw` verifies the SSP's cooperative-exit response before signing: the raw exit
  transaction must hash to the reported txid, pay the destination at least `amount - fee`, and
  the connector transaction must spend it. Leaves are swapped to exactly `amountSats` first, so
  a partial withdrawal can no longer send the full value of an oversized leaf. Fees are bounded
  by a new optional `maxFeeSats` (default: the SSP's own quote).
- `payLightningInvoice` now requires `maxFeeSats` and refuses a higher SSP estimate. Invoices
  are decoded by a BOLT-11 parser that verifies the checksum, enforces the wallet's network and
  handles hostile amounts without trapping. A caller amount is only accepted for amountless
  invoices. Failures after the coordinator locked leaves throw
  `SparkError.lightningSendIncomplete(transferId:)`; pass `transferId:` to resume.
- `createLightningInvoice` verifies the SSP-returned invoice (payment hash, amount, network)
  before storing preimage shares.
- Inbound transfer claims verify the sender's signature on every leaf, and that the transfer is
  addressed to this wallet, before any secret is decrypted.
- Token commits verify the coordinator's final transaction against the submitted partial
  transaction (inputs, outputs, amounts, owners, operator keys, withdraw bond and locktime,
  keyshare info).
- The coordinator's operator list is reconciled with the local configuration; secret shares
  are encrypted only to configured operator keys.
- Mnemonics are validated against the BIP-39 English wordlist and checksum
  (`SparkError.invalidMnemonic`); pass `validateMnemonic: false` to opt out.
- Raw transactions from operators, the SSP and the block explorer are parsed with bounds checks
  (`SparkError.malformedTransaction`) instead of unchecked indexing that could crash the app.
- Spending paths (`send`, `payLightningInvoice`, `withdraw`, swaps) renew leaves whose refund
  timelock is in [100, 200) before selecting, and never select leaves at the timelock floor, so
  one stuck leaf cannot fail a payment other leaves could cover. `renewExhaustedLeaves` reports
  leaves below the coordinator's renewal minimum (100) without a round trip; those can only be
  recovered by a unilateral exit.
- `withdraw` speaks the cooperative-exit protocol the coordinator requires today: the
  connector-input refund transactions are FROST-signed by the user and sent together with the
  key-tweak package in a single `cooperative_exit_v2` call. The previous two-step form (unsigned
  jobs, then `finalize_transfer_with_transfer_package`) is rejected by mainnet with
  "transfer_package is required for cooperative exit". Verified on mainnet.

### Added
- `SatsBalance.frozen`: sats in AVAILABLE leaves at the timelock floor. They are no longer counted
  in `available`, which now means "can be sent right now", so sending the full `available`
  balance always succeeds.
- `withdrawAll(onChainAddress:maxFeeSats:)` and `quoteWithdrawAll(onChainAddress:)`: claim pending
  transfers, renew renewable leaves, and exit every spendable leaf in one cooperative exit. The
  result reports the verified payout, the fee the SSP took, and the frozen, locked and unclaimed
  sats that stayed behind; the quote reports the same up front with `frozenFraction` for
  product decisions.
- `getSpendableLeaves()`: the leaves every spend path selects from (renews what the coordinator
  will renew, excludes frozen leaves), plus `SparkLeaf.isSpendable` and `isRenewable`. Use it, or
  `satsBalance.available`, as the basis for a "send everything" amount.
- `send(receiverSparkAddress:amountSats:)` with network-checked Spark address decoding.
- `SparkConfig.signingThreshold`, `expectedWithdrawBondSats`, `expectedWithdrawRelativeBlockLocktime`.
- `SparkError` cases: `invalidArgument`, `malformedTransaction`, `invalidAddress`,
  `invalidInvoice`, `invalidMnemonic`, `untrustedResponse`, `feeExceedsLimit`,
  `lightningSendIncomplete`.
- Bitcoin address decoding for P2PKH, P2SH, P2WPKH, P2WSH and P2TR with BIP-173/350 rules and
  network enforcement (static-deposit refunds previously rejected `bc1q` destinations).
- `claimDeposit(txID:vout:)` matches the transaction output that pays one of the wallet's unused
  deposit addresses; `vout` is now optional.

### Changed
- **Breaking:** `payLightningInvoice` takes a required `maxFeeSats`.
- **Breaking:** `exportAccountKey()` throws instead of crashing when the wallet uses a custom
  signer.
- `withdraw` amount semantics: exactly `amountSats` is withdrawn, fee deducted from it.
- `LICENSE`, `SECURITY.md`, `CONTRIBUTING.md`, `CODE_OF_CONDUCT.md`, and this `CHANGELOG.md`.
- `.env.example` and `Tests/SparkSDKTests/TestConfig.swift` for environment-driven test config.
- GitHub issue / pull request templates and Dependabot configuration.
- CI workflow (`.github/workflows/ci.yml`) running unit tests and lint on every PR.
- SwiftLint configuration (`.swiftlint.yml`).

### Changed
- `spark_frostFFI.xcframework` is now packaged as a **static-library** xcframework
  (`libspark_frostFFI.a` + headers) instead of a static archive wrapped in a `.framework`.
  It is linked into the consuming app rather than embedded under `Frameworks/`, which fixes
  App Store validation error ITMS-90208 ("does not support the minimum OS Version specified
  in the Info.plist") when an app sets a deployment target above the archive's baked-in
  minimum. No source or API changes — `import spark_frostFFI` is unchanged.
- Integration test mnemonics are now loaded from `SPARK_TEST_WALLET_*` environment variables
  or a gitignored `.env` file. Previously hardcoded mnemonics have been removed from source.
- `.gitignore` extended to cover `.env`, secrets directories, test artifacts, and DocC output.

### Security
- Removed funded-wallet mnemonics from the integration test source. **Anyone with access to
  prior git history should treat those mnemonics as compromised and rotate the funds.**

---

## [0.1.0] — TBD

Initial public release.

### Added
- `SparkWallet` core API with deposits, transfers, withdrawals, lightning send/receive,
  tokens, swaps, and event streaming.
- `SparkConfig` with mainnet and regtest defaults.
- `SparkError` typed error enum with localized descriptions.
- gRPC transport via `grpc-swift-2` and SSP GraphQL client.
- FROST threshold signing via `spark_frostFFI.xcframework` (Rust UniFFI).
- Test suite: BIP-39 vectors, key derivation, token validation, full integration coverage.

[Unreleased]: https://github.com/orklabs/spark-swift-sdk/compare/v0.4.1...HEAD
[0.4.1]: https://github.com/orklabs/spark-swift-sdk/compare/v0.4.0...v0.4.1
[0.4.0]: https://github.com/orklabs/spark-swift-sdk/compare/v0.3.2...v0.4.0
[0.3.2]: https://github.com/orklabs/spark-swift-sdk/compare/v0.3.1...v0.3.2
[0.3.1]: https://github.com/orklabs/spark-swift-sdk/compare/v0.3.0...v0.3.1
[0.3.0]: https://github.com/orklabs/spark-swift-sdk/compare/v0.2.1...v0.3.0
[0.2.1]: https://github.com/orklabs/spark-swift-sdk/compare/v0.2.0...v0.2.1
[0.2.0]: https://github.com/orklabs/spark-swift-sdk/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/orklabs/spark-swift-sdk/releases/tag/v0.1.0
