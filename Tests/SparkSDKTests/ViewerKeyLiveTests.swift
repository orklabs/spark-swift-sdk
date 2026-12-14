import Foundation
import Testing
import secp256k1
@testable import SparkSDK

/// Changes wallet A's settings on mainnet: grants a viewer key nobody holds, then revokes it.
/// Moves no sats.
@Suite("Viewer key live", .enabled(if: TestConfig.hasIntegrationCredentials))
struct ViewerKeyLiveTests {

    @Test("Should grant and revoke a viewer key, leaving privacy as it was")
    func grantAndRevoke() async throws {
        let wallet = try await makeWallet(walletAMnemonic)
        defer { Task { await wallet.close() } }

        let before = try await wallet.getWalletSettings()
        // A grant already there would be replaced, then revoked: stop first.
        try #require(before.viewerIdentityPublicKey == nil)
        let viewerKey = Data(try secp256k1.Signing.PrivateKey().publicKey.dataRepresentation).hexString

        let granted: WalletSettings
        do {
            granted = try await wallet.setViewerIdentityPublicKey(viewerKey)
        } catch {
            // The grant may have taken although its answer did not show it.
            _ = try? await wallet.clearViewerIdentityPublicKey()
            throw error
        }
        #expect(granted.viewerIdentityPublicKey == viewerKey)
        #expect(granted.privateEnabled == before.privateEnabled)
        #expect(try await wallet.getWalletSettings().viewerIdentityPublicKey == viewerKey)

        let revoked = try await wallet.clearViewerIdentityPublicKey()
        #expect(revoked.viewerIdentityPublicKey == nil)
        #expect(revoked.privateEnabled == before.privateEnabled)
        #expect(try await wallet.getWalletSettings().viewerIdentityPublicKey == nil)
    }
}
