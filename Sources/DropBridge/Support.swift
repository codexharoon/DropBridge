import AppKit
import CoreImage.CIFilterBuiltins
import CoreWLAN
import QuickShareKit
import UserNotifications

/// Gets files ready to send. Folders become a zip, because phones receive files one by one.
enum OutgoingFiles {
    private static let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("DropBridge Outgoing")

    static func removeLeftovers() { try? FileManager.default.removeItem(at: temporary) }

    private static func newFolder() throws -> URL {
        let folder = temporary.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    static func prepare(_ url: URL) async throws -> URL {
        let target = url.resolvingSymlinksInPath()
        let values = try target.resourceValues(forKeys: [.isDirectoryKey, .isReadableKey])
        guard values.isReadable == true else { throw CocoaError(.fileReadNoPermission) }
        guard values.isDirectory == true else { return target }
        return try await Task.detached {
            let destination = try newFolder().appendingPathComponent(target.lastPathComponent + ".zip")
            var coordinationError: NSError?
            var copyError: Error?
            // Finder's own way of zipping a folder.
            NSFileCoordinator().coordinate(readingItemAt: target, options: .forUploading, error: &coordinationError) { zip in
                do { try FileManager.default.copyItem(at: zip, to: destination) } catch { copyError = error }
            }
            if let error = coordinationError ?? copyError as NSError? { throw error }
            return destination
        }.value
    }

    static func savePNG(_ image: NSImage) -> URL? {
        guard let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]),
              let folder = try? newFolder() else { return nil }
        let stamp = Date().formatted(.verbatim("\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)).\(minute: .twoDigits).\(second: .twoDigits)", timeZone: .current, calendar: .current))
        let url = folder.appendingPathComponent("Clipboard \(stamp).png")
        return (try? png.write(to: url)) == nil ? nil : url
    }
}

/// Works out speed and time left from the last few seconds, so a slow start doesn't skew it.
struct SpeedMeter: Equatable {
    private struct Sample: Equatable { let time: Date; let bytes: Double }
    private var samples: [Sample] = []
    private var started: Date?
    private(set) var seconds: Double = 0

    mutating func add(bytes: Double, at time: Date = .now) {
        started = started ?? time
        seconds = time.timeIntervalSince(started!)
        samples.append(Sample(time: time, bytes: bytes))
        samples.removeAll { time.timeIntervalSince($0.time) > 5 }
    }

    /// nil until there is enough to go on.
    var bytesPerSecond: Double? {
        guard let first = samples.first, let last = samples.last, last.time.timeIntervalSince(first.time) > 1 else { return nil }
        return (last.bytes - first.bytes) / last.time.timeIntervalSince(first.time)
    }

    static func text(_ bytesPerSecond: Double) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytesPerSecond), countStyle: .file) + "/s"
    }

    static func text(seconds: Double) -> String {
        Duration.seconds(max(1, seconds.rounded())).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide, maximumUnitCount: 2))
    }

    func remaining(of total: Double) -> String? {
        guard let rate = bytesPerSecond, let last = samples.last else { return nil }
        guard rate > 1000 else { return "Waiting for the Wi-Fi…" }
        return "\(Self.text(rate)), about \(Self.text(seconds: (total - last.bytes) / rate)) left"
    }
}

enum WiFi {
    /// 2.4 GHz is the slow, crowded band. Reading it needs no location permission; the network's name would.
    static var isOnSlowBand: Bool {
        guard let interface = CWWiFiClient.shared().interface(), interface.powerOn() else { return false }
        return interface.wlanChannel()?.channelBand == .band2GHz
    }
}

enum QRImage {
    static func make(_ url: URL) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.absoluteString.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: .init(scaleX: 12, y: 12)),
              let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: image, size: output.extent.size)
    }
}

/// Notices files that reach this Mac by AirDrop, so they can go on to the phone.
/// macOS marks each AirDropped file with the name of the process that received it, "sharingd".
@MainActor
final class AirDropWatcher {
    private let onArrival: ([URL]) -> Void
    private var source: DispatchSourceFileSystemObject?
    private var folder: URL?
    private var seen: Set<String> = []
    private var pending: DispatchWorkItem?

    init(onArrival: @escaping ([URL]) -> Void) { self.onArrival = onArrival }

    func start(folder: URL) {
        stop()
        let descriptor = open(folder.path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        self.folder = folder
        seen = Set(names())
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: .write, queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.scheduleCheck() } }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        self.source = source
    }

    func stop() {
        pending?.cancel()
        source?.cancel()
        source = nil
        seen = []
    }

    private func names() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder?.path ?? "")) ?? []).filter { !$0.hasPrefix(".") }
    }

    /// Several files arrive one after another; wait until it goes quiet and offer them together.
    private func scheduleCheck() {
        pending?.cancel()
        let item = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.check() } }
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: item)
    }

    private func check() {
        guard let folder else { return }
        let current = Set(names())
        let fresh = current.subtracting(seen).sorted().map { folder.appendingPathComponent($0) }
        seen = current
        let airDropped = fresh.filter(Self.cameByAirDrop)
        if !airDropped.isEmpty { onArrival(airDropped) }
    }

    nonisolated static func cameByAirDrop(_ url: URL) -> Bool {
        var buffer = [CChar](repeating: 0, count: 512)
        let length = getxattr(url.path, "com.apple.quarantine", &buffer, buffer.count - 1, 0, 0)
        guard length > 0 else { return false }
        let fields = String(cString: buffer).split(separator: ";", omittingEmptySubsequences: false)
        return fields.count > 2 && fields[2] == "sharingd"
    }
}

@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()
    private lazy var center = UNUserNotificationCenter.current()
    private(set) var status = UNAuthorizationStatus.notDetermined
    private var reminders: [UUID: DispatchWorkItem] = [:]
    var onStatus: ((UNAuthorizationStatus) -> Void)?

    func launch() {
        center.delegate = self
        let accept = UNNotificationAction(identifier: "accept", title: "Accept")
        let decline = UNNotificationAction(identifier: "decline", title: "Decline", options: .destructive)
        let show = UNNotificationAction(identifier: "show", title: "Show in Finder", options: .foreground)
        let forward = UNNotificationAction(identifier: "forward", title: "Send to Phone", options: .foreground)
        center.setNotificationCategories([
            .init(identifier: "offer", actions: [accept, decline], intentIdentifiers: []),
            .init(identifier: "received", actions: [show], intentIdentifiers: []),
            .init(identifier: "airdrop", actions: [forward], intentIdentifiers: []),
        ])
        // Requests left over from an earlier run can no longer be answered.
        Task {
            let stale = await center.deliveredNotifications().filter { $0.request.content.categoryIdentifier == "offer" }
            center.removeDeliveredNotifications(withIdentifiers: stale.map(\.request.identifier))
        }
        refresh()
    }

    func refresh() {
        Task {
            status = await center.notificationSettings().authorizationStatus
            onStatus?(status)
        }
    }

    func ask() {
        Task {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
            refresh()
        }
    }

    private func post(_ id: String, _ category: String, _ title: String, _ body: String, info: [String: Any] = [:], sound: Bool = false) {
        guard status == .authorized || status == .provisional else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.categoryIdentifier = category
        content.userInfo = info
        if sound { content.sound = .default }
        center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }

    /// Always notifies, even with the window in front, so a request can be answered from wherever you are.
    func offered(_ transfer: Transfer, pin: String, openWindow: () -> Void) {
        guard status == .authorized || status == .provisional else { return openWindow() }
        let show = { [weak self] in
            self?.post(transfer.id.uuidString, "offer", "\(transfer.deviceName) wants to send you something",
                       "\(transfer.summary)\nPIN \(pin)", info: ["id": transfer.id.uuidString], sound: true)
        }
        show()
        // A banner hides after a few seconds and the phone waits a minute, so ask once more in between.
        let reminder = DispatchWorkItem { [weak self] in
            self?.center.removeDeliveredNotifications(withIdentifiers: [transfer.id.uuidString])
            show()
        }
        reminders[transfer.id] = reminder
        DispatchQueue.main.asyncAfter(deadline: .now() + 25, execute: reminder)
    }

    /// The request was answered or ran out.
    func withdrawOffer(_ id: UUID) {
        reminders.removeValue(forKey: id)?.cancel()
        center.removeDeliveredNotifications(withIdentifiers: [id.uuidString])
        center.removePendingNotificationRequests(withIdentifiers: [id.uuidString])
    }

    func expired() { post("expired", "", "That request has ended", "Ask for it to be sent again, then accept within a minute.") }

    func notReceived(_ transfer: Transfer, _ reason: String) {
        guard !NSApp.isActive else { return }
        post("failed-" + transfer.id.uuidString, "", "Not received from \(transfer.deviceName)", reason)
    }

    func received(_ transfer: Transfer) {
        guard case .received(let content) = transfer.state else { return }
        post("done-" + transfer.id.uuidString, content.files.isEmpty ? "" : "received", "Received from \(transfer.deviceName)", transfer.summary,
             info: ["files": content.files.map(\.path)])
    }

    func sent(_ transfer: Transfer) {
        guard !NSApp.isActive else { return }
        post("sent-" + transfer.id.uuidString, "", "Sent to \(transfer.deviceName)", transfer.summary)
    }

    func airDropped(_ files: [URL]) {
        guard !NSApp.isActive, let first = files.first else { return }
        let name = files.count == 1 ? first.lastPathComponent : "\(first.lastPathComponent) and \(files.count - 1) more"
        post("airdrop", "airdrop", "Arrived by AirDrop", "Send \(name) to your phone?")
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        let id = (info["id"] as? String).flatMap(UUID.init)
        let files = (info["files"] as? [String] ?? []).map { URL(fileURLWithPath: $0) }
        let action = response.actionIdentifier
        await MainActor.run {
            let model = AppModel.shared
            switch action {
            case "accept": if let id, !model.respond(id, accept: true) { Notifier.shared.expired() }
            case "decline": if let id { _ = model.respond(id, accept: false) }
            case "show": NSWorkspace.shared.activateFileViewerSelecting(files)
            case "forward": model.sendAirDropped(); model.openMainWindow()
            case UNNotificationDefaultActionIdentifier: model.openMainWindow()
            default: break
            }
        }
    }
}
