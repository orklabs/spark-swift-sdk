import Foundation
import GRPCCore
import secp256k1

extension SparkWallet {

    /// Enable or disable privacy mode.
    /// When enabled, transaction history becomes invisible from public endpoints and block explorers.
    /// A viewer key granted with `setViewerIdentityPublicKey(_:)` can still read it.
    public func setPrivacyEnabled(_ enabled: Bool) async throws -> WalletSettings {
        var request = Spark_UpdateWalletSettingRequest()
        request.privateEnabled = enabled
        return WalletSettings(try await updateWalletSetting(request))
    }

    /// Query current wallet settings: privacy mode, and the viewer key granted, if any.
    public func getWalletSettings() async throws -> WalletSettings {
        let client = try await getCoordinatorClient()
        let metadata = try await getAuthMetadata(for: config.coordinatorAddress)

        let response = try await client.query_wallet_setting(
            request: ClientRequest(message: Spark_QueryWalletSettingRequest(), metadata: metadata)
        )
        return WalletSettings(response.walletSetting)
    }

    /// Grants the wallet whose identity public key is `viewerIdentityPublicKey` read-only access
    /// to this one: it can read the balance and transfers even with privacy enabled, and spend
    /// nothing. One key holds the grant at a time, so a new grant replaces the last. Privacy is
    /// left as it is.
    ///
    /// The operators accept any key, and a viewer that does not authenticate as it reads a
    /// balance of zero rather than an error. Derive the key from the viewer's mnemonic with
    /// `viewerIdentityPublicKey(mnemonic:network:account:)`: it is the HD identity key, not the
    /// public key of the seed.
    ///
    /// - Parameter viewerIdentityPublicKey: The viewer's 33-byte compressed secp256k1 identity
    ///   public key, as 66 hex digits.
    /// - Throws: `SparkError.invalidArgument` for any other key, before anything is sent.
    ///   `SparkError.invalidResponse` when the coordinator's settings do not then carry the key,
    ///   as from an operator that ignores the setting.
    public func setViewerIdentityPublicKey(_ viewerIdentityPublicKey: String) async throws -> WalletSettings {
        let key = try Self.viewerKey(viewerIdentityPublicKey)
        var request = Spark_UpdateWalletSettingRequest()
        request.setMasterIdentityPublicKey = key
        let setting = try await updateWalletSetting(request)
        guard setting.masterIdentityPublicKey == key else {
            throw SparkError.invalidResponse(
                "the coordinator's settings do not carry the viewer key granted, so the grant may not have taken: "
                    + (setting.masterIdentityPublicKey.isEmpty
                        ? "they carry none" : "they carry \(setting.masterIdentityPublicKey.hexString)")
            )
        }
        return WalletSettings(setting)
    }

    /// Revokes the read-only access `setViewerIdentityPublicKey(_:)` granted. Privacy is left as
    /// it is.
    ///
    /// - Throws: `SparkError.invalidResponse` when the coordinator's settings still carry a
    ///   viewer key, as from an operator that ignores the setting.
    public func clearViewerIdentityPublicKey() async throws -> WalletSettings {
        var request = Spark_UpdateWalletSettingRequest()
        request.clearMasterIdentityPublicKey_p = true
        let setting = try await updateWalletSetting(request)
        guard setting.masterIdentityPublicKey.isEmpty else {
            throw SparkError.invalidResponse(
                "the coordinator's settings still carry viewer key \(setting.masterIdentityPublicKey.hexString), "
                    + "so the revocation may not have taken"
            )
        }
        return WalletSettings(setting)
    }

    /// The identity public key the wallet of `mnemonic` authenticates as, in lower-case hex: the
    /// key to grant with `setViewerIdentityPublicKey(_:)` for a viewer that holds the mnemonic.
    ///
    /// It is derived at `m/8797555'/account'/0'`, so it is not the public key of the seed. The
    /// account defaults as for `SparkWallet(config:mnemonic:)` and the reference SDK's read-only
    /// client: 1 on mainnet, 0 on regtest. The operators accept a key derived otherwise, and the
    /// viewer then reads nothing.
    ///
    /// - Throws: `SparkError.invalidMnemonic` for a phrase that fails BIP-39 validation;
    ///   `SparkError.invalidArgument` for an account outside 0 to 2^31-1.
    public static func viewerIdentityPublicKey(mnemonic: String, network: SparkNetwork, account: Int? = nil) throws -> String {
        try KeyDerivation(mnemonic: mnemonic, account: account ?? defaultAccount(for: network)).identityPublicKey.hexString
    }

    /// The identity public key the wallet of a BIP-32 `seed` (16 to 64 bytes, as BIP-39 makes
    /// from a mnemonic) authenticates as, in lower-case hex, derived as
    /// `viewerIdentityPublicKey(mnemonic:network:account:)` derives it.
    public static func viewerIdentityPublicKey(seed: Data, network: SparkNetwork, account: Int? = nil) throws -> String {
        try KeyDerivation(seed: seed, account: account ?? defaultAccount(for: network)).identityPublicKey.hexString
    }

    /// The account a wallet uses on `network` when none is given, as in the reference SDK.
    static func defaultAccount(for network: SparkNetwork) -> Int {
        network == .mainnet ? 1 : 0
    }

    /// A viewer identity public key: 66 hex digits of a compressed secp256k1 point.
    static func viewerKey(_ hex: String) throws -> Data {
        let isHexDigit: (UInt8) -> Bool = { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
        guard hex.utf8.count == 66, hex.utf8.allSatisfy(isHexDigit), let key = Data(hexString: hex),
              key.first == 0x02 || key.first == 0x03,
              (try? secp256k1.Signing.PublicKey(dataRepresentation: key, format: .compressed)) != nil else {
            throw SparkError.invalidArgument(
                "viewerIdentityPublicKey must be a compressed secp256k1 public key as 66 hex digits"
            )
        }
        return key
    }

    private func updateWalletSetting(_ request: Spark_UpdateWalletSettingRequest) async throws -> Spark_WalletSetting {
        let client = try await getCoordinatorClient()
        let metadata = try await getAuthMetadata(for: config.coordinatorAddress)
        return try await client.update_wallet_setting(
            request: ClientRequest(message: request, metadata: metadata)
        ).walletSetting
    }
}

extension WalletSettings {
    init(_ setting: Spark_WalletSetting) {
        self.init(
            privateEnabled: setting.privateEnabled,
            ownerIdentityPublicKey: setting.ownerIdentityPublicKey.hexString,
            viewerIdentityPublicKey: setting.masterIdentityPublicKey.isEmpty ? nil : setting.masterIdentityPublicKey.hexString
        )
    }
}
