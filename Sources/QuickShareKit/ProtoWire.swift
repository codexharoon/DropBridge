import Foundation

/// The small part of the protobuf wire format that Quick Share needs.
/// Hand-written so the app has no third-party dependencies.
struct ProtoWriter {
    private(set) var data = Data()

    init() {}

    private mutating func rawVarint(_ value: UInt64) {
        var v = value
        while v >= 0x80 {
            data.append(UInt8(truncatingIfNeeded: v) | 0x80)
            v >>= 7
        }
        data.append(UInt8(v))
    }

    private mutating func tag(_ field: Int, wireType: UInt64) {
        rawVarint(UInt64(field) << 3 | wireType)
    }

    mutating func int(_ field: Int, _ value: Int64) {
        tag(field, wireType: 0)
        rawVarint(UInt64(bitPattern: value))
    }

    mutating func int(_ field: Int, _ value: Int) { int(field, Int64(value)) }
    mutating func bool(_ field: Int, _ value: Bool) { int(field, Int64(value ? 1 : 0)) }

    mutating func bytes(_ field: Int, _ value: Data) {
        tag(field, wireType: 2)
        rawVarint(UInt64(value.count))
        data.append(value)
    }

    mutating func string(_ field: Int, _ value: String) { bytes(field, Data(value.utf8)) }

    mutating func message(_ field: Int, _ build: (inout ProtoWriter) -> Void) {
        var inner = ProtoWriter()
        build(&inner)
        bytes(field, inner.data)
    }

    static func build(_ body: (inout ProtoWriter) -> Void) -> Data {
        var writer = ProtoWriter()
        body(&writer)
        return writer.data
    }
}

/// A parsed message. Unknown fields are kept and ignored, as protobuf requires.
struct ProtoMessage {
    enum Value {
        case number(UInt64)
        case bytes(Data)
    }

    private var fields: [Int: [Value]] = [:]

    init(_ data: Data) throws {
        var index = data.startIndex
        let end = data.endIndex

        func readVarint() throws -> UInt64 {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while true {
                guard index < end, shift < 64 else { throw QuickShareError.malformedMessage }
                let byte = data[index]
                index += 1
                result |= UInt64(byte & 0x7F) << shift
                if byte & 0x80 == 0 { return result }
                shift += 7
            }
        }

        func readLittleEndian(_ count: Int) throws -> UInt64 {
            guard end - index >= count else { throw QuickShareError.malformedMessage }
            var result: UInt64 = 0
            for i in 0..<count { result |= UInt64(data[index + i]) << UInt64(8 * i) }
            index += count
            return result
        }

        while index < end {
            let key = try readVarint()
            guard key >> 3 > 0, key >> 3 < 1 << 29 else { throw QuickShareError.malformedMessage }
            let field = Int(key >> 3)
            let value: Value
            switch key & 7 {
            case 0: value = .number(try readVarint())
            case 1: value = .number(try readLittleEndian(8))
            case 5: value = .number(try readLittleEndian(4))
            case 2:
                let length = try readVarint()
                guard length <= UInt64(end - index) else { throw QuickShareError.malformedMessage }
                let stop = index + Int(length)
                value = .bytes(data[index..<stop])
                index = stop
            default: throw QuickShareError.malformedMessage
            }
            fields[field, default: []].append(value)
        }
    }

    func int64(_ field: Int) -> Int64? {
        guard case .number(let n)? = fields[field]?.last else { return nil }
        return Int64(bitPattern: n)
    }

    func int(_ field: Int) -> Int? { int64(field).flatMap { Int(exactly: $0) } }
    func bool(_ field: Int) -> Bool { (int64(field) ?? 0) != 0 }

    func bytes(_ field: Int) -> Data? {
        guard case .bytes(let d)? = fields[field]?.last else { return nil }
        return d
    }

    func string(_ field: Int) -> String? { bytes(field).flatMap { String(data: $0, encoding: .utf8) } }
    func message(_ field: Int) throws -> ProtoMessage? { try bytes(field).map(ProtoMessage.init) }

    func messages(_ field: Int) throws -> [ProtoMessage] {
        try (fields[field] ?? []).compactMap {
            guard case .bytes(let d) = $0 else { return nil }
            return try ProtoMessage(d)
        }
    }
}
