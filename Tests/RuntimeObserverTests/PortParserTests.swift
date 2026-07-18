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

    func testPortObserverUsesBoundedArgvOnlyLsofRequest() async throws {
        let arguments = ["-nP", "-iTCP", "-sTCP:LISTEN", "-Fpcn"]
        let runner = FakeCommandRunner(results: [
            CommandKey(executable: "/usr/sbin/lsof", arguments: arguments): .success(
                .success("p42\ncnode\nn127.0.0.1:5173\n"))
        ])

        let rows = try await PortObserver(runner: runner).scan(processes: [.codex])

        XCTAssertEqual(rows.map(\.port), [5_173])
        XCTAssertEqual(runner.requests[0].executable, "/usr/sbin/lsof")
        XCTAssertEqual(runner.requests[0].arguments, arguments)
        XCTAssertEqual(runner.requests[0].timeout, .seconds(2))
        XCTAssertEqual(runner.requests[0].maximumOutputBytes, 2 * 1_024 * 1_024)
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
}
