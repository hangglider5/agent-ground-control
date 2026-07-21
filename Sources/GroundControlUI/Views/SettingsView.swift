import SwiftUI

public struct SettingsView: View {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var model: AppModel
    @State private var resetPhrase = ""

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some View {
        Form {
            Section("Daemon") {
                LabeledContent("Connection", value: connectionDescription)
                LabeledContent("LaunchAgent", value: launchAgentDescription)
                launchAgentControls
                if let failure = model.launchAgentFailure {
                    Text(failure.message).foregroundStyle(.red)
                }
            }

            Section("Local data") {
                LabeledContent("Snapshots and findings", value: "Retained for 7 days")
                LabeledContent("Plans and receipts", value: "Retained for 30 days")
                LabeledContent("Database", value: model.databaseURL?.path ?? "Unavailable")
                    .textSelection(.enabled)
                Label(
                    "No cloud sync, analytics upload, LLM API, or external network service is used.",
                    systemImage: "lock.shield"
                )
                .foregroundStyle(.secondary)
            }

            Section("Reset local data") {
                Text(
                    "Deletes Ground Control snapshots, findings, plans, and receipts only. Agent processes and resources are not stopped or deleted."
                )
                .foregroundStyle(.secondary)
                TextField("Type RESET LOCAL DATA", text: $resetPhrase)
                Button("Reset local data", role: .destructive) {
                    let phrase = resetPhrase
                    resetPhrase = ""
                    Task { await model.resetLocalData(typedPhrase: phrase) }
                }
                .disabled(!model.canResetLocalData(typedPhrase: resetPhrase))
                .help(model.resetDisabledReason(typedPhrase: resetPhrase) ?? "")
                if let failure = model.settingsFailure {
                    Text(failure.message).foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
        .padding(24)
        .navigationTitle("Settings")
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            await model.refreshLaunchAgentStatus()
        }
    }

    @ViewBuilder
    private var launchAgentControls: some View {
        switch model.launchAgentStatus {
        case .enabled:
            Button("Disable automatic daemon startup") {
                Task { await model.unregisterLaunchAgent() }
            }
        case .requiresApproval:
            Button("Open Login Items settings") { model.openLaunchAgentApprovalSettings() }
        case .notRegistered, .registrationRecordMissing:
            if let title = model.launchAgentStatus.settingsPresentation.registrationActionTitle {
                Button(title) { model.registerLaunchAgent() }
            }
        case .notFound:
            Text("The installed app is missing its packaged LaunchAgent resources. Reinstall the app.")
                .foregroundStyle(.secondary)
        }
    }

    private var connectionDescription: String {
        switch model.connectionState {
        case .connecting: "Connecting"
        case .connected: "Connected"
        case .disconnected(let reason): "Disconnected · \(reason)"
        }
    }

    private var launchAgentDescription: String {
        model.launchAgentStatus.settingsPresentation.description
    }
}
