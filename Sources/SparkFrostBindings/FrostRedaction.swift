import Foundation

// Keep secret bytes in UniFFI structs out of `dump`, `String(reflecting:)`, and Mirror loggers.

private extension Data {
    var frostHexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}

extension KeyPackage: CustomReflectable {
    public var customMirror: Mirror {
        Mirror(self, children: ["publicKey": publicKey.frostHexString, "verifyingKey": verifyingKey.frostHexString], displayStyle: .struct)
    }
}

extension SigningNonce: CustomReflectable {
    public var customMirror: Mirror {
        Mirror(self, children: [:], displayStyle: .struct)
    }
}

extension AdaptorSignatureResult: CustomReflectable {
    public var customMirror: Mirror {
        Mirror(self, children: [:], displayStyle: .struct)
    }
}

extension SecretShareResult: CustomReflectable {
    public var customMirror: Mirror {
        Mirror(self, children: ["threshold": threshold, "index": index], displayStyle: .struct)
    }
}

extension VerifiableSecretShareResult: CustomReflectable {
    public var customMirror: Mirror {
        Mirror(self, children: ["threshold": threshold, "index": index], displayStyle: .struct)
    }
}
