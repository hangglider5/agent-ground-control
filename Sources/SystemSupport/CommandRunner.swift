import Foundation

public struct CommandRequest: Sendable, Hashable {
    public let executable: String
    public let arguments: [String]
    public let environment: [String: String]
    public let timeout: Duration
    public let maximumOutputBytes: Int

    public init(
        executable: String,
        arguments: [String],
        environment: [String: String],
        timeout: Duration,
        maximumOutputBytes: Int
    ) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.timeout = timeout
        self.maximumOutputBytes = maximumOutputBytes
    }
}

public struct CommandResult: Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: Data
    public let stderr: Data

    public init(exitCode: Int32, stdout: Data, stderr: Data) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

public protocol CommandRunning: Sendable {
    func run(_ request: CommandRequest) async throws -> CommandResult
}

public enum CommandRunnerError: Error, Equatable {
    case timedOut
    case outputLimitExceeded
    case nonZeroExit(Int32)
}

public struct CommandRunner: CommandRunning {
    public init() {}

    public func run(_ request: CommandRequest) async throws -> CommandResult {
        precondition(request.maximumOutputBytes > 0)

        let process = Process()
        let processBox = ProcessBox(process)
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: request.executable)
        process.arguments = request.arguments
        process.environment = request.environment.merging(["LC_ALL": "C"]) { _, required in
            required
        }
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()

        return try await withTaskCancellationHandler {
            try await collect(
                process: processBox,
                stdout: stdoutPipe.fileHandleForReading,
                stderr: stderrPipe.fileHandleForReading,
                timeout: request.timeout,
                maximumOutputBytes: request.maximumOutputBytes
            )
        } onCancel: {
            processBox.terminateIfRunning()
        }
    }

    private func collect(
        process: ProcessBox,
        stdout: FileHandle,
        stderr: FileHandle,
        timeout: Duration,
        maximumOutputBytes: Int
    ) async throws -> CommandResult {
        try await withThrowingTaskGroup(of: CommandEvent.self) { group in
            group.addTask {
                .stdout(try Self.readBounded(stdout, maximumBytes: maximumOutputBytes))
            }
            group.addTask {
                .stderr(try Self.readBounded(stderr, maximumBytes: maximumOutputBytes))
            }
            group.addTask {
                process.waitUntilExit()
                return .exited(process.terminationStatus)
            }
            group.addTask {
                try await ContinuousClock().sleep(for: timeout)
                return .timedOut
            }

            var output: Data?
            var errorOutput: Data?
            var exitCode: Int32?

            do {
                while output == nil || errorOutput == nil || exitCode == nil {
                    guard let event = try await group.next() else { break }
                    switch event {
                    case .stdout(let data):
                        output = data
                    case .stderr(let data):
                        errorOutput = data
                    case .exited(let status):
                        exitCode = status
                    case .timedOut:
                        process.terminateIfRunning()
                        throw CommandRunnerError.timedOut
                    }
                }
            } catch {
                process.terminateIfRunning()
                group.cancelAll()
                throw error
            }

            group.cancelAll()
            let status = exitCode ?? process.terminationStatus
            guard status == 0 else { throw CommandRunnerError.nonZeroExit(status) }
            return CommandResult(
                exitCode: status,
                stdout: output ?? Data(),
                stderr: errorOutput ?? Data()
            )
        }
    }

    private static func readBounded(_ handle: FileHandle, maximumBytes: Int) throws -> Data {
        var result = Data()
        while true {
            let remaining = maximumBytes - result.count
            let readSize = min(64 * 1_024, remaining + 1)
            guard let chunk = try handle.read(upToCount: readSize), !chunk.isEmpty else {
                return result
            }
            result.append(chunk)
            guard result.count <= maximumBytes else {
                throw CommandRunnerError.outputLimitExceeded
            }
        }
    }
}

private enum CommandEvent: Sendable {
    case stdout(Data)
    case stderr(Data)
    case exited(Int32)
    case timedOut
}

private final class ProcessBox: @unchecked Sendable {
    private let process: Process

    init(_ process: Process) {
        self.process = process
    }

    var terminationStatus: Int32 { process.terminationStatus }

    func waitUntilExit() {
        process.waitUntilExit()
    }

    func terminateIfRunning() {
        if process.isRunning {
            process.terminate()
        }
    }
}
