import Foundation

public struct CommandRequest: Sendable, Hashable {
    public let executable: String
    public let arguments: [String]
    public let environment: [String: String]
    public let timeout: Duration
    public let maximumOutputBytes: Int
    public let acceptedExitCodes: Set<Int32>

    public init(
        executable: String,
        arguments: [String],
        environment: [String: String],
        timeout: Duration,
        maximumOutputBytes: Int,
        acceptedExitCodes: Set<Int32> = [0]
    ) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.timeout = timeout
        self.maximumOutputBytes = maximumOutputBytes
        self.acceptedExitCodes = acceptedExitCodes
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

protocol CommandProcessLaunching: Sendable {
    func launch(_ process: Process) throws
}

private struct FoundationCommandProcessLauncher: CommandProcessLaunching {
    func launch(_ process: Process) throws {
        try process.run()
    }
}

public struct CommandRunner: CommandRunning {
    private let processLauncher: any CommandProcessLaunching

    public init() {
        processLauncher = FoundationCommandProcessLauncher()
    }

    init(processLauncher: any CommandProcessLaunching) {
        self.processLauncher = processLauncher
    }

    public func run(_ request: CommandRequest) async throws -> CommandResult {
        precondition(request.maximumOutputBytes > 0)
        let execution = CommandExecution(request: request, processLauncher: processLauncher)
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
    private enum Lifecycle {
        case pending
        case launching
        case launched
        case finished
    }

    private enum PostLaunchAction {
        case continueRunning
        case cancel
        case alreadyFinished
    }

    private enum Stream {
        case stdout
        case stderr
    }

    private let request: CommandRequest
    private let processLauncher: any CommandProcessLaunching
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
    private var lifecycle = Lifecycle.pending

    init(request: CommandRequest, processLauncher: any CommandProcessLaunching) {
        self.request = request
        self.processLauncher = processLauncher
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
            guard lifecycle != .finished else { return false }
            self.continuation = continuation
            guard !cancelRequested else { return false }
            lifecycle = .launching
            return true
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
            try processLauncher.launch(process)
            let action = lock.withLock { () -> PostLaunchAction in
                guard lifecycle != .finished else { return .alreadyFinished }
                lifecycle = .launched
                return cancelRequested ? .cancel : .continueRunning
            }
            switch action {
            case .continueRunning:
                try? stdoutPipe.fileHandleForWriting.close()
                try? stderrPipe.fileHandleForWriting.close()
                scheduleTimeout()
            case .cancel:
                complete(.failure(CancellationError()), terminate: true)
            case .alreadyFinished:
                if process.isRunning {
                    process.terminate()
                }
            }
        } catch {
            complete(.failure(error), terminate: false)
        }
    }

    func cancel() {
        let shouldComplete = lock.withLock { () -> Bool in
            cancelRequested = true
            switch lifecycle {
            case .pending, .launched:
                return continuation != nil
            case .launching, .finished:
                return false
            }
        }
        if shouldComplete {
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
            guard lifecycle != .finished else { return true }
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
            guard lifecycle != .finished else { return nil }
            let count = stream == .stdout ? stdout.count : stderr.count
            return min(64 * 1_024, request.maximumOutputBytes - count + 1)
        }
    }

    private func receive(_ data: Data, stream: Stream) {
        var result: Result<CommandResult, Error>?
        var terminate = false
        lock.withLock {
            guard lifecycle != .finished else { return }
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
            guard lifecycle != .finished else { return nil }
            exitCode = status
            return completedResultLocked()
        }
        if let result {
            complete(result, terminate: false)
        }
    }

    private func completedResultLocked() -> Result<CommandResult, Error>? {
        guard stdoutEnded, stderrEnded, let exitCode else { return nil }
        guard request.acceptedExitCodes.contains(exitCode) else {
            return .failure(CommandRunnerError.nonZeroExit(exitCode))
        }
        return .success(CommandResult(exitCode: exitCode, stdout: stdout, stderr: stderr))
    }

    private func complete(_ result: Result<CommandResult, Error>, terminate: Bool) {
        let completion = lock.withLock {
            () -> (CheckedContinuation<CommandResult, Error>, Result<CommandResult, Error>, Bool)? in
            guard lifecycle != .finished, let continuation else { return nil }
            lifecycle = .finished
            timeoutTask?.cancel()
            timeoutTask = nil
            self.continuation = nil
            if cancelRequested {
                return (continuation, .failure(CancellationError()), true)
            }
            return (continuation, result, terminate)
        }
        guard let completion else { return }

        if completion.2, process.isRunning {
            process.terminate()
        }
        process.terminationHandler = nil
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        try? stdoutPipe.fileHandleForReading.close()
        try? stderrPipe.fileHandleForReading.close()
        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()
        completion.0.resume(with: completion.1)
    }
}
