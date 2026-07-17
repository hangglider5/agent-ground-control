import AppKit
import GroundControlModel
import SwiftUI

public struct InspectorView: View {
    @ObservedObject private var model: AppModel
    @State private var selection: InspectorSelection = .overview

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Label("Overview", systemImage: "square.grid.2x2")
                    .tag(InspectorSelection.overview)

                Section("Agent Runs") {
                    ForEach(model.runs) { run in
                        Label(run.displayName, systemImage: "bolt.horizontal.circle")
                            .tag(InspectorSelection.run(run.id))
                    }
                }

                Section {
                    Label("All Findings", systemImage: "exclamationmark.triangle")
                        .tag(InspectorSelection.findings)
                    Label("Action Receipts", systemImage: "checkmark.seal")
                        .tag(InspectorSelection.receipts)
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 280)
        } detail: {
            detail
        }
        .frame(minWidth: 880, minHeight: 600)
        .onAppear {
            if let selectedRunID = model.selectedRunID {
                selection = .run(selectedRunID)
            }
        }
        .onChange(of: model.selectedRunID) { _, selectedRunID in
            if let selectedRunID {
                selection = .run(selectedRunID)
            }
        }
        .onChange(of: selection) { _, selection in
            if case .run(let id) = selection {
                model.selectedRunID = id
            }
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch selection {
        case .overview:
            OverviewDetail(model: model)
        case .run(let id):
            if let run = model.runs.first(where: { $0.id == id }) {
                RunDetail(model: model, run: run)
            } else {
                ContentUnavailableView("Run unavailable", systemImage: "bolt.slash")
            }
        case .findings:
            FindingsDetail(model: model)
        case .receipts:
            ReceiptsDetail(model: model)
        }
    }
}

private enum InspectorSelection: Hashable {
    case overview
    case run(RunID)
    case findings
    case receipts
}

private struct OverviewDetail: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("Overview")
                    .font(.largeTitle.bold())
                Text("\(model.runs.count) runtimes on this Mac")
                    .font(.title2)
                if model.isSnapshotStale {
                    Label("Snapshot is stale. Mutation is unavailable.", systemImage: "clock.badge.exclamationmark")
                        .foregroundStyle(.orange)
                }

                Text("Agent Runs")
                    .font(.headline)
                ForEach(model.runs) { run in
                    HStack {
                        Text(run.displayName)
                        Spacer()
                        Text(run.state.rawValue.capitalized)
                            .foregroundStyle(.secondary)
                    }
                    .padding()
                    .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle("Ground Control Inspector")
    }
}

private struct RunDetail: View {
    @ObservedObject var model: AppModel
    let run: AgentRun

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    header
                    Divider()
                    metrics
                    Divider()
                    Text("Resource ownership")
                        .font(.title3.bold())
                    ResourceGraphView(nodes: model.resourceGraphNodes(for: run))
                    Text("Why this is classified")
                        .font(.title3.bold())
                    evidence
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            actions
                .padding(16)
        }
        .navigationTitle("Ground Control Inspector")
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 6) {
                Text(run.displayName)
                    .font(.largeTitle.bold())
                Text(runContext)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(run.state.rawValue.capitalized)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.orange.opacity(0.12), in: Capsule())
        }
    }

    private var metrics: some View {
        HStack {
            metric("CPU", String(format: "%.1f%%", processResources.reduce(0) { $0 + $1.cpuPercent }))
            metric("Memory", memoryText)
            metric("Processes", "\(processResources.count)")
            metric("Worktree", worktreeState)
        }
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            Text(value)
                .font(.title3.bold())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var evidence: some View {
        let references = runFindings.flatMap(\.evidence)
        if references.isEmpty {
            Text("No rule evidence is available in the current snapshot.")
                .foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(references.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .top, spacing: 8) {
                        Text("·")
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(item.source): \(item.key)")
                            Text(confidenceLabel(item.confidence))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private var actions: some View {
        HStack {
            Text("Actions always begin with a fresh preview.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()

            if contextFinding != nil {
                Button("Dismiss until evidence changes") {
                    Task { await model.dismissPresentedFinding() }
                }
                .buttonStyle(.borderless)
                .disabled(model.isSnapshotStale)
            }

            Button("Copy agentctl command") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
            }

            if contextFinding != nil {
                Button("Preview cleanup…") {
                    Task { await model.previewCleanup() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.canPreviewCleanup)
            }
        }
    }

    private var runFindings: [Finding] {
        model.findings.filter { $0.runIDs.contains(run.id) }
    }

    private var contextFinding: Finding? {
        guard let finding = model.presentedFinding, finding.runIDs.contains(run.id) else {
            return nil
        }
        return finding
    }

    private var processResources: [ProcessResource] {
        let ids = Set(run.resourceIDs)
        return model.resources.compactMap { resource in
            guard case .process(let process) = resource, ids.contains(process.id) else {
                return nil
            }
            return process
        }
    }

    private var worktreeState: String {
        let ids = Set(run.resourceIDs)
        let worktrees = model.resources.compactMap { resource -> WorktreeResource? in
            guard case .worktree(let worktree) = resource, ids.contains(worktree.id) else {
                return nil
            }
            return worktree
        }
        guard !worktrees.isEmpty else { return "Unknown" }
        return worktrees.contains(where: \.isDirty) ? "Dirty" : "Clean"
    }

    private var memoryText: String {
        ByteCountFormatter.string(
            fromByteCount: Int64(processResources.reduce(0) { $0 + $1.residentBytes }),
            countStyle: .memory
        )
    }

    private var runContext: String {
        let id = run.externalID ?? run.id.rawValue
        return "Run \(id) · \(run.workingDirectory ?? "working directory unavailable")"
    }

    private var command: String {
        if let finding = contextFinding {
            return AppModel.cleanupCommand(for: finding.id)
        }
        return AppModel.inspectCommand(for: run.id)
    }

    private func confidenceLabel(_ confidence: ConfidenceTier) -> String {
        switch confidence {
        case .unknown: "Unknown confidence"
        case .heuristic: "Heuristic confidence"
        case .corroborated: "Corroborated confidence"
        case .verified: "Verified confidence"
        }
    }
}

private struct FindingsDetail: View {
    @ObservedObject var model: AppModel

    var body: some View {
        List(model.findings) { finding in
            Button {
                if let runID = finding.runIDs.first {
                    model.selectRun(runID, presenting: finding.id)
                } else {
                    model.presentedFindingID = finding.id
                }
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(finding.kind.rawValue.replacingOccurrences(of: "_", with: " ").capitalized)
                    Text("\(finding.actionability.rawValue.capitalized) · \(finding.severity.rawValue.capitalized)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)
        }
        .navigationTitle("All Findings")
    }
}

private struct ReceiptsDetail: View {
    @ObservedObject var model: AppModel

    var body: some View {
        List(model.receipts) { receipt in
            VStack(alignment: .leading, spacing: 4) {
                Text(receipt.outcome.rawValue.capitalized)
                Text("Finding \(receipt.findingID.rawValue) · \(receipt.createdAt.formatted())")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Action Receipts")
    }
}
