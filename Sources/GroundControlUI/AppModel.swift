import Combine
import Foundation
import GroundControlModel
import LocalProtocol
import SystemSupport

public enum ConnectionState: Equatable, Sendable {
    case connecting
    case connected
    case disconnected(reason: String)
}

public enum ActionViewState: Equatable, Sendable {
    case idle
    case working
    case preview(PlanEnvelope)
    case failed(String)
}

public enum InspectorRoute: Hashable, Sendable {
    case overview
    case run(RunID)
    case findings
    case finding(FindingID)
    case receipts
}

public struct EvidencePresentation: Equatable, Sendable {
    public let title: String
    public let value: String
    public let confidenceLabel: String

    public init(title: String, value: String, confidenceLabel: String) {
        self.title = title
        self.value = value
        self.confidenceLabel = confidenceLabel
    }
}

struct FindingDetailPresentation: Equatable, Sendable {
    let title: String
    let status: String
    let evidence: [EvidencePresentation]
}

private enum ConnectionLoopAction: Sendable {
    case refresh
    case setConnectionState(ConnectionState)
}

@MainActor
public final class AppModel: ObservableObject {
    @Published public private(set) var connectionState: ConnectionState = .connecting
    @Published public private(set) var snapshot: RuntimeSnapshot?
    @Published public private(set) var inspectorRoute: InspectorRoute = .overview
    @Published public private(set) var presentedFindingID: FindingID?
    @Published public private(set) var actionState: ActionViewState = .idle
    @Published public private(set) var receipts: [ActionReceipt] = []

    private let client: any DaemonClientProtocol
    private let clock: any Clock
    private var subscriptionTask: Task<Void, Never>?
    private var ageDeadlineTask: Task<Void, Never>?
    private var isRefreshing = false
    private var refreshRequested = false
    private var lifecycleGeneration: UInt = 0
    private var isStopped = false

    public init(
        client: any DaemonClientProtocol,
        clock: any Clock = SystemClock(),
        startsImmediately: Bool = true
    ) {
        self.client = client
        self.clock = clock
        if startsImmediately {
            startSubscription()
        }
    }

    deinit {
        subscriptionTask?.cancel()
        ageDeadlineTask?.cancel()
    }

    public func stop() {
        guard !isStopped else { return }
        isStopped = true
        lifecycleGeneration &+= 1
        subscriptionTask?.cancel()
        subscriptionTask = nil
        ageDeadlineTask?.cancel()
        ageDeadlineTask = nil
        refreshRequested = false
    }

    public var runs: [AgentRun] { snapshot?.runs ?? [] }
    public var popoverRuns: [AgentRun] { Array(runs.prefix(4)) }
    public var hiddenPopoverRunCount: Int { max(0, runs.count - popoverRuns.count) }
    public var resources: [Resource] { snapshot?.resources ?? [] }
    public var edges: [OwnershipEdge] { snapshot?.edges ?? [] }
    public var findings: [Finding] { snapshot?.findings ?? [] }

    public var attentionFindings: [Finding] {
        findings.filter { !$0.dismissed && $0.actionability == .eligible }
    }

    public var attentionCount: Int { attentionFindings.count }

    public var snapshotAge: TimeInterval? {
        snapshot.map { max(0, clock.now.timeIntervalSince($0.observedAt)) }
    }

    public var isSnapshotStale: Bool {
        guard connectionState == .connected, let snapshotAge else { return true }
        return snapshotAge > 5
    }

    public var selectedRunID: RunID? {
        guard case .run(let runID) = inspectorRoute else { return nil }
        return runID
    }

    public var selectedRun: AgentRun? {
        guard let selectedRunID else { return nil }
        return runs.first { $0.id == selectedRunID }
    }

    public var presentedFinding: Finding? {
        guard let presentedFindingID else { return nil }
        return findings.first { $0.id == presentedFindingID }
    }

    public var canPreviewCleanup: Bool {
        guard !isSnapshotStale, let finding = presentedFinding else { return false }
        return !finding.dismissed && finding.actionability == .eligible
    }

    public func refresh() async {
        guard !isStopped else { return }
        refreshRequested = true
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        while refreshRequested {
            refreshRequested = false
            let generation = lifecycleGeneration
            do {
                let update = try await readWireSnapshot()
                guard acceptsUpdates(from: generation) else { return }
                snapshot = update.snapshot
                receipts = update.receipts
                setConnectionState(.connected)
                ensureStableSelection()
            } catch {
                guard acceptsUpdates(from: generation) else { return }
                setConnectionState(.disconnected(reason: Self.errorDescription(error)))
            }
        }
    }

    public func dismissPresentedFinding() async {
        guard !isSnapshotStale, let finding = presentedFinding else { return }
        actionState = .working
        do {
            let response = try await client.send(.dismissFinding(finding.id))
            try Self.requireSuccess(response)
            actionState = .idle
            await refresh()
        } catch {
            actionState = .failed(Self.errorDescription(error))
        }
    }

    public func selectRun(_ runID: RunID, presenting findingID: FindingID? = nil) {
        inspectorRoute = .run(runID)
        presentedFindingID = findingID
        actionState = .idle
    }

    public func navigate(to route: InspectorRoute) {
        inspectorRoute = route
        presentedFindingID = nil
        actionState = .idle
    }

    public func inspectFinding(_ finding: Finding) {
        if let runID = finding.runIDs.first {
            inspectorRoute = .run(runID)
        } else {
            inspectorRoute = .finding(finding.id)
        }
        presentedFindingID = finding.id
        actionState = .idle
    }

    public func previewCleanup() async {
        guard canPreviewCleanup, let findingID = presentedFindingID else { return }
        actionState = .working
        do {
            let response = try await client.send(.planCleanup(findingID))
            try Self.requireSuccess(response)
            guard case .plan(let envelope)? = response.body else {
                throw AppModelError.unexpectedResponse
            }
            actionState = .preview(envelope)
        } catch {
            actionState = .failed(Self.errorDescription(error))
        }
    }

    public func accessibilitySummary(for run: AgentRun) -> String {
        let availability =
            run.state == .unknown
            ? "cleanup unavailable"
            : "cleanup \(isSnapshotStale ? "unavailable" : "available")"
        return "\(run.displayName), state \(Self.stateTitle(run.state)), \(availability)"
    }

    public func resourceGraphNodes(for run: AgentRun) -> [ResourceGraphNode] {
        let resourceByID = Dictionary(uniqueKeysWithValues: resources.map { ($0.id, $0) })
        return edges.compactMap { edge in
            guard edge.runID == run.id, let resource = resourceByID[edge.resourceID] else {
                return nil
            }
            return ResourceGraphNode(edge: edge, resource: resource)
        }
    }

    public static func inspectCommand(for runID: RunID) -> String {
        "agentctl runs inspect \(shellQuoted(runID.rawValue))"
    }

    public static func cleanupCommand(for findingID: FindingID) -> String {
        "agentctl cleanup \(shellQuoted(findingID.rawValue)) --dry-run"
    }

    public static func evidencePresentation(
        for reference: EvidenceReference
    ) -> EvidencePresentation {
        EvidencePresentation(
            title: evidenceSourceTitle(reference.source),
            value: evidenceValue(source: reference.source, key: reference.key),
            confidenceLabel: confidenceTitle(reference.confidence)
        )
    }

    func findingDetailPresentation(for id: FindingID) -> FindingDetailPresentation? {
        guard let finding = findings.first(where: { $0.id == id }) else { return nil }
        return FindingDetailPresentation(
            title: finding.kind.rawValue
                .replacingOccurrences(of: "_", with: " ")
                .capitalized,
            status:
                "\(finding.actionability.rawValue.capitalized) · "
                + finding.severity.rawValue.capitalized,
            evidence: finding.evidence.map(Self.evidencePresentation)
        )
    }

    public static func abbreviatedPath(_ path: String) -> String {
        let components = URL(fileURLWithPath: path).standardized.pathComponents
            .filter { $0 != "/" }
        guard components.count > 3 else {
            return "…/" + components.joined(separator: "/")
        }
        return "…/" + components.suffix(3).joined(separator: "/")
    }

    public static func updatedDescription(age: TimeInterval?) -> String {
        guard let age else { return "Never updated" }
        if age < 1 { return "Updated just now" }
        if age < 60 { return "Updated \(Int(age))s ago" }
        return "Updated \(Int(age / 60))m ago"
    }

    private func startSubscription() {
        let client = self.client
        let clock = self.clock
        let generation = lifecycleGeneration
        subscriptionTask = Task { [weak self, client, clock] in
            await Self.runConnectionLoop(client: client, clock: clock) { [weak self] action in
                guard let self, self.acceptsUpdates(from: generation) else { return false }
                switch action {
                case .refresh:
                    await self.refresh()
                case .setConnectionState(let state):
                    self.setConnectionState(state)
                }
                return true
            }
        }
    }

    private static func runConnectionLoop(
        client: any DaemonClientProtocol,
        clock: any Clock,
        apply: @escaping (ConnectionLoopAction) async -> Bool
    ) async {
        let retryDelays: [Duration] = [
            .milliseconds(250),
            .milliseconds(500),
            .seconds(1),
            .seconds(2),
            .seconds(5),
        ]
        var retryIndex = 0

        while !Task.isCancelled {
            do {
                let events = try await client.subscribedEvents()
                guard await apply(.refresh) else { return }
                for try await event in events {
                    guard !Task.isCancelled else { return }
                    retryIndex = 0
                    switch event {
                    case .snapshotChanged, .receiptCreated:
                        guard await apply(.refresh) else { return }
                    case .daemonStatusChanged(let status):
                        if status.connected {
                            guard await apply(.refresh) else { return }
                        } else {
                            guard
                                await apply(
                                    .setConnectionState(
                                        .disconnected(
                                            reason: status.readOnlyReason ?? "Daemon unavailable"
                                        )
                                    ))
                            else { return }
                        }
                    }
                }
                if !Task.isCancelled {
                    guard
                        await apply(
                            .setConnectionState(.disconnected(reason: "Event stream ended"))
                        )
                    else { return }
                }
            } catch {
                guard !Task.isCancelled else { return }
                guard
                    await apply(
                        .setConnectionState(
                            .disconnected(reason: Self.errorDescription(error))
                        )
                    )
                else { return }
            }

            guard !Task.isCancelled else { return }
            let delay = retryDelays[min(retryIndex, retryDelays.count - 1)]
            retryIndex = min(retryIndex + 1, retryDelays.count - 1)
            do {
                try await clock.sleep(for: delay)
            } catch {
                return
            }
            guard await apply(.setConnectionState(.connecting)) else { return }
        }
    }

    private func setConnectionState(_ state: ConnectionState) {
        connectionState = state
        resetAgeDeadline()
    }

    private func acceptsUpdates(from generation: UInt) -> Bool {
        !isStopped && lifecycleGeneration == generation
    }

    private func resetAgeDeadline() {
        ageDeadlineTask?.cancel()
        ageDeadlineTask = nil

        guard connectionState == .connected, let snapshotAge else { return }
        let millisecondsUntilUpdate = Self.millisecondsUntilNextAgeUpdate(snapshotAge)
        let clock = self.clock
        let generation = lifecycleGeneration
        ageDeadlineTask = Task { [weak self, clock] in
            do {
                try await clock.sleep(for: .milliseconds(millisecondsUntilUpdate))
            } catch {
                return
            }
            guard !Task.isCancelled, let self, self.acceptsUpdates(from: generation) else {
                return
            }
            objectWillChange.send()
            resetAgeDeadline()
        }
    }

    private static func millisecondsUntilNextAgeUpdate(_ age: TimeInterval) -> Int64 {
        let nextBoundary: TimeInterval
        if age <= 5 {
            nextBoundary = min(floor(age) + 1, 5.001)
        } else if age < 60 {
            nextBoundary = floor(age) + 1
        } else {
            nextBoundary = (floor(age / 60) + 1) * 60
        }
        return max(1, Int64(ceil((nextBoundary - age) * 1_000)) + 1)
    }

    private func readWireSnapshot() async throws -> (
        snapshot: RuntimeSnapshot,
        receipts: [ActionReceipt]
    ) {
        async let snapshotResponse = client.send(.snapshot)
        async let receiptsResponse = client.send(.listReceipts(limit: 100))

        let responses = try await (snapshotResponse, receiptsResponse)
        try Self.requireSuccess(responses.0)
        try Self.requireSuccess(responses.1)

        guard case .snapshot(let snapshot)? = responses.0.body,
            case .receipts(let receipts)? = responses.1.body
        else {
            throw AppModelError.unexpectedResponse
        }
        return (snapshot, receipts)
    }

    private func ensureStableSelection() {
        if case .run(let runID) = inspectorRoute,
            !runs.contains(where: { $0.id == runID })
        {
            inspectorRoute = .overview
            presentedFindingID = nil
        }
        if case .finding(let findingID) = inspectorRoute,
            !findings.contains(where: { $0.id == findingID })
        {
            inspectorRoute = .findings
            presentedFindingID = nil
        }
        if let presentedFindingID,
            !findings.contains(where: { $0.id == presentedFindingID })
        {
            self.presentedFindingID = nil
        }
    }

    private static func requireSuccess(_ response: WireResponse) throws {
        if let failure = response.failure {
            throw failure
        }
        guard response.body != nil else { throw AppModelError.unexpectedResponse }
    }

    private static func stateTitle(_ state: RunState) -> String {
        switch state {
        case .active: "Active"
        case .idle: "Idle"
        case .unhealthy: "Unhealthy"
        case .orphaned: "Orphaned"
        case .unknown: "Unknown"
        }
    }

    private static func evidenceSourceTitle(_ source: String) -> String {
        switch source {
        case "demo_runtime": "Demo runtime"
        case "process_identity": "Process identity"
        case "process_parent": "Parent process"
        case "snapshot_continuity": "Snapshot continuity"
        case "port_owner": "Port owner"
        case "service_owner": "Service owner"
        case "service_label": "Service label"
        case "worktree_process": "Worktree process"
        case "worktree_path": "Worktree path"
        case "run_working_directory": "Working directory"
        case "observation_contradiction": "Conflicting observation"
        case "hermes_process_runtime": "Hermes process"
        case "hermes_health": "Hermes health"
        case "openclaw_status": "OpenClaw status"
        default:
            source.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    private static func evidenceValue(source: String, key: String) -> String {
        switch source {
        case "worktree_process", "worktree_path", "run_working_directory":
            return abbreviatedPath(key)
        case "process_identity":
            let fields = key.split(separator: ":", maxSplits: 3).map(String.init)
            if fields.count == 4 {
                return "PID \(fields[1]) · \(URL(fileURLWithPath: fields[3]).lastPathComponent)"
            }
        case "process_parent":
            let fields = key.components(separatedBy: "->")
            if fields.count == 2 {
                return "PID \(fields[0]) → parent PID \(fields[1])"
            }
        case "demo_runtime":
            let count = max(1, key.split(separator: ",").count)
            return "\(count) verified \(count == 1 ? "process" : "processes")"
        case "snapshot_continuity":
            return "Seen in the previous snapshot"
        case "port_owner":
            return "Observed owner process"
        case "observation_contradiction":
            return "Ownership signals disagree"
        default:
            break
        }

        if key.hasPrefix("/") {
            return abbreviatedPath(key)
        }
        if key.hasPrefix("pid:") {
            return "PID " + key.dropFirst("pid:".count)
        }
        if key.hasPrefix("port:") {
            return "Port " + key.dropFirst("port:".count)
        }
        return key.replacingOccurrences(of: "_", with: " ")
    }

    private static func confidenceTitle(_ confidence: ConfidenceTier) -> String {
        switch confidence {
        case .unknown: "Unknown confidence"
        case .heuristic: "Heuristic confidence"
        case .corroborated: "Corroborated confidence"
        case .verified: "Verified confidence"
        }
    }

    private static func shellQuoted(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    private static func errorDescription(_ error: any Error) -> String {
        if let failure = error as? WireFailure {
            return failure.message
        }
        if case AppModelError.disconnected(let reason) = error {
            return reason
        }
        return String(describing: error)
    }
}

private enum AppModelError: Error {
    case unexpectedResponse
    case disconnected(String)
}
