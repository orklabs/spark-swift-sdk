import Foundation
import Testing
@testable import SparkSDK

/// Granting read-only access with a viewer identity key, against a local operator stand-in, and
/// deriving the key to grant.
@Suite("Viewer key")
struct ViewerKeyTests {
    static let mnemonic = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
    /// The mnemonic's identity keys at m/8797555'/0'/0' and m/8797555'/1'/0', computed apart from
    /// the SDK: BIP-32 in Python over the BIP-39 seed 5eb00bbd…e38e4.
    static let account0 = "02698b27ac308b275671b3ca25436346469d04a5bba578ae39feba1d65897a6abc"
    static let account1 = "0281363910b0dc0015a4a25e758da30f0e28388ea5252c0e3713936f2d4ef7d3d5"
    /// The reference SDK's test seed, 32 bytes of 0x09: its identity key at m/8797555'/0'/0', and
    /// the public key of the seed itself, which is not the viewer key.
    static let seedNineKey = "035fdb16a85b373020992f335cb91fb4efdbce763f9c2f5f1bc1058767424a7da9"
    static let seedNineOwnKey = "0256b328b30c8bf5839e24058747879408bdb36241dc9c2e7c619faa12b2920967"

    static func isInvalidResponse(_ error: any Swift.Error) -> Bool {
        if case SparkError.invalidResponse = error { return true }
        return false
    }

    static func isInvalidArgument(_ error: any Swift.Error) -> Bool {
        if case SparkError.invalidArgument = error { return true }
        return false
    }

    @Test("A grant sends the key alone, a revocation the clear arm alone, and privacy leaves the key be",
          .timeLimit(.minutes(1)))
    func grantAndRevoke() async throws {
        let state = FakeOperatorState { _ in false }
        let key = try #require(Data(hexString: Self.account1))
        try await withFakeOperator(state) { wallet in
            let granted = try await wallet.setViewerIdentityPublicKey(Self.account1.uppercased())
            #expect(granted.viewerIdentityPublicKey == Self.account1)
            #expect(try await wallet.getWalletSettings().viewerIdentityPublicKey == Self.account1)

            let privacy = try await wallet.setPrivacyEnabled(true)
            #expect(privacy.privateEnabled)
            #expect(privacy.viewerIdentityPublicKey == Self.account1)

            let revoked = try await wallet.clearViewerIdentityPublicKey()
            #expect(revoked.viewerIdentityPublicKey == nil)
            #expect(revoked.privateEnabled)
        }
        let updates = await state.walletSetting.updates
        try #require(updates.count == 3)
        #expect(updates[0].masterIdentityPublicKey == .setMasterIdentityPublicKey(key))
        #expect(!updates[0].hasPrivateEnabled)
        #expect(updates[1].masterIdentityPublicKey == nil)
        #expect(updates[1].hasPrivateEnabled && updates[1].privateEnabled)
        #expect(updates[2].masterIdentityPublicKey == .clearMasterIdentityPublicKey_p(true))
        #expect(!updates[2].hasPrivateEnabled)
    }

    @Test("A key that is not a compressed point as 66 hex digits is refused before anything is sent",
          .timeLimit(.minutes(1)))
    func refusedKeys() async throws {
        let offCurve = "02" + String(repeating: "0", count: 62) + "05"
        let uncompressedPrefix = "04" + Self.account1.dropFirst(2)
        let keys = [
            "", "deadbeef", "0x" + Self.account1, " " + Self.account1, Self.account1 + "00",
            String(Self.account1.dropLast()) + "g", "+" + Self.account1.dropFirst(), "０" + Self.account1.dropFirst(),
            uncompressedPrefix, offCurve,
        ]
        let state = FakeOperatorState { _ in false }
        try await withFakeOperator(state) { wallet in
            for key in keys {
                await #expect(performing: { _ = try await wallet.setViewerIdentityPublicKey(key) },
                              throws: Self.isInvalidArgument)
            }
        }
        #expect(await state.walletSetting.updates.isEmpty)
    }

    @Test("A grant or revocation the coordinator's settings do not show is reported, not taken as done",
          .timeLimit(.minutes(1)))
    func unconfirmedChanges() async throws {
        let state = FakeOperatorState { _ in false }
        await state.walletSetting.ignoreViewerKey()
        try await withFakeOperator(state) { wallet in
            await #expect(performing: { _ = try await wallet.setViewerIdentityPublicKey(Self.account1) },
                          throws: Self.isInvalidResponse)
            var earlier = Spark_WalletSetting()
            earlier.masterIdentityPublicKey = try #require(Data(hexString: Self.account0))
            await state.walletSetting.set(earlier)
            await #expect(performing: { _ = try await wallet.setViewerIdentityPublicKey(Self.account1) },
                          throws: Self.isInvalidResponse)
            await #expect(performing: { _ = try await wallet.clearViewerIdentityPublicKey() },
                          throws: Self.isInvalidResponse)
        }
        #expect(await state.walletSetting.updates.count == 3)
    }

    @Test("The key to grant is the HD identity key: account 1 on mainnet and 0 on regtest unless given")
    func derivation() throws {
        #expect(try SparkWallet.viewerIdentityPublicKey(mnemonic: Self.mnemonic, network: .mainnet) == Self.account1)
        #expect(try SparkWallet.viewerIdentityPublicKey(mnemonic: Self.mnemonic, network: .regtest) == Self.account0)
        #expect(try SparkWallet.viewerIdentityPublicKey(mnemonic: Self.mnemonic, network: .mainnet, account: 0) == Self.account0)
        #expect(try SparkWallet.viewerIdentityPublicKey(mnemonic: Self.mnemonic, network: .regtest, account: 1) == Self.account1)

        let seed = try KeyDerivation.mnemonicToSeed(Self.mnemonic, passphrase: "")
        #expect(try SparkWallet.viewerIdentityPublicKey(seed: seed, network: .mainnet) == Self.account1)
        let nine = try SparkWallet.viewerIdentityPublicKey(seed: Data(repeating: 9, count: 32), network: .regtest)
        #expect(nine == Self.seedNineKey)
        #expect(nine != Self.seedNineOwnKey)

        // A wallet opened from the mnemonic with the same defaults authenticates as the key.
        let wallet = try SparkWallet(config: SparkConfig(network: .mainnet), mnemonic: Self.mnemonic)
        #expect(wallet.identityPublicKeyHex == Self.account1)
    }

    @Test("A mnemonic that fails BIP-39, a seed outside 16 to 64 bytes or an account outside 0 to 2^31-1 is refused")
    func derivationRefusals() {
        #expect(performing: {
            _ = try SparkWallet.viewerIdentityPublicKey(mnemonic: "abandon abandon abandon", network: .mainnet)
        }, throws: { error in
            if case SparkError.invalidMnemonic = error { return true }
            return false
        })
        for seed in [Data(repeating: 1, count: 15), Data(repeating: 1, count: 65)] {
            #expect(performing: { _ = try SparkWallet.viewerIdentityPublicKey(seed: seed, network: .mainnet) },
                    throws: Self.isInvalidArgument)
        }
        for account in [-1, 1 << 31] {
            #expect(performing: {
                _ = try SparkWallet.viewerIdentityPublicKey(mnemonic: Self.mnemonic, network: .mainnet, account: account)
            }, throws: Self.isInvalidArgument)
            #expect(performing: {
                _ = try SparkWallet.viewerIdentityPublicKey(seed: Data(repeating: 1, count: 32), network: .mainnet, account: account)
            }, throws: Self.isInvalidArgument)
        }
    }
}
