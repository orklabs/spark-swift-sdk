import Foundation
import CryptoKit
import secp256k1

extension Data {
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }

    init?(hexString: String) {
        let hex = hexString.hasPrefix("0x") ? String(hexString.dropFirst(2)) : hexString
        guard hex.count % 2 == 0 else { return nil }
        var data = Data(capacity: hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let nextIndex = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<nextIndex], radix: 16) else { return nil }
            data.append(byte)
            index = nextIndex
        }
        self = data
    }
}

extension Date {
    var unixTimestamp: Int64 {
        Int64(timeIntervalSince1970)
    }
}

extension Int64 {
    /// Every bitcoin there will ever be, in sats.
    static let maxSupplySats: Int64 = 21_000_000 * 100_000_000

    /// A sats amount an operator, the SSP or a block explorer reported, capped at the bitcoin
    /// supply: `Int64(value)` traps on 2^63 and above, so a hostile or corrupt response would
    /// crash the app, and a cap this low keeps sums of such amounts far from overflowing.
    init(reportedSats value: UInt64) {
        self = Int64(Swift.min(value, UInt64(Int64.maxSupplySats)))
    }
}

// MARK: - BIP-340 Tagged Hash (matching TS SDK's hashstructure.ts)

struct SparkHasher {
    private var data: Data

    init(tag: [String]) {
        // Serialize the tag: for each component, 8-byte BE length + UTF-8 bytes
        var tagData = Data()
        for component in tag {
            let componentBytes = Data(component.utf8)
            var length = UInt64(componentBytes.count).bigEndian
            tagData.append(Data(bytes: &length, count: 8))
            tagData.append(componentBytes)
        }
        // BIP-340 tagged hash: tagHash = SHA256(serializedTag), then prefix with tagHash || tagHash
        let tagHash = Data(CryptoKit.SHA256.hash(data: tagData))
        data = Data()
        data.append(tagHash)
        data.append(tagHash)
    }

    mutating func addBytes(_ value: Data) {
        var length = UInt64(value.count).bigEndian
        data.append(Data(bytes: &length, count: 8))
        data.append(value)
    }

    mutating func addString(_ value: String) {
        addBytes(Data(value.utf8))
    }

    mutating func addUint32(_ value: UInt32) {
        // Promoted to uint64 big-endian per TS SDK
        var val = UInt64(value).bigEndian
        let valData = Data(bytes: &val, count: 8)
        addBytes(valData)
    }

    mutating func addUint64(_ value: UInt64) {
        // Length-prefixed uint64: 8-byte length prefix (always 8) + 8-byte value
        var valBE = value.bigEndian
        let valData = Data(bytes: &valBE, count: 8)
        addBytes(valData)
    }

    mutating func addMapStringToBytes(_ map: [String: Data]) {
        // Entry count as length-prefixed uint64 (matching C# AddUInt64)
        addUint64(UInt64(map.count))

        // Sort by key bytes (lexicographic on UTF-8)
        let sorted = map.sorted { Data($0.key.utf8).lexicographicallyPrecedes(Data($1.key.utf8)) }
        for (key, value) in sorted {
            addBytes(Data(key.utf8))
            addBytes(value)
        }
    }

    func hash() -> Data {
        Data(CryptoKit.SHA256.hash(data: data))
    }
}

// MARK: - Secp256k1 Scalar Arithmetic

/// `n - 1`, where `n` is the secp256k1 curve order. Multiplying a secret key by `n - 1` mod `n`
/// computes its additive inverse `-k mod n` in constant time via `libsecp256k1`.
private let secp256k1NMinusOne: [UInt8] = [
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFE,
    0xBA, 0xAE, 0xDC, 0xE6, 0xAF, 0x48, 0xA0, 0x3B,
    0xBF, 0xD2, 0x5E, 0x8C, 0xD0, 0x36, 0x41, 0x40,
]

private let zeroScalar = Data(count: 32)

/// Whether `data` is a 32-byte scalar strictly less than the secp256k1 curve order `n`
/// (either zero or a valid secp256k1 private key).
func isValidSecp256k1Scalar(_ data: Data) -> Bool {
    guard data.count == 32 else { return false }
    if data == zeroScalar { return true }
    return (try? secp256k1.Signing.PrivateKey(dataRepresentation: data)) != nil
}

/// Compute `(a - b) mod n` over the secp256k1 curve order in constant time via `libsecp256k1`.
/// Both operands must be 32-byte big-endian scalars `< n`.
func subtractPrivateKeys(_ a: Data, _ b: Data) throws -> Data {
    guard isValidSecp256k1Scalar(a), isValidSecp256k1Scalar(b) else {
        throw SparkError.keyDerivationFailed
    }
    if a == b {
        return zeroScalar
    }
    if b == zeroScalar {
        return a
    }
    do {
        let negB = try secp256k1.Signing.PrivateKey(dataRepresentation: b).multiply(secp256k1NMinusOne)
        if a == zeroScalar {
            return negB.dataRepresentation
        }
        return try negB.add(Array(a)).dataRepresentation
    } catch {
        throw SparkError.keyDerivationFailed
    }
}

/// Parse an ISO-8601 timestamp with or without fractional seconds.
func parseISO8601Date(_ string: String) -> Date? {
    let withFractional = ISO8601DateFormatter()
    withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = withFractional.date(from: string) {
        return date
    }
    let withoutFractional = ISO8601DateFormatter()
    withoutFractional.formatOptions = [.withInternetDateTime]
    return withoutFractional.date(from: string)
}

func decodeBase64URL(_ string: String) -> Data? {
    var base64 = string
        .replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/")
    switch base64.count % 4 {
    case 2: base64 += "=="
    case 3: base64 += "="
    default: break
    }
    return Data(base64Encoded: base64)
}
