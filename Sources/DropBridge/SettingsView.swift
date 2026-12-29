import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
    @State private var opensAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginProblem: String?

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                TextField("Name shown on phones", text: $model.macName, prompt: Text(AppModel.computerName))
                Toggle("Visible to phones", isOn: $model.isVisible)
            } footer: {
                Text("Anyone on the same Wi-Fi can see this name and ask to send you something. Nothing is saved until you accept.")
                    .foregroundStyle(.secondary)
            }
            Section {
                LabeledContent("Save received files to") {
                    HStack {
                        Text(model.saveFolder.lastPathComponent)
                        Button("Change…", action: chooseFolder)
                    }
                }
                Toggle("Offer to send AirDropped files to the phone", isOn: $model.offersAirDrops)
            } footer: {
                Text("When an iPhone, iPad or Mac AirDrops something to this Mac, DropBridge offers to pass it on.")
                    .foregroundStyle(.secondary)
            }
            Section {
                LabeledContent("Requests as notifications") {
                    Button("Notification Settings") { openURL(NotificationSettings.url) }
                }
            } footer: {
                Text("Accept or decline from the notification. To keep it on screen until you answer, choose the persistent style there.")
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle("Open at login", isOn: $opensAtLogin)
                if let loginProblem { Text(loginProblem).foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: opensAtLogin) { _, on in
            guard on != (SMAppService.mainApp.status == .enabled) else { return }
            do {
                try on ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister()
                loginProblem = nil
            } catch {
                loginProblem = "macOS didn’t allow this. Move DropBridge to the Applications folder and try again."
                opensAtLogin = SMAppService.mainApp.status == .enabled
            }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.directoryURL = model.saveFolder
        if panel.runModal() == .OK, let url = panel.url { model.saveFolder = url }
    }
}
