import AppKit
import SwiftUI

@main
struct DropBridgeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel.shared

    var body: some Scene {
        Window("DropBridge", id: "main") {
            MainView().environment(model)
        }
        .defaultSize(width: 520, height: 620)
        .windowResizability(.contentMinSize)
        .commands { FileCommands(model: model) }

        Settings { SettingsView().environment(model) }

        MenuBarExtra {
            MenuBarContent().environment(model)
        } label: {
            MenuBarLabel().environment(model)
        }
    }
}

struct FileCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Choose Files to Send…") { FileChooser.run(model) }.keyboardShortcut("o")
            Button("Send Clipboard") { model.openMainWindow(); model.addClipboard() }.keyboardShortcut("v", modifiers: [.command, .shift])
            Divider()
            Button("Open Save Folder") { NSWorkspace.shared.open(model.saveFolder) }
            Button("Clear Finished Transfers") { model.clearFinished() }
                .disabled(!model.transfers.contains { !$0.state.isActive })
        }
    }
}

/// Always on screen, so it is also where the app learns how to open its window.
struct MenuBarLabel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Image(systemName: model.bridge != nil ? "arrow.left.arrow.right.circle.fill" : "arrow.left.arrow.right.circle")
            .accessibilityLabel("DropBridge")
            .onAppear {
                model.openMainWindow = {
                    openWindow(id: "main")
                    NSApp.activate()
                }
            }
    }
}

struct MenuBarContent: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Button("Open DropBridge") { model.openMainWindow() }
        Button("Choose Files to Send…") { FileChooser.run(model) }
        Button("Send Clipboard") { model.openMainWindow(); model.addClipboard() }
        Divider()
        Toggle("Visible to Phones", isOn: $model.isVisible)
        SettingsLink { Text("Settings…") }
        Divider()
        Button("Quit DropBridge") { NSApp.terminate(nil) }
    }
}

@MainActor
enum FileChooser {
    static func run(_ model: AppModel) {
        model.openMainWindow()
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.prompt = "Add"
        panel.message = "Choose files or folders to send to your phone. Folders are sent as a zip."
        if panel.runModal() == .OK { model.add(files: panel.urls) }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Notifier.shared.launch()
        AppModel.shared.launch()
        NSApp.servicesProvider = self
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Files dropped on the Dock icon, opened with DropBridge, or handed over by the Share menu.
    func application(_ application: NSApplication, open urls: [URL]) {
        AppModel.shared.add(files: urls)
        AppModel.shared.openMainWindow()
    }

    /// Finder › right-click › Services › Send to Phone.
    @objc func sendFiles(_ board: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        AppModel.shared.add(files: urls)
        AppModel.shared.openMainWindow()
    }
}
