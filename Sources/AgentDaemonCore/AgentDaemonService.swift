import Foundation
import GroundControlModel
import LocalProtocol
import OwnershipGraph
import Persistence
import RuleEngine
import RuntimeObserver
import SystemSupport

public final class AgentDaemonService: @unchecked Sendable {
    private let scanCoordinator: ScanCoordinator
    private let store: any GroundControlStoring
    private let readOnlyReason: String?

    public convenience init(paths: GroundControlPaths) {
        self.init(paths: paths, eventPublisher: { _ in })
    }

    convenience init(
        paths: GroundControlPaths,
        eventPublisher: @escaping @Sendable (WireEvent) async -> Void
    ) {
        do {
            let store = try GroundControlStore(paths: paths)
            let coordinator = ScanCoordinator(
                scanner: RuntimeScanner(),
                graphBuilder: GraphBuilder(),
                ruleEvaluator: RuleEngine.default,
                store: store,
                clock: SystemClock(),
                eventPublisher: eventPublisher
            )
            self.init(scanCoordinator: coordinator, store: store, startupFailure: nil)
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
            self.init(scanCoordinator: coordinator, store: store, startupFailure: error)
        }
    }

    init(
        scanCoordinator: ScanCoordinator,
        store: any GroundControlStoring,
        startupFailure: Error?
    ) {
        self.scanCoordinator = scanCoordinator
        self.store = store
        readOnlyReason = Self.reason(for: startupFailure)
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
        case .listRuns, .inspectRun, .listFindings, .listReceipts:
            guard let snapshot = try? await scanCoordinator.latestSnapshot() else {
                return failure(
                    requestID: request.requestID,
                    code: .daemonUnavailable,
                    message: "No completed scan is available"
                )
            }
            do {
                switch request.body {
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
        case .dismissFinding, .planCleanup, .confirmCleanup, .demo, .resetLocalData:
            return failure(
                requestID: request.requestID,
                code: .planBlocked,
                message: "Mutation is unavailable in read-only daemon mode"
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
}

public enum AgentDaemonServiceError: Error, Sendable { case readOnly }

private actor UnavailableStore: GroundControlStoring {
    func saveSnapshot(_: RuntimeSnapshot) async throws { throw AgentDaemonServiceError.readOnly }
    func latestSnapshot() async throws -> RuntimeSnapshot? { throw AgentDaemonServiceError.readOnly }
    func savePlanMetadata(_: PlanEnvelope) async throws { throw AgentDaemonServiceError.readOnly }
    func saveReceipt(_: ActionReceipt) async throws { throw AgentDaemonServiceError.readOnly }
    func listReceipts(limit _: Int) async throws -> [ActionReceipt] {
        throw AgentDaemonServiceError.readOnly
    }
    func applyRetention() async throws { throw AgentDaemonServiceError.readOnly }
    func resetLocalData() async throws { throw AgentDaemonServiceError.readOnly }
}
