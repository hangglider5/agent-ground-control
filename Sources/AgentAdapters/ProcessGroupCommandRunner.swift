import Darwin
import Foundation
import SystemSupport

enum AdapterProbeRunnerError: Error, Equatable {
    case terminationUnconfirmed
}

enum ProbeOutputStream: Sendable {
    case stdout
    case stderr
}

struct BoundedProbeOutput: Sendable {
    let limit: Int
    private(set) var stdout = Data()
    private(set) var stderr = Data()

    init(limit: Int) {
        precondition(limit > 0)
        self.limit = limit
    }

    var totalCount: Int { stdout.count + stderr.count }

    func nextReadCount(maximumChunk: Int) -> Int {
        min(maximumChunk, max(1, limit - totalCount + 1))
    }

    mutating func append(_ data: Data, stream: ProbeOutputStream) throws {
        switch stream {
        case .stdout: stdout.append(data)
        case .stderr: stderr.append(data)
        }
        if totalCount > limit { throw CommandRunnerError.outputLimitExceeded }
    }
}

protocol ProcessExitWatching: Sendable {
    func watch(pid: pid_t, onExit: @escaping @Sendable () -> Void)
}

protocol ProcessGroupExitWatching: Sendable {
    func watch(processGroup: pid_t, onExit: @escaping @Sendable () -> Void)
}

private final class DispatchProcessExitWatcher: ProcessExitWatching, @unchecked Sendable {
    func watch(pid: pid_t, onExit: @escaping @Sendable () -> Void) {
        let source = DispatchSource.makeProcessSource(
            identifier: pid,
            eventMask: .exit,
            queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler {
            onExit()
            source.cancel()
        }
        source.resume()
    }
}

private final class DispatchProcessGroupExitWatcher: ProcessGroupExitWatching, @unchecked Sendable {
    func watch(processGroup: pid_t, onExit: @escaping @Sendable () -> Void) {
        let source = DispatchSource.makeTimerSource(
            flags: .strict,
            queue: DispatchQueue.global(qos: .utility)
        )
        source.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .milliseconds(1))
        source.setEventHandler {
            guard kill(-abs(processGroup), 0) == -1, errno == ESRCH else { return }
            onExit()
            source.cancel()
        }
        source.resume()
    }
}

final class LingeringProcessRegistry: @unchecked Sendable {
    static let shared = LingeringProcessRegistry()

    private let lock = NSLock()
    private let exitWatcher: any ProcessExitWatching
    private let groupExitWatcher: any ProcessGroupExitWatching
    private let reap: @Sendable (pid_t) -> Void
    private struct Entry: Equatable {
        let rootPID: pid_t
        let processGroup: pid_t
    }
    private var lingeringByExecutable: [String: Entry] = [:]

    init(
        exitWatcher: any ProcessExitWatching = DispatchProcessExitWatcher(),
        groupExitWatcher: any ProcessGroupExitWatching = DispatchProcessGroupExitWatcher(),
        reap: @escaping @Sendable (pid_t) -> Void = LingeringProcessRegistry.reapChild
    ) {
        self.exitWatcher = exitWatcher
        self.groupExitWatcher = groupExitWatcher
        self.reap = reap
    }

    func canSpawn(executable: String) -> Bool {
        lock.withLock { lingeringByExecutable[executable] == nil }
    }

    func register(executable: String, rootPID: pid_t, processGroup: pid_t) {
        let entry = Entry(rootPID: rootPID, processGroup: processGroup)
        let inserted = lock.withLock { () -> Bool in
            guard lingeringByExecutable[executable] == nil else { return false }
            lingeringByExecutable[executable] = entry
            return true
        }
        guard inserted else { return }
        exitWatcher.watch(pid: rootPID) { [self] in
            reap(rootPID)
        }
        groupExitWatcher.watch(processGroup: processGroup) { [self] in
            lock.withLock {
                if lingeringByExecutable[executable] == entry {
                    lingeringByExecutable.removeValue(forKey: executable)
                }
            }
        }
    }

    private static func reapChild(_ pid: pid_t) {
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1, errno == EINTR {}
    }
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
    private let lingeringRegistry: LingeringProcessRegistry
    private let stagingArea: PinnedStagingArea

    init(
        terminationGrace: Duration = .milliseconds(100),
        onSpawn: @escaping @Sendable (pid_t) -> Void = { _ in },
        lingeringRegistry: LingeringProcessRegistry = .shared,
        stagingBaseURL: URL = URL(
            fileURLWithPath: "/private/tmp/agent-ground-control-exec-\(getuid())"
        )
    ) {
        self.terminationGrace = terminationGrace
        self.onSpawn = onSpawn
        self.lingeringRegistry = lingeringRegistry
        stagingArea = PinnedStagingArea(baseURL: stagingBaseURL)
    }

    func run(_ request: CommandRequest) async throws -> CommandResult {
        try await runExecution(
            request,
            spawnExecutable: request.executable,
            lingeringKey: request.executable,
            afterSpawn: {},
            absoluteDeadline: nil
        )
    }

    func runPinned(
        _ request: CommandRequest,
        executable: PinnedExecutable,
        deadline: AdapterProbeDeadline? = nil
    ) async throws -> CommandResult {
        guard deadline?.isExpired != true,
            request.executable == executable.originalPath,
            executable.stillMatchesOriginalPath()
        else { throw SecurePathWalkError.untrusted }
        let link = try executable.makeExecutionLink(stagingArea: stagingArea, deadline: deadline)
        defer { withExtendedLifetime(link) {} }
        return try await runExecution(
            request,
            spawnExecutable: link.path,
            lingeringKey: executable.originalPath,
            afterSpawn: {},
            absoluteDeadline: deadline
        )
    }

    private func runExecution(
        _ request: CommandRequest,
        spawnExecutable: String,
        lingeringKey: String,
        afterSpawn: @escaping @Sendable () -> Void,
        absoluteDeadline: AdapterProbeDeadline?
    ) async throws -> CommandResult {
        guard lingeringRegistry.canSpawn(executable: lingeringKey) else {
            throw AdapterProbeRunnerError.terminationUnconfirmed
        }
        let execution = ProbeProcessExecution(
            request: request,
            spawnExecutable: spawnExecutable,
            lingeringKey: lingeringKey,
            afterSpawn: afterSpawn,
            terminationGrace: terminationGrace,
            onSpawn: onSpawn,
            lingeringRegistry: lingeringRegistry,
            absoluteDeadline: absoluteDeadline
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
    private let spawnExecutable: String
    private let lingeringKey: String
    private let afterSpawn: @Sendable () -> Void
    private let terminationGrace: Duration
    private let onSpawn: @Sendable (pid_t) -> Void
    private let lingeringRegistry: LingeringProcessRegistry
    private let absoluteDeadline: AdapterProbeDeadline?
    private let lock = NSLock()
    private var processID: pid_t = -1
    private var stdoutFD: Int32 = -1
    private var stderrFD: Int32 = -1
    private var cancelled = false
    private var waitStatus: Int32?

    init(
        request: CommandRequest,
        spawnExecutable: String,
        lingeringKey: String,
        afterSpawn: @escaping @Sendable () -> Void,
        terminationGrace: Duration,
        onSpawn: @escaping @Sendable (pid_t) -> Void,
        lingeringRegistry: LingeringProcessRegistry,
        absoluteDeadline: AdapterProbeDeadline?
    ) {
        self.request = request
        self.spawnExecutable = spawnExecutable
        self.lingeringKey = lingeringKey
        self.afterSpawn = afterSpawn
        self.terminationGrace = terminationGrace
        self.onSpawn = onSpawn
        self.lingeringRegistry = lingeringRegistry
        self.absoluteDeadline = absoluteDeadline
    }

    func cancel() {
        let pid = lock.withLock { () -> pid_t in
            cancelled = true
            return processID
        }
        guard pid > 0 else { return }
        let confirmed = ProbeProcessGroupTerminator(controller: self, grace: terminationGrace)
            .terminateAndReap(processGroup: pid)
        if !confirmed {
            lingeringRegistry.register(executable: lingeringKey, rootPID: pid, processGroup: pid)
        }
    }

    func perform() throws -> CommandResult {
        precondition(request.maximumOutputBytes > 0)
        guard
            absoluteDeadline == nil
                || absoluteDeadline?.remaining(reserving: terminationGrace) != nil
        else {
            throw CommandRunnerError.timedOut
        }
        let pid = try spawn()
        afterSpawn()
        onSpawn(pid)
        if lock.withLock({ cancelled }) {
            _ = ProbeProcessGroupTerminator(controller: self, grace: terminationGrace)
                .terminateAndReap(processGroup: pid)
            throw CancellationError()
        }

        let requestDeadline = DispatchTime.now().uptimeNanoseconds + request.timeout.nanoseconds
        let absoluteRunDeadline =
            absoluteDeadline.map {
                $0.uptimeNanoseconds > terminationGrace.nanoseconds
                    ? $0.uptimeNanoseconds - terminationGrace.nanoseconds : 0
            } ?? UInt64.max
        let deadline = min(requestDeadline, absoluteRunDeadline)
        var output = BoundedProbeOutput(limit: request.maximumOutputBytes)
        var stdoutOpen = true
        var stderrOpen = true
        var preferStdout = true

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
                if !confirmed {
                    lingeringRegistry.register(executable: lingeringKey, rootPID: pid, processGroup: pid)
                }
                throw confirmed ? CommandRunnerError.timedOut : AdapterProbeRunnerError.terminationUnconfirmed
            }

            do {
                try drainReadyFairly(
                    output: &output,
                    stdoutOpen: &stdoutOpen,
                    stderrOpen: &stderrOpen,
                    preferStdout: &preferStdout,
                    deadline: deadline
                )
            } catch CommandRunnerError.outputLimitExceeded {
                let confirmed = ProbeProcessGroupTerminator(
                    controller: self,
                    grace: terminationGrace
                ).terminateAndReap(processGroup: pid)
                if !confirmed {
                    lingeringRegistry.register(executable: lingeringKey, rootPID: pid, processGroup: pid)
                }
                throw confirmed
                    ? CommandRunnerError.outputLimitExceeded : AdapterProbeRunnerError.terminationUnconfirmed
            }

            let exited = reapRootIfNeeded(pid)
            if exited, !stdoutOpen, !stderrOpen {
                guard processGroupIsGone(pid) else {
                    let confirmed = ProbeProcessGroupTerminator(
                        controller: self,
                        grace: terminationGrace
                    ).terminateAndReap(processGroup: pid)
                    guard confirmed else {
                        lingeringRegistry.register(
                            executable: lingeringKey,
                            rootPID: pid,
                            processGroup: pid
                        )
                        throw AdapterProbeRunnerError.terminationUnconfirmed
                    }
                    return try completedResult(stdout: output.stdout, stderr: output.stderr)
                }
                return try completedResult(stdout: output.stdout, stderr: output.stderr)
            }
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
        guard (stdoutPipe + stderrPipe).allSatisfy({ fcntl($0, F_SETFD, FD_CLOEXEC) == 0 }) else {
            (stdoutPipe + stderrPipe).forEach { Darwin.close($0) }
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
        posix_spawn_file_actions_addinherit_np(&actions, STDIN_FILENO)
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
        let flags =
            POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
            | POSIX_SPAWN_CLOEXEC_DEFAULT
        posix_spawnattr_setflags(&attributes, Int16(flags))
        posix_spawnattr_setpgroup(&attributes, 0)

        let arguments = [request.executable] + request.arguments
        let environment = request.environment.merging(["LC_ALL": "C"]) { _, required in required }
        var pid: pid_t = 0
        let result = withCStringArray(arguments) { argv in
            withCStringArray(environment.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value)" }) {
                environmentPointer in
                guard
                    (absoluteDeadline == nil
                        || absoluteDeadline?.remaining(reserving: terminationGrace) != nil),
                    !lock.withLock({ cancelled })
                else { return ECANCELED }
                return posix_spawn(
                    &pid,
                    spawnExecutable,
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

    private func drainReadyFairly(
        output: inout BoundedProbeOutput,
        stdoutOpen: inout Bool,
        stderrOpen: inout Bool,
        preferStdout: inout Bool,
        deadline: UInt64
    ) throws {
        if lock.withLock({ cancelled }) { throw CancellationError() }
        let now = DispatchTime.now().uptimeNanoseconds
        guard now < deadline else { return }
        var descriptors = [
            pollfd(fd: stdoutOpen ? currentStdoutFD() : -1, events: Int16(POLLIN), revents: 0),
            pollfd(fd: stderrOpen ? currentStderrFD() : -1, events: Int16(POLLIN), revents: 0),
        ]
        let remainingMilliseconds = max(1, Int32(min((deadline - now) / 1_000_000, 5)))
        let ready = poll(&descriptors, nfds_t(descriptors.count), remainingMilliseconds)
        if ready < 0, errno != EINTR { throw CommandRunnerError.nonZeroExit(-1) }
        let order = preferStdout ? [0, 1] : [1, 0]
        preferStdout.toggle()
        for index in order {
            if lock.withLock({ cancelled }) { throw CancellationError() }
            guard DispatchTime.now().uptimeNanoseconds < deadline else { return }
            let events = descriptors[index].revents
            guard events & (Int16(POLLIN) | Int16(POLLHUP)) != 0 else { continue }
            if index == 0 {
                try readOne(
                    fd: descriptors[index].fd,
                    stream: .stdout,
                    output: &output,
                    isOpen: &stdoutOpen
                )
            } else {
                try readOne(
                    fd: descriptors[index].fd,
                    stream: .stderr,
                    output: &output,
                    isOpen: &stderrOpen
                )
            }
        }
    }

    private func readOne(
        fd: Int32,
        stream: ProbeOutputStream,
        output: inout BoundedProbeOutput,
        isOpen: inout Bool
    ) throws {
        guard fd >= 0, isOpen else { isOpen = false; return }
        var buffer = [UInt8](repeating: 0, count: output.nextReadCount(maximumChunk: 16_384))
        let count = Darwin.read(fd, &buffer, buffer.count)
        if count > 0 {
            try output.append(Data(buffer.prefix(count)), stream: stream)
        } else if count == 0 {
            closeDescriptor(fd)
            isOpen = false
        } else if errno != EAGAIN && errno != EINTR {
            closeDescriptor(fd)
            isOpen = false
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
