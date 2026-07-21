import AppKit
import GroundControlModel
import SwiftUI

enum ActionBarArrangement: Equatable {
    case horizontal
    case stacked
}

struct AdaptiveActionLayout: Layout {
    let spacing: CGFloat

    init(spacing: CGFloat = 12) {
        self.spacing = spacing
    }

    static func arrangement(
        availableWidth: CGFloat,
        itemWidths: [CGFloat],
        spacing: CGFloat
    ) -> ActionBarArrangement {
        let requiredWidth =
            itemWidths.reduce(0, +)
            + spacing * CGFloat(max(0, itemWidths.count - 1))
        return requiredWidth <= availableWidth ? .horizontal : .stacked
    }

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let availableWidth = proposal.width ?? sizes.map(\.width).reduce(0, +)
        switch Self.arrangement(
            availableWidth: availableWidth,
            itemWidths: sizes.map(\.width),
            spacing: spacing
        ) {
        case .horizontal:
            return CGSize(
                width: availableWidth,
                height: sizes.map(\.height).max() ?? 0
            )
        case .stacked:
            return CGSize(
                width: min(availableWidth, sizes.map(\.width).max() ?? 0),
                height: sizes.map(\.height).reduce(0, +)
                    + spacing * CGFloat(max(0, sizes.count - 1))
            )
        }
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        switch Self.arrangement(
            availableWidth: bounds.width,
            itemWidths: sizes.map(\.width),
            spacing: spacing
        ) {
        case .horizontal:
            guard let first = subviews.first, let firstSize = sizes.first else { return }
            first.place(
                at: CGPoint(x: bounds.minX, y: bounds.midY),
                anchor: .leading,
                proposal: ProposedViewSize(firstSize)
            )
            let trailingWidth =
                sizes.dropFirst().map(\.width).reduce(0, +)
                + spacing * CGFloat(max(0, sizes.count - 2))
            var x = bounds.maxX - trailingWidth
            for (subview, size) in zip(subviews.dropFirst(), sizes.dropFirst()) {
                subview.place(
                    at: CGPoint(x: x, y: bounds.midY),
                    anchor: .leading,
                    proposal: ProposedViewSize(size)
                )
                x += size.width + spacing
            }
        case .stacked:
            var y = bounds.minY
            for (subview, size) in zip(subviews, sizes) {
                subview.place(
                    at: CGPoint(x: bounds.minX, y: y),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(size)
                )
                y += size.height + spacing
            }
        }
    }
}

public struct InspectorView: View {
    @ObservedObject private var model: AppModel

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some View {
        NavigationSplitView {
            List(
                selection: Binding(
                    get: { model.inspectorRoute },
                    set: { model.navigate(to: $0) }
                )
            ) {
                Label("Overview", systemImage: "square.grid.2x2")
                    .tag(InspectorRoute.overview)

                Section("Agent Runs") {
                    ForEach(model.runs) { run in
                        Label(run.displayName, systemImage: "bolt.horizontal.circle")
                            .tag(InspectorRoute.run(run.id))
                    }
                }

                Section {
                    Label("All Findings", systemImage: "exclamationmark.triangle")
                        .tag(InspectorRoute.findings)
                    Label("Action Receipts", systemImage: "checkmark.seal")
                        .tag(InspectorRoute.receipts)
                }

                Section("Tools") {
                    Label("Demo Lab", systemImage: "testtube.2")
                        .tag(InspectorRoute.demoLab)
                    Label("Settings", systemImage: "gearshape")
                        .tag(InspectorRoute.settings)
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 280)
        } detail: {
            detail
        }
        .frame(minWidth: 880, minHeight: 600)
    }

    @ViewBuilder
    private var detail: some View {
        switch model.inspectorRoute {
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
        case .finding(let id):
            if let finding = model.findings.first(where: { $0.id == id }) {
                FindingDetail(model: model, finding: finding)
            } else {
                ContentUnavailableView(
                    "Finding unavailable",
                    systemImage: "exclamationmark.triangle"
                )
            }
        case .receipts:
            ReceiptsView(receipts: model.receipts)
                .navigationTitle("Action Receipts")
        case .demoLab:
            DemoLabView(model: model)
        case .settings:
            SettingsView(model: model)
        }
    }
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
                    if model.actionState != .idle {
                        CleanupPreviewView(model: model)
                    }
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
                    let presentation = AppModel.evidencePresentation(for: item)
                    HStack(alignment: .top, spacing: 8) {
                        Text("·")
                        VStack(alignment: .leading, spacing: 2) {
                            Text(presentation.title)
                                .font(.callout.weight(.medium))
                            Text(presentation.value)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                            Text(presentation.confidenceLabel)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private var actions: some View {
        AdaptiveActionLayout {
            Text("Actions always begin with a fresh preview.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if contextFinding != nil {
                Button("Dismiss until evidence changes") {
                    Task { await model.dismissPresentedFinding() }
                }
                .buttonStyle(.borderless)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
                .disabled(!model.canDismissPresentedFinding)
            }

            Button("Copy agentctl command") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
            }
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)

            if contextFinding != nil {
                Button("Preview cleanup…") {
                    Task { await model.previewCleanup() }
                }
                .buttonStyle(.borderedProminent)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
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
        let directory =
            run.workingDirectory.map(AppModel.abbreviatedPath)
            ?? "working directory unavailable"
        return "Run \(id) · \(directory)"
    }

    private var command: String {
        if let finding = contextFinding {
            return AppModel.cleanupCommand(for: finding.id)
        }
        return AppModel.inspectCommand(for: run.id)
    }

}

private struct FindingsDetail: View {
    @ObservedObject var model: AppModel

    var body: some View {
        List(model.findings) { finding in
            Button {
                model.inspectFinding(finding)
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

private struct FindingDetail: View {
    @ObservedObject var model: AppModel
    let finding: Finding

    var body: some View {
        if let presentation = model.findingDetailPresentation(for: finding.id) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text(presentation.title)
                        .font(.largeTitle.bold())
                    Text(presentation.status)
                        .font(.title3)
                        .foregroundStyle(.secondary)

                    Divider()
                    Text("Why this is classified")
                        .font(.headline)
                    if presentation.evidence.isEmpty {
                        Text("No canonical evidence is available.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(presentation.evidence.enumerated()), id: \.offset) {
                            _, evidence in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(evidence.title)
                                    .font(.headline)
                                Text(evidence.value)
                                    .foregroundStyle(.secondary)
                                Text(evidence.confidenceLabel)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    Divider()
                    Button("Preview cleanup…") {
                        Task { await model.previewCleanup(findingID: finding.id) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.canPreviewCleanup)
                    if model.actionState != .idle {
                        CleanupPreviewView(model: model)
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle("Finding")
        } else {
            ContentUnavailableView(
                "Finding unavailable",
                systemImage: "exclamationmark.triangle"
            )
        }
    }
}
