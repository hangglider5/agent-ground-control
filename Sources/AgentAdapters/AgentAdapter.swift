import Foundation
import GroundControlModel
import RuntimeObserver

package struct AdapterProbeDeadline: Sendable {
    let uptimeNanoseconds: UInt64

    init(after duration: Duration) {
        let (value, overflow) = DispatchTime.now().uptimeNanoseconds.addingReportingOverflow(
            Self.nanoseconds(duration)
        )
        uptimeNanoseconds = overflow ? UInt64.max : value
    }

    var isExpired: Bool { DispatchTime.now().uptimeNanoseconds >= uptimeNanoseconds }

    func remaining(reserving reserve: Duration = .zero) -> Duration? {
        let now = DispatchTime.now().uptimeNanoseconds
        guard now < uptimeNanoseconds else { return nil }
        let available = uptimeNanoseconds - now
        let reserved = Self.nanoseconds(reserve)
        guard available > reserved else { return nil }
        return .nanoseconds(Int64(min(available - reserved, UInt64(Int64.max))))
    }

    private static func nanoseconds(_ duration: Duration) -> UInt64 {
        let components = duration.components
        guard components.seconds >= 0, components.attoseconds >= 0 else { return 0 }
        let seconds = UInt64(components.seconds)
        let nanos = UInt64(components.attoseconds / 1_000_000_000)
        let (whole, overflow) = seconds.multipliedReportingOverflow(by: 1_000_000_000)
        if overflow { return UInt64.max }
        let (value, additionOverflow) = whole.addingReportingOverflow(nanos)
        return additionOverflow ? UInt64.max : value
    }
}

private final class DeadlineResolution: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool?, Never>?

    init(_ continuation: CheckedContinuation<Bool?, Never>) {
        self.continuation = continuation
    }

    func resolve(_ value: Bool?) {
        let pending = lock.withLock { () -> CheckedContinuation<Bool?, Never>? in
            guard let continuation else { return nil }
            self.continuation = nil
            return continuation
        }
        pending?.resume(returning: value)
    }
}

final class RuntimeValidationDeadlineGate: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var activeGeneration: UInt64?

    func perform(
        before deadline: AdapterProbeDeadline,
        operation: @escaping @Sendable () async -> Bool
    ) async -> Bool? {
        guard !deadline.isExpired, !Task.isCancelled, let token = begin() else { return nil }
        return await withCheckedContinuation { continuation in
            let resolution = DeadlineResolution(continuation)
            DispatchQueue.global(qos: .userInitiated).asyncAfter(
                deadline: DispatchTime(uptimeNanoseconds: deadline.uptimeNanoseconds)
            ) {
                resolution.resolve(nil)
            }
            Task.detached {
                let value = await operation()
                self.finish(token)
                resolution.resolve(deadline.isExpired ? nil : value)
            }
        }
    }

    private func begin() -> UInt64? {
        lock.withLock {
            guard activeGeneration == nil else { return nil }
            generation &+= 1
            activeGeneration = generation
            return generation
        }
    }

    private func finish(_ token: UInt64) {
        lock.withLock {
            guard activeGeneration == token else { return }
            activeGeneration = nil
        }
    }
}

package struct AdapterProbeContext: Sendable {
    package let baseObservations: ObservationBatch
    package let observedAt: Date
    let deadline: AdapterProbeDeadline?

    package init(
        baseObservations: ObservationBatch,
        observedAt: Date,
        deadline: AdapterProbeDeadline? = nil
    ) {
        self.baseObservations = baseObservations
        self.observedAt = observedAt
        self.deadline = deadline
    }

    func withDeadline(after duration: Duration) -> AdapterProbeContext {
        withDeadline(AdapterProbeDeadline(after: duration))
    }

    func withDeadline(_ deadline: AdapterProbeDeadline) -> AdapterProbeContext {
        AdapterProbeContext(
            baseObservations: baseObservations,
            observedAt: observedAt,
            deadline: deadline
        )
    }
}

package struct AdapterProbeResult: Codable, Equatable, Sendable {
    package let adapter: AgentKind
    package let capability: AdapterCapability
    package let identities: [AgentIdentityObservation]
    package let detectedVersion: String?

    init(
        adapter: AgentKind,
        capability: AdapterCapability,
        identities: [AgentIdentityObservation],
        detectedVersion: String?
    ) {
        self.adapter = adapter
        self.capability = capability
        self.identities = identities
        self.detectedVersion = detectedVersion
    }
}

package protocol AgentAdapter: Sendable {
    var kind: AgentKind { get }
    func probe(context: AdapterProbeContext) async throws -> AdapterProbeResult
}

package protocol AdapterCoordinating: Sendable {
    func probeAll(context: AdapterProbeContext) async -> [AdapterProbeResult]
}

package actor AdapterCoordinator {
    enum ConfigurationError: Error, Equatable { case duplicateAdapterKind }
    private enum ProbeOutcome: Sendable {
        case result(AdapterProbeResult)
        case failed
        case timedOut
    }

    private let adapters: [any AgentAdapter]
    private let deadline: Duration
    private var breakers: [AgentKind: AdapterCircuitBreaker]

    private init(
        uniqueAdapters adapters: [any AgentAdapter],
        deadline: Duration = .milliseconds(500)
    ) {
        self.adapters = adapters.sorted { $0.kind.rawValue < $1.kind.rawValue }
        self.deadline = deadline
        breakers = Dictionary(
            uniqueKeysWithValues: self.adapters.map {
                ($0.kind, AdapterCircuitBreaker())
            }
        )
    }

    package init() {
        self.init(uniqueAdapters: [CodexAdapter(), HermesAdapter(), OpenClawAdapter()])
    }

    init(
        validatingAdapters adapters: [any AgentAdapter],
        deadline: Duration = .milliseconds(500)
    ) throws {
        guard Set(adapters.map(\.kind)).count == adapters.count else {
            throw ConfigurationError.duplicateAdapterKind
        }
        self.init(uniqueAdapters: adapters, deadline: deadline)
    }

    var configuredKinds: [AgentKind] { adapters.map(\.kind) }

    package func probeAll(context: AdapterProbeContext) async -> [AdapterProbeResult] {
        await withTaskGroup(of: AdapterProbeResult.self) { group in
            for adapter in adapters {
                group.addTask { await self.probe(adapter, context: context) }
            }
            var results = [AdapterProbeResult]()
            for await result in group { results.append(result) }
            return results.sorted { $0.adapter.rawValue < $1.adapter.rawValue }
        }
    }

    private func probe(
        _ adapter: any AgentAdapter,
        context: AdapterProbeContext
    ) async -> AdapterProbeResult {
        guard let breaker = breakers[adapter.kind] else {
            return Self.failure(adapter.kind, reason: "adapter_not_configured", unavailable: true)
        }
        guard await breaker.shouldProbe() else {
            return Self.failure(adapter.kind, reason: "adapter_circuit_open", unavailable: true)
        }

        let absoluteDeadline = AdapterProbeDeadline(after: deadline)
        let deadlineContext = context.withDeadline(absoluteDeadline)
        let outcome = await withTaskGroup(of: ProbeOutcome.self) { group in
            group.addTask {
                do {
                    return .result(try await adapter.probe(context: deadlineContext))
                } catch {
                    return .failed
                }
            }
            group.addTask {
                do {
                    guard let remaining = absoluteDeadline.remaining() else { return .timedOut }
                    try await Task.sleep(for: remaining)
                    return .timedOut
                } catch {
                    return .failed
                }
            }
            let first = await group.next() ?? .failed
            group.cancelAll()
            return first
        }

        switch outcome {
        case .result(let result):
            guard result.adapter == adapter.kind else {
                await breaker.recordFailure()
                return Self.failure(adapter.kind, reason: "adapter_result_kind_mismatch")
            }
            guard result.identities.allSatisfy({ $0.agentKind == adapter.kind }) else {
                await breaker.recordFailure()
                return Self.failure(adapter.kind, reason: "adapter_identity_kind_mismatch")
            }
            switch result.capability {
            case .degraded:
                await breaker.recordFailure()
            case .available, .unavailable:
                await breaker.recordSuccess()
            }
            return result
        case .failed:
            await breaker.recordFailure()
            return Self.failure(adapter.kind, reason: "adapter_probe_failed")
        case .timedOut:
            await breaker.recordFailure()
            return Self.failure(adapter.kind, reason: "adapter_probe_timed_out")
        }
    }

    private static func failure(
        _ kind: AgentKind,
        reason: String,
        unavailable: Bool = false
    ) -> AdapterProbeResult {
        AdapterProbeResult(
            adapter: kind,
            capability: unavailable ? .unavailable(reason: reason) : .degraded(reason: reason),
            identities: [],
            detectedVersion: nil
        )
    }
}

extension AdapterCoordinator: AdapterCoordinating {}

enum ProbeBudgets {
    static let adapterTotal = Duration.milliseconds(500)
    static let openClawCommand = Duration.milliseconds(350)
    static let terminationGrace = Duration.milliseconds(100)
    static let hermesHTTP = Duration.milliseconds(450)
}
