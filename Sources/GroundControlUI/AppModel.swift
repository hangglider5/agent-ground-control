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
    case loadingPreview(FindingID)
    case preview(PlanEnvelope, secondsRemaining: Int)
    case confirming(ActionPlanID)
    case dismissing(FindingID)
    case completed(ActionReceipt)
    case failed(WireFailure)

    public var blockers: [PlanBlocker] {
        guard case .preview(let envelope, _) = self else { return [] }
        return envelope.plan.blockers
    }

    public var confirmationToken: String? {
        guard case .preview(let envelope, let secondsRemaining) = self,
            secondsRemaining > 0,
            envelope.plan.blockers.isEmpty
        else { return nil }
        return envelope.confirmationToken
    }

    public var canConfirm: Bool { confirmationToken != nil }

    fileprivate var isInFlight: Bool {
        switch self {
        case .loadingPreview, .confirming, .dismissing: true
        case .idle, .preview, .completed, .failed: false
        }
    }

    public func canonicalPlanData() throws -> Data {
        guard case .preview(let envelope, _) = self else {
            throw AppModelError.noPreview
        }
        return try JSONEncoder.groundControl.encode(envelope.plan)
    }
}

public enum InspectorRoute: Hashable, Sendable {
    case overview
    case run(RunID)
    case findings
    case finding(FindingID)
    case receipts
    case demoLab
    case settings
}

public enum DemoActivityState: Equatable, Sendable {
    case idle
    case working(DemoCommand)
    case loaded([DemoRunPresentation])
    case failed(WireFailure)
}

public struct DemoRunPresentation: Codable, Equatable, Identifiable, Sendable {
    public let runID: RunID
    public let fixtureProcessIdentities: [ProcessIdentity]
    public let ports: [UInt16]
    public let worktreePaths: [String]

    public var id: RunID { runID }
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
    @Published public private(set) var actionPlanEvidence: ActionPlan?
    @Published public private(set) var receipts: [ActionReceipt] = []
    @Published public private(set) var demoState: DemoActivityState = .idle
    @Published public private(set) var isResettingLocalData = false
    @Published public private(set) var settingsFailure: WireFailure?
    @Published public private(set) var launchAgentStatus: LaunchAgentStatus
    @Published public private(set) var launchAgentFailure: WireFailure?
    public let databaseURL: URL?

    private let client: any DaemonClientProtocol
    private let clock: any Clock
    private let launchAgentManager: LaunchAgentManager
    private let launchAgentRefreshDeferral: @MainActor () async -> Void
    private var subscriptionTask: Task<Void, Never>?
    private var ageDeadlineTask: Task<Void, Never>?
    private var countdownTask: Task<Void, Never>?
    private var isRefreshing = false
    private var refreshRequested = false
    private var refreshCompletionWaiters: [CheckedContinuation<Void, Never>] = []
    private var snapshotContextGeneration: UInt = 0
    private var lifecycleGeneration: UInt = 0
    private var actionContextGeneration: UInt = 0
    private var isStopped = false

    public init(
        client: any DaemonClientProtocol,
        clock: any Clock = SystemClock(),
        databaseURL: URL? = nil,
        launchAgentManager: LaunchAgentManager = LaunchAgentManager(),
        launchAgentRefreshDeferral: @escaping @MainActor () async -> Void = {
            await Task.yield()
        },
        startsImmediately: Bool = true
    ) {
        self.client = client
        self.clock = clock
        self.launchAgentManager = launchAgentManager
        self.launchAgentRefreshDeferral = launchAgentRefreshDeferral
        launchAgentStatus = launchAgentManager.status
        self.databaseURL = databaseURL
        if startsImmediately {
            startSubscription()
        }
    }

    deinit {
        subscriptionTask?.cancel()
        ageDeadlineTask?.cancel()
        countdownTask?.cancel()
    }

    public func stop() {
        guard !isStopped else { return }
        isStopped = true
        lifecycleGeneration &+= 1
        subscriptionTask?.cancel()
        subscriptionTask = nil
        ageDeadlineTask?.cancel()
        ageDeadlineTask = nil
        countdownTask?.cancel()
        countdownTask = nil
        actionContextGeneration &+= 1
        actionState = .idle
        actionPlanEvidence = nil
        demoState = .idle
        isResettingLocalData = false
        settingsFailure = nil
        launchAgentFailure = nil
        refreshRequested = false
        releaseRefreshCompletionWaiters()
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
        guard !isSnapshotStale, !actionState.isInFlight, let finding = presentedFinding else {
            return false
        }
        return !finding.dismissed && finding.actionability == .eligible
    }

    public var canDismissPresentedFinding: Bool {
        guard !isStopped, !isSnapshotStale, !actionState.isInFlight, !isResettingLocalData,
            let finding = presentedFinding
        else { return false }
        return !finding.dismissed
    }

    public var canConfirmCleanup: Bool {
        guard connectionState == .connected, !isSnapshotStale,
            case .preview(let envelope, _) = actionState,
            envelope.plan.snapshotID == snapshot?.id,
            envelope.plan.findingID == presentedFindingID,
            envelope.plan.expiresAt > clock.now
        else { return false }
        return actionState.canConfirm
    }

    public func refresh() async {
        guard !isStopped else { return }
        refreshRequested = true
        guard !isRefreshing else { return }
        isRefreshing = true
        defer {
            isRefreshing = false
            releaseRefreshCompletionWaiters()
        }

        while refreshRequested {
            refreshRequested = false
            let lifecycleGeneration = self.lifecycleGeneration
            let snapshotGeneration = snapshotContextGeneration
            do {
                let update = try await readWireSnapshot()
                guard acceptsUpdates(from: lifecycleGeneration) else { return }
                guard snapshotContextGeneration == snapshotGeneration else { continue }
                invalidatePreviewIfSnapshotChanged(to: update.snapshot.id)
                snapshot = update.snapshot
                receipts = update.receipts
                setConnectionState(.connected)
                ensureStableSelection()
            } catch {
                guard acceptsUpdates(from: lifecycleGeneration) else { return }
                guard snapshotContextGeneration == snapshotGeneration else { continue }
                setConnectionState(.disconnected(reason: Self.errorDescription(error)))
            }
        }
    }

    public func dismissPresentedFinding() async {
        guard canDismissPresentedFinding, let finding = presentedFinding else { return }
        invalidateActionContext()
        let lifecycleGeneration = self.lifecycleGeneration
        let actionGeneration = actionContextGeneration
        actionState = .dismissing(finding.id)
        do {
            let response = try await client.send(.dismissFinding(finding.id))
            guard
                acceptsActionUpdates(
                    lifecycleGeneration: lifecycleGeneration,
                    actionContextGeneration: actionGeneration
                )
            else { return }
            try Self.requireSuccess(response)
            guard response.body == .findingDismissed(finding.id) else {
                throw AppModelError.unexpectedResponse
            }
            actionState = .idle
            await refresh()
        } catch {
            guard
                acceptsActionUpdates(
                    lifecycleGeneration: lifecycleGeneration,
                    actionContextGeneration: actionGeneration
                )
            else { return }
            actionState = .failed(Self.wireFailure(from: error))
        }
    }

    public func selectRun(_ runID: RunID, presenting findingID: FindingID? = nil) {
        invalidateActionContext()
        inspectorRoute = .run(runID)
        presentedFindingID = findingID
    }

    public func navigate(to route: InspectorRoute) {
        invalidateActionContext()
        inspectorRoute = route
        presentedFindingID = nil
    }

    public func inspectFinding(_ finding: Finding) {
        invalidateActionContext()
        if let runID = finding.runIDs.first {
            inspectorRoute = .run(runID)
        } else {
            inspectorRoute = .finding(finding.id)
        }
        presentedFindingID = finding.id
    }

    public func previewCleanup() async {
        guard let findingID = presentedFindingID else { return }
        await previewCleanup(findingID: findingID)
    }

    public func previewCleanup(findingID: FindingID) async {
        guard !isStopped, connectionState == .connected, !isSnapshotStale,
            !actionState.isInFlight
        else { return }
        let generation = lifecycleGeneration
        let actionGeneration = actionContextGeneration
        countdownTask?.cancel()
        countdownTask = nil
        actionPlanEvidence = nil
        actionState = .loadingPreview(findingID)
        do {
            let response = try await client.send(.planCleanup(findingID))
            guard
                acceptsActionUpdates(
                    lifecycleGeneration: generation,
                    actionContextGeneration: actionGeneration
                )
            else { return }
            try Self.requireSuccess(response)
            guard case .plan(let envelope)? = response.body else {
                throw AppModelError.unexpectedResponse
            }
            guard envelope.plan.findingID == findingID else {
                throw AppModelError.unexpectedResponse
            }
            let remaining = Self.secondsRemaining(until: envelope.plan.expiresAt, now: clock.now)
            let retainsToken = remaining > 0 && envelope.plan.snapshotID == snapshot?.id
            actionState = .preview(
                Self.envelope(envelope, retainingToken: retainsToken),
                secondsRemaining: remaining
            )
            actionPlanEvidence = envelope.plan
            startCountdownIfNeeded()
        } catch {
            guard
                acceptsActionUpdates(
                    lifecycleGeneration: generation,
                    actionContextGeneration: actionGeneration
                )
            else { return }
            actionState = .failed(Self.wireFailure(from: error))
        }
    }

    public func tick() async {
        guard !isStopped, case .preview(let envelope, _) = actionState else { return }
        let remaining = Self.secondsRemaining(until: envelope.plan.expiresAt, now: clock.now)
        actionState = .preview(
            Self.envelope(envelope, retainingToken: remaining > 0),
            secondsRemaining: remaining
        )
        if remaining == 0 {
            countdownTask?.cancel()
            countdownTask = nil
        }
    }

    public func confirmCleanup() async {
        guard !isStopped, canConfirmCleanup,
            case .preview(let envelope, _) = actionState,
            let token = envelope.confirmationToken
        else { return }
        let generation = lifecycleGeneration
        let actionGeneration = actionContextGeneration

        countdownTask?.cancel()
        countdownTask = nil
        actionState = .confirming(envelope.plan.id)
        do {
            let response = try await client.send(
                .confirmCleanup(
                    findingID: envelope.plan.findingID,
                    confirmationToken: token
                )
            )
            guard
                acceptsActionUpdates(
                    lifecycleGeneration: generation,
                    actionContextGeneration: actionGeneration
                )
            else { return }
            try Self.requireSuccess(response)
            guard case .receipt(let receipt)? = response.body else {
                throw AppModelError.unexpectedResponse
            }
            guard receipt.planID == envelope.plan.id,
                receipt.findingID == envelope.plan.findingID
            else {
                throw AppModelError.unexpectedResponse
            }
            actionState = .completed(receipt)
            await refresh()
        } catch {
            guard
                acceptsActionUpdates(
                    lifecycleGeneration: generation,
                    actionContextGeneration: actionGeneration
                )
            else { return }
            actionState = .failed(Self.wireFailure(from: error))
        }
    }

    public func canRunDemo(_ command: DemoCommand) -> Bool {
        guard !isStopped, connectionState == .connected else { return false }
        if case .working = demoState { return false }
        if command == .status { return true }
        return !isSnapshotStale
    }

    public func demoDisabledReason(for command: DemoCommand) -> String? {
        guard !isStopped else { return "Ground Control is stopped." }
        guard connectionState == .connected else {
            return "Connect to the local daemon before using Demo Lab."
        }
        if case .working = demoState {
            return "Wait for the current Demo Lab request to finish."
        }
        if command != .status, isSnapshotStale {
            return "Wait for a fresh snapshot before changing Demo Lab fixtures."
        }
        return nil
    }

    public func runDemo(_ command: DemoCommand) async {
        guard canRunDemo(command) else { return }
        let generation = lifecycleGeneration
        demoState = .working(command)
        do {
            let response = try await client.send(.demo(command))
            guard acceptsUpdates(from: generation) else { return }
            try Self.requireSuccess(response)
            guard case .demoStatus(let value)? = response.body else {
                throw AppModelError.unexpectedResponse
            }
            if command == .stop {
                demoState = .loaded([])
            } else {
                demoState = .loaded(try Self.decodeDemoRuns(value))
            }
            await refresh()
        } catch {
            guard acceptsUpdates(from: generation) else { return }
            demoState = .failed(Self.wireFailure(from: error))
        }
    }

    public func canResetLocalData(typedPhrase: String) -> Bool {
        !isStopped && connectionState == .connected && !isSnapshotStale
            && !isResettingLocalData && typedPhrase == "RESET LOCAL DATA"
    }

    public func resetDisabledReason(typedPhrase: String) -> String? {
        guard !isStopped else { return "Ground Control is stopped." }
        guard connectionState == .connected else {
            return "Connect to the local daemon before resetting local data."
        }
        guard !isSnapshotStale else {
            return "Wait for a fresh snapshot before resetting local data."
        }
        guard !isResettingLocalData else { return "Local data reset is already in progress." }
        guard typedPhrase == "RESET LOCAL DATA" else {
            return "Type RESET LOCAL DATA exactly to enable reset."
        }
        return nil
    }

    public func resetLocalData(typedPhrase: String) async {
        guard !isStopped, canResetLocalData(typedPhrase: typedPhrase), !isResettingLocalData else {
            return
        }
        snapshotContextGeneration &+= 1
        invalidateActionContext()
        let generation = lifecycleGeneration
        isResettingLocalData = true
        settingsFailure = nil
        do {
            let response = try await client.send(.resetLocalData)
            guard acceptsUpdates(from: generation) else { return }
            try Self.requireSuccess(response)
            guard response.body == .resetAcknowledged else {
                throw AppModelError.unexpectedResponse
            }
            invalidateActionContext()
            snapshot = nil
            receipts = []
            presentedFindingID = nil
            inspectorRoute = .settings
            await refreshAfterReset()
            guard acceptsUpdates(from: generation) else { return }
            isResettingLocalData = false
        } catch {
            guard acceptsUpdates(from: generation) else { return }
            settingsFailure = Self.wireFailure(from: error)
            isResettingLocalData = false
        }
    }

    public func refreshLaunchAgentStatus() async {
        let generation = lifecycleGeneration
        await launchAgentRefreshDeferral()
        guard !Task.isCancelled, acceptsUpdates(from: generation) else { return }
        updateLaunchAgentStatus()
    }

    private func updateLaunchAgentStatus() {
        launchAgentStatus = launchAgentManager.status
    }

    public func registerLaunchAgent() {
        launchAgentFailure = nil
        do {
            try launchAgentManager.register()
            updateLaunchAgentStatus()
        } catch {
            launchAgentFailure = Self.wireFailure(from: error)
            updateLaunchAgentStatus()
        }
    }

    public func unregisterLaunchAgent() async {
        guard !isStopped else { return }
        let generation = lifecycleGeneration
        launchAgentFailure = nil
        do {
            try await launchAgentManager.unregister()
            guard acceptsUpdates(from: generation) else { return }
            updateLaunchAgentStatus()
        } catch {
            guard acceptsUpdates(from: generation) else { return }
            launchAgentFailure = Self.wireFailure(from: error)
            updateLaunchAgentStatus()
        }
    }

    public func openLaunchAgentApprovalSettings() {
        launchAgentManager.openApprovalSettings()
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

    private func startCountdownIfNeeded() {
        guard actionState.canConfirm,
            case .preview(let envelope, _) = actionState
        else { return }
        let clock = self.clock
        let expiry = envelope.plan.expiresAt
        let lifecycleGeneration = self.lifecycleGeneration
        let actionGeneration = actionContextGeneration
        countdownTask = Task { [weak self, clock] in
            while !Task.isCancelled {
                let interval = expiry.timeIntervalSince(clock.now)
                if interval <= 0 {
                    guard
                        let self,
                        self.acceptsActionUpdates(
                            lifecycleGeneration: lifecycleGeneration,
                            actionContextGeneration: actionGeneration
                        )
                    else { return }
                    await self.tick()
                    return
                }
                let nanoseconds = max(
                    1,
                    Int64(ceil(min(1, interval) * 1_000_000_000))
                )
                do {
                    try await clock.sleep(for: .nanoseconds(nanoseconds))
                } catch {
                    return
                }
                guard
                    !Task.isCancelled,
                    let self,
                    self.acceptsActionUpdates(
                        lifecycleGeneration: lifecycleGeneration,
                        actionContextGeneration: actionGeneration
                    )
                else { return }
                await self.tick()
                guard self.actionState.confirmationToken != nil else { return }
            }
        }
    }

    private func cancelActionPreview() {
        countdownTask?.cancel()
        countdownTask = nil
    }

    private func invalidateActionContext() {
        actionContextGeneration &+= 1
        cancelActionPreview()
        actionPlanEvidence = nil
        actionState = .idle
    }

    private func invalidatePreviewIfSnapshotChanged(to snapshotID: SnapshotID) {
        guard case .preview(let envelope, let remaining) = actionState,
            envelope.plan.snapshotID != snapshotID
        else { return }
        cancelActionPreview()
        actionState = .preview(
            Self.envelope(envelope, retainingToken: false),
            secondsRemaining: remaining
        )
    }

    private func acceptsUpdates(from generation: UInt) -> Bool {
        !isStopped && lifecycleGeneration == generation
    }

    private func acceptsActionUpdates(
        lifecycleGeneration: UInt,
        actionContextGeneration: UInt
    ) -> Bool {
        acceptsUpdates(from: lifecycleGeneration)
            && self.actionContextGeneration == actionContextGeneration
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

    private func refreshAfterReset() async {
        guard !isStopped else { return }
        refreshRequested = true
        if isRefreshing {
            await withCheckedContinuation { refreshCompletionWaiters.append($0) }
        } else {
            await refresh()
        }
    }

    private func releaseRefreshCompletionWaiters() {
        let waiters = refreshCompletionWaiters
        refreshCompletionWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    private func ensureStableSelection() {
        var stableRoute = inspectorRoute
        var stableFindingID = presentedFindingID
        if case .run(let runID) = stableRoute,
            !runs.contains(where: { $0.id == runID })
        {
            stableRoute = .overview
            stableFindingID = nil
        }
        if case .finding(let findingID) = stableRoute,
            !findings.contains(where: { $0.id == findingID })
        {
            stableRoute = .findings
            stableFindingID = nil
        }
        if let findingID = stableFindingID,
            !findings.contains(where: { $0.id == findingID })
        {
            stableFindingID = nil
        }
        guard stableRoute != inspectorRoute || stableFindingID != presentedFindingID else {
            return
        }
        invalidateActionContext()
        inspectorRoute = stableRoute
        presentedFindingID = stableFindingID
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

    private static func secondsRemaining(until expiry: Date, now: Date) -> Int {
        max(0, Int(ceil(expiry.timeIntervalSince(now))))
    }

    private static func envelope(
        _ envelope: PlanEnvelope,
        retainingToken: Bool
    ) -> PlanEnvelope {
        PlanEnvelope(
            plan: envelope.plan,
            confirmationToken: retainingToken ? envelope.confirmationToken : nil
        )
    }

    private static func decodeDemoRuns(_ value: String) throws -> [DemoRunPresentation] {
        let registry = try JSONDecoder.groundControl.decode(
            DemoRegistryPayload.self,
            from: Data(value.utf8)
        )
        return registry.runs.sorted { $0.runID.rawValue < $1.runID.rawValue }
    }

    private static func wireFailure(from error: any Error) -> WireFailure {
        if let failure = error as? WireFailure { return failure }
        return WireFailure(
            code: .internalError,
            message: errorDescription(error),
            retryable: false
        )
    }

    private static func errorDescription(_ error: any Error) -> String {
        if let failure = error as? WireFailure {
            return failure.message
        }
        if case AppModelError.disconnected(let reason) = error {
            return reason
        }
        if error as? UnixSocketError == .daemonUnavailable {
            return "Daemon unavailable"
        }
        return String(describing: error)
    }
}

private struct DemoRegistryPayload: Codable {
    let runs: [DemoRunPresentation]
}

public enum AppModelError: Error, Equatable, Sendable {
    case unexpectedResponse
    case disconnected(String)
    case noPreview
}
