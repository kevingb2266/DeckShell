import CCitadelBcrypt
import CCryptoBoringSSL
import Citadel
import Crypto
import CommonCrypto
import DeckShellCore
import Foundation
import NIOSSH

/// Loads private keys from disk in the formats `ssh-keygen` writes.
///
/// Supported:
/// - OpenSSH private key format (`-----BEGIN OPENSSH PRIVATE KEY-----`), unencrypted or
///   passphrase protected (`aes256-ctr` + `bcrypt`, which is what `ssh-keygen` uses)
/// - PEM PKCS#1 (`BEGIN RSA PRIVATE KEY`)
/// - PEM PKCS#8 (`BEGIN PRIVATE KEY`) holding an RSA or EC key
/// - PEM SEC 1 (`BEGIN EC PRIVATE KEY`)
///
/// Key types: RSA, Ed25519, ECDSA P-256 / P-384 / P-521.
public enum PrivateKeyLoader {
    public enum LoaderError: LocalizedError {
        case fileUnreadable(String)
        case unsupportedFormat(String)
        case wrongPassphrase
        case corrupt(String)

        public var errorDescription: String? {
            switch self {
            case .fileUnreadable(let path): return "Could not read the private key file: \(path)"
            case .unsupportedFormat(let detail): return "Unsupported private key format: \(detail)"
            case .wrongPassphrase: return "The private key passphrase is wrong"
            case .corrupt(let detail): return "The private key file is damaged (\(detail))"
            }
        }
    }

    /// Reads `path` and turns it into a key the SSH client can sign with.
    /// `passphrase` is only needed for encrypted keys.
    public static func load(path: String, passphrase: String) throws -> NIOSSHPrivateKey {
        guard FileManager.default.fileExists(atPath: path), let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            throw LoaderError.fileUnreadable(path)
        }
        return try load(pem: text, passphrase: passphrase)
    }

    public static func load(pem text: String, passphrase: String) throws -> NIOSSHPrivateKey {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = body.lowercased()

        if lower.contains("begin openssh private key") {
            return try loadOpenSSH(body, passphrase: passphrase)
        }
        if lower.contains("begin encrypted private key") {
            throw LoaderError.unsupportedFormat("Encrypted PKCS#8 private keys are not supported. Convert the key with ssh-keygen -p to the OpenSSH format.")
        }
        if lower.contains("begin ec private key") {
            let der = try base64Body(of: body)
            let (curve, scalar) = try parseSEC1(der)
            return try makeEC(curve: curve, privateScalar: scalar)
        }
        if lower.contains("begin rsa private key") {
            let der = try base64Body(of: body)
            return try makeRSA(try parsePKCS1(der))
        }
        if lower.contains("begin private key") {
            let der = try base64Body(of: body)
            switch try parsePKCS8(der) {
            case .rsa(let numbers): return try makeRSA(numbers)
            case .ec(let curve, let scalar): return try makeEC(curve: curve, privateScalar: scalar)
            }
        }
        throw LoaderError.unsupportedFormat("Not a recognized private key file (OpenSSH, RSA PEM and EC PEM are supported)")
    }

    // MARK: - OpenSSH private key format

    private static func loadOpenSSH(_ pem: String, passphrase: String) throws -> NIOSSHPrivateKey {
        let der = try base64Body(of: pem)
        var cursor = DERReader(der)

        let magic = try cursor.bytes(15)
        guard magic == Array("openssh-key-v1\0".utf8) else { throw LoaderError.corrupt("magic") }

        let cipherName = try cursor.sshText()
        let kdfName = try cursor.sshText()
        let kdfOptions = try cursor.sshString()
        let keyCount = try cursor.uint32()
        guard keyCount == 1 else { throw LoaderError.corrupt("Only single-key files are supported") }

        let publicKeyBlob = try cursor.sshString()
        var privateBlock = try cursor.sshString()

        if cipherName != "none" {
            guard cipherName == "aes256-ctr", kdfName == "bcrypt" else {
                throw LoaderError.unsupportedFormat("cipher \(cipherName) / kdf \(kdfName)")
            }
            guard !passphrase.isEmpty else { throw LoaderError.wrongPassphrase }
            var options = DERReader(kdfOptions)
            let salt = try options.sshString()
            let rounds = try options.uint32()

            // 32 bytes of AES key followed by a 16 byte IV, both derived from the passphrase.
            var keyMaterial = [UInt8](repeating: 0, count: 48)
            let saltBytes = [UInt8](salt)
            let passBytes = Array(passphrase.utf8)
            let status = keyMaterial.withUnsafeMutableBufferPointer { derived in
                saltBytes.withUnsafeBufferPointer { saltBytes in
                    passBytes.withUnsafeBufferPointer { passBytes in
                        citadel_bcrypt_pbkdf(
                            passBytes.baseAddress, passBytes.count,
                            saltBytes.baseAddress, saltBytes.count,
                            derived.baseAddress, derived.count, rounds
                        )
                    }
                }
            }
            guard status == 0 else { throw LoaderError.corrupt("kdf") }
            let key = Array(keyMaterial[0..<32])
            let iv = Array(keyMaterial[32..<48])
            privateBlock = try aesCTR(key: key, iv: iv, input: privateBlock)
        }

        // Sanity checks from the spec: two equal checkints, and the private key must carry the
        // same type and public half as the public blob.
        var priv = DERReader(privateBlock)
        let check1 = try priv.uint32()
        let check2 = try priv.uint32()
        guard check1 == check2 else {
            throw cipherName == "none" ? LoaderError.corrupt("checkint") : LoaderError.wrongPassphrase
        }

        let keyType = try priv.sshText()
        var pubReader = DERReader(publicKeyBlob)
        let publicType = try pubReader.sshText()
        guard keyType == publicType else { throw LoaderError.corrupt("key type") }

        switch keyType {
        case "ssh-rsa":
            _ = try pubReader.mpint() // e
            _ = try pubReader.mpint() // n
            let n = try priv.mpint()
            let e = try priv.mpint()
            let d = try priv.mpint()
            _ = try priv.mpint() // iqmp
            _ = try priv.mpint() // p
            _ = try priv.mpint() // q
            return try makeRSA(RSANumbers(modulus: n, exponent: e, privateExponent: d))
        case "ssh-ed25519":
            _ = try pubReader.sshString()
            _ = try priv.sshString() // public half repeated
            let seedAndPublic = try priv.sshString()
            guard seedAndPublic.count == 64 else { throw LoaderError.corrupt("ed25519") }
            let privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: Array(seedAndPublic[0..<32]))
            return NIOSSHPrivateKey(ed25519Key: privateKey)
        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            _ = try pubReader.sshString() // curve
            _ = try pubReader.sshString() // Q
            _ = try priv.sshString() // curve
            _ = try priv.sshString() // Q
            let scalar = try priv.mpint()
            let curve = keyType == "ecdsa-sha2-nistp256" ? "1.2.840.10045.3.1.7"
                : keyType == "ecdsa-sha2-nistp384" ? "1.3.132.0.34" : "1.3.132.0.35"
            return try makeEC(curve: curve, privateScalar: scalar)
        default:
            throw LoaderError.unsupportedFormat(keyType)
        }
    }

    private static func aesCTR(key: [UInt8], iv: [UInt8], input: Data) throws -> Data {
        let source = [UInt8](input)
        var out = [UInt8](repeating: 0, count: source.count)
        var cryptor: CCCryptorRef?
        let created = key.withUnsafeBufferPointer { keyBytes in
            iv.withUnsafeBufferPointer { ivBytes in
                CCCryptorCreateWithMode(
                    CCOperation(kCCDecrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES),
                    CCPadding(ccNoPadding), ivBytes.baseAddress, keyBytes.baseAddress, key.count,
                    nil, 0, 0, 0, &cryptor
                )
            }
        }
        guard created == kCCSuccess, let cryptor else { throw LoaderError.corrupt("decrypt") }
        defer { CCCryptorRelease(cryptor) }
        var moved = 0
        let status = source.withUnsafeBufferPointer { src in
            CCCryptorUpdate(cryptor, src.baseAddress, source.count, &out, out.count, &moved)
        }
        guard status == kCCSuccess else { throw LoaderError.corrupt("decrypt") }
        return Data(out.prefix(moved))
    }

    // MARK: - PEM (DER) formats

    private static func base64Body(of pem: String) throws -> Data {
        let lines = pem.split(whereSeparator: \.isNewline).map(String.init)
        let payload = lines.filter { !$0.hasPrefix("-----") && !$0.hasPrefix("Proc-Type:") && !$0.hasPrefix("DEK-Info:") }
        guard let data = Data(base64Encoded: payload.joined(), options: .ignoreUnknownCharacters), !data.isEmpty else {
            throw LoaderError.corrupt("base64")
        }
        return data
    }

    private static func parsePKCS1(_ der: Data) throws -> RSANumbers {
        var top = DERReader(try outerSequence(der))
        _ = try top.uint() // version
        let n = try top.uint()
        let e = try top.uint()
        let d = try top.uint()
        return RSANumbers(modulus: n, exponent: e, privateExponent: d)
    }

    private enum PKCS8Content {
        case rsa(RSANumbers)
        case ec(curve: String, scalar: Data)
    }

    private static func parsePKCS8(_ der: Data) throws -> PKCS8Content {
        var top = DERReader(try outerSequence(der))
        _ = try top.uint() // version
        let algorithmOID = try top.objectIdentifier()
        _ = try top.sequence() // parameters
        let privateKeyOctets = try top.octetString()
        switch algorithmOID {
        case "1.2.840.113549.1.1.1":
            return .rsa(try parsePKCS1(privateKeyOctets))
        case "1.2.840.10045.2.1":
            let inner = try parseSEC1(privateKeyOctets)
            return .ec(curve: inner.0, scalar: inner.1)
        default:
            throw LoaderError.unsupportedFormat("OID \(algorithmOID)")
        }
    }

    /// SEC 1 / RFC 5915: returns the curve OID and the private scalar.
    private static func parseSEC1(_ der: Data) throws -> (String, Data) {
        var top = DERReader(try outerSequence(der))
        _ = try top.uint() // version
        let scalar = try top.octetString()
        var curve = "1.2.840.10045.3.1.7" // P-256 by default
        while !top.isAtEnd {
            let tag = try top.peekTag()
            if tag == 0xA0 {
                var ctx = DERReader(try top.primitive(tag: tag))
                curve = try ctx.objectIdentifier()
            } else {
                _ = try top.primitive(tag: tag)
            }
        }
        return (curve, scalar)
    }

    // MARK: - Key construction

    private static func makeRSA(_ numbers: RSANumbers) throws -> NIOSSHPrivateKey {
        let dBytes = [UInt8](numbers.privateExponent)
        let eBytes = [UInt8](numbers.exponent)
        let nBytes = [UInt8](numbers.modulus)
        let key: Insecure.RSA.PrivateKey = try dBytes.withUnsafeBufferPointer { d in
            try eBytes.withUnsafeBufferPointer { e in
                try nBytes.withUnsafeBufferPointer { n in
                    guard let dBN = CCryptoBoringSSL_BN_bin2bn(d.baseAddress, Int(d.count), nil),
                          let eBN = CCryptoBoringSSL_BN_bin2bn(e.baseAddress, Int(e.count), nil),
                          let nBN = CCryptoBoringSSL_BN_bin2bn(n.baseAddress, Int(n.count), nil) else {
                        throw LoaderError.corrupt("bignum")
                    }
                    return Insecure.RSA.PrivateKey(privateExponent: dBN, publicExponent: eBN, modulus: nBN)
                }
            }
        }
        return NIOSSHPrivateKey(custom: key)
    }

    private static func makeEC(curve: String, privateScalar: Data) throws -> NIOSSHPrivateKey {
        var scalar = privateScalar
        while scalar.first == 0 && scalar.count > 1 { scalar.removeFirst() }
        do {
            switch curve {
            case "1.2.840.10045.3.1.7":
                return NIOSSHPrivateKey(p256Key: try P256.Signing.PrivateKey(rawRepresentation: scalar))
            case "1.3.132.0.34":
                return NIOSSHPrivateKey(p384Key: try P384.Signing.PrivateKey(rawRepresentation: scalar))
            case "1.3.132.0.35":
                return NIOSSHPrivateKey(p521Key: try P521.Signing.PrivateKey(rawRepresentation: scalar))
            default:
                throw LoaderError.unsupportedFormat("curve \(curve)")
            }
        } catch let error as LoaderError {
            throw error
        } catch {
            throw LoaderError.corrupt("ec key")
        }
    }
}

private struct RSANumbers {
    let modulus: Data
    let exponent: Data
    let privateExponent: Data
}

/// Minimal DER reader: just enough for the key formats above.
struct DERReader {
    private let bytes: [UInt8]
    private(set) var index = 0

    init(_ data: Data) { bytes = [UInt8](data) }

    var isAtEnd: Bool { index >= bytes.count }

    mutating func bytes(_ count: Int) throws -> [UInt8] {
        guard index + count <= bytes.count else { throw PrivateKeyLoader.LoaderError.corrupt("short read") }
        defer { index += count }
        return Array(bytes[index ..< index + count])
    }

    mutating func peekTag() throws -> UInt8 {
        guard index < bytes.count else { throw PrivateKeyLoader.LoaderError.corrupt("short read") }
        return bytes[index]
    }

    /// Reads one TLV with the given tag and returns its contents.
    mutating func primitive(tag: UInt8) throws -> Data {
        let readTag = try bytes(1)[0]
        guard readTag == tag else { throw PrivateKeyLoader.LoaderError.corrupt("unexpected tag") }
        return Data(try lengthDelimited())
    }

    mutating func sequence() throws -> Data { try primitive(tag: 0x30) }
    mutating func octetString() throws -> Data { try primitive(tag: 0x04) }

    /// Dotted-decimal object identifier.
    mutating func objectIdentifier() throws -> String {
        let content = try primitive(tag: 0x06)
        var parts = [Int(content[0] / 40), Int(content[0] % 40)]
        var value = 0
        for byte in content.dropFirst() {
            value = (value << 7) | Int(byte & 0x7F)
            if byte & 0x80 == 0 {
                parts.append(value)
                value = 0
            }
        }
        return parts.map(String.init).joined(separator: ".")
    }

    /// Unsigned INTEGER or mpint, with the sign byte stripped.
    mutating func uint() throws -> Data {
        let raw = try primitive(tag: 0x02)
        return raw.drop { $0 == 0 }
    }

    private mutating func lengthDelimited() throws -> [UInt8] {
        let first = try bytes(1)[0]
        var length = Int(first & 0x7F)
        if first & 0x80 != 0 {
            let count = length
            length = 0
            for byte in try bytes(count) { length = (length << 8) | Int(byte) }
        }
        return try bytes(length)
    }

    // ssh wire format helpers
    mutating func uint32() throws -> UInt32 {
        let b = try bytes(4)
        return UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3])
    }

    mutating func sshString() throws -> Data { Data(try lengthDelimited()) }

    /// Length-prefixed UTF-8 string (key type names, cipher names...).
    mutating func sshText() throws -> String { String(decoding: try lengthDelimited(), as: UTF8.self) }

    mutating func mpint() throws -> Data {
        var value = try sshString()
        while value.first == 0 { value.removeFirst() }
        return value
    }
}

private func outerSequence(_ der: Data) throws -> Data {
    var reader = DERReader(der)
    return try reader.sequence()
}
