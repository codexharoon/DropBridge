import CryptoKit
import Foundation
import Network
import os

/// Frame types inside an OfflineFrame.
enum OfflineType: Int {
    case connectionRequest = 1, connectionResponse, payloadTransfer, bandwidthUpgrade, keepAlive, disconnection
}

/// Frame types inside a Quick Share frame.
enum SharingType: Int {
    case introduction = 1, response, pairedKeyEncryption, pairedKeyResult, certificateInfo, cancel
}

struct PayloadChunk {
    let id: Int64
    let isFile: Bool
    let fileName: String?
    let totalSize: Int64
    let offset: Int64
    let isLast: Bool
    let body: Data
}

/// Everything both directions share: framing, the encrypted envelope, payloads, keep-alives and closing.
/// All work happens on `queue`, so subclasses never need locks.
public class PeerConnection {
    static let maxFrame = 5 * 1024 * 1024
    static let maxHandshakeFrame = 64 * 1024
    private static let log = Logger(subsystem: "com.haroon.dropbridge", category: "speed")

    let queue = DispatchQueue(label: "dropbridge.connection", qos: .userInitiated)
    private let connection: NWConnection
    var channel: SecureChannel?
    private(set) var isClosed = false
    private var inbox = Data()
    private var messageBuffers: [Int64: Data] = [:]
    private var measurement: (report: NWConnection.PendingDataTransferReport, start: Date)?
    private var keepAlive: DispatchSourceTimer?
    private var deadline: DispatchWorkItem?

    init(connection: NWConnection) {
        self.connection = connection
    }

    // MARK: For subclasses

    func connected() throws {}
    /// A frame that arrived before encryption was on. Returns nothing; may set `channel`.
    func received(handshake raw: Data) throws {}
    func received(sharing type: SharingType, _ frame: ProtoMessage) throws {}
    func received(file chunk: PayloadChunk) throws {}
    /// Return true if this payload was content (a text or link) and not a control message.
    func received(bytes payload: Data, id: Int64) throws -> Bool { false }
    /// The other side said goodbye or closed the socket.
    func peerFinished() { fail(.connectionLost) }
    /// Called exactly once, after the connection is no longer usable.
    func ended(_ error: QuickShareError?) {}

    // MARK: Lifecycle

    func open() {
        setDeadline(20)
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, !self.isClosed else { return }
            switch state {
            case .ready:
                self.attempt { try self.connected() }
                self.readMore()
            case .failed: self.fail(.connectionLost)
            default: break // .waiting is covered by the deadline
            }
        }
        connection.start(queue: queue)
    }

    /// Fails the transfer if nothing moves it on in time. Pass nil to stop waiting.
    func setDeadline(_ seconds: Double?) {
        deadline?.cancel()
        deadline = nil
        guard let seconds else { return }
        let item = DispatchWorkItem { [weak self] in self?.deadlinePassed() }
        deadline = item
        queue.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    func deadlinePassed() { fail(.timedOut) }

    func attempt(_ work: () throws -> Void) {
        do { try work() } catch let error as QuickShareError { fail(error) } catch { fail(.connectionLost) }
    }

    func fail(_ error: QuickShareError) { finish(error) }

    /// Says goodbye, flushes what is queued and closes.
    func finish(_ error: QuickShareError?) {
        guard !isClosed else { return }
        if channel != nil {
            try? sendOffline(.disconnection) { $0.message(7) { _ in } }
        }
        isClosed = true
        setDeadline(nil)
        keepAlive?.cancel()
        messageBuffers.removeAll()
        logSpeed()
        let connection = self.connection
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
        // Closing at once could reset the socket before the other side has read our last frame.
        queue.asyncAfter(deadline: .now() + 2) { connection.cancel() }
        ended(error)
    }

    // MARK: Measuring

    /// Call when content starts to move. The result goes to the system log and says whether the link was the limit.
    /// It holds only sizes and timings, never names or content.
    func startMeasuring() { measurement = (connection.startDataTransferReport(), Date()) }

    private func logSpeed() {
        guard let (report, start) = measurement else { return }
        measurement = nil
        let seconds = Date().timeIntervalSince(start)
        report.collect(queue: queue) { result in
            let path = result.aggregatePathReport
            let bytes = max(path.receivedTransportByteCount, path.sentTransportByteCount)
            let text = String(format: "%.1f MB in %.1f s = %.2f MB/s, round trip min %.0f ms smoothed %.0f ms, resent %llu KB, out of order %llu KB",
                              Double(bytes) / 1e6, seconds, Double(bytes) / 1e6 / max(seconds, 0.001),
                              path.transportMinimumRTT * 1000, path.transportSmoothedRTT * 1000,
                              path.retransmittedTransportByteCount / 1000, path.receivedTransportOutOfOrderByteCount / 1000)
            Self.log.notice("\(text, privacy: .public)")
        }
    }

    // MARK: Reading

    /// Takes whatever has arrived, as soon as it arrives. Waiting for whole 512 KB frames would leave data
    /// sitting in the system's buffer, and a full buffer tells the phone to slow down.
    private func readMore() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, complete, error in
            guard let self, !self.isClosed else { return }
            if let data, !data.isEmpty {
                self.inbox.append(data)
                self.attempt { try self.handleCompleteFrames() }
                if self.isClosed { return }
            }
            if complete || error != nil { self.socketEnded(complete: complete, error: error) } else { self.readMore() }
        }
    }

    private func handleCompleteFrames() throws {
        var position = inbox.startIndex
        defer { inbox = position == inbox.endIndex ? Data() : Data(inbox[position...]) }
        while !isClosed, inbox.endIndex - position >= 4 {
            let length = inbox[position..<position + 4].reduce(0) { $0 << 8 | Int($1) }
            let limit = channel == nil ? Self.maxHandshakeFrame : Self.maxFrame
            guard length > 0, length <= limit else { throw QuickShareError.protocolViolation("frame of \(length) bytes") }
            guard inbox.endIndex - position - 4 >= length else { return }
            let frame = Data(inbox[position + 4..<position + 4 + length])
            position += 4 + length
            try handle(frame)
        }
    }

    private func socketEnded(complete: Bool, error: NWError?) {
        if complete, error == nil { peerFinished() } else { fail(.connectionLost) }
    }

    private func handle(_ raw: Data) throws {
        guard let channel else { return try received(handshake: raw) }
        let frame = try ProtoMessage(channel.open(raw))
        guard let v1 = try frame.message(2) else { return }
        switch v1.int(1).flatMap(OfflineType.init) {
        case .payloadTransfer:
            if let transfer = try v1.message(4) { try handle(payload: transfer) }
        case .keepAlive:
            if try v1.message(6)?.bool(1) != true { try sendKeepAlive(ack: true) }
        case .disconnection:
            peerFinished()
        default:
            break // Bandwidth upgrades and newer frames: staying on Wi-Fi is always allowed.
        }
    }

    private func handle(payload transfer: ProtoMessage) throws {
        guard let header = try transfer.message(2), let id = header.int64(1) else { throw QuickShareError.malformedMessage }
        if transfer.int(1) == 2 { // CONTROL: the other side stopped this payload
            let event = try transfer.message(4)?.int(1)
            if event == 1 || event == 2 { throw QuickShareError.cancelledByPeer }
            return
        }
        guard let chunk = try transfer.message(3) else { return }
        let part = PayloadChunk(id: id, isFile: header.int(2) == 2, fileName: header.string(5), totalSize: header.int64(3) ?? 0,
                                offset: chunk.int64(2) ?? 0, isLast: (chunk.int(1) ?? 0) & 1 == 1,
                                body: chunk.bytes(3) ?? Data())
        if part.isFile { return try received(file: part) }

        guard part.totalSize <= Self.maxFrame else { throw QuickShareError.protocolViolation("message too large") }
        var buffer = messageBuffers[id] ?? Data()
        guard part.offset == buffer.count, buffer.count + part.body.count <= Self.maxFrame,
              messageBuffers.count < 32 else { throw QuickShareError.protocolViolation("chunk offset") }
        buffer.append(part.body)
        guard part.isLast else { messageBuffers[id] = buffer; return }
        messageBuffers[id] = nil
        if try received(bytes: buffer, id: id) { return }
        guard let v1 = try ProtoMessage(buffer).message(2), let type = v1.int(1).flatMap(SharingType.init) else { return }
        if type == .cancel { throw QuickShareError.cancelledByPeer }
        try received(sharing: type, v1)
    }

    // MARK: Writing

    func send(raw: Data, then: (() -> Void)? = nil) {
        guard !isClosed else { return }
        var framed = Data(capacity: raw.count + 4)
        withUnsafeBytes(of: UInt32(raw.count).bigEndian) { framed.append(contentsOf: $0) }
        framed.append(raw)
        connection.send(content: framed, completion: .contentProcessed { [weak self] error in
            guard let self, !self.isClosed else { return }
            if error != nil { self.fail(.connectionLost) } else { then?() }
        })
    }

    static func offline(_ type: OfflineType, _ body: (inout ProtoWriter) -> Void) -> Data {
        ProtoWriter.build {
            $0.int(1, 1)
            $0.message(2) { $0.int(1, type.rawValue); body(&$0) }
        }
    }

    func sendOffline(_ type: OfflineType, _ body: (inout ProtoWriter) -> Void, then: (() -> Void)? = nil) throws {
        guard let channel else { throw QuickShareError.handshakeFailed("not encrypted yet") }
        send(raw: try channel.seal(Self.offline(type, body)), then: then)
    }

    /// `fileName` goes on every chunk of a file: Windows takes the name from here, not from the introduction.
    func sendChunk(id: Int64, isFile: Bool, fileName: String? = nil, total: Int64, offset: Int64, body: Data?, last: Bool,
                   then: (() -> Void)? = nil) throws {
        try sendOffline(.payloadTransfer, {
            $0.message(4) {
                $0.int(1, 1) // DATA
                $0.message(2) {
                    $0.int(1, id)
                    $0.int(2, isFile ? 2 : 1)
                    $0.int(3, total)
                    $0.bool(4, false)
                    if let fileName { $0.string(5, fileName) }
                }
                $0.message(3) {
                    $0.int(1, last ? 1 : 0)
                    $0.int(2, offset)
                    if let body { $0.bytes(3, body) }
                }
            }
        }, then: then)
    }

    /// Android sends each message as its content, then an empty "last" chunk. We do the same.
    func sendBytes(_ data: Data, id: Int64 = .random(in: .min ... .max)) throws {
        try sendChunk(id: id, isFile: false, total: Int64(data.count), offset: 0, body: data, last: false)
        try sendChunk(id: id, isFile: false, total: Int64(data.count), offset: Int64(data.count), body: nil, last: true)
    }

    func sendSharing(_ type: SharingType, _ body: (inout ProtoWriter) -> Void = { _ in }) throws {
        try sendBytes(ProtoWriter.build {
            $0.int(1, 1)
            $0.message(2) { $0.int(1, type.rawValue); body(&$0) }
        })
    }

    func sendConnectionResponse() {
        send(raw: Self.offline(.connectionResponse) {
            $0.message(3) {
                $0.int(1, 0)
                $0.int(3, 1) // ACCEPT
                $0.message(4) { $0.int(1, 4) } // Apple
            }
        })
    }

    func sendPairedKeyEncryption(qrSignature: Data? = nil) throws {
        try sendSharing(.pairedKeyEncryption) {
            $0.message(4) {
                $0.bytes(1, randomData(72))
                $0.bytes(2, randomData(6))
                if let qrSignature { $0.bytes(4, qrSignature) }
            }
        }
    }

    func sendPairedKeyResult() throws {
        try sendSharing(.pairedKeyResult) { $0.message(5) { $0.int(1, 3) } } // UNABLE: we have no Google account keys
    }

    private func sendKeepAlive(ack: Bool) throws {
        try sendOffline(.keepAlive) { $0.message(6) { $0.bool(1, ack) } }
    }

    /// Android hangs up on peers that stay quiet, for example while someone decides whether to accept.
    func startKeepAlive() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 8, repeating: 8)
        timer.setEventHandler { [weak self] in
            guard let self, !self.isClosed else { return }
            try? self.sendKeepAlive(ack: false)
        }
        timer.resume()
        keepAlive = timer
    }
}
