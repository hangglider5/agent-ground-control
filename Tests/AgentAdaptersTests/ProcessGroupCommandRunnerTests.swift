import Darwin
import Foundation
import SystemSupport
import XCTest

@testable import AgentAdapters

final class ProcessGroupCommandRunnerTests: XCTestCase {
    func testCombinedOutputBudgetAllowsOnlyCapPlusOneAcrossBothStreams() throws {
        var output = BoundedProbeOutput(limit: 4)

        XCTAssertEqual(output.nextReadCount(maximumChunk: 16), 5)
        try output.append(Data("abc".utf8), stream: .stdout)
        XCTAssertEqual(output.nextReadCount(maximumChunk: 16), 2)
        XCTAssertThrowsError(try output.append(Data("de".utf8), stream: .stderr)) { error in
            XCTAssertEqual(error as? CommandRunnerError, .outputLimitExceeded)
        }
        XCTAssertEqual(output.totalCount, 5)
    }

    func testLingeringRegistryRootExitOnlyReapsAndGroupExitReleasesExecutable() {
        let watcher = FakeProcessExitWatcher()
        let groupWatcher = FakeProcessGroupExitWatcher()
        let reaped = LockedPIDs()
        let registry = LingeringProcessRegistry(
            exitWatcher: watcher,
            groupExitWatcher: groupWatcher,
            reap: { reaped.append($0) }
        )

        registry.register(executable: "/bin/tool", rootPID: 42, processGroup: 84)
        XCTAssertFalse(registry.canSpawn(executable: "/bin/tool"))
        XCTAssertTrue(registry.canSpawn(executable: "/bin/other"))

        watcher.complete(pid: 42)
        XCTAssertEqual(reaped.values, [42])
        XCTAssertFalse(registry.canSpawn(executable: "/bin/tool"))

        groupWatcher.complete(processGroup: 84)
        XCTAssertTrue(registry.canSpawn(executable: "/bin/tool"))
    }

    func testRootExitWithTermIgnoringGrandchildBlocksSameExecutableUntilWholeGroupIsGone() async throws {
        let registry = LingeringProcessRegistry()
        let runner = ProcessGroupCommandRunner(
            terminationGrace: .milliseconds(20),
            lingeringRegistry: registry
        )
        let request = CommandRequest(
            executable: "/bin/sh",
            arguments: ["-c", "(trap '' TERM; sleep 0.25) & exit 0"],
            environment: [:],
            timeout: .milliseconds(20),
            maximumOutputBytes: 1_024
        )

        do {
            _ = try await runner.run(request)
            XCTFail("Expected unconfirmed group termination")
        } catch {
            XCTAssertEqual(error as? AdapterProbeRunnerError, .terminationUnconfirmed)
        }

        do {
            _ = try await runner.run(
                CommandRequest(
                    executable: "/bin/sh",
                    arguments: ["-c", "exit 0"],
                    environment: [:],
                    timeout: .milliseconds(100),
                    maximumOutputBytes: 1_024
                ))
            XCTFail("Expected lingering executable gate")
        } catch {
            XCTAssertEqual(error as? AdapterProbeRunnerError, .terminationUnconfirmed)
        }

        try await waitUntil(timeout: .seconds(1)) { registry.canSpawn(executable: "/bin/sh") }
        _ = try await runner.run(
            CommandRequest(
                executable: "/bin/sh",
                arguments: ["-c", "exit 0"],
                environment: [:],
                timeout: .milliseconds(100),
                maximumOutputBytes: 1_024
            ))
    }

    func testUnconfirmedTimeoutSignalsWholeGroupWithTermAndClosesPipes() {
        let controller = RecordingTerminationController(reapResults: [false, false, false])
        let terminator = ProbeProcessGroupTerminator(
            controller: controller,
            grace: .milliseconds(2)
        )

        XCTAssertFalse(terminator.terminateAndReap(processGroup: 42))
        XCTAssertEqual(controller.signals.count, 1)
        XCTAssertEqual(controller.signals[0].0, -42)
        XCTAssertEqual(controller.signals[0].1, SIGTERM)
        XCTAssertEqual(controller.closeCount, 1)
        XCTAssertGreaterThanOrEqual(controller.reapCount, 1)
        XCTAssertFalse(controller.signals.contains { $0.1 != SIGTERM })
    }

    func testCooperativeProbeIsReapedAfterTimeoutAndNoProcessRemains() async throws {
        let pids = SpawnedPIDRecorder()
        let runner = ProcessGroupCommandRunner(
            terminationGrace: .milliseconds(100),
            onSpawn: { pids.record($0) }
        )
        do {
            _ = try await runner.run(
                CommandRequest(
                    executable: "/bin/sleep",
                    arguments: ["30"],
                    environment: [:],
                    timeout: .milliseconds(20),
                    maximumOutputBytes: 1_024
                ))
            XCTFail("Expected timeout")
        } catch {
            XCTAssertEqual(error as? CommandRunnerError, .timedOut)
        }
        let pid = try XCTUnwrap(pids.pid)
        XCTAssertEqual(kill(pid, 0), -1)
        XCTAssertEqual(errno, ESRCH)
    }

    func testArgvOnlyRunnerCapturesBoundedOutputWithSanitizedEnvironment() async throws {
        let runner = ProcessGroupCommandRunner()
        let result = try await runner.run(
            CommandRequest(
                executable: "/usr/bin/env",
                arguments: [],
                environment: ["AGC_SAFE": "yes"],
                timeout: .milliseconds(500),
                maximumOutputBytes: 1_024
            ))
        let output = String(decoding: result.stdout, as: UTF8.self)
        XCTAssertTrue(output.contains("AGC_SAFE=yes"))
        XCTAssertTrue(output.contains("LC_ALL=C"))
        XCTAssertFalse(output.contains("HOME="))
        XCTAssertEqual(result.stderr, Data())
    }

    func testCancellationTerminatesAndReapsCooperativeProcessGroup() async throws {
        let pids = SpawnedPIDRecorder()
        let runner = ProcessGroupCommandRunner(onSpawn: { pids.record($0) })
        let task = Task {
            try await runner.run(
                CommandRequest(
                    executable: "/bin/sleep",
                    arguments: ["30"],
                    environment: [:],
                    timeout: .seconds(10),
                    maximumOutputBytes: 1_024
                ))
        }
        try await waitUntil { pids.pid != nil }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        let pid = try XCTUnwrap(pids.pid)
        XCTAssertEqual(kill(pid, 0), -1)
        XCTAssertEqual(errno, ESRCH)
    }

    func testContinuousWriterCannotStarveDeadlineOrExceedCombinedBudget() async throws {
        let runner = ProcessGroupCommandRunner(terminationGrace: .milliseconds(100))
        let clock = ContinuousClock()
        let started = clock.now
        do {
            _ = try await runner.run(
                CommandRequest(
                    executable: "/bin/sh",
                    arguments: [
                        "-c",
                        "yes stdout & writer=$!; sleep 0.20; kill $writer 2>/dev/null; wait $writer 2>/dev/null",
                    ],
                    environment: [:],
                    timeout: .milliseconds(20),
                    maximumOutputBytes: 1_024
                ))
            XCTFail("Expected bounded-output failure")
        } catch {
            XCTAssertTrue(
                error as? CommandRunnerError == .outputLimitExceeded
                    || error as? CommandRunnerError == .timedOut
            )
        }
        XCTAssertLessThan(started.duration(to: clock.now), .milliseconds(150))
    }

    func testProductionOpenClawTimeoutIncludingTermGraceStaysWithinFiveHundredMilliseconds() async throws {
        let runner = ProcessGroupCommandRunner(terminationGrace: ProbeBudgets.terminationGrace)
        let clock = ContinuousClock()
        let started = clock.now
        do {
            _ = try await runner.run(
                CommandRequest(
                    executable: "/bin/sleep",
                    arguments: ["30"],
                    environment: [:],
                    timeout: ProbeBudgets.openClawCommand,
                    maximumOutputBytes: 1_024
                )
            )
            XCTFail("Expected timeout")
        } catch {
            XCTAssertEqual(error as? CommandRunnerError, .timedOut)
        }
        XCTAssertLessThanOrEqual(started.duration(to: clock.now), .milliseconds(500))
    }
}

private final class FakeProcessExitWatcher: ProcessExitWatching, @unchecked Sendable {
    private let lock = NSLock()
    private var callbacks: [pid_t: @Sendable () -> Void] = [:]

    func watch(pid: pid_t, onExit: @escaping @Sendable () -> Void) {
        lock.withLock { callbacks[pid] = onExit }
    }

    func complete(pid: pid_t) {
        let callback = lock.withLock { callbacks.removeValue(forKey: pid) }
        callback?()
    }
}

private final class FakeProcessGroupExitWatcher: ProcessGroupExitWatching, @unchecked Sendable {
    private let lock = NSLock()
    private var callbacks: [pid_t: @Sendable () -> Void] = [:]

    func watch(processGroup: pid_t, onExit: @escaping @Sendable () -> Void) {
        lock.withLock { callbacks[processGroup] = onExit }
    }

    func complete(processGroup: pid_t) {
        let callback = lock.withLock { callbacks.removeValue(forKey: processGroup) }
        callback?()
    }
}

private final class LockedPIDs: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [pid_t] = []
    var values: [pid_t] { lock.withLock { storage } }
    func append(_ pid: pid_t) { lock.withLock { storage.append(pid) } }
}

private final class RecordingTerminationController: ProbeProcessGroupTerminating, @unchecked Sendable {
    private let lock = NSLock()
    private var reapResults: [Bool]
    private(set) var signals: [(pid_t, Int32)] = []
    private(set) var closeCount = 0
    private(set) var reapCount = 0

    init(reapResults: [Bool]) { self.reapResults = reapResults }

    func signal(processGroup: pid_t, signal: Int32) {
        lock.withLock { signals.append((processGroup, signal)) }
    }

    func closePipes() { lock.withLock { closeCount += 1 } }

    func reap(processGroup _: pid_t) -> Bool {
        lock.withLock {
            reapCount += 1
            return reapResults.isEmpty ? false : reapResults.removeFirst()
        }
    }
}

private final class SpawnedPIDRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: pid_t?
    var pid: pid_t? { lock.withLock { storage } }
    func record(_ pid: pid_t) { lock.withLock { storage = pid } }
}

private func waitUntil(
    timeout: Duration = .seconds(1),
    condition: @escaping @Sendable () -> Bool
) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
        if condition() { return }
        try await clock.sleep(for: .milliseconds(5))
    }
    XCTFail("Timed out")
}
