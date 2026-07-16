import Foundation
import GroundControlModel
import RuntimeObserver

public struct AdapterProbeContext: Sendable {
    public let baseObservations: ObservationBatch
    public let observedAt: Date

    public init(baseObservations: ObservationBatch, observedAt: Date) {
        self.baseObservations = baseObservations
        self.observedAt = observedAt
    }
}

public struct AdapterProbeResult: Codable, Equatable, Sendable {
    public let adapter: AgentKind
    public let capability: AdapterCapability
    public let identities: [AgentIdentityObservation]
    public let detectedVersion: String?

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

public protocol AgentAdapter: Sendable {
    var kind: AgentKind { get }
    func probe(context: AdapterProbeContext) async throws -> AdapterProbeResult
}

public protocol AdapterCoordinating: Sendable {
    func probeAll(context: AdapterProbeContext) async -> [AdapterProbeResult]
}

public actor AdapterCoordinator {
    private enum ProbeOutcome: Sendable {
        case result(AdapterProbeResult)
        case failed
        case timedOut
    }

    private let adapters: [any AgentAdapter]
    private let deadline: Duration
    private var breakers: [AgentKind: AdapterCircuitBreaker]

    public init(
        adapters: [any AgentAdapter],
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

    public func probeAll(context: AdapterProbeContext) async -> [AdapterProbeResult] {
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

        let outcome = await withTaskGroup(of: ProbeOutcome.self) { group in
            group.addTask {
                do {
                    return .result(try await adapter.probe(context: context))
                } catch {
                    return .failed
                }
            }
            group.addTask { [deadline] in
                do {
                    try await Task.sleep(for: deadline)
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
