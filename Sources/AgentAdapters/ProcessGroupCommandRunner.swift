import Darwin
import Foundation
import SystemSupport

enum AdapterProbeRunnerError: Error, Equatable {
    case terminationUnconfirmed
}

protocol ProbeProcessGroupTerminating: Sendable {
    func signal(processGroup: pid_t, signal: Int32)
    func closePipes()
    func reap(processGroup: pid_t) -> Bool
}

struct ProbeProcessGroupTerminator: Sendable {
    private let controller: any ProbeProcessGroupTerminating
    private let graceSeconds: TimeInterval

    init(controller: any ProbeProcessGroupTerminating, grace: Duration) {
        self.controller = controller
        graceSeconds = grace.timeInterval
    }

    func terminateAndReap(processGroup: pid_t) -> Bool {
        controller.signal(processGroup: -abs(processGroup), signal: SIGTERM)
        controller.closePipes()
        let deadline = Date().addingTimeInterval(graceSeconds)
        repeat {
            if controller.reap(processGroup: processGroup) { return true }
            usleep(1_000)
        } while Date() < deadline
        return controller.reap(processGroup: processGroup)
    }
}

struct ProcessGroupCommandRunner: CommandRunning {
    private let terminationGrace: Duration
    private let onSpawn: @Sendable (pid_t) -> Void

    init(
        terminationGrace: Duration = .milliseconds(100),
        onSpawn: @escaping @Sendable (pid_t) -> Void = { _ in }
    ) {
        self.terminationGrace = terminationGrace
        self.onSpawn = onSpawn
    }

    func run(_ request: CommandRequest) async throws -> CommandResult {
        let execution = ProbeProcessExecution(
            request: request,
            terminationGrace: terminationGrace,
            onSpawn: onSpawn
        )
        return try await withTaskCancellationHandler {
            try await Task.detached { try execution.perform() }.value
        } onCancel: {
            execution.cancel()
        }
    }
}

private final class ProbeProcessExecution: ProbeProcessGroupTerminating, @unchecked Sendable {
    private let request: CommandRequest
    private let terminationGrace: Duration
    private let onSpawn: @Sendable (pid_t) -> Void
    private let lock = NSLock()
    private var processID: pid_t = -1
    private var stdoutFD: Int32 = -1
    private var stderrFD: Int32 = -1
    private var cancelled = false
    private var waitStatus: Int32?

    init(
        request: CommandRequest,
        terminationGrace: Duration,
        onSpawn: @escaping @Sendable (pid_t) -> Void
    ) {
        self.request = request
        self.terminationGrace = terminationGrace
        self.onSpawn = onSpawn
    }

    func cancel() {
        let pid = lock.withLock { () -> pid_t in
            cancelled = true
            return processID
        }
        guard pid > 0 else { return }
        _ = ProbeProcessGroupTerminator(controller: self, grace: terminationGrace)
            .terminateAndReap(processGroup: pid)
    }

    func perform() throws -> CommandResult {
        precondition(request.maximumOutputBytes > 0)
        let pid = try spawn()
        onSpawn(pid)
        if lock.withLock({ cancelled }) {
            _ = ProbeProcessGroupTerminator(controller: self, grace: terminationGrace)
                .terminateAndReap(processGroup: pid)
            throw CancellationError()
        }

        let deadline = DispatchTime.now().uptimeNanoseconds + request.timeout.nanoseconds
        var stdout = Data()
        var stderr = Data()
        var stdoutOpen = true
        var stderrOpen = true

        while true {
            if lock.withLock({ cancelled }) {
                _ = ProbeProcessGroupTerminator(controller: self, grace: terminationGrace)
                    .terminateAndReap(processGroup: pid)
                throw CancellationError()
            }
            if DispatchTime.now().uptimeNanoseconds >= deadline {
                let confirmed = ProbeProcessGroupTerminator(
                    controller: self,
                    grace: terminationGrace
                ).terminateAndReap(processGroup: pid)
                throw confirmed ? CommandRunnerError.timedOut : AdapterProbeRunnerError.terminationUnconfirmed
            }

            drain(fd: currentStdoutFD(), into: &stdout, isOpen: &stdoutOpen)
            drain(fd: currentStderrFD(), into: &stderr, isOpen: &stderrOpen)
            if stdout.count + stderr.count > request.maximumOutputBytes {
                let confirmed = ProbeProcessGroupTerminator(
                    controller: self,
                    grace: terminationGrace
                ).terminateAndReap(processGroup: pid)
                throw confirmed
                    ? CommandRunnerError.outputLimitExceeded
                    : AdapterProbeRunnerError.terminationUnconfirmed
            }

            let exited = reapRootIfNeeded(pid)
            if exited, !stdoutOpen, !stderrOpen {
                guard processGroupIsGone(pid) else {
                    let confirmed = ProbeProcessGroupTerminator(
                        controller: self,
                        grace: terminationGrace
                    ).terminateAndReap(processGroup: pid)
                    guard confirmed else { throw AdapterProbeRunnerError.terminationUnconfirmed }
                    return try completedResult(stdout: stdout, stderr: stderr)
                }
                return try completedResult(stdout: stdout, stderr: stderr)
            }
            usleep(1_000)
        }
    }

    private func spawn() throws -> pid_t {
        var stdoutPipe = [Int32](repeating: -1, count: 2)
        var stderrPipe = [Int32](repeating: -1, count: 2)
        guard pipe(&stdoutPipe) == 0 else { throw CommandRunnerError.timedOut }
        guard pipe(&stderrPipe) == 0 else {
            Darwin.close(stdoutPipe[0])
            Darwin.close(stdoutPipe[1])
            throw CommandRunnerError.timedOut
        }

        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        posix_spawn_file_actions_adddup2(&actions, stdoutPipe[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, stderrPipe[1], STDERR_FILENO)
        for descriptor in stdoutPipe + stderrPipe {
            posix_spawn_file_actions_addclose(&actions, descriptor)
        }
        var defaultSignals = sigset_t()
        sigemptyset(&defaultSignals)
        sigaddset(&defaultSignals, SIGTERM)
        var signalMask = sigset_t()
        sigemptyset(&signalMask)
        posix_spawnattr_setsigdefault(&attributes, &defaultSignals)
        posix_spawnattr_setsigmask(&attributes, &signalMask)
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        posix_spawnattr_setflags(&attributes, Int16(flags))
        posix_spawnattr_setpgroup(&attributes, 0)

        let arguments = [request.executable] + request.arguments
        let environment = request.environment.merging(["LC_ALL": "C"]) { _, required in required }
        var pid: pid_t = 0
        let result = withCStringArray(arguments) { argv in
            withCStringArray(environment.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value)" }) {
                environmentPointer in
                posix_spawn(
                    &pid,
                    request.executable,
                    &actions,
                    &attributes,
                    argv,
                    environmentPointer
                )
            }
        }
        Darwin.close(stdoutPipe[1])
        Darwin.close(stderrPipe[1])
        guard result == 0 else {
            Darwin.close(stdoutPipe[0])
            Darwin.close(stderrPipe[0])
            throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO)
        }
        _ = fcntl(stdoutPipe[0], F_SETFL, O_NONBLOCK)
        _ = fcntl(stderrPipe[0], F_SETFL, O_NONBLOCK)
        lock.withLock {
            processID = pid
            stdoutFD = stdoutPipe[0]
            stderrFD = stderrPipe[0]
        }
        return pid
    }

    private func completedResult(stdout: Data, stderr: Data) throws -> CommandResult {
        let status = lock.withLock { waitStatus ?? 0 }
        guard status & 0x7F == 0 else { throw CommandRunnerError.nonZeroExit(-1) }
        let exitCode = (status >> 8) & 0xFF
        guard exitCode == 0 else { throw CommandRunnerError.nonZeroExit(exitCode) }
        return CommandResult(exitCode: exitCode, stdout: stdout, stderr: stderr)
    }

    private func reapRootIfNeeded(_ pid: pid_t) -> Bool {
        if lock.withLock({ waitStatus != nil }) { return true }
        var status: Int32 = 0
        let result = waitpid(pid, &status, WNOHANG)
        if result == pid {
            lock.withLock { waitStatus = status }
            return true
        }
        return result == -1 && errno == ECHILD
    }

    private func processGroupIsGone(_ pid: pid_t) -> Bool {
        if kill(-pid, 0) == -1 { return errno == ESRCH }
        return false
    }

    private func currentStdoutFD() -> Int32 { lock.withLock { stdoutFD } }
    private func currentStderrFD() -> Int32 { lock.withLock { stderrFD } }

    private func drain(fd: Int32, into data: inout Data, isOpen: inout Bool) {
        guard fd >= 0, isOpen else {
            isOpen = false
            return
        }
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                data.append(contentsOf: buffer.prefix(count))
            } else if count == 0 {
                closeDescriptor(fd)
                isOpen = false
                return
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN {
                return
            } else {
                closeDescriptor(fd)
                isOpen = false
                return
            }
        }
    }

    func signal(processGroup: pid_t, signal: Int32) {
        _ = kill(processGroup, signal)
    }

    func closePipes() {
        let descriptors = lock.withLock { () -> [Int32] in
            let current = [stdoutFD, stderrFD]
            stdoutFD = -1
            stderrFD = -1
            return current
        }
        descriptors.filter { $0 >= 0 }.forEach { Darwin.close($0) }
    }

    func reap(processGroup: pid_t) -> Bool {
        _ = reapRootIfNeeded(processGroup)
        return processGroupIsGone(processGroup)
    }

    private func closeDescriptor(_ descriptor: Int32) {
        let shouldClose = lock.withLock { () -> Bool in
            if stdoutFD == descriptor { stdoutFD = -1; return true }
            if stderrFD == descriptor { stderrFD = -1; return true }
            return false
        }
        if shouldClose { Darwin.close(descriptor) }
    }
}

private func withCStringArray<R>(
    _ strings: [String],
    _ body: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> R
) -> R {
    let pointers = strings.map { strdup($0) }
    defer { pointers.forEach { free($0) } }
    var array = pointers + [nil]
    return array.withUnsafeMutableBufferPointer { body($0.baseAddress!) }
}

private extension Duration {
    var timeInterval: TimeInterval {
        let components = self.components
        return TimeInterval(components.seconds)
            + TimeInterval(components.attoseconds) / 1_000_000_000_000_000_000
    }

    var nanoseconds: UInt64 {
        let components = self.components
        guard components.seconds >= 0, components.attoseconds >= 0 else { return 0 }
        return UInt64(components.seconds) * 1_000_000_000
            + UInt64(components.attoseconds / 1_000_000_000)
    }
}
