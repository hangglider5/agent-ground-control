import Darwin
import Foundation
import SystemSupport
import XCTest

@testable import AgentAdapters

final class ProcessGroupCommandRunnerTests: XCTestCase {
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
