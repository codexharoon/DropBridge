import AppKit
import Network
import Observation
import QuickShareKit
import ServiceManagement

struct Transfer: Identifiable {
    enum Direction { case toMac, toPhone }
    enum State: Equatable {
        case connecting
        case offered(TransferOffer)
        case waiting(pin: String)
        case moving(Double)
        case received(ReceivedContent)
        case sent
        case failed(String, saved: ReceivedContent)

        var isActive: Bool {
            switch self {
            case .received, .sent, .failed: false
            default: true
            }
        }
    }

    let id: UUID
    let direction: Direction
    var deviceName: String
    var summary: String
    var state: State
    var items: [SendItem] = []
    var totalBytes: Int64 = 0
    var meter = SpeedMeter()

    mutating func moved(_ fraction: Double) {
        state = .moving(fraction)
        meter.add(bytes: fraction * Double(totalBytes))
    }

    /// Shown while it moves.
    var pace: String? { meter.remaining(of: Double(totalBytes)) }

    /// Shown once it is done, for anything big enough to have taken a moment.
    var recap: String? {
        guard meter.seconds > 2, totalBytes > 0 else { return nil }
        return "Took \(SpeedMeter.text(seconds: meter.seconds)) at \(SpeedMeter.text(Double(totalBytes) / meter.seconds))"
    }
}

@MainActor @Observable
final class AppModel {
    static let shared = AppModel()

    // Settings
    var macName: String { didSet { save(macName, "macName"); if macName != oldValue { restartReceiver() } } }
    var isVisible: Bool { didSet { save(isVisible, "isVisible"); restartReceiver() } }
    var offersAirDrops: Bool { didSet { save(offersAirDrops, "offersAirDrops"); updateWatcher() } }
    var saveFolder: URL { didSet { save(saveFolder.path, "saveFolder") } }

    // Live state
    private(set) var receiverStatus = Receiver.Status.off
    private(set) var nearby = Discovery.Snapshot()
    private(set) var isOnline = true
    private(set) var isOnSlowWiFi = false
    private(set) var tray: [SendItem] = []
    private(set) var isPreparing = false
    private(set) var qr: QRSession?
    private(set) var transfers: [Transfer] = []
    private(set) var airDropped: [URL] = []
    var problem: String?

    @ObservationIgnored var openMainWindow: () -> Void = {}
    @ObservationIgnored private let receiver = Receiver()
    @ObservationIgnored private lazy var discovery = Discovery(ignoring: receiver.endpointID)
    @ObservationIgnored private var incoming: [UUID: IncomingTransfer] = [:]
    @ObservationIgnored private var outgoing: [UUID: OutgoingTransfer] = [:]
    @ObservationIgnored private let paths = NWPathMonitor()
    @ObservationIgnored private lazy var watcher = AirDropWatcher { [weak self] urls in self?.airDropArrived(urls) }
    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private var restart: DispatchWorkItem?

    static let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
    static var computerName: String { Host.current().localizedName ?? "Mac" }

    private init() {
        defaults.register(defaults: ["isVisible": true, "offersAirDrops": true])
        macName = defaults.string(forKey: "macName") ?? Self.computerName
        isVisible = defaults.bool(forKey: "isVisible")
        offersAirDrops = defaults.bool(forKey: "offersAirDrops")
        saveFolder = defaults.string(forKey: "saveFolder").map { URL(fileURLWithPath: $0) } ?? Self.downloads
    }

    private func save(_ value: Any, _ key: String) { defaults.set(value, forKey: key) }

    func launch() {
        OutgoingFiles.removeLeftovers()
        receiver.onStatus = { [weak self] status in MainActor.assumeIsolated { self?.receiverStatus = status } }
        receiver.onPhase = { [weak self] transfer, phase in MainActor.assumeIsolated { self?.incomingChanged(transfer, phase) } }
        discovery.onChange = { [weak self] snapshot in MainActor.assumeIsolated { self?.nearby = snapshot } }
        discovery.onScan = { [weak self] device, session in MainActor.assumeIsolated { self?.phoneScanned(device, session) } }
        paths.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            let slow = path.usesInterfaceType(.wifi) && WiFi.isOnSlowBand
            DispatchQueue.main.async { self?.isOnline = online; self?.isOnSlowWiFi = slow }
        }
        paths.start(queue: .global())
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.restartReceiver(); self?.discovery.start() }
        }
        restartReceiver()
        discovery.start()
        updateWatcher()
    }

    /// Waits a moment, so typing a new name doesn't re-announce this Mac on every key.
    private func restartReceiver() {
        restart?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard self.isVisible else { return self.receiver.stop() }
            let name = self.macName.trimmingCharacters(in: .whitespaces)
            self.receiver.start(name: name.isEmpty ? Self.computerName : name) { [weak self] in
                MainActor.assumeIsolated { self?.saveFolder ?? Self.downloads }
            }
        }
        restart = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: item)
    }

    // MARK: Sending

    func add(files urls: [URL]) {
        let urls = urls.filter { url in url.isFileURL && !tray.contains(.file(url)) }
        guard !urls.isEmpty else { return }
        isPreparing = true
        Task {
            var problems: [String] = []
            for url in urls {
                do { append(.file(try await OutgoingFiles.prepare(url))) } catch { problems.append(url.lastPathComponent) }
            }
            isPreparing = false
            if !problems.isEmpty { problem = "Couldn’t read \(problems.joined(separator: ", ")). Check that you can open it in Finder." }
        }
    }

    func addClipboard() {
        let board = NSPasteboard.general
        if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            add(files: urls)
        } else if let text = board.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            if let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased()), url.host() != nil, !text.contains(where: \.isWhitespace) {
                append(.link(url))
            } else {
                append(.text(text))
            }
        } else if let image = NSImage(pasteboard: board), let url = OutgoingFiles.savePNG(image) {
            append(.file(url))
        } else {
            problem = "There’s nothing on the clipboard to send. Copy a file, picture, link or some text first."
        }
    }

    private func append(_ item: SendItem) {
        guard !tray.contains(item) else { return }
        tray.append(item)
        refreshCode()
    }

    func remove(_ item: SendItem) {
        tray.removeAll { $0 == item }
        refreshCode()
    }

    func clearTray() {
        tray = []
        refreshCode()
    }

    /// A code is only live while there is something to send.
    private func refreshCode() {
        if tray.isEmpty { qr = nil } else if qr == nil { qr = QRSession() }
        if discovery.qr?.url != qr?.url { discovery.qr = qr }
    }

    private func phoneScanned(_ device: NearbyDevice, _ session: QRSession) { send(to: device, session: session) }

    func send(to device: NearbyDevice, session: QRSession? = nil) {
        guard !tray.isEmpty, !isPreparing else { return }
        let items = tray
        clearTray()
        var id = UUID()
        let transfer = OutgoingTransfer(to: device.endpoint, senderName: macName, endpointID: receiver.endpointID,
                                        items: items, qr: session) { [weak self] phase in
            MainActor.assumeIsolated { self?.outgoingChanged(id, phase) }
        }
        id = transfer.id
        outgoing[id] = transfer
        transfers.insert(Transfer(id: id, direction: .toPhone, deviceName: device.name, summary: Self.describe(items),
                                  state: .connecting, items: items, totalBytes: Self.size(items)), at: 0)
        transfer.start()
    }

    private func outgoingChanged(_ id: UUID, _ phase: OutgoingTransfer.Phase) {
        guard let index = transfers.firstIndex(where: { $0.id == id }) else { return }
        switch phase {
        case .connecting: transfers[index].state = .connecting
        case .waitingForAcceptance(let pin): transfers[index].state = .waiting(pin: pin)
        case .sending(let fraction): transfers[index].moved(fraction)
        case .finished:
            transfers[index].moved(1)
            transfers[index].state = .sent
            outgoing[id] = nil
            Notifier.shared.sent(transfers[index])
        case .failed(let error):
            transfers[index].state = .failed(error.userMessage, saved: .init())
            outgoing[id] = nil
        }
    }

    /// Puts the same items back in the tray, with a fresh code.
    func retry(_ transfer: Transfer) {
        transfers.removeAll { $0.id == transfer.id }
        transfer.items.forEach(append)
    }

    // MARK: Receiving

    private func incomingChanged(_ transfer: IncomingTransfer, _ phase: IncomingTransfer.Phase) {
        let id = transfer.id
        if case .offered(let offer) = phase {
            incoming[id] = transfer
            let row = Transfer(id: id, direction: .toMac, deviceName: offer.deviceName, summary: Self.describe(offer), state: .offered(offer), totalBytes: offer.totalBytes)
            transfers.insert(row, at: 0)
            Notifier.shared.offered(row, pin: offer.pin) { [weak self] in self?.openMainWindow() }
            return
        }
        guard let index = transfers.firstIndex(where: { $0.id == id }) else { return }
        switch phase {
        case .receiving(let fraction): transfers[index].moved(fraction)
        case .finished(let content):
            transfers[index].moved(1)
            transfers[index].state = .received(content)
            incoming[id] = nil
            Notifier.shared.withdrawOffer(id)
            Notifier.shared.received(transfers[index])
            if !content.files.isEmpty {
                DistributedNotificationCenter.default().post(name: .init("com.apple.DownloadFileFinished"), object: content.files[0].path)
            }
        case .failed(let error, let saved):
            if case .moving = transfers[index].state, error != .cancelledHere { Notifier.shared.notReceived(transfers[index], error.userMessage) }
            transfers[index].state = .failed(error.userMessage, saved: saved)
            incoming[id] = nil
            Notifier.shared.withdrawOffer(id)
        case .connecting, .offered: break
        }
    }

    /// Returns false if the request is no longer waiting for an answer.
    @discardableResult
    func respond(_ id: UUID, accept: Bool) -> Bool {
        Notifier.shared.withdrawOffer(id)
        guard let transfer = incoming[id], let row = transfers.first(where: { $0.id == id }), case .offered = row.state else { return false }
        transfer.respond(accept: accept)
        if !accept { transfers.removeAll { $0.id == id }; incoming[id] = nil }
        return true
    }

    func cancel(_ id: UUID) {
        incoming[id]?.cancel()
        outgoing[id]?.cancel()
    }

    func dismiss(_ id: UUID) { transfers.removeAll { $0.id == id && !$0.state.isActive } }
    func clearFinished() { transfers.removeAll { !$0.state.isActive } }

    // MARK: AirDrop

    private func updateWatcher() { offersAirDrops ? watcher.start(folder: Self.downloads) : watcher.stop() }

    private func airDropArrived(_ urls: [URL]) {
        airDropped = Array((airDropped + urls).suffix(50))
        Notifier.shared.airDropped(airDropped)
    }

    func sendAirDropped() {
        add(files: airDropped.filter { FileManager.default.fileExists(atPath: $0.path) })
        airDropped = []
    }

    func dismissAirDropped() { airDropped = [] }

    func airDrop(_ files: [URL]) {
        guard let service = NSSharingService(named: .sendViaAirDrop), service.canPerform(withItems: files) else {
            problem = "AirDrop isn’t available. Turn on Wi-Fi and Bluetooth, then try again."
            return
        }
        service.perform(withItems: files)
    }

    // MARK: Wording

    private static func size(_ items: [SendItem]) -> Int64 {
        items.reduce(0) { sum, item in
            guard case .file(let url) = item else { return sum }
            return sum + Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }

    static func describe(_ items: [SendItem]) -> String {
        guard let first = items.first else { return "" }
        let name = switch first {
        case .file(let url): url.lastPathComponent
        case .link(let url): url.host() ?? "Link"
        case .text(let text): "“\(text.prefix(40))\(text.count > 40 ? "…" : "")”"
        }
        return items.count == 1 ? name : "\(name) and \(items.count - 1) more"
    }

    static func describe(_ offer: TransferOffer) -> String {
        guard let first = offer.items.first else { return "" }
        let size = ByteCountFormatter.string(fromByteCount: offer.totalBytes, countStyle: .file)
        let name = offer.items.count == 1 ? first.name : "\(first.name) and \(offer.items.count - 1) more"
        return first.kind == .file ? "\(name), \(size)" : name
    }

    /// Progress of the first running transfer, for the bridge drawing.
    var bridge: (direction: Transfer.Direction, fraction: Double)? {
        for transfer in transfers.reversed() {
            if case .moving(let fraction) = transfer.state { return (transfer.direction, fraction) }
        }
        return nil
    }
}
