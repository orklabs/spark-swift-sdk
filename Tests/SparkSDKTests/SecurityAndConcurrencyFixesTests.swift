import Foundation
import CryptoKit
import SparkFrostBindings
import Synchronization
import Testing
import secp256k1
@testable import SparkSDK

private final class LockedCounter: Sendable {
    private let state = Mutex(0)
    var value: Int { state.withLock { $0 } }
    func increment() -> Int {
        state.withLock { value in
            value += 1
            return value
        }
    }
}

private final class LockedFlag: Sendable {
    private let state = Mutex(false)
    var value: Bool { state.withLock { $0 } }
    func set() { state.withLock { $0 = true } }
}

@Suite("Security and concurrency regression tests")
struct SecurityAndConcurrencyFixesTests {
    private static let secp256k1Order = Data([
        0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
        0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFE,
        0xBA, 0xAE, 0xDC, 0xE6, 0xAF, 0x48, 0xA0, 0x3B,
        0xBF, 0xD2, 0x5E, 0x8C, 0xD0, 0x36, 0x41, 0x41,
    ])
    private static let secp256k1OrderMinusOne = Data([
        0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
        0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFE,
        0xBA, 0xAE, 0xDC, 0xE6, 0xAF, 0x48, 0xA0, 0x3B,
        0xBF, 0xD2, 0x5E, 0x8C, 0xD0, 0x36, 0x41, 0x40,
    ])
    private static let scalarOne = Data(repeating: 0, count: 31) + Data([0x01])
    private static let scalarTwo = Data(repeating: 0, count: 31) + Data([0x02])
    private static let scalarZero = Data(count: 32)

    @Test("subtractPrivateKeys reduces a == b to 0 and rejects malformed or out-of-range scalars")
    func scalarSubtraction() throws {
        let keyA = try randomSecretKeyBytes()
        let keyB = try randomSecretKeyBytes()

        // Exact equality must return 0 (previously returned curve order n).
        #expect(try subtractPrivateKeys(keyA, keyA) == Self.scalarZero)
        #expect(try subtractPrivateKeys(Self.scalarOne, Self.scalarOne) == Self.scalarZero)
        #expect(try subtractPrivateKeys(Self.scalarZero, Self.scalarZero) == Self.scalarZero)

        // Wrap-around and identity cases.
        #expect(try subtractPrivateKeys(Self.scalarOne, Self.scalarTwo) == Self.secp256k1OrderMinusOne)
        #expect(try subtractPrivateKeys(Self.scalarTwo, Self.scalarOne) == Self.scalarOne)
        #expect(try subtractPrivateKeys(keyA, Self.scalarZero) == keyA)
        #expect(try subtractPrivateKeys(Self.scalarZero, Self.scalarOne) == Self.secp256k1OrderMinusOne)

        // Round-trip: ((a - b) + b) mod n == a.
        let diff = try subtractPrivateKeys(keyA, keyB)
        #expect(try KeyDerivation.addPrivateKeys(diff, keyB) == keyA)

        // Short, long, and >= n scalars must throw instead of trapping or underflowing.
        for bad in [Data(), Data([0x01, 0x02]), Data(repeating: 0x01, count: 33), Self.secp256k1Order, Data(repeating: 0xFF, count: 32)] {
            #expect(throws: SparkError.self) { _ = try subtractPrivateKeys(bad, keyB) }
            #expect(throws: SparkError.self) { _ = try subtractPrivateKeys(keyA, bad) }
        }
    }

    @Test("KeyDerivation enforces BIP-32 scalar bounds and rejects malformed account keys")
    func bip32Bounds() throws {
        // IL == 0 is valid in BIP-32 (child == parent).
        #expect(try KeyDerivation.addPrivateKeys(Self.scalarZero, Self.scalarOne) == Self.scalarOne)
        // IL >= n must be rejected per BIP-32.
        #expect(throws: SparkError.self) { _ = try KeyDerivation.addPrivateKeys(Self.secp256k1Order, Self.scalarOne) }
        #expect(throws: SparkError.self) { _ = try KeyDerivation.addPrivateKeys(Data(repeating: 0xFF, count: 32), Self.scalarOne) }
        // (IL + parent) mod n == 0 must be rejected per BIP-32.
        #expect(throws: SparkError.self) { _ = try KeyDerivation.addPrivateKeys(Self.secp256k1OrderMinusOne, Self.scalarOne) }
        // Malformed accountKey / chainCode must throw instead of trapping.
        #expect(throws: SparkError.self) { _ = try KeyDerivation(accountKey: Data([1, 2]), accountChainCode: Data(count: 32)) }
        #expect(throws: SparkError.self) { _ = try KeyDerivation(accountKey: Self.scalarZero, accountChainCode: Data(count: 32)) }
        #expect(throws: SparkError.self) { _ = try KeyDerivation(accountKey: Self.secp256k1Order, accountChainCode: Data(count: 32)) }
        #expect(throws: SparkError.self) { _ = try KeyDerivation(accountKey: Self.scalarOne, accountChainCode: Data([1, 2])) }
    }

    @Test("A validly signed inbound transfer with a malformed decrypted secretCipher fails closed instead of crashing",
          .timeLimit(.minutes(1)))
    func poisonPillSecretCipherDoesNotCrash() async throws {
        let state = FakeOperatorState { _ in false }
        let sender = try KeyDerivation(
            mnemonic: "legal winner thank year wave sausage worth useful legal winner thank yellow", account: 0
        )
        try await withFakeOperator(state) { wallet in
            let transferId = "0190a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b"
            for badSecret in [Data([0x01, 0x02]), Self.scalarZero, Self.secp256k1Order] {
                let cipher = try encryptEcies(msg: badSecret, publicKey: wallet.signer.identityPublicKey)
                let digest = TransferLeafVerifier.payloadHash(leafId: "leaf-poison", transferId: transferId, secretCipher: cipher)
                let sig = try sender.signCompactECDSA(messageHash: digest, with: sender.identityPrivateKey)

                var leaf = Spark_TransferLeaf()
                leaf.leaf.id = "leaf-poison"
                leaf.leaf.value = 1
                leaf.secretCipher = cipher
                leaf.signature = sig

                var transfer = Spark_Transfer()
                transfer.id = transferId
                transfer.network = .regtest
                transfer.senderIdentityPublicKey = sender.identityPublicKey
                transfer.receiverIdentityPublicKey = wallet.signer.identityPublicKey
                transfer.leaves = [leaf]

                do {
                    try await wallet.claimTransfer(transfer)
                    Issue.record("claimTransfer accepted malformed decrypted secret of length \(badSecret.count)")
                } catch SparkError.untrustedResponse {}
            }

            // Wrong-network transfer is also refused directly by claimTransfer.
            var wrongNetwork = Spark_Transfer()
            wrongNetwork.id = transferId
            wrongNetwork.network = .mainnet
            do {
                try await wallet.claimTransfer(wrongNetwork)
                Issue.record("claimTransfer accepted transfer on another network")
            } catch SparkError.untrustedResponse {}
        }
    }

    @Test("Swap amount validation refuses empty, non-positive, or overflowing amounts")
    func swapAmountValidation() throws {
        #expect(try SparkWallet.checkedPositiveSum([100, 250], label: "targets") == 350)
        // Empty, non-positive, or overflowing target amounts are refused.
        #expect(throws: SparkError.self) { _ = try SparkWallet.checkedPositiveSum([], label: "targets") }
        #expect(throws: SparkError.self) { _ = try SparkWallet.checkedPositiveSum([0], label: "targets") }
        #expect(throws: SparkError.self) { _ = try SparkWallet.checkedPositiveSum([-5], label: "targets") }
        #expect(throws: SparkError.self) { _ = try SparkWallet.checkedPositiveSum([Int64.max, 1], label: "targets") }
    }

    @Test("Adaptor v2 FROST signing binds the adaptor public key into the signature share")
    func adaptorV2BindsSignatureShareToAdaptorPublicKey() throws {
        let secretKey = try randomSecretKeyBytes()
        let publicKey = try getPublicKeyBytes(privateKeyBytes: secretKey, compressed: true)
        let keyPackage = KeyPackage(secretKey: secretKey, publicKey: publicKey, verifyingKey: publicKey)
        let userNonce = try frostNonce(keyPackage: keyPackage)
        let soNonce = try frostNonce(keyPackage: keyPackage)
        let soIdentifier = Data(repeating: 0, count: 31) + Data([0x01])
        let statechainCommitments = [soIdentifier.hexString: soNonce.commitment]
        let msg = Data(SHA256.hash(data: Data("adaptor-v2-binding-check".utf8)))
        let adaptorA = try getPublicKeyBytes(privateKeyBytes: try randomSecretKeyBytes(), compressed: true)
        let adaptorB = try getPublicKeyBytes(privateKeyBytes: try randomSecretKeyBytes(), compressed: true)

        let shareV1 = try signFrost(
            msg: msg,
            keyPackage: keyPackage,
            nonce: userNonce.nonce,
            selfCommitment: userNonce.commitment,
            statechainCommitments: statechainCommitments,
            adaptorPublicKey: adaptorA,
            adaptorV2: false
        )
        let shareV2A = try signFrost(
            msg: msg,
            keyPackage: keyPackage,
            nonce: userNonce.nonce,
            selfCommitment: userNonce.commitment,
            statechainCommitments: statechainCommitments,
            adaptorPublicKey: adaptorA,
            adaptorV2: true
        )
        let shareV2B = try signFrost(
            msg: msg,
            keyPackage: keyPackage,
            nonce: userNonce.nonce,
            selfCommitment: userNonce.commitment,
            statechainCommitments: statechainCommitments,
            adaptorPublicKey: adaptorB,
            adaptorV2: true
        )

        #expect(shareV2A.count == 32)
        #expect(shareV1 != shareV2A)
        #expect(shareV2A != shareV2B)
    }

    @Test("Mainnet refuses plaintext http:// SSP endpoints, and SspAuthenticator coalesces concurrent sign-ins",
          .timeLimit(.minutes(1)))
    func sspTransportAndAuthHardening() async throws {
        let host = "ssp-coalesce-\(UUID().uuidString.lowercased()).example"
        let endpoint = StubSsp.endpoint(host: host, replies: [.json(#"{"data":{"ok":true}}"#)])
        let signer = try SparkSigner(
            mnemonic: "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about", account: 0
        )

        // Plaintext HTTP SSP is refused when allowsPlaintext == false (mainnet).
        do {
            _ = try await executeGraphQL(
                session: endpoint.session,
                url: "http://\(host)/graphql",
                token: nil,
                query: "{ ok }",
                variables: nil,
                allowsPlaintext: false
            )
            Issue.record("executeGraphQL allowed plaintext HTTP on mainnet")
        } catch SparkError.invalidArgument {}
        #expect(StubSsp.signIns(host) == 0)

        // Concurrent getToken calls coalesce into one challenge exchange.
        let authenticator = SspAuthenticator(clock: ServerClock(), allowsPlaintext: false)
        let tokens = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<6 {
                group.addTask {
                    try await authenticator.getToken(session: endpoint.session, sspURL: endpoint.url, signer: signer)
                }
            }
            var collected: [String] = []
            for try await token in group { collected.append(token) }
            return collected
        }
        #expect(Set(tokens) == ["session-1"])
        #expect(StubSsp.signIns(host) == 1)

        // Invalidating an older/different token does not evict the current cached session.
        await authenticator.invalidate(signer: signer, token: "stale-session")
        let stillCached = try await authenticator.getToken(session: endpoint.session, sspURL: endpoint.url, signer: signer)
        #expect(stillCached == "session-1")
        #expect(StubSsp.signIns(host) == 1)

        // Invalidating the actual current token triggers a fresh sign-in.
        await authenticator.invalidate(signer: signer, token: "session-1")
        let refreshed = try await authenticator.getToken(session: endpoint.session, sspURL: endpoint.url, signer: signer)
        #expect(refreshed == "session-2")
        #expect(StubSsp.signIns(host) == 2)

        // ISO-8601 parsing works with and without fractional seconds.
        #expect(parseISO8601Date("2099-01-01T00:00:00Z") != nil)
        #expect(parseISO8601Date("2099-01-01T00:00:00.123Z") != nil)

        // Transient TLS handshake failures retry; certificate validation failures never do.
        #expect(SspRetry.retryableErrors.contains(.secureConnectionFailed))
        #expect(!SspRetry.retryableErrors.contains(.serverCertificateUntrusted))
        #expect(!SspRetry.retryableErrors.contains(.serverCertificateHasBadDate))
        #expect(!SspRetry.retryableErrors.contains(.serverCertificateHasUnknownRoot))
    }

    @Test("AsyncSerialLock wakes cancelled waiters immediately without running their work or breaking the queue",
          .timeLimit(.minutes(1)))
    func asyncSerialLockCancellation() async throws {
        let lock = AsyncSerialLock()
        let releaseGate = AsyncStream<Void>.makeStream()
        let firstEntered = AsyncStream<Void>.makeStream()
        let ranCancelled = LockedFlag()

        let holder = Task {
            try await lock.run {
                firstEntered.continuation.yield()
                for await _ in releaseGate.stream { break }
            }
        }
        for await _ in firstEntered.stream { break }

        let waiter = Task {
            try await lock.run {
                ranCancelled.set()
            }
        }
        try await Task.sleep(for: .milliseconds(30))
        waiter.cancel()

        // Cancelled waiter must finish with CancellationError while holder still holds the lock.
        do {
            try await waiter.value
            Issue.record("cancelled waiter did not throw")
        } catch is CancellationError {}
        #expect(!ranCancelled.value)

        // Subsequent waiter still runs once holder releases.
        let next = Task {
            try await lock.run { 42 }
        }
        releaseGate.continuation.yield()
        releaseGate.continuation.finish()
        try await holder.value
        #expect(try await next.value == 42)
    }

    @Test("TokenTransferAttempts.resolve coalesces concurrent calls for the same idempotency key",
          .timeLimit(.minutes(1)))
    func tokenTransferAttemptsCoalescing() async throws {
        let attempts = TokenTransferAttempts()
        let request = TokenTransferAttempts.Request(
            tokenIdentifier: Data(repeating: 0x11, count: 32),
            amount: 100,
            receiverIdentityPublicKey: Data([0x02] + Array(repeating: 0x22, count: 32))
        )
        let otherRequest = TokenTransferAttempts.Request(
            tokenIdentifier: Data(repeating: 0x11, count: 32),
            amount: 200,
            receiverIdentityPublicKey: Data([0x02] + Array(repeating: 0x22, count: 32))
        )
        let builds = LockedCounter()

        let results = try await withThrowingTaskGroup(of: UInt64.self) { group in
            for _ in 0..<5 {
                group.addTask {
                    let attempt = try await attempts.resolve(key: "idem-1", request: request) {
                        let count = builds.increment()
                        try await Task.sleep(for: .milliseconds(50))
                        var partial = SparkToken_PartialTokenTransaction()
                        partial.version = UInt32(count)
                        return TokenTransferAttempts.Attempt(request: request, transaction: .v3(partial), spentOutputs: [])
                    }
                    if case .v3(let partial) = attempt.transaction {
                        return UInt64(partial.version)
                    }
                    return 0
                }
            }
            var versions: [UInt64] = []
            for try await version in group { versions.append(version) }
            return versions
        }

        #expect(builds.value == 1)
        #expect(Set(results) == [1])

        // Reusing the key for a different request is refused.
        do {
            _ = try await attempts.resolve(key: "idem-1", request: otherRequest) {
                Issue.record("build should not run for mismatched request")
                return TokenTransferAttempts.Attempt(
                    request: otherRequest, transaction: .v3(SparkToken_PartialTokenTransaction()), spentOutputs: []
                )
            }
            Issue.record("mismatched request was accepted")
        } catch SparkError.invalidArgument {}
    }

    @Test("Token output selection handles >1000 outputs, UInt128 overflow, token id reporting, and deterministic sorting")
    func tokenOutputSelectionAndOverflow() throws {
        func makeOutput(amount: UInt128, vout: UInt32, txByte: UInt8) -> SparkToken_OutputWithPreviousTransactionData {
            var output = SparkToken_OutputWithPreviousTransactionData()
            output.previousTransactionHash = Data(repeating: txByte, count: 32)
            output.previousTransactionVout = vout
            output.output.tokenAmount = encodeUInt128(amount)
            return output
        }

        // 1,200 outputs (> 2 * 500): 700 tiny (1 each) + 500 large (10 each).
        // Target 5,000 can only be met by picking all 500 large outputs without evicting them.
        var outputs: [SparkToken_OutputWithPreviousTransactionData] = []
        for idx in 0..<700 {
            outputs.append(makeOutput(amount: 1, vout: UInt32(idx), txByte: 0x01))
        }
        for idx in 0..<500 {
            outputs.append(makeOutput(amount: 10, vout: UInt32(idx), txByte: 0x02))
        }
        let selected = try SparkWallet.selectTokenOutputs(outputs, amount: 5_000, strategy: .smallFirst, tokenIdentifier: "btkn1test")
        #expect(selected.count == 500)
        #expect(selected.reduce(UInt128(0)) { $0 + decodeUInt128($1.output.tokenAmount) } == 5_000)

        // Insufficient balance reports the actual tokenIdentifier.
        do {
            _ = try SparkWallet.selectTokenOutputs(
                [makeOutput(amount: 5, vout: 0, txByte: 1)], amount: 10, strategy: .smallFirst, tokenIdentifier: "btkn1xyz"
            )
            Issue.record("expected insufficientTokenBalance")
        } catch SparkError.insufficientTokenBalance(let token, let need, let have) {
            #expect(token == "btkn1xyz")
            #expect(need == "10")
            #expect(have == "5")
        }

        // UInt128 overflow throws instead of trapping.
        #expect(throws: SparkError.self) {
            _ = try SparkWallet.selectTokenOutputs(
                [makeOutput(amount: UInt128.max, vout: 0, txByte: 1), makeOutput(amount: 1, vout: 1, txByte: 2)],
                amount: 10,
                strategy: .smallFirst
            )
        }

        // Deterministic sort breaks ties by previousTransactionHash when vout is equal.
        let outputA = makeOutput(amount: 1, vout: 0, txByte: 0x20)
        let outputB = makeOutput(amount: 1, vout: 0, txByte: 0x10)
        let expectedOrder = [outputB.previousTransactionHash, outputA.previousTransactionHash]
        #expect(SparkWallet.sortedSpentOutputs([outputA, outputB]).map(\.previousTransactionHash) == expectedOrder)
        #expect(SparkWallet.sortedSpentOutputs([outputB, outputA]).map(\.previousTransactionHash) == expectedOrder)
    }

    @Test("ByteReader rejects non-canonical Bitcoin CompactSize encodings")
    func canonicalCompactSize() throws {
        // 0xFD encoding value 1 (< 0xFD) is non-canonical.
        var nonCanonical16 = ByteReader(Data([0xFD, 0x01, 0x00]), context: "test")
        #expect(throws: SparkError.self) { _ = try nonCanonical16.readVarInt() }

        // 0xFE encoding value 0xFFFF (<= 0xFFFF) is non-canonical.
        var nonCanonical32 = ByteReader(Data([0xFE, 0xFF, 0xFF, 0x00, 0x00]), context: "test")
        #expect(throws: SparkError.self) { _ = try nonCanonical32.readVarInt() }

        // 0xFF encoding value 0xFFFF_FFFF (<= 0xFFFF_FFFF) is non-canonical.
        var nonCanonical64 = ByteReader(Data([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x00]), context: "test")
        #expect(throws: SparkError.self) { _ = try nonCanonical64.readVarInt() }

        // Minimal encodings at each boundary succeed.
        var min16 = ByteReader(Data([0xFD, 0xFD, 0x00]), context: "test")
        #expect(try min16.readVarInt() == 0xFD)
        var min32 = ByteReader(Data([0xFE, 0x00, 0x00, 0x01, 0x00]), context: "test")
        #expect(try min32.readVarInt() == 0x1_0000)
        var min64 = ByteReader(Data([0xFF, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00]), context: "test")
        #expect(try min64.readVarInt() == 0x1_0000_0000)
    }

    @Test("SparkConfig handles empty or single operator list safely and enforces HTTPS explorer URL on mainnet")
    func sparkConfigEdgeCases() async throws {
        let empty = SparkConfig(signingOperators: [])
        #expect(empty.coordinatorAddress.isEmpty)
        #expect(SparkConfig.defaultThreshold(operatorCount: 1) == 2)
        #expect(SparkConfig.defaultThreshold(operatorCount: 3) == 2)
        #expect(SparkConfig.defaultThreshold(operatorCount: 5) == 3)

        // Mainnet refuses plaintext http:// explorer URLs; https:// passes; regtest allows http://.
        let insecureMainnet = SparkConfig(network: .mainnet, explorerBaseURL: "http://mempool.space/api")
        #expect(throws: SparkError.self) { _ = try insecureMainnet.validatedExplorerBaseURL() }
        #expect(try SparkConfig(network: .mainnet, explorerBaseURL: "https://mempool.space/api").validatedExplorerBaseURL() == "https://mempool.space/api")
        #expect(try SparkConfig(network: .regtest, explorerBaseURL: "http://localhost:3000").validatedExplorerBaseURL() == "http://localhost:3000")

        let wallet = try SparkWallet(
            config: insecureMainnet,
            mnemonic: "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
        )
        do {
            _ = try await wallet.broadcastTransaction("02000000")
            Issue.record("broadcastTransaction allowed plaintext http:// explorer on mainnet")
        } catch SparkError.invalidArgument {}
        do {
            _ = try await wallet.getWatchtowerExitedLeaves()
            Issue.record("getWatchtowerExitedLeaves allowed plaintext http:// explorer on mainnet")
        } catch SparkError.invalidArgument {}
        await wallet.close()
    }

    @Test("TokenOutputLocks releases outputs on pre-RPC failure/cancellation without unlocking others")
    func tokenOutputLocksReleaseAndPreRpcCancel() async throws {
        func makeOutput(_ byte: UInt8) -> SparkToken_OutputWithPreviousTransactionData {
            var output = SparkToken_OutputWithPreviousTransactionData()
            output.previousTransactionHash = Data(repeating: byte, count: 32)
            output.previousTransactionVout = 0
            output.output.status = .available
            output.output.tokenAmount = encodeUInt128(10)
            return output
        }

        let locks = TokenOutputLocks(expiry: .seconds(30))
        let outA = makeOutput(0xAA)
        let outB = makeOutput(0xBB)
        let (pickedA, ownerA) = try locks.acquireWithOwner([outA, outB]) { available in
            #expect(available.count == 2)
            return [available[0]]
        }
        let (pickedB, ownerB) = try locks.acquireWithOwner([outA, outB]) { available in
            #expect(available.count == 1)
            return [available[0]]
        }
        #expect(pickedA.count == 1 && pickedB.count == 1)

        // Wrong owner token cannot unlock A; matching ownerA frees only outA; outB remains locked.
        locks.release(pickedA, ownerToken: ownerB)
        #expect(try locks.acquire([outA, outB]) { $0 }.isEmpty)

        locks.release(pickedA, ownerToken: ownerA)
        let reacquired = try locks.acquire([outA, outB]) { available in
            #expect(available.count == 1)
            #expect(available[0].previousTransactionHash == outA.previousTransactionHash)
            return available
        }
        #expect(reacquired.count == 1)

        // After expiry and re-acquisition by owner 2, a stale release by owner 1 leaves owner 2's lock intact.
        let shortLocks = TokenOutputLocks(expiry: .milliseconds(40))
        let (first, firstOwner) = try shortLocks.acquireWithOwner([outA]) { $0 }
        try await Task.sleep(for: .milliseconds(80))
        let (second, secondOwner) = try shortLocks.acquireWithOwner([outA]) { $0 }
        #expect(second.count == 1 && secondOwner != firstOwner)
        shortLocks.release(first, ownerToken: firstOwner)
        #expect(try shortLocks.acquire([outA]) { $0 }.isEmpty)
        shortLocks.release(second, ownerToken: secondOwner)
        #expect(try shortLocks.acquire([outA]) { $0 }.count == 1)

        // Pre-RPC failure (or cancellation before dispatch) in sendTokenTransaction releases its outputs.
        let wallet = try SparkWallet(
            config: SparkConfig(network: .regtest, signingOperators: []),
            mnemonic: "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
        )
        let (locked, lockedOwner) = try wallet.tokenOutputLocks.acquireWithOwner([outA]) { $0 }
        let draft = TokenTransactionDraft.v3(SparkToken_PartialTokenTransaction())
        do {
            _ = try await wallet.sendTokenTransaction(draft, spentOutputs: locked, idempotencyKey: nil, lockOwner: lockedOwner)
            Issue.record("empty partial token transaction succeeded")
        } catch {}
        // Output was released because failure happened before RPC dispatch.
        let (availableAfterFailure, failureOwner) = try wallet.tokenOutputLocks.acquireWithOwner([outA]) { $0 }
        #expect(availableAfterFailure.count == 1)

        // A cancelled task entering sendTokenTransaction releases its outputs before RPC dispatch.
        let cancelledTask = Task {
            while !Task.isCancelled { await Task.yield() }
            return try await wallet.sendTokenTransaction(
                draft, spentOutputs: availableAfterFailure, idempotencyKey: nil, lockOwner: failureOwner
            )
        }
        cancelledTask.cancel()
        do {
            _ = try await cancelledTask.value
            Issue.record("cancelled sendTokenTransaction succeeded")
        } catch is CancellationError {}
        let availableAfterCancel = try wallet.tokenOutputLocks.acquire([outA]) { $0 }
        #expect(availableAfterCancel.count == 1)
        await wallet.close()
    }

    @Test("renewExhaustedLeaves serializes on spendLock", .timeLimit(.minutes(1)))
    func renewExhaustedLeavesUsesSpendLock() async throws {
        let wallet = try SparkWallet(
            config: SparkConfig(network: .regtest, signingOperators: []),
            mnemonic: "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
        )
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let renewStarted = LockedFlag()

        let holder = Task {
            try await wallet.spendLock.run {
                entered.continuation.yield()
                for await _ in release.stream { break }
            }
        }
        for await _ in entered.stream { break }

        let renewer = Task {
            _ = try? await wallet.renewExhaustedLeaves()
            renewStarted.set()
        }
        try await Task.sleep(for: .milliseconds(40))
        // While spendLock is held, renewExhaustedLeaves cannot proceed or complete.
        #expect(!renewStarted.value)

        renewer.cancel()
        release.continuation.yield()
        release.continuation.finish()
        try await holder.value
        await renewer.value
        await wallet.close()
    }

    @Test("SwapService sets adaptorV2 = true on InitiateSwapPrimaryTransferRequest", .timeLimit(.minutes(1)))
    func swapServiceSendsAdaptorV2OnInitiateSwapPrimaryTransfer() async throws {
        let coordinator = FakeOperatorState { _ in false }
        let participant = FakeOperatorState { _ in false }
        try await withFakeOperators([coordinator, participant]) { wallet in
            func makeTx(_ tag: UInt8) -> Data {
                RawTransaction(
                    version: 2,
                    inputs: [RawTransaction.Input(previousTxid: Data(repeating: tag, count: 32), previousIndex: 0, sequence: (1 << 30) | 2000)],
                    outputs: [RawTransaction.Output(value: 1_000, scriptPubKey: Data([0x51, 0x20]) + Data(repeating: tag, count: 32))],
                    locktime: 0,
                    hasWitnessSerialization: false
                ).serialized(includeWitness: true)
            }
            let verifyingKey = try getPublicKeyBytes(privateKeyBytes: Data(repeating: 0x33, count: 32), compressed: true)
            var node = Spark_TreeNode()
            node.id = "leaf-swap-v2"
            node.treeID = "tree-1"
            node.value = 1_000
            node.status = "AVAILABLE"
            node.verifyingPublicKey = verifyingKey
            node.nodeTx = makeTx(0x33)
            node.refundTx = makeTx(0x44)
            let leaf = SparkLeaf(id: "leaf-swap-v2", treeID: "tree-1", valueSats: 1_000, status: "AVAILABLE", node: node)

            do {
                _ = try await wallet.processSwapBatch(leaves: [leaf], targetAmounts: [500])
                Issue.record("expected fake operator abort")
            } catch {}

            let recorded = await coordinator.swapPrimaryTransferRequests
            #expect(recorded.count == 1)
            let req = try #require(recorded.first)
            #expect(req.adaptorPublicKeys.adaptorV2 == true)
            #expect(req.adaptorPublicKeys.adaptorPublicKey.count == 33)
            #expect(req.transfer.transferPackage.leavesToSend.count == 1)
            #expect(req.transfer.transferPackage.leavesToSend[0].userSignature.count == 32)
        }
    }
}
