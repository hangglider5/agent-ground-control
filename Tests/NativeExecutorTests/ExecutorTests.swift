import Darwin
import Foundation
import GroundControlModel
import SystemSupport
import XCTest

@testable import ActionPlanner
@testable import NativeExecutor

final class ExecutorTests: XCTestCase {
    func testOpenClawControlUsesDiscoveredExecutableAndArgvOnly() async {
        let runner = RecordingCommandRunner()
        let executor = AgentControlExecutor(
            executablePath: "/opt/homebrew/bin/openclaw",
            runner: runner
        )

        let stop = await executor.execute(
            .agentControl(
                agent: .openClaw,
                action: AgentControlAction.gatewayStop.rawValue,
                profile: nil
            )
        )
        let restart = await executor.execute(
            .agentControl(
                agent: .openClaw,
                action: AgentControlAction.gatewayRestart.rawValue,
                profile: "personal"
            )
        )

        XCTAssertTrue(stop.succeeded)
        XCTAssertTrue(restart.succeeded)
        let requests = await runner.requests()
        XCTAssertEqual(
            requests,
            [
                CommandRequest.fixture(
                    executable: "/opt/homebrew/bin/openclaw",
                    arguments: ["gateway", "stop"]
                ),
                CommandRequest.fixture(
                    executable: "/opt/homebrew/bin/openclaw",
                    arguments: ["--profile", "personal", "gateway", "restart"]
                ),
            ]
        )
    }

    func testAgentControlRejectsEveryNonAllowlistedCombinationWithoutRunningCommand() async {
        let cases: [(String, String, PlannedOperation)] = [
            (
                "executable",
                "/bin/echo",
                .agentControl(
                    agent: .openClaw,
                    action: AgentControlAction.gatewayStop.rawValue,
                    profile: nil
                )
            ),
            (
                "agent",
                "/usr/local/bin/openclaw",
                .agentControl(agent: .codex, action: AgentControlAction.gatewayStop.rawValue, profile: nil)
            ),
            (
                "action",
                "/usr/local/bin/openclaw",
                .agentControl(agent: .openClaw, action: "arbitrary", profile: nil)
            ),
            (
                "profile",
                "/usr/local/bin/openclaw",
                .agentControl(
                    agent: .openClaw,
                    action: AgentControlAction.gatewayStop.rawValue,
                    profile: "../../other"
                )
            ),
        ]

        for (name, executable, operation) in cases {
            let runner = RecordingCommandRunner()
            let result = await AgentControlExecutor(
                executablePath: executable,
                runner: runner
            ).execute(operation)

            XCTAssertFalse(result.succeeded, name)
            XCTAssertEqual(result.errorCode, NativeExecutionErrorCode.notAllowListed.rawValue, name)
            let requests = await runner.requests()
            XCTAssertTrue(requests.isEmpty, name)
        }
    }

    func testLaunchctlUsesCurrentUserTargetAndExactAllowlistedArgv() async {
        let runner = RecordingCommandRunner()
        let executor = LaunchctlExecutor(
            allowedLabels: ["com.example.fixture"],
            runner: runner,
            uid: 501
        )

        let kickstart = await executor.execute(
            .launchctl(label: "com.example.fixture", action: LaunchctlAction.kickstart.rawValue)
        )
        let bootout = await executor.execute(
            .launchctl(label: "com.example.fixture", action: LaunchctlAction.bootout.rawValue)
        )

        XCTAssertTrue(kickstart.succeeded)
        XCTAssertTrue(bootout.succeeded)
        let requests = await runner.requests()
        XCTAssertEqual(
            requests,
            [
                CommandRequest.fixture(
                    executable: "/bin/launchctl",
                    arguments: ["kickstart", "-k", "gui/501/com.example.fixture"]
                ),
                CommandRequest.fixture(
                    executable: "/bin/launchctl",
                    arguments: ["bootout", "gui/501/com.example.fixture"]
                ),
            ]
        )
    }

    func testLaunchctlRejectsUnknownLabelAndAction() async {
        let runner = RecordingCommandRunner()
        let executor = LaunchctlExecutor(
            allowedLabels: ["com.example.fixture"],
            runner: runner,
            uid: 501
        )
        let cases: [PlannedOperation] = [
            .launchctl(label: "com.example.other", action: LaunchctlAction.bootout.rawValue),
            .launchctl(label: "com.example.fixture", action: "delete"),
            .launchctl(label: "../fixture", action: LaunchctlAction.bootout.rawValue),
        ]

        for operation in cases {
            let result = await executor.execute(operation)
            XCTAssertFalse(result.succeeded)
            XCTAssertEqual(result.errorCode, NativeExecutionErrorCode.notAllowListed.rawValue)
        }
        let requests = await runner.requests()
        XCTAssertTrue(requests.isEmpty)
    }

    func testSignalExecutorRechecksFullIdentityAndSendsOnlyGracefulSignal() async {
        let identity = ExecutorFixtures.identity
        let reader = StubIdentityReader(identity: identity)
        let sender = LockedSignalSender(result: 0)
        let executor = SignalExecutor(reader: reader, signalSender: sender, uid: identity.uid)

        let result = await executor.execute(.terminate(identity: identity))

        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(sender.calls(), [.init(pid: identity.pid, signal: SIGTERM)])
    }

    func testSignalExecutorRejectsPIDReuseMissingProcessAndOtherUser() async {
        let planned = ExecutorFixtures.identity
        let changed = ProcessIdentity(
            uid: planned.uid,
            pid: planned.pid,
            startedAt: planned.startedAt.addingTimeInterval(1),
            executablePath: "/bin/other"
        )
        let cases: [(String, ProcessIdentity?, UInt32)] = [
            ("reused", changed, planned.uid),
            ("missing", nil, planned.uid),
            ("other user", planned, planned.uid + 1),
        ]

        for (name, current, uid) in cases {
            let sender = LockedSignalSender(result: 0)
            let result = await SignalExecutor(
                reader: StubIdentityReader(identity: current),
                signalSender: sender,
                uid: uid
            ).execute(.terminate(identity: planned))

            XCTAssertFalse(result.succeeded, name)
            XCTAssertEqual(result.errorCode, NativeExecutionErrorCode.processIdentityChanged.rawValue)
            XCTAssertTrue(sender.calls().isEmpty, name)
        }
    }

    func testSignalFailureIsReportedWithoutEscalation() async {
        let identity = ExecutorFixtures.identity
        let sender = LockedSignalSender(result: -1)
        let result = await SignalExecutor(
            reader: StubIdentityReader(identity: identity),
            signalSender: sender,
            uid: identity.uid
        ).execute(.terminate(identity: identity))

        XCTAssertFalse(result.succeeded)
        XCTAssertEqual(result.errorCode, NativeExecutionErrorCode.signalFailed.rawValue)
        XCTAssertEqual(sender.calls().count, 1)
    }

    func testNativeExecutorRunsSeriallyInOrder() async {
        let recorder = SerialRecordingExecutor()
        let executor = NativeExecutor(
            agentControlExecutor: recorder,
            launchctlExecutor: recorder,
            signalExecutor: recorder
        )
        let operations = ExecutorFixtures.operations

        let results = await executor.execute(operations)

        XCTAssertEqual(results.map(\.operation), operations)
        XCTAssertTrue(results.allSatisfy(\.succeeded))
        let recorded = await recorder.operations()
        let maximumConcurrent = await recorder.maximumConcurrentExecutions()
        XCTAssertEqual(recorded, operations)
        XCTAssertEqual(maximumConcurrent, 1)
    }

    func testNativeExecutorStopsAtFirstFailureAndReturnsOrderedPartialResults() async {
        let operations = ExecutorFixtures.operations
        let recorder = SerialRecordingExecutor(failingOperation: operations[1])
        let executor = NativeExecutor(
            agentControlExecutor: recorder,
            launchctlExecutor: recorder,
            signalExecutor: recorder
        )

        let results = await executor.execute(operations)

        XCTAssertEqual(results.map(\.operation), Array(operations.prefix(2)))
        XCTAssertEqual(results.map(\.succeeded), [true, false])
        let recorded = await recorder.operations()
        XCTAssertEqual(recorded, Array(operations.prefix(2)))
    }
}

private enum ExecutorFixtures {
    static let identity = ProcessIdentity(
        uid: 501,
        pid: 42,
        startedAt: Date(timeIntervalSince1970: 10),
        executablePath: "/usr/local/bin/node"
    )
    static let operations: [PlannedOperation] = [
        .agentControl(
            agent: .openClaw,
            action: AgentControlAction.gatewayStop.rawValue,
            profile: nil
        ),
        .launchctl(label: "com.example.fixture", action: LaunchctlAction.bootout.rawValue),
        .terminate(identity: identity),
    ]
}

private actor RecordingCommandRunner: CommandRunning {
    private var recorded: [CommandRequest] = []

    func run(_ request: CommandRequest) async throws -> CommandResult {
        recorded.append(request)
        return CommandResult(exitCode: 0, stdout: Data(), stderr: Data())
    }

    func requests() -> [CommandRequest] { recorded }
}

private extension CommandRequest {
    static func fixture(executable: String, arguments: [String]) -> CommandRequest {
        CommandRequest(
            executable: executable,
            arguments: arguments,
            environment: [:],
            timeout: .seconds(2),
            maximumOutputBytes: 1_024 * 1_024
        )
    }
}

private struct StubIdentityReader: ProcessIdentityReading {
    let identity: ProcessIdentity?

    func identity(for _: Int32) async throws -> ProcessIdentity? { identity }
}

private enum RecordingSignalSender {
    struct Call: Equatable {
        let pid: Int32
        let signal: Int32
    }

}

private final class LockedSignalSender: SignalSending, @unchecked Sendable {
    private let lock = NSLock()
    private let result: Int32
    private var recorded: [RecordingSignalSender.Call] = []

    init(result: Int32) { self.result = result }

    func send(_ signal: Int32, to pid: Int32) -> Int32 {
        lock.withLock { recorded.append(.init(pid: pid, signal: signal)) }
        return result
    }

    func calls() -> [RecordingSignalSender.Call] { lock.withLock { recorded } }
}

private actor SerialRecordingExecutor: OperationExecuting {
    private let failingOperation: PlannedOperation?
    private var recorded: [PlannedOperation] = []
    private var concurrent = 0
    private var maximumConcurrent = 0

    init(failingOperation: PlannedOperation? = nil) {
        self.failingOperation = failingOperation
    }

    func execute(_ operation: PlannedOperation) async -> OperationResult {
        concurrent += 1
        maximumConcurrent = max(maximumConcurrent, concurrent)
        recorded.append(operation)
        await Task.yield()
        concurrent -= 1
        let succeeded = operation != failingOperation
        return OperationResult(
            operation: operation,
            succeeded: succeeded,
            errorCode: succeeded ? nil : NativeExecutionErrorCode.commandFailed.rawValue
        )
    }

    func operations() -> [PlannedOperation] { recorded }
    func maximumConcurrentExecutions() -> Int { maximumConcurrent }
}
