import GroundControlModel

public struct CommandExecutionResult: Equatable, Sendable {
    public let output: String
    public let exitCode: Int32

    public init(output: String, exitCode: Int32) {
        self.output = output
        self.exitCode = exitCode
    }
}

public enum CommandExecution {
    public static func result(
        command: AgentCtlCommand,
        response: WireResponse
    ) throws -> CommandExecutionResult {
        let output = try Renderer.render(command: command, response: response)
        let exitCode: Int32
        if case .cleanupConfirm = command,
            case .receipt(let receipt)? = response.body,
            receipt.outcome == .failed || receipt.outcome == .partiallySucceeded
        {
            exitCode = 6
        } else {
            exitCode = 0
        }
        return CommandExecutionResult(output: output, exitCode: exitCode)
    }
}
