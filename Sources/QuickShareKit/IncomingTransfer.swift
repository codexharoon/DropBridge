import CryptoKit
import Foundation
import Network

public struct TransferOffer: Equatable, Sendable {
    public struct Item: Equatable, Sendable {
        public enum Kind: Sendable { case file, text, link }
        public let kind: Kind
        public let name: String
        public let size: Int64
    }
    public let deviceName: String
    public let deviceKind: DeviceKind
    public let pin: String
    public let items: [Item]
    public var totalBytes: Int64 { items.reduce(0) { $0 + $1.size } }
}

public struct ReceivedContent: Equatable, Sendable {
    public var files: [URL] = []
    public var texts: [String] = []
    public var links: [URL] = []
    public init() {}
}

/// Phone → Mac. This side is the "server" of the Quick Share protocol.
public final class IncomingTransfer: PeerConnection {
    public enum Phase: Equatable, Sendable {
        case connecting
        case offered(TransferOffer)
        case receiving(Double)
        case finished(ReceivedContent)
        /// Files that were already complete when it stopped are kept, and listed here.
        case failed(QuickShareError, saved: ReceivedContent)
    }

    private enum Step {
        case request, clientInit, clientFinish, response, pairedEncryption, pairedResult, introduction, consent, receiving, done
    }

    private struct PendingFile {
        let name: String
        let folders: [String]
        let size: Int64
        var received: Int64 = 0
        var temporary: URL?
        var handle: FileHandle?
    }

    public let id = UUID()
    /// Called on the main thread.
    var onPhase: ((IncomingTransfer, Phase) -> Void)?

    private let saveFolder: URL
    private var step = Step.request
    private var deviceName = "Android device"
    private var deviceKind = DeviceKind.phone
    private let privateKey = P256.KeyAgreement.PrivateKey()
    private var clientInit = Data(), serverInit = Data(), commitment = Data()
    private var pendingChannel: SecureChannel?
    private var files: [Int64: PendingFile] = [:]
    private var texts: [Int64: Bool] = [:] // value: is it a link?
    private var content = ReceivedContent()
    private var expectedBytes: Int64 = 0
    private var receivedBytes: Int64 = 0
    private var lastProgress = Date.distantPast
    private var rootFolders: [String: URL] = [:]
    private var qrSignature: Data?

    init(connection: NWConnection, saveFolder: URL) {
        self.saveFolder = saveFolder
        super.init(connection: connection)
    }

    public func respond(accept: Bool) {
        queue.async { [self] in
            guard !isClosed, step == .consent else { return }
            accept ? attempt { try self.accept() } : reject(status: 2, .cancelledHere)
        }
    }

    public func cancel() {
        queue.async { [self] in
            guard !isClosed else { return }
            if step == .receiving { try? sendSharing(.cancel) }
            fail(.cancelledHere)
        }
    }

    /// Whether the sender proved it is the device that showed this code. Phones use this to skip the question.
    public func isFromDevice(showing code: URL) -> Bool {
        queue.sync {
            guard let qrSignature, let channel, let scan = QRSession.scan(code),
                  let signature = try? P256.Signing.ECDSASignature(rawRepresentation: qrSignature) else { return false }
            return scan.key.isValidSignature(signature, for: channel.authKey.data)
        }
    }

    // MARK: Handshake

    override func received(handshake raw: Data) throws {
        switch step {
        case .request:
            guard let v1 = try ProtoMessage(raw).message(2), v1.int(1) == OfflineType.connectionRequest.rawValue,
                  let request = try v1.message(2) else { throw QuickShareError.malformedMessage }
            if let info = request.bytes(6).flatMap(EndpointInfo.init) {
                deviceKind = info.kind
                if let name = info.name, !name.isEmpty { deviceName = name }
            }
            step = .clientInit
        case .clientInit:
            commitment = try Ukey2.commitment(fromClientInit: raw)
            clientInit = raw
            serverInit = Ukey2.serverInit(privateKey.publicKey)
            send(raw: serverInit)
            step = .clientFinish
        case .clientFinish:
            let peer = try Ukey2.publicKey(fromClientFinish: raw, commitment: commitment)
            pendingChannel = try SecureChannel(privateKey: privateKey, peer: peer, clientInit: clientInit,
                                               serverInit: serverInit, isServer: true)
            step = .response
        case .response:
            guard let v1 = try ProtoMessage(raw).message(2) else { throw QuickShareError.malformedMessage }
            guard v1.int(1) == OfflineType.connectionResponse.rawValue else { return } // e.g. an early keep-alive
            guard try v1.message(3)?.int(3) != 2 else { throw QuickShareError.cancelledByPeer }
            sendConnectionResponse()
            channel = pendingChannel // everything after this point is encrypted
            startKeepAlive()
            try sendPairedKeyEncryption()
            step = .pairedEncryption
        default:
            throw QuickShareError.protocolViolation("unexpected plain frame")
        }
    }

    override func received(sharing type: SharingType, _ frame: ProtoMessage) throws {
        switch (step, type) {
        case (.pairedEncryption, .pairedKeyEncryption):
            qrSignature = try frame.message(4)?.bytes(4)
            try sendPairedKeyResult()
            step = .pairedResult
        case (.pairedResult, .pairedKeyResult):
            step = .introduction
        case (.introduction, .introduction):
            guard let introduction = try frame.message(2) else { throw QuickShareError.malformedMessage }
            try offer(introduction)
        default:
            break
        }
    }

    // MARK: Asking

    private func offer(_ introduction: ProtoMessage) throws {
        var items: [TransferOffer.Item] = []
        for meta in try introduction.messages(1) {
            guard let id = meta.int64(3), let size = meta.int64(4), size >= 0, files[id] == nil else {
                throw QuickShareError.malformedMessage
            }
            let (sum, overflow) = expectedBytes.addingReportingOverflow(size)
            guard !overflow else { throw QuickShareError.malformedMessage }
            expectedBytes = sum
            let name = SafeFiles.component(meta.string(1))
            files[id] = PendingFile(name: name, folders: SafeFiles.folderComponents(meta.string(7)), size: size)
            items.append(.init(kind: .file, name: name, size: size))
        }
        for meta in try introduction.messages(2) {
            guard let id = meta.int64(4) else { throw QuickShareError.malformedMessage }
            let isLink = meta.int(3) == 2
            texts[id] = isLink
            items.append(.init(kind: isLink ? .link : .text, name: meta.string(2) ?? (isLink ? "Link" : "Text"),
                               size: max(0, meta.int64(5) ?? 0)))
        }
        guard !items.isEmpty else { return reject(status: 4, .unsupportedContent) }

        let space = try? saveFolder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
        if let space, space > 0, expectedBytes > space - 200_000_000 { return reject(status: 3, .notEnoughSpaceHere) }

        step = .consent
        setDeadline(60)
        report(.offered(TransferOffer(deviceName: deviceName, deviceKind: deviceKind,
                                      pin: channel?.pin ?? "", items: items)))
    }

    private func reject(status: Int, _ error: QuickShareError) {
        try? sendSharing(.response) { $0.message(3) { $0.int(1, status) } }
        fail(error)
    }

    private func accept() throws {
        do { try FileManager.default.createDirectory(at: saveFolder, withIntermediateDirectories: true) }
        catch { return reject(status: 2, .fileUnwritable(saveFolder.lastPathComponent)) }
        step = .receiving
        setDeadline(60)
        startMeasuring()
        report(.receiving(0))
        try sendSharing(.response) { $0.message(3) { $0.int(1, 1) } }
    }

    // MARK: Content

    override func received(file chunk: PayloadChunk) throws {
        guard step == .receiving, files[chunk.id] != nil else { throw QuickShareError.protocolViolation("unknown file") }
        setDeadline(60)
        try write(chunk.body, offset: chunk.offset, last: chunk.isLast, id: chunk.id)
    }

    override func received(bytes payload: Data, id: Int64) throws -> Bool {
        if files[id] != nil { // small files may arrive as a single message
            guard step == .receiving else { throw QuickShareError.protocolViolation("file before approval") }
            try write(payload, offset: 0, last: true, id: id)
            return true
        }
        guard let isLink = texts[id] else { return false }
        guard step == .receiving else { throw QuickShareError.protocolViolation("text before approval") }
        let text = String(decoding: payload, as: UTF8.self)
        if isLink, let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
           ["http", "https"].contains(url.scheme?.lowercased()) {
            content.links.append(url)
        } else {
            content.texts.append(text)
        }
        texts[id] = nil
        completeIfDone()
        return true
    }

    private func write(_ body: Data, offset: Int64, last: Bool, id: Int64) throws {
        var file = files[id]!
        guard offset == file.received, file.received + Int64(body.count) <= file.size else {
            throw QuickShareError.protocolViolation("file offset")
        }
        do {
            if file.handle == nil {
                let url = saveFolder.appendingPathComponent(".\(UUID().uuidString).dropbridge")
                guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
                file.temporary = url
                file.handle = try FileHandle(forWritingTo: url)
                files[id] = file
            }
            if !body.isEmpty { try file.handle!.write(contentsOf: body) }
            file.received += Int64(body.count)
            receivedBytes += Int64(body.count)
            files[id] = file
            if last {
                guard file.received == file.size else { throw QuickShareError.protocolViolation("file is incomplete") }
                try file.handle!.close()
                let destination = SafeFiles.freeURL(for: file.name, in: try folder(for: file))
                try FileManager.default.moveItem(at: file.temporary!, to: destination)
                SafeFiles.quarantine(destination)
                content.files.append(destination)
                files[id] = nil
            }
        } catch let error as QuickShareError {
            throw error
        } catch {
            throw QuickShareError.fileUnwritable(file.name)
        }
        if !last, Date().timeIntervalSince(lastProgress) > 0.1 {
            lastProgress = Date()
            report(.receiving(expectedBytes == 0 ? 1 : Double(receivedBytes) / Double(expectedBytes)))
        }
        completeIfDone()
    }

    /// Recreates a shared folder. Its top level gets a new name if one is already there, so nothing is merged.
    private func folder(for file: PendingFile) throws -> URL {
        guard let root = file.folders.first else { return saveFolder }
        let base = rootFolders[root] ?? SafeFiles.freeURL(for: root, in: saveFolder)
        rootFolders[root] = base
        let folder = file.folders.dropFirst().reduce(base) { $0.appendingPathComponent($1) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func completeIfDone() {
        guard files.isEmpty, texts.isEmpty, step == .receiving else { return }
        step = .done
        finish(nil)
    }

    override func deadlinePassed() {
        step == .consent ? reject(status: 5, .timedOut) : fail(.timedOut)
    }

    override func peerFinished() {
        fail(step == .consent || step == .receiving ? .cancelledByPeer : .connectionLost)
    }

    override func ended(_ error: QuickShareError?) {
        for file in files.values {
            try? file.handle?.close()
            if let url = file.temporary { try? FileManager.default.removeItem(at: url) }
        }
        files.removeAll()
        report(error.map { .failed($0, saved: content) } ?? .finished(content))
    }

    private func report(_ phase: Phase) {
        DispatchQueue.main.async { self.onPhase?(self, phase) }
    }
}
