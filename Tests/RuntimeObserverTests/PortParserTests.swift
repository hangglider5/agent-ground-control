import Foundation
import GroundControlModel
import XCTest

@testable import RuntimeObserver
@testable import SystemSupport

final class PortParserTests: XCTestCase {
    func testPortParserReadsOnlyListeningTCPRows() throws {
        let output = "p42\ncnode\nn127.0.0.1:5173\np50\nchelper\nn*:9222\n"
        let rows = try PortObserver.parseLsof(
            output,
            processIDs: [42: ResourceID("p42"), 50: ResourceID("p50")]
        )
        XCTAssertEqual(rows.map(\.port), [5173, 9222])
    }

    func testPortParserHandlesBracketedIPv6AndOmitsUnknownOwners() throws {
        let output = "p42\ncnode\nn[::1]:5173\np50\nchelper\nn127.0.0.1:9000\n"

        let rows = try PortObserver.parseLsof(
            output,
            processIDs: [42: ResourceID("p42")]
        )

        XCTAssertEqual(
            rows,
            [
                PortObservation(
                    transport: "tcp",
                    localAddress: "::1",
                    port: 5_173,
                    ownerProcessID: ResourceID("p42")
                )
            ])
    }

    func testPortObserverReturnsEmptyWithoutRunningLsofWhenProcessesAreEmpty() async throws {
        let runner = FakeCommandRunner(results: [:])

        let rows = try await PortObserver(runner: runner).scan(processes: [])

        XCTAssertEqual(rows, [])
        XCTAssertEqual(runner.requests, [])
    }

    func testPortObserverUsesSortedUniquePIDsInConjoinedBoundedLsofRequest() async throws {
        let node = process(pid: 50, resourceID: ResourceID("process:node"))
        let duplicateCodex = process(pid: 42, resourceID: ResourceID("process:codex"))
        let arguments = [
            "-nP", "-a", "-p", "42,50", "-iTCP", "-sTCP:LISTEN", "-Fpcn",
        ]
        let runner = FakeCommandRunner(results: [
            CommandKey(executable: "/usr/sbin/lsof", arguments: arguments): .success(
                .success(
                    "p42\nccodex\nn127.0.0.1:5173\n"
                        + "p50\ncnode\nn127.0.0.1:9222\n"
                ))
        ])
        let now = ContinuousClock.now

        let rows = try await PortObserver(runner: runner, monotonicNow: { now }).scan(
            processes: [node, .codex, duplicateCodex]
        )

        XCTAssertEqual(rows.map(\.port), [5_173, 9_222])
        XCTAssertEqual(runner.requests[0].executable, "/usr/sbin/lsof")
        XCTAssertEqual(runner.requests[0].arguments, arguments)
        XCTAssertEqual(runner.requests[0].environment, [:])
        XCTAssertEqual(runner.requests[0].timeout, .seconds(2))
        XCTAssertEqual(runner.requests[0].maximumOutputBytes, 2 * 1_024 * 1_024)
        XCTAssertEqual(runner.requests[0].acceptedExitCodes, [0, 1])
    }

    func testPortObserverRejectsConflictingResourceIDsForDuplicatePIDWithoutRunningLsof()
        async
    {
        let runner = FakeCommandRunner(results: [:])
        let conflict = process(pid: 42, resourceID: ResourceID("process:other"))

        do {
            _ = try await PortObserver(runner: runner).scan(processes: [.codex, conflict])
            XCTFail("Expected conflicting duplicate PID validation to fail")
        } catch {
            XCTAssertEqual(
                error as? PortObserverError,
                .conflictingResourceIDs(pid: 42)
            )
        }
        XCTAssertEqual(runner.requests, [])
    }

    func testPortObserverBatchesMoreThan256PIDsAndMergesWithoutDuplicateRows() async throws {
        let processes = (1...257).map {
            process(pid: Int32($0), resourceID: ResourceID("process:\($0)"))
        }
        let firstPIDs = (1...256).map(String.init).joined(separator: ",")
        let firstArguments = [
            "-nP", "-a", "-p", firstPIDs, "-iTCP", "-sTCP:LISTEN", "-Fpcn",
        ]
        let secondArguments = [
            "-nP", "-a", "-p", "257", "-iTCP", "-sTCP:LISTEN", "-Fpcn",
        ]
        let runner = FakeCommandRunner(results: [
            CommandKey(executable: "/usr/sbin/lsof", arguments: firstArguments): .success(
                .success("p1\ncnode\nn127.0.0.1:1001\nn127.0.0.1:1001\n")),
            CommandKey(executable: "/usr/sbin/lsof", arguments: secondArguments): .success(
                .success("p257\ncnode\nn127.0.0.1:1257\n")),
        ])

        let rows = try await PortObserver(runner: runner).scan(processes: processes)

        XCTAssertEqual(rows.map(\.port), [1_001, 1_257])
        XCTAssertEqual(runner.requests.map(\.arguments), [firstArguments, secondArguments])
        XCTAssertTrue(runner.requests.allSatisfy { $0.acceptedExitCodes == [0, 1] })
    }

    func testPortObserverUsesOneDeadlineAndShrinksSecondBatchTimeout() async throws {
        let processes = (1...257).map {
            process(pid: Int32($0), resourceID: ResourceID("process:\($0)"))
        }
        let clock = TestPortObserverClock()
        let runner = AdvancingCommandRunner(
            clock: clock,
            steps: [
                TimedCommandStep(
                    advance: .milliseconds(400),
                    result: .success(.success("p1\ncnode\nn127.0.0.1:1001\n"))
                ),
                TimedCommandStep(
                    advance: .milliseconds(400),
                    result: .success(.success("p257\ncnode\nn127.0.0.1:1257\n"))
                ),
            ]
        )

        let rows = try await PortObserver(runner: runner, monotonicNow: clock.now).scan(
            processes: processes
        )

        XCTAssertEqual(rows.map(\.port), [1_001, 1_257])
        XCTAssertEqual(runner.requests.map(\.timeout), [.seconds(2), .milliseconds(1_600)])
    }

    func testPortObserverTimesOutWhenFirstBatchReturnsAtDeadline() async {
        let clock = TestPortObserverClock()
        let runner = AdvancingCommandRunner(
            clock: clock,
            steps: [
                TimedCommandStep(
                    advance: .seconds(2),
                    result: .success(.success("p42\nccodex\nn127.0.0.1:5173\n"))
                )
            ]
        )

        do {
            _ = try await PortObserver(runner: runner, monotonicNow: clock.now).scan(
                processes: [.codex]
            )
            XCTFail("Expected total deadline failure")
        } catch {
            XCTAssertEqual(error as? CommandRunnerError, .timedOut)
        }
        XCTAssertEqual(runner.requests.count, 1)
    }

    func testPortObserverFailsWholeScanWhenSecondBatchReturnsPastDeadline() async {
        let processes = (1...257).map {
            process(pid: Int32($0), resourceID: ResourceID("process:\($0)"))
        }
        let clock = TestPortObserverClock()
        let runner = AdvancingCommandRunner(
            clock: clock,
            steps: [
                TimedCommandStep(
                    advance: .milliseconds(500),
                    result: .success(.success("p1\ncnode\nn127.0.0.1:1001\n"))
                ),
                TimedCommandStep(
                    advance: .seconds(2),
                    result: .success(.success("p257\ncnode\nn127.0.0.1:1257\n"))
                ),
            ]
        )

        do {
            _ = try await PortObserver(runner: runner, monotonicNow: clock.now).scan(
                processes: processes
            )
            XCTFail("Expected total deadline failure without partial rows")
        } catch {
            XCTAssertEqual(error as? CommandRunnerError, .timedOut)
        }
        XCTAssertEqual(runner.requests.count, 2)
        XCTAssertEqual(runner.requests.map(\.timeout), [.seconds(2), .milliseconds(1_500)])
    }

    func testPortObserverCompletesManyInstantBatchesWithinSingleDeadline() async throws {
        let processes = (1...1_025).map {
            process(pid: Int32($0), resourceID: ResourceID("process:\($0)"))
        }
        let clock = TestPortObserverClock()
        let empty = CommandResult(exitCode: 1, stdout: Data(), stderr: Data())
        let runner = AdvancingCommandRunner(
            clock: clock,
            steps: (0..<5).map { _ in
                TimedCommandStep(advance: .zero, result: .success(empty))
            }
        )

        let rows = try await PortObserver(runner: runner, monotonicNow: clock.now).scan(
            processes: processes
        )

        XCTAssertEqual(rows, [])
        XCTAssertEqual(runner.requests.count, 5)
        XCTAssertTrue(runner.requests.allSatisfy { $0.timeout == .seconds(2) })
    }

    func testPortObserverTreatsLsofNoMatchExitOneAsEmpty() async throws {
        let arguments = [
            "-nP", "-a", "-p", "42", "-iTCP", "-sTCP:LISTEN", "-Fpcn",
        ]
        let runner = FakeCommandRunner(results: [
            CommandKey(executable: "/usr/sbin/lsof", arguments: arguments):
                .success(CommandResult(exitCode: 1, stdout: Data(), stderr: Data()))
        ])

        let rows = try await PortObserver(runner: runner).scan(processes: [.codex])

        XCTAssertEqual(rows, [])
        XCTAssertEqual(runner.requests.count, 1)
    }

    func testPortObserverRejectsLsofExitOneWithDiagnosticOutput() async {
        let arguments = [
            "-nP", "-a", "-p", "42", "-iTCP", "-sTCP:LISTEN", "-Fpcn",
        ]
        let runner = FakeCommandRunner(results: [
            CommandKey(executable: "/usr/sbin/lsof", arguments: arguments):
                .success(
                    CommandResult(
                        exitCode: 1,
                        stdout: Data(),
                        stderr: Data("lsof: unacceptable PID list".utf8)
                    ))
        ])

        do {
            _ = try await PortObserver(runner: runner).scan(processes: [.codex])
            XCTFail("Expected diagnostic exit 1 to propagate")
        } catch {
            XCTAssertEqual(error as? CommandRunnerError, .nonZeroExit(1))
        }
    }

    func testPortObserverPropagatesOtherLsofExitCodes() async {
        let arguments = [
            "-nP", "-a", "-p", "42", "-iTCP", "-sTCP:LISTEN", "-Fpcn",
        ]
        let runner = FakeCommandRunner(results: [
            CommandKey(executable: "/usr/sbin/lsof", arguments: arguments):
                .failure(CommandRunnerError.nonZeroExit(2))
        ])

        do {
            _ = try await PortObserver(runner: runner).scan(processes: [.codex])
            XCTFail("Expected lsof exit 2 to propagate")
        } catch {
            XCTAssertEqual(error as? CommandRunnerError, .nonZeroExit(2))
        }
    }

    func testPortObserverFailsWholeScanWhenSecondBatchFails() async {
        let processes = (1...257).map {
            process(pid: Int32($0), resourceID: ResourceID("process:\($0)"))
        }
        let firstPIDs = (1...256).map(String.init).joined(separator: ",")
        let firstArguments = [
            "-nP", "-a", "-p", firstPIDs, "-iTCP", "-sTCP:LISTEN", "-Fpcn",
        ]
        let secondArguments = [
            "-nP", "-a", "-p", "257", "-iTCP", "-sTCP:LISTEN", "-Fpcn",
        ]
        let runner = FakeCommandRunner(results: [
            CommandKey(executable: "/usr/sbin/lsof", arguments: firstArguments): .success(
                .success("p1\ncnode\nn127.0.0.1:1001\n")),
            CommandKey(executable: "/usr/sbin/lsof", arguments: secondArguments):
                .failure(CommandRunnerError.nonZeroExit(2)),
        ])

        do {
            _ = try await PortObserver(runner: runner).scan(processes: processes)
            XCTFail("Expected second-batch failure to fail the whole scan")
        } catch {
            XCTAssertEqual(error as? CommandRunnerError, .nonZeroExit(2))
        }
        XCTAssertEqual(runner.requests.map(\.arguments), [firstArguments, secondArguments])
    }

    func testPortObserverEnforcesGlobalOutputLimitAcrossBatches() async {
        let processes = (1...257).map {
            process(pid: Int32($0), resourceID: ResourceID("process:\($0)"))
        }
        let firstPIDs = (1...256).map(String.init).joined(separator: ",")
        let firstArguments = [
            "-nP", "-a", "-p", firstPIDs, "-iTCP", "-sTCP:LISTEN", "-Fpcn",
        ]
        let secondArguments = [
            "-nP", "-a", "-p", "257", "-iTCP", "-sTCP:LISTEN", "-Fpcn",
        ]
        let halfPlusOne = String(repeating: "x", count: 1_048_577)
        let runner = FakeCommandRunner(results: [
            CommandKey(executable: "/usr/sbin/lsof", arguments: firstArguments): .success(
                .success(halfPlusOne)),
            CommandKey(executable: "/usr/sbin/lsof", arguments: secondArguments): .success(
                .success(halfPlusOne)),
        ])

        do {
            _ = try await PortObserver(runner: runner).scan(processes: processes)
            XCTFail("Expected global output limit failure")
        } catch {
            XCTAssertEqual(error as? CommandRunnerError, .outputLimitExceeded)
        }
    }

    func testLaunchdParserKeepsOnlySupportedSameUserLabels() throws {
        let output = """
            120 0 ai.openclaw.gateway
            - 0 ai.openclaw.work
            777 0 io.github.hangglider5.agent-ground-control.agentd
            888 0 com.example.unrelated
            """

        let rows = LaunchdObserver.parsePrint(output)

        XCTAssertEqual(
            rows.map(\.label),
            [
                "ai.openclaw.gateway",
                "ai.openclaw.work",
                "io.github.hangglider5.agent-ground-control.agentd",
            ])
        XCTAssertEqual(rows.map(\.ownerPID), [120, nil, 777])
    }

    func testLaunchdObserverUsesCompactBoundedArgvOnlyListRequest() async throws {
        let arguments = ["list"]
        let runner = FakeCommandRunner(results: [
            CommandKey(executable: "/bin/launchctl", arguments: arguments): .success(
                .success("120\t0\tai.openclaw.gateway\n")
            )
        ])

        let rows = try await LaunchdObserver(runner: runner, uid: 501).scan()

        XCTAssertEqual(rows.map(\.label), ["ai.openclaw.gateway"])
        XCTAssertEqual(runner.requests[0].arguments, arguments)
        XCTAssertEqual(runner.requests[0].timeout, .seconds(1))
        XCTAssertEqual(runner.requests[0].maximumOutputBytes, 512 * 1_024)
    }

    func testLaunchdParserTokenizesOnlyLinesThatCanContainSupportedLabels() {
        let unrelated =
            (0..<10_000).map { "\($0) 0 com.example.service-\($0)" }
            + ["1 0 prefix-ai.openclaw.embedded"]
        let supported = [
            "120 0 ai.openclaw.gateway",
            "- 0 ai.openclaw.work",
            "777 0 io.github.hangglider5.agent-ground-control.agentd",
        ]
        var tokenizedLineCount = 0

        let rows = LaunchdObserver.parsePrint(
            (unrelated + supported).joined(separator: "\n"),
            onTokenizedLine: { tokenizedLineCount += 1 }
        )

        XCTAssertEqual(tokenizedLineCount, supported.count + 1)
        XCTAssertEqual(
            rows.map(\.label),
            [
                "ai.openclaw.gateway",
                "ai.openclaw.work",
                "io.github.hangglider5.agent-ground-control.agentd",
            ])
    }

    func testWorktreeObserverDeduplicatesRootsAndChecksPorcelainV2() async throws {
        let root = "/Users/test/Project"
        let statusArguments = ["-C", root, "status", "--porcelain=v2", "-z", "--untracked-files=normal"]
        let runner = FakeCommandRunner(results: [
            CommandKey(
                executable: "/usr/bin/git",
                arguments: ["-C", root, "rev-parse", "--show-toplevel"]
            ): .success(.success("\(root)\n")),
            CommandKey(executable: "/usr/bin/git", arguments: statusArguments): .success(
                .success("? untracked\u{0}")),
        ])
        let second = ProcessObservation(
            identity: ProcessIdentity(
                uid: 501,
                pid: 50,
                startedAt: Date(timeIntervalSince1970: 1_768_000_001),
                executablePath: "/usr/bin/node"
            ),
            resourceID: ResourceID("process:node"),
            parentPID: 42,
            commandName: "node",
            cpuPercent: 0,
            residentBytes: 1,
            workingDirectory: root
        )

        let rows = try await WorktreeObserver(runner: runner).scan(processes: [.codex, second])

        XCTAssertEqual(rows.count, 1)
        XCTAssertTrue(rows[0].isDirty)
        XCTAssertEqual(rows[0].sourceProcessIDs, [ResourceID("process:codex"), ResourceID("process:node")])
        XCTAssertEqual(runner.requests.filter { $0.arguments == statusArguments }.count, 1)
    }

    private func process(pid: Int32, resourceID: ResourceID) -> ProcessObservation {
        ProcessObservation(
            identity: ProcessIdentity(
                uid: 501,
                pid: pid,
                startedAt: Date(timeIntervalSince1970: 1_768_000_000),
                executablePath: "/usr/local/bin/test-process"
            ),
            resourceID: resourceID,
            parentPID: 1,
            commandName: "test-process",
            cpuPercent: 0,
            residentBytes: 1,
            workingDirectory: nil
        )
    }
}

private struct TimedCommandStep {
    let advance: Duration
    let result: Result<CommandResult, Error>
}

private final class TestPortObserverClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock.now

    func now() -> ContinuousClock.Instant {
        lock.withLock { instant }
    }

    func advance(by duration: Duration) {
        lock.withLock { instant = instant.advanced(by: duration) }
    }
}

private final class AdvancingCommandRunner: CommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    private let clock: TestPortObserverClock
    private var steps: [TimedCommandStep]
    private var recordedRequests: [CommandRequest] = []

    init(clock: TestPortObserverClock, steps: [TimedCommandStep]) {
        self.clock = clock
        self.steps = steps
    }

    var requests: [CommandRequest] {
        lock.withLock { recordedRequests }
    }

    func run(_ request: CommandRequest) async throws -> CommandResult {
        let step = lock.withLock { () -> TimedCommandStep in
            recordedRequests.append(request)
            return steps.removeFirst()
        }
        clock.advance(by: step.advance)
        return try step.result.get()
    }
}
