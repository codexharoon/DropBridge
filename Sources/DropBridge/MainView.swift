import QuickShareKit
import SwiftUI
import UserNotifications

struct MainView: View {
    @Environment(AppModel.self) private var model
    @State private var isTargeted = false
    @State private var notifications = Notifier.shared.status
    private var hasActive: Bool { model.transfers.contains { $0.state.isActive } }

    var body: some View {
        @Bindable var model = model
        ScrollView {
            VStack(spacing: 20) {
                VStack(spacing: 10) {
                    BridgeView(activity: model.bridge)
                    StatusLine()
                }
                // Something is waiting or moving: that comes first. Finished transfers drop below.
                if hasActive { TransferList() }
                if model.isOnSlowWiFi, hasActive || !model.tray.isEmpty { SlowWiFiCard() }
                if !model.airDropped.isEmpty { AirDropCard() }
                if model.tray.isEmpty { DropPrompt(isTargeted: isTargeted) } else { SendPanel() }
                if !hasActive, !model.transfers.isEmpty { TransferList() }
                if notifications == .notDetermined || notifications == .denied { NotificationCard(isDenied: notifications == .denied) }
            }
            .padding(24)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
        }
        .frame(minWidth: 460, minHeight: 480)
        .dropDestination(for: URL.self) { urls, _ in
            model.add(files: urls)
            return urls.contains(where: \.isFileURL)
        } isTargeted: { isTargeted = $0 }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button("Send Clipboard", systemImage: "doc.on.clipboard") { model.addClipboard() }
                    .help("Send the copied file, picture, link or text")
                Button("Choose Files", systemImage: "plus") { FileChooser.run(model) }
                    .help("Choose files to send")
            }
        }
        .alert("Couldn’t Do That", isPresented: .init(get: { model.problem != nil }, set: { if !$0 { model.problem = nil } })) {
            Button("Close", role: .cancel) {}
        } message: { Text(model.problem ?? "") }
        .onAppear { Notifier.shared.onStatus = { notifications = $0 }; Notifier.shared.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in Notifier.shared.refresh() }
    }
}

/// The app in one drawing: Mac on one side, phone on the other, and the span filling in the direction files travel.
/// Blue is always the Mac end and green the phone end.
struct BridgeView: View {
    let activity: (direction: Transfer.Direction, fraction: Double)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Drawn from the sending end, so filling it always moves with the files.
    private struct Span: Shape {
        var fromPhone = false
        func path(in rect: CGRect) -> Path {
            let mac = CGPoint(x: rect.minX, y: rect.maxY - 3), phone = CGPoint(x: rect.maxX, y: rect.maxY - 3)
            return Path { p in
                p.move(to: fromPhone ? phone : mac)
                p.addQuadCurve(to: fromPhone ? mac : phone, control: .init(x: rect.midX, y: rect.minY - rect.height * 0.7))
            }
        }
    }

    private var filled: Double { activity.map { max(0.02, min($0.fraction, 1)) } ?? 0 }

    var body: some View {
        HStack(alignment: .bottom, spacing: 14) {
            Image(systemName: "macbook").font(.system(size: 46, weight: .light)).foregroundStyle(.blue)
            ZStack {
                Span().stroke(.quaternary, style: .init(lineWidth: 5, lineCap: .round))
                Span(fromPhone: activity?.direction == .toMac).trim(from: 0, to: filled)
                    .stroke(LinearGradient(colors: [.blue, .green], startPoint: .leading, endPoint: .trailing),
                            style: .init(lineWidth: 5, lineCap: .round))
                    .opacity(activity == nil ? 0 : 1)
                    .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: filled)
            }
            .frame(width: 170, height: 50)
            Image(systemName: "smartphone").font(.system(size: 42, weight: .light)).foregroundStyle(.green)
        }
        .accessibilityElement()
        .accessibilityLabel("Mac and phone")
        .accessibilityValue(activity.map { "\($0.direction == .toPhone ? "Sending" : "Receiving"), \(Int($0.fraction * 100)) percent" } ?? "Idle")
    }
}

struct StatusLine: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(spacing: 8) {
            if !model.isOnline {
                Label("Connect this Mac to the same Wi-Fi as your phone.", systemImage: "wifi.slash")
            } else if model.receiverStatus == .blocked || model.nearby.isBlocked {
                Label("macOS is blocking DropBridge from your local network.", systemImage: "exclamationmark.triangle")
                Button("Open Privacy Settings") {
                    openURL(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")!)
                }
            } else {
                switch model.receiverStatus {
                case .visible: Text("Your phone can find this Mac as **\(model.macName)**")
                case .off:
                    Text("This Mac is hidden from phones.")
                    Button("Make Visible") { model.isVisible = true }
                case .failed: Text("Couldn’t go online. Trying again…")
                default: Text("Getting ready…")
                }
            }
        }
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
    }
}

struct DropPrompt: View {
    @Environment(AppModel.self) private var model
    let isTargeted: Bool

    /// A phone that announces itself has Quick Share open to receive, so it is a place to send to.
    private var ready: String? {
        if let device = model.nearby.devices.first { return "\(device.name) is ready to receive" }
        return model.nearby.hiddenCount > 0 ? "A phone nearby is ready to receive" : nil
    }

    var body: some View {
        VStack(spacing: 14) {
            if model.isPreparing {
                ProgressView("Getting files ready…")
            } else {
                Text(isTargeted ? "Drop to add" : "Drop files here to send them to your phone").font(.title3.weight(.medium))
                Button("Choose Files…") { FileChooser.run(model) }.buttonStyle(.borderedProminent).controlSize(.large)
                if let ready { Label(ready, systemImage: "smartphone").foregroundStyle(.green).font(.callout.weight(.medium)) }
                Text("To send from the phone, open the photo or file there first. Then tap Share, Quick Share, and pick this Mac. Opening Quick Share by itself only lets the phone receive.")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 170)
        .padding()
        .background {
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(isTargeted ? AnyShapeStyle(.tint) : AnyShapeStyle(.separator), style: .init(lineWidth: isTargeted ? 3 : 1.5, dash: [7, 5]))
        }
    }
}

struct SendPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("Ready to Send").font(.headline)
                    if model.isPreparing { ProgressView().controlSize(.small) }
                    Spacer()
                    Button("Clear") { model.clearTray() }
                }
                ForEach(Array(model.tray.prefix(4).enumerated()), id: \.offset) { _, item in TrayRow(item: item) }
                if model.tray.count > 4 { Text("and \(model.tray.count - 4) more").foregroundStyle(.secondary) }
                Divider()
                HStack(alignment: .top, spacing: 20) {
                    if let qr = model.qr { CodeView(url: qr.url) }
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Scan with the phone’s camera").font(.headline)
                        Text("Tap the Quick Share link that appears. Sending starts by itself.").foregroundStyle(.secondary)
                        if !model.nearby.devices.isEmpty {
                            Text("Or choose a device").font(.headline).padding(.top, 4)
                            ForEach(model.nearby.devices) { device in
                                Button { model.send(to: device) } label: {
                                    Label(device.name, systemImage: device.kind.symbol).frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .controlSize(.large)
                                .disabled(model.isPreparing)
                            }
                        } else {
                            Text(model.nearby.hiddenCount > 0
                                ? "A phone nearby is hiding its name. To pick it here instead, open Quick Share on the phone and choose Everyone."
                                : "Phones that are open to Everyone in Quick Share also appear here by name.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(10)
        }
    }
}

struct CodeView: View {
    let url: URL

    var body: some View {
        if let image = QRImage.make(url) {
            Image(nsImage: image).interpolation(.none).resizable().scaledToFit()
                .frame(width: 156, height: 156)
                .padding(10)
                .background(.white, in: .rect(cornerRadius: 10)) // cameras need dark on light, in both appearances
                .clipShape(.rect(cornerRadius: 10))
                .accessibilityLabel("Quick Share code. Scan it with the phone’s camera.")
        }
    }
}

struct TrayRow: View {
    @Environment(AppModel.self) private var model
    let item: SendItem

    var body: some View {
        HStack(spacing: 10) {
            switch item {
            case .file(let url):
                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 24, height: 24).accessibilityHidden(true)
            case .text: Image(systemName: "text.alignleft").frame(width: 24)
            case .link: Image(systemName: "link").frame(width: 24)
            }
            Text(AppModel.describe([item])).lineLimit(1).truncationMode(.middle)
            Spacer()
            Button("Remove", systemImage: "xmark.circle.fill") { model.remove(item) }
                .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary).frame(width: 24, height: 24).contentShape(.rect)
                .help("Remove")
        }
    }
}

struct AirDropCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        GroupBox {
            HStack(spacing: 12) {
                Image(systemName: "dot.radiowaves.left.and.right").font(.title2).foregroundStyle(.blue).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Arrived by AirDrop").font(.headline)
                    Text(AppModel.describe(model.airDropped.map(SendItem.file))).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                Button("Not Now") { model.dismissAirDropped() }
                Button("Send to Phone") { model.sendAirDropped() }.buttonStyle(.borderedProminent)
            }
            .padding(8)
        }
    }
}

struct SlowWiFiCard: View {
    @Environment(\.openURL) private var openURL

    var body: some View {
        HStack(spacing: 12) {
            Label("This Mac is on 2.4 GHz Wi-Fi, which is slow for big files. If your router has a 5 GHz network, join it on both devices.",
                  systemImage: "tortoise")
                .foregroundStyle(.secondary)
            Spacer()
            Button("Wi-Fi Settings") { openURL(URL(string: "x-apple.systempreferences:com.apple.wifi-settings-extension")!) }
        }
        .font(.callout)
    }
}

struct NotificationCard: View {
    let isDenied: Bool
    @Environment(\.openURL) private var openURL

    var body: some View {
        HStack(spacing: 12) {
            Text(isDenied ? "Notifications are off, so requests only appear in this window."
                          : "Accept files from a notification, even when this window is closed.")
                .foregroundStyle(.secondary)
            Spacer()
            if isDenied {
                Button("Notification Settings") { openURL(NotificationSettings.url) }
            } else {
                Button("Turn On Notifications") { Notifier.shared.ask() }
            }
        }
        .font(.callout)
    }
}

enum NotificationSettings {
    static let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=com.haroon.dropbridge")!
}

struct TransferList: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Transfers").font(.headline)
                Spacer()
                if model.transfers.contains(where: { !$0.state.isActive }) { Button("Clear Finished") { model.clearFinished() }.controlSize(.small) }
            }
            ForEach(model.transfers) { TransferRow(transfer: $0) }
        }
    }
}

struct TransferRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
    let transfer: Transfer

    var body: some View {
        GroupBox {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: symbol).font(.title2).foregroundStyle(color).frame(width: 28).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 6) {
                    Text(title).font(.headline)
                    Text(transfer.summary).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                    detail
                }
                Spacer(minLength: 0)
                if !transfer.state.isActive {
                    Button("Dismiss", systemImage: "xmark") { model.dismiss(transfer.id) }
                        .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary).frame(width: 24, height: 24).contentShape(.rect)
                        .help("Dismiss")
                }
            }
            .padding(8)
        }
    }

    @ViewBuilder private var detail: some View {
        switch transfer.state {
        case .connecting:
            HStack { ProgressView().controlSize(.small); cancel }
        case .offered(let offer):
            Text("Check that the phone shows PIN **\(offer.pin)**")
            HStack {
                Button("Decline") { model.respond(transfer.id, accept: false) }
                Button("Accept") { model.respond(transfer.id, accept: true) }.buttonStyle(.borderedProminent)
            }
        case .waiting(let pin):
            Text("Accept on the phone. It should show PIN **\(pin)**")
            cancel
        case .moving(let fraction):
            HStack {
                ProgressView(value: min(max(fraction, 0), 1))
                Text(fraction, format: .percent.precision(.fractionLength(0))).monospacedDigit().foregroundStyle(.secondary)
                cancel
            }
            if let pace = transfer.pace { Text(pace).monospacedDigit().foregroundStyle(.secondary) }
        case .sent: recap
        case .received(let content): recap; actions(content)
        case .failed(let message, let saved):
            Text(message)
            if transfer.direction == .toPhone { Button("Try Again") { model.retry(transfer) } }
            if !saved.files.isEmpty { Text("Saved before it stopped:").foregroundStyle(.secondary); actions(saved) }
        }
    }

    @ViewBuilder private var recap: some View {
        if let text = transfer.recap { Text(text).font(.callout).foregroundStyle(.secondary) }
    }

    private var cancel: some View { Button("Cancel") { model.cancel(transfer.id) } }

    @ViewBuilder private func actions(_ content: ReceivedContent) -> some View {
        ForEach(Array(content.texts.enumerated()), id: \.offset) { _, text in Text(text).lineLimit(4).textSelection(.enabled) }
        ForEach(content.links, id: \.self) { Text($0.absoluteString).lineLimit(2).textSelection(.enabled) }
        HStack {
            if !content.files.isEmpty {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(content.files) }
                Button("AirDrop…") { model.airDrop(content.files) }.help("Pass these on to an iPhone, iPad or another Mac")
            }
            if let link = content.links.first { Button("Open Link") { openURL(link) } }
            if !content.texts.isEmpty || !content.links.isEmpty {
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString((content.texts + content.links.map(\.absoluteString)).joined(separator: "\n"), forType: .string)
                }
            }
        }
    }

    private var title: String {
        let name = transfer.deviceName
        return switch (transfer.state, transfer.direction) {
        case (.connecting, _): "Connecting to \(name)"
        case (.offered, _): "\(name) wants to send you something"
        case (.waiting, _): "Waiting for \(name)"
        case (.moving, .toMac): "Receiving from \(name)"
        case (.moving, .toPhone): "Sending to \(name)"
        case (.received, _): "Received from \(name)"
        case (.sent, _): "Sent to \(name)"
        case (.failed, .toMac): "Not received from \(name)"
        case (.failed, .toPhone): "Not sent to \(name)"
        }
    }

    private var symbol: String {
        switch transfer.state {
        case .received, .sent: "checkmark.circle.fill"
        case .failed: "exclamationmark.circle.fill"
        default: transfer.direction == .toMac ? "arrow.down.circle" : "arrow.up.circle"
        }
    }

    private var color: Color {
        switch transfer.state {
        case .failed: .orange
        default: transfer.direction == .toMac ? .blue : .green
        }
    }
}

extension DeviceKind {
    var symbol: String {
        switch self {
        case .tablet: "ipad.landscape"
        case .laptop: "laptopcomputer"
        case .car: "car"
        case .headset: "visionpro"
        default: "smartphone"
        }
    }
}
