import Darwin
import Foundation
import XCTest

@testable import SystemSupport

final class CommandRunnerTests: XCTestCase {
    func testCommandRunnerPassesArgumentsWithoutShellExpansion() async throws {
        let literal = "$(printf shell-was-used)"
        let result = try await CommandRunner().run(
            CommandRequest(
                executable: "/usr/bin/printf",
                arguments: ["%s", literal],
                environment: [:],
                timeout: .seconds(1),
                maximumOutputBytes: 1_024
            ))

        XCTAssertEqual(String(decoding: result.stdout, as: UTF8.self), literal)
        XCTAssertEqual(result.stderr, Data())
    }

    func testCommandRunnerTerminatesAfterDeadline() async throws {
        let started = Date()

        do {
            _ = try await CommandRunner().run(
                CommandRequest(
                    executable: "/bin/sleep",
                    arguments: ["5"],
                    environment: [:],
                    timeout: .milliseconds(50),
                    maximumOutputBytes: 1_024
                ))
            XCTFail("Expected timeout")
        } catch CommandRunnerError.timedOut {
            XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        }
    }

    func testCommandRunnerTimeoutDoesNotWaitForChildIgnoringSIGTERM() async throws {
        let started = Date()

        do {
            _ = try await CommandRunner().run(
                CommandRequest(
                    executable: "/usr/bin/python3",
                    arguments: [
                        "-c",
                        "import signal,time; signal.signal(signal.SIGTERM, signal.SIG_IGN); print('ready', flush=True); time.sleep(1)",
                    ],
                    environment: [:],
                    timeout: .milliseconds(150),
                    maximumOutputBytes: 1_024
                ))
            XCTFail("Expected timeout")
        } catch CommandRunnerError.timedOut {
            XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
        }

        try await ContinuousClock().sleep(for: .seconds(1))
    }

    func testCommandRunnerTimeoutDoesNotWaitForDescendantHoldingPipeWriter() async throws {
        let started = Date()
        let script =
            "import subprocess,sys; subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(1)'])"

        do {
            _ = try await CommandRunner().run(
                CommandRequest(
                    executable: "/usr/bin/python3",
                    arguments: ["-c", script],
                    environment: [:],
                    timeout: .milliseconds(150),
                    maximumOutputBytes: 1_024
                ))
            XCTFail("Expected timeout")
        } catch CommandRunnerError.timedOut {
            XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
        }

        try await ContinuousClock().sleep(for: .seconds(1))
    }

    func testCancellationDuringLaunchDoesNotLeaveChildRunning() async throws {
        let launcher = BlockingProcessLauncher()
        let runner = CommandRunner(processLauncher: launcher)
        let task = Task {
            try await runner.run(
                CommandRequest(
                    executable: "/bin/cat",
                    arguments: [],
                    environment: [:],
                    timeout: .seconds(5),
                    maximumOutputBytes: 1_024
                ))
        }
        defer { launcher.terminateAndWait() }

        XCTAssertTrue(launcher.waitUntilLaunchIsBlocked())
        task.cancel()
        launcher.allowLaunchToFinish()

        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
        }

        XCTAssertTrue(
            launcher.waitUntilChildExits(),
            "Cancellation during launch left the direct child running"
        )
        XCTAssertFalse(launcher.isChildRunning)
    }

    func testCommandRunnerRejectsOutputBeyondPerStreamLimit() async throws {
        do {
            _ = try await CommandRunner().run(
                CommandRequest(
                    executable: "/usr/bin/printf",
                    arguments: ["%064d", 0.description],
                    environment: [:],
                    timeout: .seconds(1),
                    maximumOutputBytes: 16
                ))
            XCTFail("Expected output limit error")
        } catch CommandRunnerError.outputLimitExceeded {
        }
    }

    func testCommandRunnerReportsNonzeroExit() async throws {
        do {
            _ = try await CommandRunner().run(
                CommandRequest(
                    executable: "/usr/bin/false",
                    arguments: [],
                    environment: [:],
                    timeout: .seconds(1),
                    maximumOutputBytes: 1_024
                ))
            XCTFail("Expected nonzero exit")
        } catch CommandRunnerError.nonZeroExit(let code) {
            XCTAssertEqual(code, 1)
        }
    }

    func testCommandRunnerReturnsOutputForExplicitlyAcceptedNonzeroExit() async throws {
        let script =
            "import sys; sys.stdout.write('selected'); sys.stderr.write('diagnostic'); sys.exit(1)"

        let result = try await CommandRunner().run(
            CommandRequest(
                executable: "/usr/bin/python3",
                arguments: ["-c", script],
                environment: [:],
                timeout: .seconds(1),
                maximumOutputBytes: 1_024,
                acceptedExitCodes: [0, 1]
            ))

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertEqual(String(decoding: result.stdout, as: UTF8.self), "selected")
        XCTAssertEqual(String(decoding: result.stderr, as: UTF8.self), "diagnostic")
    }

    func testTestClockAdvanceResumesSleepWithoutWallClockDelay() async throws {
        let clock = TestClock(now: Date(timeIntervalSince1970: 100))
        let sleeper = Task {
            try await clock.sleep(for: .seconds(5))
            return true
        }

        let registrationDeadline = ContinuousClock.now.advanced(by: .seconds(1))
        while clock.pendingSleeperCount == 0, ContinuousClock.now < registrationDeadline {
            await Task.yield()
        }
        XCTAssertEqual(clock.pendingSleeperCount, 1)
        clock.advance(by: .seconds(5))

        let resumed = try await sleeper.value
        XCTAssertTrue(resumed)
        XCTAssertEqual(clock.now, Date(timeIntervalSince1970: 105))
    }

    func testPathsCreatePrivateRuntimeDirectoryAndRejectLongSocketPath() throws {
        let base = URL(
            fileURLWithPath: "/tmp/agc-path-\(UUID().uuidString.prefix(8))",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: base) }

        let paths = try GroundControlPaths(
            databaseURL: base.appendingPathComponent("ground-control.sqlite3"),
            runtimeDirectoryURL: base.appendingPathComponent("runtime", isDirectory: true),
            socketURL: base.appendingPathComponent("runtime/agentd.sock"),
            demoRegistryURL: base.appendingPathComponent("demo/registry.json")
        )
        let attributes = try FileManager.default.attributesOfItem(
            atPath: paths.runtimeDirectoryURL.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)

        let longName = String(repeating: "x", count: MemoryLayout<sockaddr_un>.size)
        XCTAssertThrowsError(
            try GroundControlPaths(
                databaseURL: base.appendingPathComponent("db"),
                runtimeDirectoryURL: base.appendingPathComponent("other", isDirectory: true),
                socketURL: base.appendingPathComponent(longName),
                demoRegistryURL: base.appendingPathComponent("registry")
            ))
    }
}

private final class BlockingProcessLauncher: CommandProcessLaunching, @unchecked Sendable {
    private let lock = NSLock()
    private let launchEntered = DispatchSemaphore(value: 0)
    private let launchMayFinish = DispatchSemaphore(value: 0)
    private let childExited = DispatchGroup()
    private let standardInput = Pipe()
    private var process: Process?

    func launch(_ process: Process) throws {
        process.standardInput = standardInput
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        launchEntered.signal()
        launchMayFinish.wait()
        try process.run()
        lock.withLock { self.process = process }
        childExited.enter()
        DispatchQueue.global().async { [childExited] in
            process.waitUntilExit()
            childExited.leave()
        }
    }

    var isChildRunning: Bool {
        lock.withLock { process?.isRunning ?? false }
    }

    func waitUntilLaunchIsBlocked() -> Bool {
        launchEntered.wait(timeout: .now() + 1) == .success
    }

    func allowLaunchToFinish() {
        launchMayFinish.signal()
    }

    func waitUntilChildExits() -> Bool {
        childExited.wait(timeout: .now() + 1) == .success
    }

    func terminateAndWait() {
        let process = lock.withLock { self.process }
        if process?.isRunning == true {
            process?.terminate()
        }
        _ = childExited.wait(timeout: .now() + 1)
    }
}
