import GroundControlModel
import SwiftUI

public struct DemoLabView: View {
    @ObservedObject private var model: AppModel

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Demo Lab").font(.largeTitle.bold())
                Label(
                    "All Demo Lab scenarios are simulated and run only local fixtures.",
                    systemImage: "testtube.2"
                )
                .foregroundStyle(.secondary)

                GroupBox("Simulated scenarios") {
                    VStack(alignment: .leading, spacing: 8) {
                        scenario("Simulated orphan browser")
                        scenario("Simulated port conflict")
                        scenario("Simulated dirty worktree")
                        scenario("Simulated adapter timeout")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                HStack {
                    Button("Start simulated suite") { Task { await model.runDemo(.start) } }
                        .buttonStyle(.borderedProminent)
                        .disabled(!model.canRunDemo(.start))
                        .help(model.demoDisabledReason(for: .start) ?? "")
                    Button("Stop simulated suite") { Task { await model.runDemo(.stop) } }
                        .disabled(!model.canRunDemo(.stop))
                        .help(model.demoDisabledReason(for: .stop) ?? "")
                    Button("Refresh status") { Task { await model.runDemo(.status) } }
                        .disabled(!model.canRunDemo(.status))
                        .help(model.demoDisabledReason(for: .status) ?? "")
                }

                status
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle("Demo Lab")
    }

    private func scenario(_ title: String) -> some View {
        Label(title, systemImage: "sparkles.rectangle.stack")
    }

    @ViewBuilder
    private var status: some View {
        switch model.demoState {
        case .idle:
            Text("Request status to see daemon-owned fixture processes and ports.")
                .foregroundStyle(.secondary)
        case .working:
            ProgressView("Waiting for the daemon…")
        case .failed(let failure):
            Label(failure.message, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.red)
        case .loaded(let runs):
            if runs.isEmpty {
                ContentUnavailableView("No simulated fixtures running", systemImage: "stop.circle")
            } else {
                ForEach(runs) { run in
                    GroupBox("Simulated · \(run.runID.rawValue)") {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Actual fixture PIDs: \(pidList(run))")
                            Text("Actual fixture ports: \(portList(run))")
                            if !run.worktreePaths.isEmpty {
                                Text(
                                    "Fixture worktrees: \(run.worktreePaths.map(AppModel.abbreviatedPath).joined(separator: ", "))"
                                )
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    private func pidList(_ run: DemoRunPresentation) -> String {
        let values = run.fixtureProcessIdentities.map { String($0.pid) }
        return values.isEmpty ? "none" : values.joined(separator: ", ")
    }

    private func portList(_ run: DemoRunPresentation) -> String {
        let values = run.ports.map(String.init)
        return values.isEmpty ? "none" : values.joined(separator: ", ")
    }
}
