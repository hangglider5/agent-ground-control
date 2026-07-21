import GroundControlModel

public protocol OperationExecuting: Sendable {
    func execute(_ operation: PlannedOperation) async -> OperationResult
}

public enum NativeExecutionErrorCode: String, Sendable {
    case notAllowListed = "not_allowlisted"
    case commandFailed = "command_failed"
    case processIdentityChanged = "process_identity_changed"
    case processIdentityUnavailable = "process_identity_unavailable"
    case signalFailed = "signal_failed"
}

public struct NativeExecutor: OperationExecuting, Sendable {
    private let agentControlExecutor: any OperationExecuting
    private let launchctlExecutor: any OperationExecuting
    private let signalExecutor: any OperationExecuting

    public init(allowedLaunchdLabels: Set<String>) {
        agentControlExecutor = AgentControlExecutor()
        launchctlExecutor = LaunchctlExecutor(allowedLabels: allowedLaunchdLabels)
        signalExecutor = SignalExecutor()
    }

    init(
        agentControlExecutor: any OperationExecuting,
        launchctlExecutor: any OperationExecuting,
        signalExecutor: any OperationExecuting
    ) {
        self.agentControlExecutor = agentControlExecutor
        self.launchctlExecutor = launchctlExecutor
        self.signalExecutor = signalExecutor
    }

    public func execute(_ operation: PlannedOperation) async -> OperationResult {
        switch operation {
        case .agentControl:
            await agentControlExecutor.execute(operation)
        case .launchctl:
            await launchctlExecutor.execute(operation)
        case .terminate:
            await signalExecutor.execute(operation)
        }
    }

    public func execute(_ operations: [PlannedOperation]) async -> [OperationResult] {
        var results: [OperationResult] = []
        for (index, operation) in operations.enumerated() {
            let result = await execute(operation)
            results.append(result)
            if !result.succeeded {
                results.append(
                    contentsOf: operations.dropFirst(index + 1).map {
                        OperationResult(
                            operation: $0,
                            status: .skipped,
                            errorCode: "prior_operation_failed"
                        )
                    }
                )
                break
            }
        }
        return results
    }
}
