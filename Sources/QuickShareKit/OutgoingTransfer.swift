import CryptoKit
import Foundation
import Network
import UniformTypeIdentifiers

public enum SendItem: Equatable, Sendable {
    case file(URL)
    case text(String)
    case link(URL)
}

/// Mac → phone. This side is the "client" of the Quick Share protocol.
public final class OutgoingTransfer: PeerConnection {
    public enum Phase: Equatable, Sendable {
        case connecting
        case waitingForAcceptance(pin: String)
        case sending(Double)
        case finished
        case failed(QuickShareError)
    }

    private enum Step {
        case start, serverInit, response, pairedEncryption, pairedResult, consent, sending, goodbye
    }

    private struct OutgoingFile {
        let id = Int64.random(in: .min ... .max)
        let url: URL
        let name: String
        let size: Int64
        let mime: String
        let type: Int
    }

    public let id = UUID()
    private var onPhase: ((Phase) -> Void)?
    private let senderName: String
    private let endpointID: String
    private let items: [SendItem]
    private let qr: QRSession?

    private var step = Step.start
    private let privateKey = P256.KeyAgreement.PrivateKey()
    private var clientInit = Data(), clientFinish = Data()
    private var pendingChannel: SecureChannel?
    private var files: [OutgoingFile] = []
    private var texts: [(id: Int64, body: Data, isLink: Bool, title: String)] = []
    private var fileIndex = 0
    private var handle: FileHandle?
    private var offset: Int64 = 0
    private var sentBytes: Int64 = 0
    private var totalBytes: Int64 = 0
    private var lastProgress = Date.distantPast
    private var chunksInFlight = 0
    private static let chunkSize = 512 * 1024
    private static let maxChunksInFlight = 4

    /// `onPhase` is called on the main thread.
    public init(to endpoint: NWEndpoint, senderName: String, endpointID: String, items: [SendItem],
                qr: QRSession? = nil, onPhase: @escaping (Phase) -> Void) {
        self.senderName = senderName
        self.endpointID = endpointID
        self.items = items
        self.qr = qr
        self.onPhase = onPhase
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 15
        super.init(connection: NWConnection(to: endpoint, using: NWParameters(tls: nil, tcp: tcp)))
    }

    public func start() { open() }

    public func cancel() {
        queue.async { [self] in
            guard !isClosed else { return }
            if step == .consent || step == .sending { try? sendSharing(.cancel) }
            fail(.cancelledHere)
        }
    }

    // MARK: Handshake

    override func connected() throws {
        report(.connecting)
        try prepareItems()
        let info = EndpointInfo(name: senderName, kind: .laptop).serialized
        send(raw: Self.offline(.connectionRequest) {
            $0.message(2) {
                $0.string(1, endpointID)
                $0.string(2, senderName)
                $0.int(5, 5) // Wi-Fi LAN is the only link a Mac app can use
                $0.bytes(6, info)
            }
        })
        clientFinish = Ukey2.clientFinish(privateKey.publicKey)
        clientInit = Ukey2.clientInit(committingTo: clientFinish)
        send(raw: clientInit)
        step = .serverInit
    }

    override func received(handshake raw: Data) throws {
        switch step {
        case .serverInit:
            let peer = try Ukey2.publicKey(fromServerInit: raw)
            pendingChannel = try SecureChannel(privateKey: privateKey, peer: peer, clientInit: clientInit,
                                               serverInit: raw, isServer: false)
            send(raw: clientFinish)
            sendConnectionResponse()
            step = .response
        case .response:
            guard let v1 = try ProtoMessage(raw).message(2) else { throw QuickShareError.malformedMessage }
            guard v1.int(1) == OfflineType.connectionResponse.rawValue else { return }
            guard try v1.message(3)?.int(3) != 2 else { throw QuickShareError.declined }
            channel = pendingChannel // everything after this point is encrypted
            startKeepAlive()
            try sendPairedKeyEncryption(qrSignature: qr?.signature(over: channel!.authKey))
            step = .pairedEncryption
        default:
            throw QuickShareError.protocolViolation("unexpected plain frame")
        }
    }

    override func received(sharing type: SharingType, _ frame: ProtoMessage) throws {
        switch (step, type) {
        case (.pairedEncryption, .pairedKeyEncryption):
            try sendPairedKeyResult()
            step = .pairedResult
        case (.pairedResult, .pairedKeyResult):
            try sendIntroduction()
            step = .consent
            setDeadline(90)
            report(.waitingForAcceptance(pin: channel?.pin ?? ""))
        case (.consent, .response):
            switch try frame.message(3)?.int(1) {
            case 1:
                step = .sending
                setDeadline(60)
                report(.sending(0))
                try sendTexts()
                startMeasuring()
                try fillPipe()
            case 3: throw QuickShareError.peerOutOfSpace
            case 4: throw QuickShareError.unsupportedContent
            case 5: throw QuickShareError.timedOut
            default: throw QuickShareError.declined
            }
        default:
            break
        }
    }

    // MARK: Content

    private func prepareItems() throws {
        for item in items {
            switch item {
            case .file(let url):
                guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey, .isRegularFileKey]),
                      values.isRegularFile == true, let size = values.fileSize,
                      FileManager.default.isReadableFile(atPath: url.path) else {
                    throw QuickShareError.fileUnreadable(url.lastPathComponent)
                }
                let mime = values.contentType?.preferredMIMEType ?? "application/octet-stream"
                files.append(OutgoingFile(url: url, name: Self.androidSafe(url.lastPathComponent), size: Int64(size), mime: mime,
                                          type: Self.attachmentType(mime: mime, ext: url.pathExtension)))
                totalBytes += Int64(size)
            case .text(let text):
                texts.append((.random(in: .min ... .max), Data(text.utf8), false, String(text.prefix(60))))
            case .link(let url):
                texts.append((.random(in: .min ... .max), Data(url.absoluteString.utf8), true, url.host() ?? "Link"))
            }
        }
    }

    static func androidSafe(_ name: String) -> String {
        name.replacingOccurrences(of: "[/\\\\?%*:|\"<>=\\p{Cntrl}]", with: "_", options: .regularExpression)
    }

    static func attachmentType(mime: String, ext: String) -> Int {
        if mime.hasPrefix("image/") { return 1 }
        if mime.hasPrefix("video/") { return 2 }
        if ext.lowercased() == "apk" { return 3 }
        if mime.hasPrefix("audio/") { return 4 }
        return 0
    }

    private func sendIntroduction() throws {
        try sendSharing(.introduction) {
            $0.message(2) {
                for file in files {
                    $0.message(1) {
                        $0.string(1, file.name)
                        $0.int(2, file.type)
                        $0.int(3, file.id)
                        $0.int(4, file.size)
                        $0.string(5, file.mime)
                    }
                }
                for text in texts {
                    $0.message(2) {
                        $0.string(2, text.title)
                        $0.int(3, text.isLink ? 2 : 1)
                        $0.int(4, text.id)
                        $0.int(5, text.body.count)
                    }
                }
            }
        }
    }

    private func sendTexts() throws {
        for text in texts { try sendBytes(text.body, id: text.id) }
    }

    /// Keeps a few chunks queued so the network never waits for the disk, and no more than that,
    /// so a 20 GB video never fills memory.
    private func fillPipe() throws {
        while step == .sending, !isClosed, chunksInFlight < Self.maxChunksInFlight, fileIndex < files.count {
            let file = files[fileIndex]
            if handle == nil {
                guard let opened = try? FileHandle(forReadingFrom: file.url) else { throw QuickShareError.fileUnreadable(file.name) }
                handle = opened
                offset = 0
            }
            if offset == file.size {
                try? handle?.close()
                handle = nil
                fileIndex += 1
                try enqueue(file, offset: file.size, body: nil)
            } else {
                let want = Int(min(Int64(Self.chunkSize), file.size - offset))
                guard let body = try? handle?.read(upToCount: want), !body.isEmpty else {
                    throw QuickShareError.fileUnreadable(file.name)
                }
                try enqueue(file, offset: offset, body: body)
                offset += Int64(body.count)
            }
        }
        if step == .sending, chunksInFlight == 0, fileIndex >= files.count {
            step = .goodbye // the phone closes the connection once it has everything
            // The last few megabytes may still be on their way, and on slow Wi-Fi that takes a while.
            setDeadline(60)
        }
    }

    private func enqueue(_ file: OutgoingFile, offset: Int64, body: Data?) throws {
        chunksInFlight += 1
        try sendChunk(id: file.id, isFile: true, fileName: file.name, total: file.size, offset: offset, body: body,
                      last: body == nil) { [weak self] in
            guard let self else { return }
            self.chunksInFlight -= 1
            self.sentBytes += Int64(body?.count ?? 0)
            self.setDeadline(60)
            if Date().timeIntervalSince(self.lastProgress) > 0.1 {
                self.lastProgress = Date()
                self.report(.sending(Double(self.sentBytes) / Double(max(self.totalBytes, 1))))
            }
            self.attempt { try self.fillPipe() }
        }
    }

    override func deadlinePassed() {
        // Everything was handed over and the phone simply didn't say goodbye.
        step == .goodbye ? finish(nil) : fail(.timedOut)
    }

    override func peerFinished() {
        switch step {
        case .goodbye: finish(nil)
        case .sending where fileIndex >= files.count: finish(nil)
        case .consent, .sending: fail(.cancelledByPeer)
        default: fail(.connectionLost)
        }
    }

    override func ended(_ error: QuickShareError?) {
        try? handle?.close()
        handle = nil
        report(error.map { .failed($0) } ?? .finished)
        DispatchQueue.main.async { self.onPhase = nil }
    }

    private func report(_ phase: Phase) {
        DispatchQueue.main.async { self.onPhase?(phase) }
    }
}
