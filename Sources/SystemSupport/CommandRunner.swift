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
        let execution = CommandExecution(request: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                execution.start(continuation)
            }
        } onCancel: {
            execution.cancel()
        }
    }
}

private final class CommandExecution: @unchecked Sendable {
    private enum Stream {
        case stdout
        case stderr
    }

    private let request: CommandRequest
    private let process = Process()
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()
    private let lock = NSLock()
    private var continuation: CheckedContinuation<CommandResult, Error>?
    private var timeoutTask: Task<Void, Never>?
    private var stdout = Data()
    private var stderr = Data()
    private var stdoutEnded = false
    private var stderrEnded = false
    private var exitCode: Int32?
    private var cancelRequested = false
    private var finished = false

    init(request: CommandRequest) {
        self.request = request
        process.executableURL = URL(fileURLWithPath: request.executable)
        process.arguments = request.arguments
        process.environment = request.environment.merging(["LC_ALL": "C"]) { _, required in
            required
        }
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
    }

    func start(_ continuation: CheckedContinuation<CommandResult, Error>) {
        let shouldStart = lock.withLock { () -> Bool in
            guard !finished else { return false }
            self.continuation = continuation
            return !cancelRequested
        }
        guard shouldStart else {
            complete(.failure(CancellationError()), terminate: false)
            return
        }

        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            self?.readAvailable(from: handle, stream: .stdout)
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            self?.readAvailable(from: handle, stream: .stderr)
        }
        process.terminationHandler = { [weak self] process in
            self?.processExited(with: process.terminationStatus)
        }

        do {
            try process.run()
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()
            scheduleTimeout()
        } catch {
            complete(.failure(error), terminate: false)
        }
    }

    func cancel() {
        let hasContinuation = lock.withLock { () -> Bool in
            cancelRequested = true
            return continuation != nil
        }
        if hasContinuation {
            complete(.failure(CancellationError()), terminate: true)
        }
    }

    private func scheduleTimeout() {
        let task = Task { [weak self, timeout = request.timeout] in
            do {
                try await ContinuousClock().sleep(for: timeout)
            } catch {
                return
            }
            self?.complete(.failure(CommandRunnerError.timedOut), terminate: true)
        }
        let cancelImmediately = lock.withLock { () -> Bool in
            guard !finished else { return true }
            timeoutTask = task
            return false
        }
        if cancelImmediately {
            task.cancel()
        }
    }

    private func readAvailable(from handle: FileHandle, stream: Stream) {
        guard let readSize = nextReadSize(for: stream) else { return }
        do {
            let data = try handle.read(upToCount: readSize) ?? Data()
            receive(data, stream: stream)
        } catch {
            complete(.failure(error), terminate: true)
        }
    }

    private func nextReadSize(for stream: Stream) -> Int? {
        lock.withLock {
            guard !finished else { return nil }
            let count = stream == .stdout ? stdout.count : stderr.count
            return min(64 * 1_024, request.maximumOutputBytes - count + 1)
        }
    }

    private func receive(_ data: Data, stream: Stream) {
        var result: Result<CommandResult, Error>?
        var terminate = false
        lock.withLock {
            guard !finished else { return }
            if data.isEmpty {
                if stream == .stdout {
                    stdoutEnded = true
                } else {
                    stderrEnded = true
                }
            } else if stream == .stdout {
                if data.count > request.maximumOutputBytes - stdout.count {
                    result = .failure(CommandRunnerError.outputLimitExceeded)
                    terminate = true
                } else {
                    stdout.append(data)
                }
            } else if data.count > request.maximumOutputBytes - stderr.count {
                result = .failure(CommandRunnerError.outputLimitExceeded)
                terminate = true
            } else {
                stderr.append(data)
            }
            result = result ?? completedResultLocked()
        }
        if let result {
            complete(result, terminate: terminate)
        }
    }

    private func processExited(with status: Int32) {
        let result = lock.withLock { () -> Result<CommandResult, Error>? in
            guard !finished else { return nil }
            exitCode = status
            return completedResultLocked()
        }
        if let result {
            complete(result, terminate: false)
        }
    }

    private func completedResultLocked() -> Result<CommandResult, Error>? {
        guard stdoutEnded, stderrEnded, let exitCode else { return nil }
        guard exitCode == 0 else {
            return .failure(CommandRunnerError.nonZeroExit(exitCode))
        }
        return .success(CommandResult(exitCode: exitCode, stdout: stdout, stderr: stderr))
    }

    private func complete(_ result: Result<CommandResult, Error>, terminate: Bool) {
        let completion = lock.withLock { () -> CheckedContinuation<CommandResult, Error>? in
            guard !finished else { return nil }
            finished = true
            timeoutTask?.cancel()
            timeoutTask = nil
            let completion = continuation
            continuation = nil
            return completion
        }
        guard let completion else { return }

        if terminate, process.isRunning {
            process.terminate()
        }
        process.terminationHandler = nil
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        try? stdoutPipe.fileHandleForReading.close()
        try? stderrPipe.fileHandleForReading.close()
        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()
        completion.resume(with: result)
    }
}
