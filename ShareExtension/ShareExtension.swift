import AppKit
import UniformTypeIdentifiers

/// Puts DropBridge in the Share menu, next to AirDrop.
/// It only hands the files to the app, which shows the code and does the sending.
@objc(ShareExtension)
final class ShareExtension: NSViewController {
    private let label = NSTextField(labelWithString: "Opening DropBridge…")

    override func loadView() {
        view = NSView(frame: .init(x: 0, y: 0, width: 280, height: 70))
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                                     label.centerYAnchor.constraint(equalTo: view.centerYAnchor)])
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        Task { @MainActor in await handOver() }
    }

    @MainActor private func handOver() async {
        let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
        var files: [URL] = []
        for provider in items.flatMap({ $0.attachments ?? [] }) {
            if let url = await fileURL(from: provider) { files.append(url) }
        }
        // …/DropBridge.app/Contents/PlugIns/DropBridgeShare.appex
        let app = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        do {
            guard !files.isEmpty else { throw CocoaError(.fileReadUnknown) }
            _ = try await NSWorkspace.shared.open(files, withApplicationAt: app, configuration: .init())
            extensionContext?.completeRequest(returningItems: nil)
        } catch {
            label.stringValue = "Couldn’t hand this over. Drag it to DropBridge."
            try? await Task.sleep(for: .seconds(2.5))
            extensionContext?.cancelRequest(withError: error)
        }
    }

    private func fileURL(from provider: NSItemProvider) async -> URL? {
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            return await withCheckedContinuation { done in
                _ = provider.loadObject(ofClass: URL.self) { url, _ in done.resume(returning: url) }
            }
        }
        // Photos and some other apps share data instead of a file on disk.
        guard let type = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .data) == true }) else { return nil }
        return await withCheckedContinuation { done in
            provider.loadFileRepresentation(forTypeIdentifier: type) { url, _ in
                guard let url else { return done.resume(returning: nil) }
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                let copy = folder.appendingPathComponent(url.lastPathComponent)
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                done.resume(returning: (try? FileManager.default.copyItem(at: url, to: copy)) == nil ? nil : copy)
            }
        }
    }
}
