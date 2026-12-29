import Foundation
import Network

/// Makes this Mac show up in Quick Share, and accepts what is sent to it.
/// Call from the main thread; callbacks arrive there too.
public final class Receiver {
    public enum Status: Equatable, Sendable { case off, starting, visible, blocked, failed }

    public private(set) var status = Status.off { didSet { if status != oldValue { onStatus?(status) } } }
    public var onStatus: ((Status) -> Void)?
    /// Every phase from the first offer on. Connections that never offer anything stay silent.
    public var onPhase: ((IncomingTransfer, IncomingTransfer.Phase) -> Void)?
    public let endpointID: String
    /// The port in use, once visible.
    public var port: UInt16? { listener?.port?.rawValue }

    private var listener: NWListener?
    private var active: [UUID: (transfer: IncomingTransfer, offered: Bool)] = [:]
    private var retry: DispatchWorkItem?
    private static let maxConnections = 12

    public init(endpointID: String = ServiceIdentity.newEndpointID()) {
        self.endpointID = endpointID
    }

    /// `scannedCode` makes this device advertise the way a phone does after scanning that code.
    public func start(name: String, kind: DeviceKind = .laptop, scannedCode: URL? = nil, saveFolder: @escaping () -> URL) {
        stop()
        status = .starting
        let listener: NWListener
        do { listener = try NWListener(using: .tcp) } catch { status = .failed; return }
        var endpoint = EndpointInfo(name: name, kind: kind)
        endpoint.qrRecord = scannedCode.flatMap(QRSession.scan)?.token
        let info = endpoint.serialized.base64URL
        listener.service = .init(name: ServiceName.make(endpointID: endpointID), type: ServiceName.type,
                                 domain: nil, txtRecord: NWTXTRecord(["n": info]))
        listener.serviceRegistrationUpdateHandler = { [weak self, weak listener] change in
            DispatchQueue.main.async {
                guard let self, self.listener === listener, case .add = change else { return }
                self.status = .visible
            }
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            DispatchQueue.main.async {
                guard let self, self.listener === listener else { return }
                switch state {
                case .waiting(let error): self.status = error.isPrivacyDenial ? .blocked : .starting
                case .failed:
                    self.status = .failed
                    let item = DispatchWorkItem { [weak self] in self?.start(name: name, kind: kind, scannedCode: scannedCode, saveFolder: saveFolder) }
                    self.retry = item
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: item)
                default: break
                }
            }
        }
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            DispatchQueue.main.async {
                guard let self, self.listener === listener, self.active.count < Self.maxConnections else {
                    return connection.cancel()
                }
                self.accept(connection, saveFolder: saveFolder())
            }
        }
        self.listener = listener
        listener.start(queue: .global(qos: .userInitiated))
    }

    /// Stops being visible. Transfers already running carry on.
    public func stop() {
        retry?.cancel()
        retry = nil
        listener?.cancel()
        listener = nil
        status = .off
    }

    private func accept(_ connection: NWConnection, saveFolder: URL) {
        let transfer = IncomingTransfer(connection: connection, saveFolder: saveFolder)
        active[transfer.id] = (transfer, false)
        transfer.onPhase = { [weak self] transfer, phase in
            guard let self, let entry = self.active[transfer.id] else { return }
            var offered = entry.offered
            if case .offered = phase { offered = true }
            switch phase {
            case .finished, .failed: self.active[transfer.id] = nil
            default: self.active[transfer.id] = (transfer, offered)
            }
            if offered { self.onPhase?(transfer, phase) }
        }
        transfer.open()
    }
}

public enum ServiceIdentity {
    public static func newEndpointID() -> String { ServiceName.randomEndpointID() }
}

public struct NearbyDevice: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let kind: DeviceKind
    public let endpoint: NWEndpoint
}

/// Finds phones that are ready to receive.
/// Call from the main thread; callbacks arrive there too.
public final class Discovery {
    public struct Snapshot: Equatable, Sendable {
        public var devices: [NearbyDevice] = []
        /// Devices that are nearby but keep their name private.
        public var hiddenCount = 0
        public var isBlocked = false
        public init() {}
    }

    public private(set) var snapshot = Snapshot() { didSet { if snapshot != oldValue { onChange?(snapshot) } } }
    public var onChange: ((Snapshot) -> Void)?
    /// A phone scanned the current QR code. Fires once per code.
    public var onScan: ((NearbyDevice, QRSession) -> Void)?
    public var qr: QRSession? { didSet { refresh() } }

    private let ownEndpointID: String?
    private var browser: NWBrowser?
    private var results: Set<NWBrowser.Result> = []

    public init(ignoring ownEndpointID: String?) {
        self.ownEndpointID = ownEndpointID
    }

    public func start() {
        stop()
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: ServiceName.type, domain: nil), using: .tcp)
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            guard let self, self.browser === browser else { return }
            switch state {
            case .waiting(let error): self.snapshot.isBlocked = error.isPrivacyDenial
            case .ready: self.snapshot.isBlocked = false
            case .failed:
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                    guard let self, self.browser === browser else { return }
                    self.start()
                }
            default: break
            }
        }
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            guard let self, self.browser === browser else { return }
            self.results = results
            self.refresh()
        }
        self.browser = browser
        browser.start(queue: .main)
    }

    public func stop() {
        browser?.cancel()
        browser = nil
        results = []
        snapshot = Snapshot()
    }

    private func refresh() {
        var next = Snapshot()
        next.isBlocked = snapshot.isBlocked
        var scanned: NearbyDevice?
        for result in results {
            guard case .service(let serviceName, _, _, _) = result.endpoint,
                  let id = ServiceName.endpointID(from: serviceName), id != ownEndpointID,
                  case .bonjour(let record) = result.metadata,
                  let info = record.dictionary["n"].flatMap(Data.init(base64URL:)).flatMap(EndpointInfo.init) else { continue }
            let match = qr?.match(info)
            var name = info.name
            if case .hidden(let revealed) = match { name = revealed }
            guard let name, !name.isEmpty else { next.hiddenCount += 1; continue }
            let device = NearbyDevice(id: id, name: name, kind: info.kind, endpoint: result.endpoint)
            next.devices.append(device)
            if match != nil { scanned = device }
        }
        next.devices.sort { ($0.name, $0.id) < ($1.name, $1.id) }
        snapshot = next
        if let scanned, let session = qr {
            qr = nil // one code, one phone
            onScan?(scanned, session)
        }
    }
}

private extension NWError {
    /// kDNSServiceErr_PolicyDenied: the person said no to local network access.
    var isPrivacyDenial: Bool {
        if case .dns(let code) = self { return code == -65570 }
        return false
    }
}
