import GroundControlModel
import SwiftUI

public struct PopoverView: View {
    @ObservedObject private var model: AppModel
    private let onOpenInspector: (RunID?) -> Void
    private let onInspectFinding: (Finding) -> Void
    private let onQuit: () -> Void

    public init(
        model: AppModel,
        onOpenInspector: @escaping (RunID?) -> Void,
        onInspectFinding: @escaping (Finding) -> Void,
        onQuit: @escaping () -> Void
    ) {
        self.model = model
        self.onOpenInspector = onOpenInspector
        self.onInspectFinding = onInspectFinding
        self.onQuit = onQuit
    }

    public var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    sectionTitle("Agent Runs")
                    if model.runs.isEmpty {
                        Text("No runtimes observed")
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 14)
                    } else {
                        ForEach(model.popoverRuns) { run in
                            runRow(run)
                            Divider().padding(.leading, 42)
                        }
                        if model.hiddenPopoverRunCount > 0 {
                            Text("\(model.hiddenPopoverRunCount) more in Inspector")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                        }
                    }

                    sectionTitle("Needs attention")
                    if model.attentionFindings.isEmpty {
                        Text("No actionable findings")
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 14)
                    } else {
                        ForEach(model.attentionFindings) { finding in
                            findingRow(finding)
                        }
                    }
                }
            }
            .frame(maxHeight: 510)
            Divider()
            footer
        }
        .frame(width: 390)
        .background(.regularMaterial)
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Agent Ground Control")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                Text("\(model.runs.count) runtimes on this Mac")
                    .font(.title2.bold())
                Text(resourceSummary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if model.attentionCount > 0 {
                VStack(spacing: 0) {
                    Text(model.attentionCount, format: .number)
                        .font(.title.bold())
                        .foregroundStyle(.orange)
                    Text("attention")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(16)
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.caption)
            .foregroundStyle(.secondary)
            .textCase(.uppercase)
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 8)
    }

    private func runRow(_ run: AgentRun) -> some View {
        Button {
            model.selectRun(run.id)
            onOpenInspector(run.id)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: stateSymbol(run.state))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(stateColor(run.state))
                    .frame(width: 16)

                VStack(alignment: .leading, spacing: 3) {
                    Text(run.displayName)
                        .font(.headline)
                        .lineLimit(1)
                    Text(contextLine(run))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 3) {
                    Text(memoryText(run))
                        .font(.callout.weight(.medium))
                    Text("\(processes(for: run).count) proc")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(model.accessibilitySummary(for: run))
    }

    private func findingRow(_ finding: Finding) -> some View {
        Button {
            onInspectFinding(finding)
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark")
                    .foregroundStyle(.orange)
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 3) {
                    Text(findingTitle(finding))
                        .font(.headline)
                        .lineLimit(2)
                    Text("Notice · Inspect evidence")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .buttonStyle(.plain)
    }

    private var footer: some View {
        HStack {
            Text(AppModel.updatedDescription(age: model.snapshotAge))
                .font(.caption)
                .foregroundStyle(model.isSnapshotStale ? .orange : .secondary)
            Spacer()
            Button("Quit") {
                onQuit()
            }
            .keyboardShortcut("q", modifiers: .command)
            .help("Quit Agent Ground Control")
            Button("Open Inspector") {
                onOpenInspector(model.selectedRunID)
            }
            .keyboardShortcut("k", modifiers: .command)
        }
        .padding(14)
    }

    private var resourceSummary: String {
        let processCount = model.resources.count { resource in
            if case .process = resource { return true }
            return false
        }
        let serviceCount = model.resources.count { resource in
            if case .service = resource { return true }
            return false
        }
        let portCount = model.resources.count { resource in
            if case .port = resource { return true }
            return false
        }
        return "\(processCount) processes · \(serviceCount) services · \(portCount) ports"
    }

    private func processes(for run: AgentRun) -> [ProcessResource] {
        let ids = Set(run.resourceIDs)
        return model.resources.compactMap { resource in
            guard case .process(let process) = resource, ids.contains(process.id) else {
                return nil
            }
            return process
        }
    }

    private func memoryText(_ run: AgentRun) -> String {
        ByteCountFormatter.string(
            fromByteCount: Int64(processes(for: run).reduce(0) { $0 + $1.residentBytes }),
            countStyle: .memory
        )
    }

    private func contextLine(_ run: AgentRun) -> String {
        let state = run.state.rawValue.capitalized
        let context =
            run.workingDirectory.map {
                URL(fileURLWithPath: $0).lastPathComponent
            } ?? run.agentKind.rawValue
        return "\(state) · \(context)"
    }

    private func stateSymbol(_ state: RunState) -> String {
        switch state {
        case .active: "circle.fill"
        case .idle: "circle"
        case .unhealthy: "exclamationmark.circle.fill"
        case .orphaned: "diamond.fill"
        case .unknown: "questionmark.circle"
        }
    }

    private func stateColor(_ state: RunState) -> Color {
        switch state {
        case .active: .green
        case .idle: .secondary
        case .unhealthy, .orphaned: .orange
        case .unknown: .secondary
        }
    }

    private func findingTitle(_ finding: Finding) -> String {
        switch finding.kind {
        case .orphanProcessTree: "Orphan process tree"
        case .orphanBrowser: "Browser process outlived its run"
        case .portOwnershipConflict: "Port ownership conflict"
        case .staleAgentService: "Stale agent service"
        case .ownershipAmbiguous: "Ownership needs review"
        case .dirtyWorktreeRisk: "Dirty worktree risk"
        }
    }
}
