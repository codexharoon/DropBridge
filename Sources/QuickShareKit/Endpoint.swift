import CryptoKit
import Foundation

public enum DeviceKind: Int, Sendable {
    case unknown = 0, phone, tablet, laptop, car, foldable, headset
}

/// The "n" record a device advertises, also sent when it connects.
struct EndpointInfo {
    var name: String?
    var kind: DeviceKind
    var qrRecord: Data?

    init(name: String, kind: DeviceKind) {
        self.name = name
        self.kind = kind
    }

    init?(_ raw: Data) {
        let data = Data(raw)
        guard data.count >= 17 else { return nil }
        kind = DeviceKind(rawValue: Int(data[0] >> 1) & 7) ?? .unknown
        var offset = 17
        let hidden = data[0] & 0x10 != 0
        if !hidden {
            guard data.count > 17 else { return nil }
            let length = Int(data[17])
            guard data.count >= 18 + length,
                  let text = String(data: data[18..<18 + length], encoding: .utf8) else { return nil }
            name = text
            offset = 18 + length
        }
        while data.count - offset >= 2 {
            let type = data[offset], length = Int(data[offset + 1])
            offset += 2
            guard data.count - offset >= length else { break }
            if type == 1 { qrRecord = Data(data[offset..<offset + length]) }
            offset += length
        }
    }

    var serialized: Data {
        // Cut on a character boundary so a long emoji name never becomes invalid UTF-8.
        var trimmed = name ?? ""
        while trimmed.utf8.count > 255 { trimmed.removeLast() }
        var data = Data([UInt8(kind.rawValue << 1) | (name == nil ? 0x10 : 0)])
        data.append(randomData(16))
        if name != nil {
            data.append(UInt8(trimmed.utf8.count))
            data.append(Data(trimmed.utf8))
        }
        if let qrRecord {
            data.append(contentsOf: [1, UInt8(qrRecord.count)])
            data.append(qrRecord)
        }
        return data
    }
}

/// The Bonjour service name: a fixed header around a four-character endpoint ID.
enum ServiceName {
    static let type = "_FC9F5ED42C8A._tcp"

    static func make(endpointID: String) -> String {
        (Data([0x23]) + Data(endpointID.utf8) + Data([0xFC, 0x9F, 0x5E, 0, 0])).base64URL
    }

    static func endpointID(from name: String) -> String? {
        guard let data = Data(base64URL: name), data.count >= 10, data[0] == 0x23,
              data[5..<8] == Data([0xFC, 0x9F, 0x5E]) else { return nil }
        return String(data: data[1..<5], encoding: .ascii)
    }

    static func randomEndpointID() -> String {
        String((0..<4).map { _ in "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ".randomElement()! })
    }
}

/// One QR code. Scanning it makes the phone visible to this Mac only, and lets the
/// Mac prove it is the device that showed the code.
public struct QRSession: Sendable {
    let key: P256.Signing.PrivateKey
    let advertisingToken: Data
    let nameKey: SymmetricKey
    public let url: URL

    public init() {
        self.init(key: P256.Signing.PrivateKey())
    }

    init(key: P256.Signing.PrivateKey) {
        self.key = key
        // Two version bytes, then the compressed point. Its first byte is 2 or 3 depending on the
        // key, and it must be right or the phone can't verify the signature.
        let encoded = Data([0, 0]) + key.publicKey.compressedRepresentation
        let input = SymmetricKey(data: encoded)
        advertisingToken = hkdf(input, salt: Data(), info: Data("advertisingContext".utf8), length: 16).data
        nameKey = hkdf(input, salt: Data(), info: Data("encryptionKey".utf8), length: 16)
        url = URL(string: "https://quickshare.google/qrcode#key=\(encoded.base64URL)")!
    }

    enum Match: Equatable { case visible, hidden(name: String) }

    /// Whether a device is advertising because it scanned this code.
    func match(_ info: EndpointInfo) -> Match? {
        guard let record = info.qrRecord else { return nil }
        if record == advertisingToken { return .visible }
        guard record.count > 28, let box = try? AES.GCM.SealedBox(combined: record),
              let plain = try? AES.GCM.open(box, using: nameKey, authenticating: advertisingToken),
              let name = String(data: plain, encoding: .utf8) else { return nil }
        return .hidden(name: name)
    }

    /// What a phone works out after scanning a code: the token to advertise, and the key that must sign the connection.
    static func scan(_ url: URL) -> (token: Data, key: P256.Signing.PublicKey)? {
        guard let text = url.fragment()?.split(separator: "&").first(where: { $0.hasPrefix("key=") })?.dropFirst(4),
              let encoded = Data(base64URL: String(text)), encoded.count == 35,
              let key = try? P256.Signing.PublicKey(compressedRepresentation: encoded.dropFirst(2)) else { return nil }
        return (hkdf(SymmetricKey(data: encoded), salt: Data(), info: Data("advertisingContext".utf8), length: 16).data, key)
    }

    func signature(over authKey: SymmetricKey) throws -> Data {
        try key.signature(for: authKey.data).rawRepresentation
    }
}
