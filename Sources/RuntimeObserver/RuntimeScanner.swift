import Foundation
import GroundControlModel
import SystemSupport

public struct RuntimeScanner: RuntimeScanning {
    private let processes: any ProcessObserving
    private let ports: any PortObserving
    private let launchd: any LaunchdObserving
    private let worktrees: any WorktreeObserving
    private let clock: any Clock

    public init(
        processes: any ProcessObserving = ProcessObserver(),
        ports: any PortObserving = PortObserver(),
        launchd: any LaunchdObserving = LaunchdObserver(),
        worktrees: any WorktreeObserving = WorktreeObserver(),
        clock: any Clock = SystemClock()
    ) {
        self.processes = processes
        self.ports = ports
        self.launchd = launchd
        self.worktrees = worktrees
        self.clock = clock
    }

    public func scan() async -> ObservationBatch {
        let observedAt = clock.now
        let processRows: [ProcessObservation]
        do {
            processRows = try await processes.scan()
        } catch {
            return ObservationBatch(
                observedAt: observedAt,
                processes: [],
                ports: [],
                services: [],
                worktrees: [],
                identities: [],
                capabilityErrors: [capabilityError(for: error, capability: "processes")]
            )
        }

        async let portResult = captured { try await self.ports.scan(processes: processRows) }
        async let launchdResult = captured { try await self.launchd.scan() }
        async let worktreeResult = captured {
            try await self.worktrees.scan(processes: processRows)
        }

        let (portOutcome, serviceOutcome, worktreeOutcome) = await (
            portResult, launchdResult, worktreeResult
        )
        var errors: [CapabilityError] = []
        let portRows = partial(portOutcome, capability: "ports", errors: &errors)
        let serviceRows = partial(serviceOutcome, capability: "launchd", errors: &errors)
        let worktreeRows = partial(worktreeOutcome, capability: "worktrees", errors: &errors)
        return ObservationBatch(
            observedAt: observedAt,
            processes: processRows,
            ports: portRows,
            services: serviceRows,
            worktrees: worktreeRows,
            identities: [],
            capabilityErrors: errors
        )
    }

    private func captured<T: Sendable>(
        _ operation: @Sendable () async throws -> T
    ) async -> Result<T, Error> {
        do {
            return .success(try await operation())
        } catch {
            return .failure(error)
        }
    }

    private func partial<T>(
        _ result: Result<[T], Error>,
        capability: String,
        errors: inout [CapabilityError]
    ) -> [T] {
        switch result {
        case .success(let values):
            return values
        case .failure(let error):
            errors.append(capabilityError(for: error, capability: capability))
            return []
        }
    }

    private func capabilityError(for error: Error, capability: String) -> CapabilityError {
        let code: String
        switch error {
        case CommandRunnerError.timedOut:
            code = "timed_out"
        case CommandRunnerError.outputLimitExceeded:
            code = "output_limit_exceeded"
        case CommandRunnerError.nonZeroExit:
            code = "command_failed"
        default:
            code = "unavailable"
        }
        return CapabilityError(
            capability: capability,
            code: code,
            message: "\(capability) observation unavailable"
        )
    }
}
