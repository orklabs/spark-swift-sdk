import CryptoKit
import Foundation
import GRPCCore
import SparkFrostBindings
import Testing
@testable import SparkSDK

@Suite("Watchtower recovery through the wallet")
struct WatchtowerRecoveryWalletTests {
    let fixtures: RecoveryFixtures

    init() throws {
        fixtures = try RecoveryFixtures()
    }

    /// A watchtower-exited leaf of `wallet`'s and the ancestor whose exit left 3000 sats paying
    /// the leaf key, as an id query with parents returns them.
    func strandedLeaf(of wallet: SparkWallet) throws -> (nodes: [Spark_TreeNode], exitTx: RawTransaction) {
        let exitTx = try fixtures.directTx(paying: fixtures.leafScript, 3000, salt: 43)
        var leaf = fixtures.node(
            "exited-leaf", status: .watchtowerExited,
            directTx: try fixtures.directTx(paying: fixtures.leafScript, 900, salt: 44),
            refundTx: Data([0x02]), owner: wallet.signer.identityPublicKey
        )
        leaf.ownerSigningPublicKey = try wallet.signer.deriveLeafSigningKeyPair(leaf.id).publicKey
        return (RecoveryFixtures.chain(leaf, fixtures.node("exited-ancestor", directTx: exitTx)), exitTx)
    }

    func recover(
        _ wallet: SparkWallet,
        leafId: String = "exited-leaf",
        recoveryTxid: String? = nil,
        destination: String? = nil,
        satsPerVbyte: UInt64 = 2
    ) async throws -> String {
        try await wallet.recoverWatchtowerExitedLeaf(
            leafId: leafId, recoveryTxid: recoveryTxid, outputIndex: nil,
            destinationAddress: try destination ?? BitcoinAddress.p2trAddress(scriptPubKey: fixtures.otherScript, network: .regtest),
            satsPerVbyte: satsPerVbyte, chain: FakeChain()
        )
    }

    @Test("lists the wallet's stranded leaves from an owner query with parents")
    func listsThroughTheOperators() async throws {
        let state = FakeOperatorState { _ in false }
        try await withFakeOperator(state) { wallet in
            let (nodes, exitTx) = try strandedLeaf(of: wallet)
            let available = fixtures.node(
                "available-leaf", status: .available, refundTx: Data([0x02]), owner: wallet.signer.identityPublicKey
            )
            await state.setNodes(nodes + [available])

            let listed = try await wallet.watchtowerExitedLeaves(chain: FakeChain())

            #expect(listed == [WatchtowerExitedLeaf(
                leafId: "exited-leaf", status: .watchtowerExited, valueSats: 1000,
                recovery: .init(txid: exitTx.txidHex, outputIndex: 0, valueSats: 3000)
            )])
            let query = try #require(await state.nodeQueries.last)
            #expect(query.ownerIdentityPubkey == wallet.signer.identityPublicKey)
            #expect(query.includeParents)
            #expect(query.statuses == [.watchtowerExited, .watchtowerExitRecovered, .onChain])
            #expect(query.network == .regtest)
        }
    }

    @Test("asks the operators to co-sign a sweep of the recorded output, authorised by the identity key")
    func recoveryRequest() async throws {
        let state = FakeOperatorState { _ in false }
        try await withFakeOperator(state) { wallet in
            let (nodes, exitTx) = try strandedLeaf(of: wallet)
            await state.setNodes(nodes)

            await #expect(throws: RPCError.self) {
                _ = try await recover(wallet)
            }

            let query = try #require(await state.nodeQueries.last)
            #expect(query.nodeIds.nodeIds == ["exited-leaf"])
            #expect(query.includeParents)
            let requests = await state.watchtowerRecoveries
            #expect(requests.count == 1)
            let request = try #require(requests.first)
            #expect(request.leafID == "exited-leaf")
            let job = request.recoveryTxSigningJob
            // 3000 sats less 2 sat/vB on 194 vB, to the destination, from the ancestor's output.
            #expect(try RawTransaction.parse(job.rawTx) == RawTransaction(
                version: 3,
                inputs: [RawTransaction.Input(previousTxid: exitTx.txid, previousIndex: 0)],
                outputs: [RawTransaction.Output(value: 3000 - 2 * 194, scriptPubKey: fixtures.otherScript)],
                locktime: 0,
                hasWitnessSerialization: false
            ))
            #expect(job.signingPublicKey == (try wallet.signer.deriveLeafSigningKeyPair("exited-leaf").publicKey))
            #expect(job.signingNonceCommitment.hiding.count == 33)
            #expect(job.signingNonceCommitment.binding.count == 33)
            let sighash = try computeMultiInputSighashUniffi(
                tx: job.rawTx, inputIndex: 0, prevOutScripts: [fixtures.leafScript], prevOutValues: [3000]
            )
            let statement = WatchtowerRecovery.statement(network: "REGTEST", leafId: "exited-leaf", sighash: sighash)
            #expect(TransferLeafVerifier.verifyECDSA(
                signature: request.userSignature,
                digest: Data(SHA256.hash(data: statement)),
                compressedPublicKey: wallet.signer.identityPublicKey
            ))
        }
    }

    @Test("refuses a signature under a verifying key the output does not pay")
    func refusesAnotherVerifyingKey() async throws {
        let state = FakeOperatorState { _ in false }
        try await withFakeOperator(state) { wallet in
            await state.setNodes(try strandedLeaf(of: wallet).nodes)
            await state.setWatchtowerRecoveryAnswer(.with { $0.verifyingKey = fixtures.otherKey })

            let error = await #expect(throws: SparkError.self) {
                _ = try await recover(wallet)
            }

            guard case .untrustedResponse? = error else {
                Issue.record("expected untrustedResponse, got \(String(describing: error))")
                return
            }
        }
    }

    @Test("refuses a leaf the operators record under another signing key, before asking them to sign")
    func refusesAnotherSigningKey() async throws {
        let state = FakeOperatorState { _ in false }
        try await withFakeOperator(state) { wallet in
            var nodes = try strandedLeaf(of: wallet).nodes
            nodes[0].ownerSigningPublicKey = fixtures.otherKey
            await state.setNodes(nodes)

            let error = await #expect(throws: SparkError.self) {
                _ = try await recover(wallet)
            }

            if case .untrustedResponse? = error {} else {
                Issue.record("expected untrustedResponse, got \(String(describing: error))")
            }
            #expect(await state.watchtowerRecoveries.isEmpty)
        }
    }

    @Test("refuses a fee rate outside 1 to 150, a silent payment address and a malformed txid unasked")
    func refusesBadArguments() async throws {
        let state = FakeOperatorState { _ in false }
        try await withFakeOperator(state) { wallet in
            await state.setNodes(try strandedLeaf(of: wallet).nodes)

            for rate: UInt64 in [0, 151] {
                let error = await #expect(throws: SparkError.self) { _ = try await recover(wallet, satsPerVbyte: rate) }
                if case .invalidArgument? = error {} else { Issue.record("rate \(rate): \(String(describing: error))") }
            }
            let silent = await #expect(throws: SparkError.self) {
                _ = try await recover(wallet, destination: "sprt1qqw508d6qejxtdg4y5r3zarvary0c5xw7kz")
            }
            if case .invalidAddress? = silent {} else { Issue.record("silent payment: \(String(describing: silent))") }
            let malformed = await #expect(throws: SparkError.self) { _ = try await recover(wallet, recoveryTxid: "not-a-txid") }
            if case .invalidArgument? = malformed {} else { Issue.record("txid: \(String(describing: malformed))") }

            #expect(await state.nodeQueries.isEmpty)
        }
    }

    @Test("refuses a fee that leaves nothing, an unknown leaf and a txid holding none of the leaf's output")
    func refusesWhatCannotBeRecovered() async throws {
        let state = FakeOperatorState { _ in false }
        try await withFakeOperator(state) { wallet in
            await state.setNodes(try strandedLeaf(of: wallet).nodes)

            // 16 sat/vB on 194 vB is 3104 sats, more than the 3000-sat output.
            let tooDear = await #expect(throws: SparkError.self) { _ = try await recover(wallet, satsPerVbyte: 16) }
            let unknown = await #expect(throws: SparkError.self) { _ = try await recover(wallet, leafId: "missing") }
            let elsewhere = await #expect(throws: SparkError.self) {
                _ = try await recover(wallet, recoveryTxid: String(repeating: "ff", count: 32))
            }

            for error in [tooDear, unknown, elsewhere] {
                if case .invalidArgument? = error {} else { Issue.record("expected invalidArgument, got \(String(describing: error))") }
            }
            #expect(await state.watchtowerRecoveries.isEmpty)
        }
    }
}
