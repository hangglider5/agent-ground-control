import Foundation
import GroundControlModel
import RuntimeObserver
import SystemSupport
import XCTest

@testable import AgentAdapters

final class CircuitBreakerTests: XCTestCase {
    func testProductionCoordinatorHasFixedUniqueAdapterCompositionAndBoundedBudgets() async {
        let coordinator = AdapterCoordinator()
        let kinds = await coordinator.configuredKinds
        XCTAssertEqual(kinds, [.codex, .hermes, .openClaw])
        XCTAssertLessThanOrEqual(
            ProbeBudgets.openClawCommand + ProbeBudgets.terminationGrace,
            .milliseconds(500)
        )
        XCTAssertLessThanOrEqual(ProbeBudgets.hermesHTTP, .milliseconds(500))
    }

    func testThreeFailuresWithinWindowOpenForSixtySecondsAndSuccessResets() async {
        let clock = TestClock(now: Date(timeIntervalSince1970: 100))
        let breaker = AdapterCircuitBreaker(
            failureThreshold: 3,
            failureWindow: .seconds(60),
            openDuration: .seconds(60),
            clock: clock
        )

        var shouldProbe = await breaker.shouldProbe()
        XCTAssertTrue(shouldProbe)
        await breaker.recordFailure()
        await breaker.recordFailure()
        shouldProbe = await breaker.shouldProbe()
        XCTAssertTrue(shouldProbe)
        await breaker.recordFailure()
        shouldProbe = await breaker.shouldProbe()
        XCTAssertFalse(shouldProbe)

        clock.advance(by: .seconds(60))
        shouldProbe = await breaker.shouldProbe()
        XCTAssertTrue(shouldProbe)
        await breaker.recordSuccess()
        await breaker.recordFailure()
        shouldProbe = await breaker.shouldProbe()
        XCTAssertTrue(shouldProbe)
    }

    func testCoordinatorDeadlinesAreIndependentAndCircuitStateIsPerAgentKind() async throws {
        let cancellation = CancellationRecorder()
        let context = AdapterProbeContext(baseObservations: .empty, observedAt: .fixture)
        let coordinator = try AdapterCoordinator(
            validatingAdapters: [
                FixtureAdapter(kind: .codex, behavior: .success),
                FixtureAdapter(kind: .hermes, behavior: .hang(cancellation)),
            ],
            deadline: .milliseconds(25)
        )

        let first = await coordinator.probeAll(context: context)
        XCTAssertEqual(first.first(where: { $0.adapter == .codex })?.capability, .available)
        XCTAssertEqual(
            first.first(where: { $0.adapter == .hermes })?.capability,
            .degraded(reason: "adapter_probe_timed_out")
        )
        try await waitUntil { cancellation.wasCancelled }

        _ = await coordinator.probeAll(context: context)
        let third = await coordinator.probeAll(context: context)
        XCTAssertEqual(
            third.first(where: { $0.adapter == .hermes })?.capability,
            .degraded(reason: "adapter_probe_timed_out")
        )
        let fourth = await coordinator.probeAll(context: context)
        XCTAssertEqual(
            fourth.first(where: { $0.adapter == .hermes })?.capability,
            .unavailable(reason: "adapter_circuit_open")
        )
        XCTAssertEqual(fourth.first(where: { $0.adapter == .codex })?.capability, .available)
    }

    func testDegradedProbeResultsCountTowardCircuitFailure() async throws {
        let context = AdapterProbeContext(baseObservations: .empty, observedAt: .fixture)
        let coordinator = try AdapterCoordinator(validatingAdapters: [
            FixtureAdapter(kind: .openClaw, behavior: .degraded)
        ])
        _ = await coordinator.probeAll(context: context)
        _ = await coordinator.probeAll(context: context)
        _ = await coordinator.probeAll(context: context)
        let fourth = await coordinator.probeAll(context: context)
        XCTAssertEqual(
            fourth.single?.capability,
            .unavailable(reason: "adapter_circuit_open")
        )
    }

    func testDuplicateConfigurationAndMismatchedResultsFailClosed() async throws {
        XCTAssertThrowsError(
            try AdapterCoordinator(validatingAdapters: [
                FixtureAdapter(kind: .codex, behavior: .success),
                FixtureAdapter(kind: .codex, behavior: .success),
            ])
        )

        let context = AdapterProbeContext(baseObservations: .empty, observedAt: .fixture)
        let wrongResultKind = try AdapterCoordinator(validatingAdapters: [
            MismatchedAdapter(
                kind: .codex,
                resultKind: .hermes,
                identityKind: .hermes
            )
        ])
        let kindResult = await wrongResultKind.probeAll(context: context).single
        XCTAssertEqual(kindResult?.identities, [])
        XCTAssertEqual(
            kindResult?.capability,
            .degraded(reason: "adapter_result_kind_mismatch")
        )

        let wrongIdentityKind = try AdapterCoordinator(validatingAdapters: [
            MismatchedAdapter(
                kind: .codex,
                resultKind: .codex,
                identityKind: .hermes
            )
        ])
        let identityResult = await wrongIdentityKind.probeAll(context: context).single
        XCTAssertEqual(identityResult?.identities, [])
        XCTAssertEqual(
            identityResult?.capability,
            .degraded(reason: "adapter_identity_kind_mismatch")
        )
    }
}

private struct MismatchedAdapter: AgentAdapter {
    let kind: AgentKind
    let resultKind: AgentKind
    let identityKind: AgentKind

    func probe(context: AdapterProbeContext) async throws -> AdapterProbeResult {
        AdapterProbeResult(
            adapter: resultKind,
            capability: .available,
            identities: [
                AgentIdentityObservation(
                    agentKind: identityKind,
                    externalID: "mismatch",
                    displayName: "Mismatch",
                    lifecycle: .live,
                    rootProcessIdentity: nil,
                    workingDirectory: nil,
                    evidence: []
                )
            ],
            detectedVersion: nil
        )
    }
}

private enum FixtureBehavior: Sendable {
    case success
    case degraded
    case hang(CancellationRecorder)
}

private struct FixtureAdapter: AgentAdapter {
    let kind: AgentKind
    let behavior: FixtureBehavior

    func probe(context _: AdapterProbeContext) async throws -> AdapterProbeResult {
        switch behavior {
        case .success:
            return AdapterProbeResult(
                adapter: kind,
                capability: .available,
                identities: [],
                detectedVersion: nil
            )
        case .degraded:
            return AdapterProbeResult(
                adapter: kind,
                capability: .degraded(reason: "adapter_probe_termination_unconfirmed"),
                identities: [],
                detectedVersion: nil
            )
        case .hang(let recorder):
            return try await withTaskCancellationHandler {
                try await Task.sleep(for: .seconds(30))
                throw CancellationError()
            } onCancel: {
                recorder.recordCancellation()
            }
        }
    }
}

private extension Array {
    var single: Element? { count == 1 ? self[0] : nil }
}

private final class CancellationRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = false
    var wasCancelled: Bool { lock.withLock { storage } }
    func recordCancellation() { lock.withLock { storage = true } }
}

private extension ObservationBatch {
    static var empty: ObservationBatch {
        ObservationBatch(
            observedAt: .fixture,
            processes: [],
            ports: [],
            services: [],
            worktrees: [],
            identities: [],
            capabilityErrors: []
        )
    }
}

private extension Date {
    static let fixture = Date(timeIntervalSince1970: 1_000)
}

private func waitUntil(
    timeout: Duration = .seconds(1),
    condition: @escaping @Sendable () async -> Bool
) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
        if await condition() { return }
        try await clock.sleep(for: .milliseconds(5))
    }
    XCTFail("Timed out waiting for condition")
}
