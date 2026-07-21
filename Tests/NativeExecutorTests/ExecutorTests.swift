import Darwin
import Foundation
import GroundControlModel
import SystemSupport
import XCTest

@testable import ActionPlanner
@testable import NativeExecutor

final class ExecutorTests: XCTestCase {
    func testProductionExecutorsUseSafePublicConstructionAndRejectWrongOperationKinds() async {
        let signal = await SignalExecutor().execute(
            .launchctl(
                label: "com.example.fixture",
                action: LaunchctlAction.bootout.rawValue
            )
        )
        let launchctl = await LaunchctlExecutor(
            allowedLabels: ["com.example.fixture"]
        ).execute(.terminate(identity: ExecutorFixtures.identity))
        let agent = await AgentControlExecutor().execute(
            .launchctl(
                label: "com.example.fixture",
                action: LaunchctlAction.bootout.rawValue
            )
        )
        let native = await NativeExecutor(
            allowedLaunchdLabels: ["com.example.fixture"]
        ).execute(.launchctl(label: "../fixture", action: LaunchctlAction.bootout.rawValue))

        for result in [signal, launchctl, agent, native] {
            XCTAssertFalse(result.succeeded)
            XCTAssertEqual(result.errorCode, NativeExecutionErrorCode.notAllowListed.rawValue)
        }
    }

    func testOpenClawControlUsesDiscoveredExecutableAndArgvOnly() async {
        let runner = RecordingCommandRunner()
        let executor = makeAgentExecutor(runner: runner)

        let stop = await executor.execute(
            .agentControl(
                agent: .openClaw,
                action: AgentControlAction.gatewayStop.rawValue,
                profile: nil,
                executableIdentity: ExecutorFixtures.openClawIdentity
            )
        )
        let restart = await executor.execute(
            .agentControl(
                agent: .openClaw,
                action: AgentControlAction.gatewayRestart.rawValue,
                profile: "personal",
                executableIdentity: ExecutorFixtures.openClawIdentity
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
        let cases: [(String, PlannedOperation)] = [
            (
                "executable",
                .agentControl(
                    agent: .openClaw,
                    action: AgentControlAction.gatewayStop.rawValue,
                    profile: nil,
                    executableIdentity: ProcessIdentity(
                        uid: 501,
                        pid: 45,
                        startedAt: Date(timeIntervalSince1970: 12),
                        executablePath: "/bin/echo"
                    )
                )
            ),
            (
                "agent",
                .agentControl(
                    agent: .codex,
                    action: AgentControlAction.gatewayStop.rawValue,
                    profile: nil,
                    executableIdentity: ExecutorFixtures.openClawIdentity
                )
            ),
            (
                "action",
                .agentControl(
                    agent: .openClaw,
                    action: "arbitrary",
                    profile: nil,
                    executableIdentity: ExecutorFixtures.openClawIdentity
                )
            ),
            (
                "profile",
                .agentControl(
                    agent: .openClaw,
                    action: AgentControlAction.gatewayStop.rawValue,
                    profile: "../../other",
                    executableIdentity: ExecutorFixtures.openClawIdentity
                )
            ),
        ]

        for (name, operation) in cases {
            let runner = RecordingCommandRunner()
            guard case .agentControl(_, _, _, let identity) = operation else {
                XCTFail("fixture must be agent control")
                continue
            }
            let result = await makeAgentExecutor(
                runner: runner,
                identity: identity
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

    func testAgentAndLaunchctlNonzeroExitAreFailures() async {
        let agentRunner = RecordingCommandRunner(exitCode: 7)
        let agent = await makeAgentExecutor(runner: agentRunner).execute(
            .agentControl(
                agent: .openClaw,
                action: AgentControlAction.gatewayStop.rawValue,
                profile: nil,
                executableIdentity: ExecutorFixtures.openClawIdentity
            )
        )
        let launchctl = await LaunchctlExecutor(
            allowedLabels: ["com.example.fixture"],
            runner: RecordingCommandRunner(exitCode: 9),
            uid: 501
        ).execute(
            .launchctl(label: "com.example.fixture", action: LaunchctlAction.bootout.rawValue)
        )

        XCTAssertFalse(agent.succeeded)
        XCTAssertEqual(agent.errorCode, NativeExecutionErrorCode.commandFailed.rawValue)
        XCTAssertFalse(launchctl.succeeded)
        XCTAssertEqual(launchctl.errorCode, NativeExecutionErrorCode.commandFailed.rawValue)
    }

    func testAgentControlRejectsCallerPathWhenBoundIdentityIsNotCurrent() async {
        let runner = RecordingCommandRunner()
        let claimed = ProcessIdentity(
            uid: 501,
            pid: 44,
            startedAt: Date(timeIntervalSince1970: 12),
            executablePath: "/tmp/openclaw"
        )
        let executor = AgentControlExecutor(
            runner: runner,
            reader: StubIdentityReader(identity: nil),
            uid: claimed.uid
        )

        let result = await executor.execute(
            .agentControl(
                agent: .openClaw,
                action: AgentControlAction.gatewayStop.rawValue,
                profile: nil,
                executableIdentity: claimed
            )
        )

        XCTAssertFalse(result.succeeded)
        XCTAssertEqual(result.errorCode, NativeExecutionErrorCode.processIdentityChanged.rawValue)
        let requests = await runner.requests()
        XCTAssertTrue(requests.isEmpty)
    }

    func testNativeExecutorStopsAfterNonzeroAgentCommand() async {
        let agentRunner = RecordingCommandRunner(exitCode: 3)
        let downstream = SerialRecordingExecutor()
        let executor = NativeExecutor(
            agentControlExecutor: makeAgentExecutor(runner: agentRunner),
            launchctlExecutor: downstream,
            signalExecutor: downstream
        )

        let results = await executor.execute(ExecutorFixtures.operations)

        XCTAssertEqual(results.map(\.status), [.failed, .skipped, .skipped])
        XCTAssertFalse(results[0].succeeded)
        let downstreamOperations = await downstream.operations()
        XCTAssertTrue(downstreamOperations.isEmpty)
    }

    func testSystemIdentityReaderRejectsTornBSDIdentity() async throws {
        let syscalls = SequenceProcessIdentitySyscalls(
            identities: [
                .init(uid: 501, pid: 42, startSeconds: 10, startMicroseconds: 0),
                .init(uid: 501, pid: 42, startSeconds: 20, startMicroseconds: 0),
            ],
            executablePath: "/usr/local/bin/openclaw"
        )

        let identity = try await SystemProcessIdentityReader(syscalls: syscalls).identity(for: 42)

        XCTAssertNil(identity)
        XCTAssertEqual(syscalls.calls(), [.bsd, .path, .bsd])
    }

    func testSignalExecutorRechecksFullIdentityAndSendsOnlyGracefulSignal() async {
        let identity = ExecutorFixtures.identity
        let reader = StubIdentityReader(identity: identity)
        let sender = LockedSignalSender(result: 0)
        let waiter = LockedIdentityWaiter()
        let executor = SignalExecutor(
            reader: reader,
            signalSender: sender,
            uid: identity.uid,
            waitForExit: { identity in
                waiter.record(identity)
            }
        )

        let result = await executor.execute(.terminate(identity: identity))

        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(sender.calls(), [.init(pid: identity.pid, signal: SIGTERM)])
        XCTAssertEqual(waiter.identities(), [identity])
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

    func testNativeExecutorStopsAtFirstFailureAndReturnsExplicitSkippedResults() async {
        let operations = ExecutorFixtures.operations
        let recorder = SerialRecordingExecutor(failingOperation: operations[1])
        let executor = NativeExecutor(
            agentControlExecutor: recorder,
            launchctlExecutor: recorder,
            signalExecutor: recorder
        )

        let results = await executor.execute(operations)

        XCTAssertEqual(results.map(\.operation), operations)
        XCTAssertEqual(results.map(\.status), [.completed, .failed, .skipped])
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
    static let openClawIdentity = ProcessIdentity(
        uid: 501,
        pid: 44,
        startedAt: Date(timeIntervalSince1970: 12),
        executablePath: "/opt/homebrew/bin/openclaw"
    )
    static let operations: [PlannedOperation] = [
        .agentControl(
            agent: .openClaw,
            action: AgentControlAction.gatewayStop.rawValue,
            profile: nil,
            executableIdentity: openClawIdentity
        ),
        .launchctl(label: "com.example.fixture", action: LaunchctlAction.bootout.rawValue),
        .terminate(identity: identity),
    ]
}

private func makeAgentExecutor(
    runner: any CommandRunning,
    identity: ProcessIdentity = ExecutorFixtures.openClawIdentity
) -> AgentControlExecutor {
    AgentControlExecutor(
        runner: runner,
        reader: StubIdentityReader(identity: identity),
        uid: identity.uid
    )
}

private actor RecordingCommandRunner: CommandRunning {
    private var recorded: [CommandRequest] = []
    private let exitCode: Int32

    init(exitCode: Int32 = 0) {
        self.exitCode = exitCode
    }

    func run(_ request: CommandRequest) async throws -> CommandResult {
        recorded.append(request)
        return CommandResult(exitCode: exitCode, stdout: Data(), stderr: Data())
    }

    func requests() -> [CommandRequest] { recorded }
}

private final class SequenceProcessIdentitySyscalls: ProcessIdentitySystemCalling, @unchecked Sendable {
    enum Call: Equatable { case bsd, path }

    private let lock = NSLock()
    private var identities: [ProcessBSDIdentity]
    private let executablePath: String?
    private var recorded: [Call] = []

    init(identities: [ProcessBSDIdentity], executablePath: String?) {
        self.identities = identities
        self.executablePath = executablePath
    }

    func bsdIdentity(for _: Int32) throws -> ProcessBSDIdentity? {
        lock.withLock {
            recorded.append(.bsd)
            return identities.isEmpty ? nil : identities.removeFirst()
        }
    }

    func executablePath(for _: Int32) throws -> String? {
        lock.withLock { recorded.append(.path) }
        return executablePath
    }

    func calls() -> [Call] { lock.withLock { recorded } }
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

private final class LockedIdentityWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [ProcessIdentity] = []

    func record(_ identity: ProcessIdentity) {
        lock.withLock { recorded.append(identity) }
    }

    func identities() -> [ProcessIdentity] { lock.withLock { recorded } }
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
