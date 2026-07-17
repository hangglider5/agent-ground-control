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

@MainActor
public final class AppModel: ObservableObject {
    @Published public private(set) var connectionState: ConnectionState = .connecting
    @Published public private(set) var snapshot: RuntimeSnapshot?
    @Published public var selectedRunID: RunID?
    @Published public var presentedFindingID: FindingID?
    @Published public private(set) var actionState: ActionViewState = .idle
    @Published public private(set) var receipts: [ActionReceipt] = []

    private let client: any DaemonClientProtocol
    private let clock: any Clock
    private var subscriptionTask: Task<Void, Never>?
    private var isRefreshing = false

    public init(
        client: any DaemonClientProtocol,
        clock: any Clock = SystemClock(),
        startsImmediately: Bool = true
    ) {
        self.client = client
        self.clock = clock
        if startsImmediately {
            subscriptionTask = Task { [weak self] in
                await self?.runConnectionLoop()
            }
        }
    }

    deinit {
        subscriptionTask?.cancel()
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
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        do {
            try await refreshFromWireSnapshot()
            connectionState = .connected
            ensureStableSelection()
        } catch {
            connectionState = .disconnected(reason: Self.errorDescription(error))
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
        selectedRunID = runID
        presentedFindingID = findingID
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

    private func runConnectionLoop() async {
        await refresh()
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
                for try await event in client.events() {
                    guard !Task.isCancelled else { return }
                    retryIndex = 0
                    switch event {
                    case .snapshotChanged, .receiptCreated:
                        await refresh()
                    case .daemonStatusChanged(let status):
                        if status.connected {
                            await refresh()
                        } else {
                            connectionState = .disconnected(
                                reason: status.readOnlyReason ?? "Daemon unavailable"
                            )
                        }
                    }
                }
                if !Task.isCancelled {
                    connectionState = .disconnected(reason: "Event stream ended")
                }
            } catch {
                guard !Task.isCancelled else { return }
                connectionState = .disconnected(reason: Self.errorDescription(error))
            }

            guard !Task.isCancelled else { return }
            let delay = retryDelays[min(retryIndex, retryDelays.count - 1)]
            retryIndex = min(retryIndex + 1, retryDelays.count - 1)
            do {
                try await clock.sleep(for: delay)
            } catch {
                return
            }
            connectionState = .connecting
            await refresh()
        }
    }

    private func refreshFromWireSnapshot() async throws {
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
        self.snapshot = snapshot
        self.receipts = receipts
    }

    private func ensureStableSelection() {
        if selectedRunID == nil || !runs.contains(where: { $0.id == selectedRunID }) {
            selectedRunID = runs.first?.id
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
