import CommonCrypto
import CryptoKit
import Foundation

func randomData(_ count: Int) -> Data {
    var data = Data(count: count)
    data.withUnsafeMutableBytes { if let base = $0.baseAddress { arc4random_buf(base, count) } } // cryptographically secure on macOS
    return data
}

extension Data {
    var base64URL: String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    init?(base64URL string: String) {
        var s = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        s = s.replacingOccurrences(of: "=", with: "")
        s += String(repeating: "=", count: (4 - s.count % 4) % 4)
        self.init(base64Encoded: s)
    }
}

extension SymmetricKey {
    var data: Data { withUnsafeBytes { Data($0) } }
}

func hkdf(_ input: SymmetricKey, salt: Data, info: Data, length: Int = 32) -> SymmetricKey {
    HKDF<SHA256>.deriveKey(inputKeyMaterial: input, salt: salt, info: info, outputByteCount: length)
}

/// AES-256-CBC with PKCS7 padding, which CryptoKit does not offer.
enum AESCBC {
    static func encrypt(_ plain: Data, key: SymmetricKey, iv: Data) throws -> Data {
        try run(CCOperation(kCCEncrypt), plain, key, iv)
    }

    static func decrypt(_ cipher: Data, key: SymmetricKey, iv: Data) throws -> Data {
        guard !cipher.isEmpty, cipher.count % kCCBlockSizeAES128 == 0 else { throw QuickShareError.malformedMessage }
        return try run(CCOperation(kCCDecrypt), cipher, key, iv)
    }

    private static func run(_ operation: CCOperation, _ input: Data, _ key: SymmetricKey, _ iv: Data) throws -> Data {
        guard iv.count == kCCBlockSizeAES128 else { throw QuickShareError.malformedMessage }
        let capacity = input.count + kCCBlockSizeAES128
        var output = Data(count: capacity)
        var written = 0
        let status = output.withUnsafeMutableBytes { out in
            input.withUnsafeBytes { inp in
                key.withUnsafeBytes { k in
                    iv.withUnsafeBytes { v in
                        CCCrypt(operation, CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                k.baseAddress, k.count, v.baseAddress,
                                inp.baseAddress, inp.count, out.baseAddress, capacity, &written)
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw QuickShareError.malformedMessage }
        output.removeSubrange(written..<output.count)
        return output
    }
}

/// Google's UKEY2 key exchange: message building, parsing and key derivation.
enum Ukey2 {
    static let nextProtocol = "AES_256_CBC-HMAC_SHA256"
    static let cipherP256SHA512 = 100

    enum MessageType: Int { case alert = 1, clientInit = 2, serverInit = 3, clientFinish = 4 }

    static func wrap(_ type: MessageType, _ body: Data) -> Data {
        ProtoWriter.build { $0.int(1, type.rawValue); $0.bytes(2, body) }
    }

    static func unwrap(_ raw: Data, expecting type: MessageType) throws -> ProtoMessage {
        let message = try ProtoMessage(raw)
        guard message.int(1) == type.rawValue, let body = message.bytes(2) else {
            throw QuickShareError.handshakeFailed("expected \(type), got type \(message.int(1) ?? -1)")
        }
        return try ProtoMessage(body)
    }

    static func clientFinish(_ key: P256.KeyAgreement.PublicKey) -> Data {
        wrap(.clientFinish, ProtoWriter.build { $0.bytes(1, encode(key)) })
    }

    static func clientInit(committingTo clientFinish: Data) -> Data {
        wrap(.clientInit, ProtoWriter.build {
            $0.int(1, 1)
            $0.bytes(2, randomData(32))
            $0.message(3) {
                $0.int(1, cipherP256SHA512)
                $0.bytes(2, Data(SHA512.hash(data: clientFinish)))
            }
            $0.string(4, nextProtocol)
        })
    }

    static func serverInit(_ key: P256.KeyAgreement.PublicKey) -> Data {
        wrap(.serverInit, ProtoWriter.build {
            $0.int(1, 1)
            $0.bytes(2, randomData(32))
            $0.int(3, cipherP256SHA512)
            $0.bytes(4, encode(key))
        })
    }

    /// Returns the client's commitment to its key, checked later against ClientFinish.
    static func commitment(fromClientInit raw: Data) throws -> Data {
        let message = try unwrap(raw, expecting: .clientInit)
        guard message.int(1) == 1 else { throw QuickShareError.handshakeFailed("version") }
        guard message.bytes(2)?.count == 32 else { throw QuickShareError.handshakeFailed("random") }
        guard message.string(4) == nextProtocol else { throw QuickShareError.handshakeFailed("next protocol") }
        for entry in try message.messages(3) where entry.int(1) == cipherP256SHA512 {
            if let commitment = entry.bytes(2) { return Data(commitment) }
        }
        throw QuickShareError.handshakeFailed("no shared cipher")
    }

    static func publicKey(fromServerInit raw: Data) throws -> P256.KeyAgreement.PublicKey {
        let message = try unwrap(raw, expecting: .serverInit)
        guard message.int(1) == 1, message.bytes(2)?.count == 32, message.int(3) == cipherP256SHA512,
              let key = message.bytes(4) else { throw QuickShareError.handshakeFailed("server init") }
        return try decode(key)
    }

    static func publicKey(fromClientFinish raw: Data, commitment: Data) throws -> P256.KeyAgreement.PublicKey {
        guard Data(SHA512.hash(data: raw)) == commitment else {
            throw QuickShareError.handshakeFailed("commitment mismatch")
        }
        guard let key = try unwrap(raw, expecting: .clientFinish).bytes(1) else {
            throw QuickShareError.handshakeFailed("client finish")
        }
        return try decode(key)
    }

    // GenericPublicKey. Coordinates are Java BigIntegers: big-endian, signed, minimal length.
    static func encode(_ key: P256.KeyAgreement.PublicKey) -> Data {
        let raw = key.rawRepresentation
        return ProtoWriter.build {
            $0.int(1, 1)
            $0.message(2) {
                $0.bytes(1, signedBigEndian(raw.prefix(32)))
                $0.bytes(2, signedBigEndian(raw.suffix(32)))
            }
        }
    }

    static func decode(_ data: Data) throws -> P256.KeyAgreement.PublicKey {
        guard let point = try ProtoMessage(data).message(2),
              let x = point.bytes(1).flatMap(fixed32), let y = point.bytes(2).flatMap(fixed32) else {
            throw QuickShareError.handshakeFailed("public key")
        }
        do { return try P256.KeyAgreement.PublicKey(rawRepresentation: x + y) } // rejects points off the curve
        catch { throw QuickShareError.handshakeFailed("public key not on curve") }
    }

    static func signedBigEndian(_ value: Data) -> Data {
        var bytes = Data(value.drop(while: { $0 == 0 }))
        if bytes.isEmpty || bytes[bytes.startIndex] & 0x80 != 0 { bytes.insert(0, at: bytes.startIndex) }
        return bytes
    }

    static func fixed32(_ value: Data) -> Data? {
        let trimmed = Data(value.drop(while: { $0 == 0 }))
        guard trimmed.count <= 32 else { return nil }
        return Data(count: 32 - trimmed.count) + trimmed
    }
}

/// The keys both sides end up with, and the encrypted envelope built on them.
final class SecureChannel {
    let authKey: SymmetricKey
    private let encryptKey, sendMAC, decryptKey, receiveMAC: SymmetricKey
    private var sendSequence = 0
    private var receiveSequence = 0

    private static let d2dSalt = Data(SHA256.hash(data: Data("D2D".utf8)))
    private static let messageSalt = Data(SHA256.hash(data: Data("SecureMessage".utf8)))
    /// GcmMetadata { type = DEVICE_TO_DEVICE_MESSAGE (13), version = 1 }
    private static let metadata = ProtoWriter.build { $0.int(1, 13); $0.int(2, 1) }

    init(privateKey: P256.KeyAgreement.PrivateKey, peer: P256.KeyAgreement.PublicKey,
         clientInit: Data, serverInit: Data, isServer: Bool) throws {
        let shared = try privateKey.sharedSecretFromKeyAgreement(with: peer)
        let secret = SymmetricKey(data: Data(SHA256.hash(data: shared.withUnsafeBytes { Data($0) })))
        let transcript = clientInit + serverInit
        authKey = hkdf(secret, salt: Data("UKEY2 v1 auth".utf8), info: transcript)
        let next = hkdf(secret, salt: Data("UKEY2 v1 next".utf8), info: transcript)

        let client = hkdf(next, salt: Self.d2dSalt, info: Data("client".utf8))
        let server = hkdf(next, salt: Self.d2dSalt, info: Data("server".utf8))
        let (mine, theirs) = isServer ? (server, client) : (client, server)
        encryptKey = hkdf(mine, salt: Self.messageSalt, info: Data("ENC:2".utf8))
        sendMAC = hkdf(mine, salt: Self.messageSalt, info: Data("SIG:1".utf8))
        decryptKey = hkdf(theirs, salt: Self.messageSalt, info: Data("ENC:2".utf8))
        receiveMAC = hkdf(theirs, salt: Self.messageSalt, info: Data("SIG:1".utf8))
    }

    /// The four digits shown on both screens.
    var pin: String {
        var hash = 0, multiplier = 1
        for byte in authKey.data {
            hash = (hash + Int(Int8(bitPattern: byte)) * multiplier) % 9973
            multiplier = multiplier * 31 % 9973
        }
        return String(format: "%04d", abs(hash))
    }

    func seal(_ frame: Data) throws -> Data {
        sendSequence += 1
        let inner = ProtoWriter.build { $0.bytes(1, frame); $0.int(2, sendSequence) }
        let iv = randomData(16)
        let body = try AESCBC.encrypt(inner, key: encryptKey, iv: iv)
        let headerAndBody = ProtoWriter.build {
            $0.message(1) {
                $0.int(1, 1) // HMAC_SHA256
                $0.int(2, 2) // AES_256_CBC
                $0.bytes(5, iv)
                $0.bytes(6, Self.metadata)
            }
            $0.bytes(2, body)
        }
        let signature = Data(HMAC<SHA256>.authenticationCode(for: headerAndBody, using: sendMAC))
        return ProtoWriter.build { $0.bytes(1, headerAndBody); $0.bytes(2, signature) }
    }

    func open(_ raw: Data) throws -> Data {
        let envelope = try ProtoMessage(raw)
        guard let headerAndBody = envelope.bytes(1), let signature = envelope.bytes(2),
              HMAC<SHA256>.isValidAuthenticationCode(signature, authenticating: headerAndBody, using: receiveMAC) else {
            throw QuickShareError.protocolViolation("bad signature")
        }
        let parts = try ProtoMessage(headerAndBody)
        guard let header = try parts.message(1), header.int(1) == 1, header.int(2) == 2,
              let iv = header.bytes(5), let body = parts.bytes(2) else { throw QuickShareError.malformedMessage }
        let inner = try ProtoMessage(AESCBC.decrypt(body, key: decryptKey, iv: iv))
        receiveSequence += 1
        guard inner.int(2) == receiveSequence, let frame = inner.bytes(1) else {
            throw QuickShareError.protocolViolation("sequence number")
        }
        return frame
    }
}
