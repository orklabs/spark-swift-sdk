import Foundation

// What reflection shows of the types that hold secrets. `dump`, `String(reflecting:)`, `print` of
// a struct and any logger built on `Mirror` walk stored properties, and `Data` under 64 bytes
// reflects its bytes: without these, `dump(wallet)` printed every derived private key and chain
// code, the account key included. A wallet and a signer show their identity public key only, as
// the reference SDK serialises them since 0.17.0; the FFI types show their public parts.

extension SparkWallet: CustomReflectable, CustomStringConvertible {
    public var customMirror: Mirror {
        Mirror(self, children: ["identityPublicKey": identityPublicKeyHex], displayStyle: .class)
    }

    public var description: String {
        "SparkWallet(identityPublicKey: \(identityPublicKeyHex))"
    }
}

extension SparkSigner: CustomReflectable, CustomStringConvertible {
    public var customMirror: Mirror {
        Mirror(self, children: ["identityPublicKey": identityPublicKey.hexString], displayStyle: .class)
    }

    public var description: String {
        "SparkSigner(identityPublicKey: \(identityPublicKey.hexString))"
    }
}

extension KeyDerivation: CustomReflectable {
    var customMirror: Mirror {
        Mirror(self, children: ["identityPublicKey": identityPublicKey.hexString], displayStyle: .class)
    }
}

extension DerivedKey: CustomReflectable {
    var customMirror: Mirror {
        Mirror(self, children: ["publicKey": publicKeyData.hexString], displayStyle: .struct)
    }
}
