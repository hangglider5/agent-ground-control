import ActionPlanner
import AgentAdapters
import DemoLab
import Foundation
import GroundControlModel
import LocalProtocol
import NativeExecutor
import OwnershipGraph
import Persistence
import RuleEngine
import RuntimeObserver
import SystemSupport

public final class AgentDaemonService: @unchecked Sendable {
    private let scanCoordinator: any DaemonScanning
    private let store: any GroundControlStoring
    private let readOnlyReason: String?
    private let actionCoordinator: ActionCoordinator?
    private let demoController: (any DemoControlling)?
    private let recoveryReset: (@Sendable () throws -> Void)?

    public convenience init(paths: GroundControlPaths) {
        self.init(paths: paths, eventPublisher: { _ in })
    }

    convenience init(
        paths: GroundControlPaths,
        eventPublisher: @escaping @Sendable (WireEvent) async -> Void
    ) {
        do {
            let store = try GroundControlStore(paths: paths)
            let clock = SystemClock()
            let fixtureURL = URL(fileURLWithPath: CommandLine.arguments[0])
                .resolvingSymlinksInPath()
                .deletingLastPathComponent()
                .appendingPathComponent("agent-fixture")
            let coordinator = ScanCoordinator(
                scanner: DemoRuntimeScanner(
                    base: RuntimeScanner(),
                    registryURL: paths.demoRegistryURL,
                    fixtureExecutableURL: fixtureURL
                ),
                adapterCoordinator: AdapterCoordinator(),
                graphBuilder: GraphBuilder(),
                ruleEvaluator: RuleEngine.default,
                store: store,
                clock: clock,
                eventPublisher: eventPublisher
            )
            let actions = ActionCoordinator(
                scanner: coordinator,
                planner: ActionPlanner(),
                validator: ActionValidator(),
                tokenVault: ConfirmationVault(),
                executor: NativeExecutor(allowedLaunchdLabels: [
                    "ai.openclaw.gateway",
                    "io.github.hangglider5.agent-ground-control.agentd",
                ]),
                store: store,
                clock: clock,
                eventPublisher: eventPublisher
            )
            self.init(
                scanCoordinator: coordinator,
                store: store,
                startupFailure: nil,
                actionCoordinator: actions,
                demoController: DemoController(paths: paths, fixtureExecutableURL: fixtureURL),
                recoveryReset: nil
            )
        } catch {
            let store = UnavailableStore()
            let coordinator = ScanCoordinator(
                scanner: RuntimeScanner(),
                graphBuilder: GraphBuilder(),
                ruleEvaluator: RuleEngine.default,
                store: store,
                clock: SystemClock(),
                eventPublisher: eventPublisher
            )
            self.init(
                scanCoordinator: coordinator,
                store: store,
                startupFailure: error,
                actionCoordinator: nil,
                demoController: nil,
                recoveryReset: { try GroundControlStore.recoverLocalData(paths: paths) }
            )
        }
    }

    init(
        scanCoordinator: any DaemonScanning,
        store: any GroundControlStoring,
        startupFailure: Error?,
        actionCoordinator: ActionCoordinator? = nil,
        demoController: (any DemoControlling)? = nil,
        recoveryReset: (@Sendable () throws -> Void)? = nil
    ) {
        self.scanCoordinator = scanCoordinator
        self.store = store
        readOnlyReason = Self.reason(for: startupFailure)
        self.actionCoordinator = actionCoordinator
        self.demoController = demoController
        self.recoveryReset = recoveryReset
    }

    public func scanNow(reason: ScanReason) async throws -> RuntimeSnapshot {
        guard readOnlyReason == nil else { throw AgentDaemonServiceError.readOnly }
        return try await scanCoordinator.scanNow(reason: reason)
    }

    public func startPeriodicScan(interval: Duration = .seconds(2)) async {
        guard readOnlyReason == nil else { return }
        await scanCoordinator.startPeriodicScan(interval: interval)
    }

    public func stopPeriodicScan() async { await scanCoordinator.stopPeriodicScan() }

    public func latestSnapshot() async throws -> RuntimeSnapshot {
        guard let snapshot = try await scanCoordinator.latestSnapshot() else {
            throw Self.wireFailure(.daemonUnavailable, "No completed scan is available")
        }
        return snapshot
    }

    public func preview(findingID: FindingID) async throws -> PlanEnvelope {
        guard readOnlyReason == nil, let actionCoordinator else {
            throw Self.wireFailure(.planBlocked, "Mutation is unavailable")
        }
        return try await actionCoordinator.preview(findingID: findingID)
    }

    public func confirm(findingID: FindingID, token: String) async throws -> ActionReceipt {
        guard readOnlyReason == nil, let actionCoordinator else {
            throw Self.wireFailure(.planBlocked, "Mutation is unavailable")
        }
        return try await actionCoordinator.confirm(findingID: findingID, token: token)
    }

    public func dismissFinding(_ findingID: FindingID) async throws -> RuntimeSnapshot {
        guard readOnlyReason == nil, actionCoordinator != nil else {
            throw Self.wireFailure(.planBlocked, "Mutation is unavailable")
        }
        do {
            return try await scanCoordinator.dismissFinding(findingID)
        } catch ScanCoordinatorError.findingNotFound {
            throw Self.wireFailure(.invalidInput, "Finding does not exist")
        }
    }

    public func handle(_ request: WireRequest) async -> WireResponse {
        guard request.protocolVersion == WireRequest.currentProtocolVersion else {
            return failure(
                requestID: request.requestID,
                code: .protocolMismatch,
                message: "Unsupported protocol version"
            )
        }

        switch request.body {
        case .status:
            let snapshot = try? await scanCoordinator.latestSnapshot()
            return .success(
                requestID: request.requestID,
                body: .status(
                    DaemonStatus(
                        connected: true,
                        snapshotID: snapshot?.id,
                        observedAt: snapshot?.observedAt,
                        readOnlyReason: readOnlyReason
                    )
                )
            )
        case .subscribe:
            return .success(requestID: request.requestID, body: .subscribed)
        case .snapshot, .listRuns, .inspectRun, .listFindings, .listReceipts:
            guard let snapshot = try? await scanCoordinator.latestSnapshot() else {
                return failure(
                    requestID: request.requestID,
                    code: .daemonUnavailable,
                    message: "No completed scan is available"
                )
            }
            do {
                switch request.body {
                case .snapshot:
                    return .success(requestID: request.requestID, body: .snapshot(snapshot))
                case .listRuns:
                    return .success(requestID: request.requestID, body: .runs(snapshot.runs))
                case .inspectRun(let id):
                    return .success(
                        requestID: request.requestID,
                        body: .run(snapshot.runs.first { $0.id == id })
                    )
                case .listFindings:
                    return .success(
                        requestID: request.requestID,
                        body: .findings(snapshot.findings)
                    )
                case .listReceipts(let limit):
                    guard (0...10_000).contains(limit) else {
                        return failure(
                            requestID: request.requestID,
                            code: .invalidInput,
                            message: "Invalid receipt limit"
                        )
                    }
                    return .success(
                        requestID: request.requestID,
                        body: .receipts(try await store.listReceipts(limit: limit))
                    )
                default:
                    return failure(
                        requestID: request.requestID,
                        code: .internalError,
                        message: "Internal request dispatch error"
                    )
                }
            } catch {
                return failure(
                    requestID: request.requestID,
                    code: .internalError,
                    message: "Read request failed"
                )
            }
        case .dismissFinding(let findingID):
            return await mutationResponse(requestID: request.requestID) {
                _ = try await self.dismissFinding(findingID)
                return .findingDismissed(findingID)
            }
        case .planCleanup(let findingID):
            return await mutationResponse(requestID: request.requestID) {
                .plan(try await self.preview(findingID: findingID))
            }
        case .confirmCleanup(let findingID, let confirmationToken):
            return await mutationResponse(requestID: request.requestID) {
                .receipt(
                    try await self.confirm(findingID: findingID, token: confirmationToken)
                )
            }
        case .demo(let command):
            return await mutationResponse(requestID: request.requestID) {
                .demoStatus(try await self.runDemoCommand(command))
            }
        case .resetLocalData:
            return await mutationResponse(requestID: request.requestID) {
                try await self.resetLocalData()
                return .resetAcknowledged
            }
        }
    }

    private func runDemoCommand(_ command: DemoCommand) async throws -> String {
        guard readOnlyReason == nil, let demoController else {
            throw Self.wireFailure(.planBlocked, "Demo mutation is unavailable")
        }
        switch command {
        case .start:
            let lease = try await scanCoordinator.beginExclusiveScanPause()
            do {
                let registry = try await demoController.startAll()
                _ = try await scanCoordinator.scanWhilePaused(
                    lease: lease,
                    reason: .manual
                )
                await scanCoordinator.endExclusiveScanPause(lease)
                return try Self.registryString(registry)
            } catch {
                await scanCoordinator.endExclusiveScanPause(lease)
                throw error
            }
        case .stop:
            let lease = try await scanCoordinator.beginExclusiveScanPause()
            do {
                try await demoController.stop()
                _ = try await scanCoordinator.scanWhilePaused(
                    lease: lease,
                    reason: .manual
                )
                await scanCoordinator.endExclusiveScanPause(lease)
                return "stopped"
            } catch {
                await scanCoordinator.endExclusiveScanPause(lease)
                throw error
            }
        case .status:
            return try Self.registryString(try await demoController.status())
        }
    }

    private func resetLocalData() async throws {
        if readOnlyReason != nil {
            guard let recoveryReset else {
                throw Self.wireFailure(.planBlocked, "Data reset is unavailable")
            }
            try recoveryReset()
            return
        }
        guard let actionCoordinator else {
            throw Self.wireFailure(.planBlocked, "Data reset is unavailable")
        }
        let actionLease = try await actionCoordinator.beginDataReset()
        var scanLease: ScanPauseLease?
        do {
            let acquiredScanLease = try await scanCoordinator.beginExclusiveScanPause()
            scanLease = acquiredScanLease
            try await scanCoordinator.prepareForDataReset()
            try await store.resetLocalData()
            _ = try await scanCoordinator.installEmptySnapshotAfterDataReset()
            await scanCoordinator.endExclusiveScanPause(acquiredScanLease)
            await actionCoordinator.endDataReset(actionLease)
        } catch {
            if let scanLease {
                await scanCoordinator.endExclusiveScanPause(scanLease)
            }
            await actionCoordinator.endDataReset(actionLease)
            throw error
        }
    }

    private func mutationResponse(
        requestID: String,
        operation: () async throws -> ResponseBody
    ) async -> WireResponse {
        do {
            return .success(requestID: requestID, body: try await operation())
        } catch let failure as WireFailure {
            return WireResponse(requestID: requestID, failure: failure)
        } catch {
            return failure(
                requestID: requestID,
                code: .internalError,
                message: "Mutation failed"
            )
        }
    }

    private func failure(requestID: String, code: WireErrorCode, message: String) -> WireResponse {
        WireResponse(
            requestID: requestID,
            failure: WireFailure(code: code, message: message, retryable: false)
        )
    }

    private static func reason(for error: Error?) -> String? {
        switch error {
        case PersistenceError.integrityFailed?: "persistence_integrity_failed"
        case PersistenceError.unsupportedSchema?: "persistence_schema_unsupported"
        case .some: "persistence_unavailable"
        case nil: nil
        }
    }

    private static func wireFailure(_ code: WireErrorCode, _ message: String) -> WireFailure {
        WireFailure(code: code, message: message, retryable: false)
    }

    private static func registryString(_ registry: DemoRegistry) throws -> String {
        let data = try JSONEncoder.groundControl.encode(registry)
        guard let value = String(data: data, encoding: .utf8) else {
            throw AgentDaemonServiceError.invalidDemoStatus
        }
        return value
    }
}

public enum AgentDaemonServiceError: Error, Sendable { case readOnly, invalidDemoStatus }

protocol DemoControlling: Actor {
    func start(_ scenario: DemoScenarioID) async throws -> DemoRegistry
    func startAll() async throws -> DemoRegistry
    func stop() async throws
    func status() throws -> DemoRegistry
}

extension DemoController: DemoControlling {}

private actor UnavailableStore: GroundControlStoring {
    func saveSnapshot(_: RuntimeSnapshot) async throws { throw AgentDaemonServiceError.readOnly }
    func saveSnapshotApplyingRetention(_: RuntimeSnapshot) async throws -> Date {
        throw AgentDaemonServiceError.readOnly
    }
    func latestSnapshot() async throws -> RuntimeSnapshot? { throw AgentDaemonServiceError.readOnly }
    func savePlanMetadata(_: PlanEnvelope) async throws { throw AgentDaemonServiceError.readOnly }
    func saveReceipt(_: ActionReceipt) async throws { throw AgentDaemonServiceError.readOnly }
    func listReceipts(limit _: Int) async throws -> [ActionReceipt] {
        throw AgentDaemonServiceError.readOnly
    }
    func applyRetention() async throws -> Date { throw AgentDaemonServiceError.readOnly }
    func resetLocalData() async throws { throw AgentDaemonServiceError.readOnly }
}
