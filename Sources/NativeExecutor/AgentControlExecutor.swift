import ActionPlanner
import Foundation
import GroundControlModel
import SystemSupport

public struct AgentControlExecutor: OperationExecuting, Sendable {
    private let executablePath: String
    private let runner: any CommandRunning

    public init(
        executablePath: String,
        runner: any CommandRunning = CommandRunner()
    ) {
        self.executablePath = executablePath
        self.runner = runner
    }

    public func execute(_ operation: PlannedOperation) async -> OperationResult {
        guard case .agentControl(let agent, let actionValue, let profile) = operation,
            agent == .openClaw,
            let action = AgentControlAction(rawValue: actionValue),
            Self.validExecutable(executablePath),
            profile.map(ActionValidator.validProfile) ?? true
        else {
            return failure(operation, .notAllowListed)
        }

        let verb: String
        switch action {
        case .gatewayRestart:
            verb = "restart"
        case .gatewayStop:
            verb = "stop"
        }
        var arguments: [String] = []
        if let profile {
            arguments += ["--profile", profile]
        }
        arguments += ["gateway", verb]

        do {
            _ = try await runner.run(
                CommandRequest(
                    executable: executablePath,
                    arguments: arguments,
                    environment: [:],
                    timeout: .seconds(2),
                    maximumOutputBytes: 1_024 * 1_024
                ))
            return OperationResult(operation: operation, succeeded: true, errorCode: nil)
        } catch {
            return failure(operation, .commandFailed)
        }
    }

    private static func validExecutable(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.contains("\0") else { return false }
        let url = URL(fileURLWithPath: path)
        return url.standardizedFileURL.path == path
            && url.lastPathComponent.lowercased() == "openclaw"
    }

    private func failure(
        _ operation: PlannedOperation,
        _ code: NativeExecutionErrorCode
    ) -> OperationResult {
        OperationResult(operation: operation, succeeded: false, errorCode: code.rawValue)
    }
}
