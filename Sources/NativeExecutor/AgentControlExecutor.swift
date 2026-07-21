import ActionPlanner
import Darwin
import Foundation
import GroundControlModel
import SystemSupport

public struct AgentControlExecutor: OperationExecuting, Sendable {
    private let runner: any CommandRunning
    private let reader: any ProcessIdentityReading
    private let uid: UInt32

    public init() {
        runner = CommandRunner()
        reader = SystemProcessIdentityReader()
        uid = getuid()
    }

    init(
        runner: any CommandRunning,
        reader: any ProcessIdentityReading,
        uid: UInt32
    ) {
        self.runner = runner
        self.reader = reader
        self.uid = uid
    }

    public func execute(_ operation: PlannedOperation) async -> OperationResult {
        guard
            case .agentControl(
                let agent,
                let actionValue,
                let profile,
                let executableIdentity
            ) = operation,
            agent == .openClaw,
            let action = AgentControlAction(rawValue: actionValue),
            Self.validExecutable(executableIdentity.executablePath),
            profile.map(ActionValidator.validProfile) ?? true
        else {
            return failure(operation, .notAllowListed)
        }
        guard executableIdentity.uid == uid else {
            return failure(operation, .processIdentityChanged)
        }
        let currentIdentity: ProcessIdentity?
        do {
            currentIdentity = try await reader.identity(for: executableIdentity.pid)
        } catch {
            return failure(operation, .processIdentityUnavailable)
        }
        guard currentIdentity == executableIdentity else {
            return failure(operation, .processIdentityChanged)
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
            let result = try await runner.run(
                CommandRequest(
                    executable: executableIdentity.executablePath,
                    arguments: arguments,
                    environment: [:],
                    timeout: .seconds(2),
                    maximumOutputBytes: 1_024 * 1_024
                ))
            guard result.exitCode == 0 else { return failure(operation, .commandFailed) }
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
