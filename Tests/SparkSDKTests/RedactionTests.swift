import Foundation
import SparkFrostBindings
import Testing
@testable import SparkSDK

/// `dump`, `print` and `String(reflecting:)` must not show key material: they walk stored
/// properties, and `Data` under 64 bytes reflects its bytes, one decimal line each.
@Suite("Secret redaction")
struct RedactionTests {
    static let mnemonic = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"

    /// The value as `dump`, `print` and `String(reflecting:)` render it.
    private static func renderings(_ value: Any) -> [String] {
        var dumped = ""
        dump(value, to: &dumped)
        return [dumped, String(describing: value), String(reflecting: value)]
    }

    /// Whether `text` shows `secret`: as hex, or as `dump` prints a `Data`'s bytes.
    private static func shows(_ secret: Data, in text: String) -> Bool {
        let lines = Set(text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) })
        let byteLines = secret.map { "- \($0)" }
        return text.lowercased().contains(secret.hexString.lowercased())
            || (text.contains("pointer:") && byteLines.allSatisfy(lines.contains))
    }

    @Test("A wallet and a signer show their identity public key and nothing else")
    func walletAndSigner() async throws {
        let wallet = try SparkWallet(mnemonic: Self.mnemonic, account: 0)
        let keys = try KeyDerivation(mnemonic: Self.mnemonic, account: 0)
        let signer = try SparkSigner(mnemonic: Self.mnemonic, account: 0)
        let account = try wallet.exportAccountKey()
        let secrets = [
            Data(account.prefix(32)), Data(account.suffix(32)),
            keys.identityPrivateKey, keys.accountKeyData, keys.accountChainCodeData,
            try signer.deriveStaticDepositKey(0), try signer.generatePreimage("transfer"),
        ]
        let identity = wallet.identityPublicKeyHex
        for value in [wallet, signer, keys] as [Any] {
            let renderings = Self.renderings(value)
            #expect(renderings[0].contains(identity), "the dump of \(type(of: value)) names no identity key")
            for text in renderings {
                #expect(!text.contains("pointer:"), "\(type(of: value)) reflects raw bytes: \(text)")
                for secret in secrets {
                    #expect(!Self.shows(secret, in: text), "\(type(of: value)) shows a secret: \(text)")
                }
            }
        }
        #expect("\(wallet)" == "SparkWallet(identityPublicKey: \(identity))")
        #expect("\(signer)" == "SparkSigner(identityPublicKey: \(identity))")
        await wallet.close()
    }

    @Test("Key packages, nonces, adaptor keys and secret shares show none of their secrets")
    func ffiSecrets() {
        let secret = Data(repeating: 0xAB, count: 32)
        let point2 = Data(repeating: 0x02, count: 33)
        let point3 = Data(repeating: 0x03, count: 33)
        let nonce = SigningNonce(hiding: secret, binding: secret)
        let package = KeyPackage(secretKey: secret, publicKey: point2, verifyingKey: point3)
        let values: [Any] = [
            package,
            nonce,
            NonceResult(nonce: nonce, commitment: SigningCommitment(hiding: point2, binding: point3)),
            AdaptorSignatureResult(signature: Data(repeating: 0x04, count: 64), adaptorPrivateKey: secret),
            SecretShareResult(threshold: 2, index: 1, share: secret),
            VerifiableSecretShareResult(threshold: 2, index: 1, share: secret, proofs: [Data(repeating: 0x05, count: 33)]),
            DerivedKey(privateKeyData: secret, publicKeyData: point2),
        ]
        for value in values {
            for text in Self.renderings(value) {
                #expect(!Self.shows(secret, in: text), "\(type(of: value)) shows its secret: \(text)")
                #expect(!text.contains("- 171"), "\(type(of: value)) shows a secret byte: \(text)")
            }
        }
        // The public parts stay visible.
        #expect(String(describing: package).contains(point2.hexString))
        #expect(String(describing: package).contains(point3.hexString))
    }
}
