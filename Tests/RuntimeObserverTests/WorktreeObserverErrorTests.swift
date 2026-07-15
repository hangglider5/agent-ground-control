import XCTest

@testable import RuntimeObserver
@testable import SystemSupport

final class WorktreeObserverErrorTests: XCTestCase {
    private let root = "/Users/test/Project"

    func testNonRepositoryExitIsAnExpectedEmptyResult() async throws {
        let runner = FakeCommandRunner(results: [
            revParseKey: .failure(CommandRunnerError.nonZeroExit(128))
        ])

        let rows = try await WorktreeObserver(runner: runner).scan(processes: [.codex])

        XCTAssertTrue(rows.isEmpty)
    }

    func testTimeoutBecomesRuntimeScannerCapabilityError() async {
        let runner = FakeCommandRunner(results: [
            revParseKey: .failure(CommandRunnerError.timedOut)
        ])
        let scanner = RuntimeScanner(
            processes: FakeProcessObserver.oneCodex,
            ports: FakePortObserver.empty,
            launchd: FakeLaunchdObserver.empty,
            worktrees: WorktreeObserver(runner: runner)
        )

        let batch = await scanner.scan()

        XCTAssertTrue(
            batch.capabilityErrors.contains {
                $0.capability == "worktrees" && $0.code == "timed_out"
            })
    }

    func testStatusOutputLimitIsPropagated() async throws {
        let runner = FakeCommandRunner(results: [
            revParseKey: .success(.success("\(root)\n")),
            statusKey: .failure(CommandRunnerError.outputLimitExceeded),
        ])

        do {
            _ = try await WorktreeObserver(runner: runner).scan(processes: [.codex])
            XCTFail("Expected output-limit failure")
        } catch CommandRunnerError.outputLimitExceeded {
        }
    }

    func testTransportFailureIsPropagated() async throws {
        let runner = FakeCommandRunner(results: [revParseKey: .failure(FakeError.failed)])

        do {
            _ = try await WorktreeObserver(runner: runner).scan(processes: [.codex])
            XCTFail("Expected transport failure")
        } catch FakeError.failed {
        }
    }

    private var revParseKey: CommandKey {
        CommandKey(
            executable: "/usr/bin/git",
            arguments: ["-C", root, "rev-parse", "--show-toplevel"]
        )
    }

    private var statusKey: CommandKey {
        CommandKey(
            executable: "/usr/bin/git",
            arguments: [
                "-C", root, "status", "--porcelain=v2", "-z", "--untracked-files=normal",
            ]
        )
    }
}
