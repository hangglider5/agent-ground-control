import Darwin
import Foundation
import GroundControlModel
import RuntimeObserver
import SystemSupport
import XCTest

@testable import AgentAdapters

final class OpenClawAdapterTests: XCTestCase {
    func testNestedNoProbeStatusEmitsReducedIdentityAfterExactCorroboration() async throws {
        let runner = RecordingCommandRunner(stdout: Self.nestedStatus)
        let adapter = OpenClawAdapter(
            runner: runner,
            currentUID: 501,
            executableTrust: AlwaysTrustedExecutable()
        )

        let result = try await adapter.probe(context: .openClaw)
        XCTAssertEqual(result.capability, .available)
        XCTAssertEqual(result.detectedVersion, "2026.7.16")
        XCTAssertEqual(result.identities.map(\.externalID), ["personal"])
        XCTAssertEqual(
            result.identities[0].evidence.map(\.key),
            ["ai.openclaw.personal", "pid:42", "port:18789"]
        )
        let requests = await runner.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests[0].executable, "/opt/agc/openclaw")
        XCTAssertEqual(
            requests[0].arguments,
            ["--profile", "personal", "gateway", "status", "--json", "--no-probe"]
        )
        XCTAssertEqual(requests[0].environment, [:])
        XCTAssertEqual(requests[0].timeout, ProbeBudgets.openClawCommand)
        XCTAssertEqual(requests[0].maximumOutputBytes, 1_048_576)

        let reduced = String(decoding: try JSONEncoder.groundControl.encode(result), as: UTF8.self)
        for poison in ["PRIVATE_PREVIEW", "PRIVATE_TITLE", "PRIVATE_PATH", "PRIVATE_MODEL", "PRIVATE_TOKEN"] {
            XCTAssertFalse(reduced.contains(poison))
        }
    }

    func testNodeWrapperPathOnlyAndUntrustedExecutableCandidatesAreNeverInvoked() async throws {
        let runner = RecordingCommandRunner(stdout: Self.nestedStatus)
        for (path, trusted) in [
            ("/opt/homebrew/bin/node", true),
            ("/opt/agc/openclaw-wrapper", true),
            ("openclaw", true),
            ("/opt/agc/openclaw", false),
        ] {
            let context = AdapterProbeContext.openClaw(executablePath: path)
            let result = try await OpenClawAdapter(
                runner: runner,
                currentUID: 501,
                executableTrust: FixedExecutableTrust(trusted)
            ).probe(context: context)
            XCTAssertEqual(result.identities, [])
        }
        let requestCount = await runner.requestCount
        XCTAssertEqual(requestCount, 0)
    }

    func testConflictingBaseEvidenceNeverInvokesStatus() async throws {
        let runner = RecordingCommandRunner(stdout: Self.nestedStatus)
        let base = AdapterProbeContext.openClaw
        let missingPort = base.replacing(ports: [])
        let wrongPID = base.replacing(
            services: [ServiceObservation(label: "ai.openclaw.personal", status: "running", ownerPID: 99)]
        )
        let ambiguousLabel = base.replacing(
            services: base.baseObservations.services + [
                ServiceObservation(label: "ai.openclaw.other", status: "running", ownerPID: 42)
            ]
        )
        let wrongUID = base.replacingProcessUID(777)

        for context in [missingPort, wrongPID, ambiguousLabel, wrongUID] {
            let result = try await OpenClawAdapter(
                runner: runner,
                currentUID: 501,
                executableTrust: AlwaysTrustedExecutable()
            ).probe(context: context)
            XCTAssertEqual(result.identities, [])
        }
        let requestCount = await runner.requestCount
        XCTAssertEqual(requestCount, 0)
    }

    func testUnknownFlatConflictingAndRPCFalseStatusFailClosed() async throws {
        let fixtures = [
            #"{"label":"ai.openclaw.personal","pid":42,"port":18789}"#,
            Self.nestedStatus.replacingOccurrences(of: #""pid":42"#, with: #""pid":99"#),
            Self.nestedStatus.replacingOccurrences(of: #""port":18789"#, with: #""port":18888"#),
            Self.nestedStatus.replacingOccurrences(of: #""rpc":{"ok":true}"#, with: #""rpc":{"ok":false}"#),
            Self.nestedStatus.replacingOccurrences(of: #""status":"running""#, with: #""status":"mystery""#),
            Self.nestedStatus.replacingOccurrences(of: #""extraServices":[]"#, with: #""unknownSchema":true"#),
        ]

        for fixture in fixtures {
            let result = try await OpenClawAdapter(
                runner: RecordingCommandRunner(stdout: fixture),
                currentUID: 501,
                executableTrust: AlwaysTrustedExecutable()
            ).probe(context: .openClaw)
            XCTAssertEqual(result.identities, [], fixture)
            XCTAssertEqual(result.capability, .degraded(reason: "openclaw_status_untrusted"))
        }
    }

    func testNonzeroAndOversizedStatusFailClosedWithoutLeakingOutput() async throws {
        for runner in [
            RecordingCommandRunner(stdout: Self.nestedStatus, exitCode: 1),
            RecordingCommandRunner(error: CommandRunnerError.outputLimitExceeded),
            RecordingCommandRunner(error: CommandRunnerError.timedOut),
        ] {
            let result = try await OpenClawAdapter(
                runner: runner,
                currentUID: 501,
                executableTrust: AlwaysTrustedExecutable()
            ).probe(context: .openClaw)
            XCTAssertEqual(result.identities, [])
            XCTAssertEqual(result.capability, .degraded(reason: "openclaw_status_unavailable"))
        }
    }

    func testUnconfirmedProbeTerminationHasStableDegradedReason() async throws {
        let result = try await OpenClawAdapter(
            runner: RecordingCommandRunner(error: AdapterProbeRunnerError.terminationUnconfirmed),
            currentUID: 501,
            executableTrust: AlwaysTrustedExecutable()
        ).probe(context: .openClaw)
        XCTAssertEqual(result.identities, [])
        XCTAssertEqual(
            result.capability,
            .degraded(reason: "adapter_probe_termination_unconfirmed")
        )
    }

    func testRuntimeIdentityIsRevalidatedBeforeAndAfterStatusCommand() async throws {
        let beforeRunner = RecordingCommandRunner(stdout: Self.nestedStatus)
        let before = try await OpenClawAdapter(
            runner: beforeRunner,
            currentUID: 501,
            executableTrust: AlwaysTrustedExecutable(),
            runtimeRevalidator: SequenceOpenClawRuntimeRevalidator([false])
        ).probe(context: .openClaw)
        XCTAssertEqual(before.identities, [])
        let beforeCount = await beforeRunner.requestCount
        XCTAssertEqual(beforeCount, 0)

        let afterRunner = RecordingCommandRunner(stdout: Self.nestedStatus)
        let after = try await OpenClawAdapter(
            runner: afterRunner,
            currentUID: 501,
            executableTrust: AlwaysTrustedExecutable(),
            runtimeRevalidator: SequenceOpenClawRuntimeRevalidator([true, false])
        ).probe(context: .openClaw)
        XCTAssertEqual(after.identities, [])
        let afterCount = await afterRunner.requestCount
        XCTAssertEqual(afterCount, 1)
        XCTAssertEqual(after.capability, .degraded(reason: "openclaw_runtime_identity_changed"))
    }

    func testDuplicateEscapedKeysWrongRPCTypeAndNonIntegerNumbersFailClosed() async throws {
        let fixtures = [
            Self.nestedStatus.replacingOccurrences(
                of: #""rpc":{"ok":true}"#,
                with: #""rpc":{"ok":true},"rpc":{"ok":true}"#
            ),
            Self.nestedStatus.replacingOccurrences(
                of: #""pid":42"#,
                with: #""pid":42,"\u0070id":42"#
            ),
            Self.nestedStatus.replacingOccurrences(
                of: #""rpc":{"ok":true}"#,
                with: #""rpc":{"ok":true,"\u006fk":true}"#
            ),
            Self.nestedStatus.replacingOccurrences(of: #""rpc":{"ok":true}"#, with: #""rpc":null"#),
            Self.nestedStatus.replacingOccurrences(of: #""rpc":{"ok":true}"#, with: #""rpc":"true""#),
            Self.nestedStatus.replacingOccurrences(of: #""rpc":{"ok":true}"#, with: #""rpc":{"ok":1}"#),
            Self.nestedStatus.replacingOccurrences(of: #""pid":42"#, with: #""pid":42.0"#),
            Self.nestedStatus.replacingOccurrences(
                of: #""port":18789,"portSource""#,
                with: #""port":18789e0,"portSource""#
            ),
        ]
        for fixture in fixtures {
            let result = try await OpenClawAdapter(
                runner: RecordingCommandRunner(stdout: fixture),
                currentUID: 501,
                executableTrust: AlwaysTrustedExecutable()
            ).probe(context: .openClaw)
            XCTAssertEqual(result.identities, [], fixture)
            XCTAssertEqual(result.capability, .degraded(reason: "openclaw_status_untrusted"))
        }
    }

    func testDeeplyNestedStatusDegradesWithoutCrashing() async throws {
        let deep = String(repeating: "[", count: 65) + "0" + String(repeating: "]", count: 65)
        let fixture = Self.nestedStatus.replacingOccurrences(
            of: #""lastError":"PRIVATE_PREVIEW""#,
            with: #""lastError":\#(deep)"#
        )
        let result = try await OpenClawAdapter(
            runner: RecordingCommandRunner(stdout: fixture),
            currentUID: 501,
            executableTrust: AlwaysTrustedExecutable()
        ).probe(context: .openClaw)

        XCTAssertEqual(result.identities, [])
        XCTAssertEqual(result.capability, .degraded(reason: "openclaw_status_untrusted"))
    }

    func testWholeAdapterDeadlinePreventsLateSecureStagingSpawn() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/agc-openclaw-deadline-\(UUID().uuidString)")
        let executable = root.appendingPathComponent("openclaw")
        let staging = URL(fileURLWithPath: "/private/tmp/agc-openclaw-stage-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: staging)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let spawns = SpawnCountRecorder()
        let adapter = OpenClawAdapter(
            runner: ProcessGroupCommandRunner(
                onSpawn: { _ in spawns.record() },
                stagingBaseURL: staging
            ),
            currentUID: getuid(),
            executableTrust: POSIXDirectExecutableTrust(),
            runtimeRevalidator: DelayedOpenClawRuntimeRevalidator(delay: .milliseconds(550))
        )
        let coordinator = try AdapterCoordinator(
            validatingAdapters: [adapter],
            deadline: .milliseconds(450)
        )
        let clock = ContinuousClock()
        let started = clock.now

        _ = await coordinator.probeAll(context: .openClaw(executablePath: executable.path))

        XCTAssertLessThanOrEqual(started.duration(to: clock.now), .milliseconds(500))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(spawns.count, 0)
    }

    func testBlockingRuntimeValidationHonorsDeadlineWithoutAccumulatingOrSpawningLate() async throws {
        let runner = RecordingCommandRunner(stdout: Self.nestedStatus)
        let revalidator = BlockingOpenClawRuntimeRevalidator(delayMicroseconds: 800_000)
        let adapter = OpenClawAdapter(
            runner: runner,
            currentUID: 501,
            executableTrust: AlwaysTrustedExecutable(),
            runtimeRevalidator: revalidator
        )
        let coordinator = try AdapterCoordinator(
            validatingAdapters: [adapter],
            deadline: .milliseconds(450)
        )
        let clock = ContinuousClock()
        let firstStarted = clock.now

        let first = await coordinator.probeAll(context: .openClaw)

        XCTAssertLessThanOrEqual(firstStarted.duration(to: clock.now), .milliseconds(500))
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(first.first?.identities, [])
        let secondStarted = clock.now

        let second = await coordinator.probeAll(context: .openClaw)

        XCTAssertLessThanOrEqual(secondStarted.duration(to: clock.now), .milliseconds(100))
        XCTAssertEqual(second.count, 1)
        XCTAssertEqual(second.first?.identities, [])
        XCTAssertEqual(revalidator.callCount, 1)
        try await Task.sleep(for: .milliseconds(450))
        let requestCount = await runner.requestCount
        XCTAssertEqual(requestCount, 0)

        let thirdStarted = clock.now
        let third = await coordinator.probeAll(context: .openClaw)

        XCTAssertLessThanOrEqual(thirdStarted.duration(to: clock.now), .milliseconds(500))
        XCTAssertEqual(third.first?.identities, [])
        XCTAssertEqual(revalidator.callCount, 2)
        try await Task.sleep(for: .milliseconds(400))
        let finalRequestCount = await runner.requestCount
        XCTAssertEqual(finalRequestCount, 0)
    }

    private static let nestedStatus =
        #"{"cli":{"version":"2026.7.16","entrypoint":"PRIVATE_PATH"},"service":{"label":"ai.openclaw.personal","loaded":true,"loadedText":"loaded","notLoadedText":"not loaded","runtime":{"status":"running","pid":42},"command":{"programArguments":["PRIVATE_TOKEN"],"environment":{"OPENCLAW_PROFILE":"personal","SECRET":"PRIVATE_TOKEN"},"sourcePath":"PRIVATE_PATH"}},"gateway":{"bindMode":"loopback","bindHost":"127.0.0.1","port":18789,"portSource":"service args","probeUrl":"ws://127.0.0.1:18789"},"port":{"port":18789,"status":"busy","listeners":[],"hints":[]},"rpc":{"ok":true},"extraServices":[],"lastError":"PRIVATE_PREVIEW","config":{"cli":{"path":"PRIVATE_PATH","exists":true,"valid":true}},"pluginVersionDrift":{"title":"PRIVATE_TITLE","model":"PRIVATE_MODEL"}}"#
}

private actor SequenceOpenClawRuntimeRevalidator: HermesRuntimeRevalidating {
    private var values: [Bool]
    init(_ values: [Bool]) { self.values = values }
    func validate(identity _: ProcessIdentity, port _: PortObservation) async -> Bool {
        values.isEmpty ? false : values.removeFirst()
    }
}

private struct DelayedOpenClawRuntimeRevalidator: HermesRuntimeRevalidating {
    let delay: Duration
    func validate(identity _: ProcessIdentity, port _: PortObservation) async -> Bool {
        try? await Task.sleep(for: delay)
        return true
    }
}

private final class BlockingOpenClawRuntimeRevalidator: HermesRuntimeRevalidating, @unchecked Sendable {
    private let lock = NSLock()
    private let delayMicroseconds: useconds_t
    private var calls = 0

    init(delayMicroseconds: useconds_t) { self.delayMicroseconds = delayMicroseconds }

    var callCount: Int { lock.withLock { calls } }

    func validate(identity _: ProcessIdentity, port _: PortObservation) async -> Bool {
        lock.withLock { calls += 1 }
        usleep(delayMicroseconds)
        return true
    }
}

private final class SpawnCountRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0
    var count: Int { lock.withLock { storage } }
    func record() { lock.withLock { storage += 1 } }
}

private actor RecordingCommandRunner: CommandRunning {
    private let result: Result<CommandResult, ErrorBox>
    private(set) var requests: [CommandRequest] = []

    init(stdout: String, exitCode: Int32 = 0) {
        result = .success(
            CommandResult(exitCode: exitCode, stdout: Data(stdout.utf8), stderr: Data("PRIVATE_STDERR".utf8))
        )
    }

    init(error: any Error) { result = .failure(ErrorBox(error)) }

    var requestCount: Int { requests.count }

    func run(_ request: CommandRequest) async throws -> CommandResult {
        requests.append(request)
        switch result {
        case .success(let value): return value
        case .failure(let error): throw error.value
        }
    }
}

private struct ErrorBox: Error, @unchecked Sendable {
    let value: any Error
    init(_ value: any Error) { self.value = value }
}

private struct AlwaysTrustedExecutable: ExecutableTrustChecking {
    func isTrustedDirectExecutable(_: String) -> Bool { true }
}

private struct FixedExecutableTrust: ExecutableTrustChecking {
    let trusted: Bool
    init(_ trusted: Bool) { self.trusted = trusted }
    func isTrustedDirectExecutable(_: String) -> Bool { trusted }
}

private extension AdapterProbeContext {
    static var openClaw: AdapterProbeContext { openClaw(executablePath: "/opt/agc/openclaw") }

    static func openClaw(executablePath: String) -> AdapterProbeContext {
        let observedAt = Date(timeIntervalSince1970: 1_000)
        let identity = ProcessIdentity(
            uid: 501,
            pid: 42,
            startedAt: Date(timeIntervalSince1970: 900),
            executablePath: executablePath
        )
        let processID = ResourceID("process:openclaw")
        return AdapterProbeContext(
            baseObservations: ObservationBatch(
                observedAt: observedAt,
                processes: [
                    ProcessObservation(
                        identity: identity,
                        resourceID: processID,
                        parentPID: 1,
                        commandName: "openclaw",
                        cpuPercent: 0,
                        residentBytes: 1,
                        workingDirectory: "/PRIVATE_PATH"
                    )
                ],
                ports: [
                    PortObservation(
                        transport: "tcp",
                        localAddress: "127.0.0.1",
                        port: 18789,
                        ownerProcessID: processID
                    )
                ],
                services: [
                    ServiceObservation(
                        label: "ai.openclaw.personal",
                        status: "running",
                        ownerPID: 42
                    )
                ],
                worktrees: [],
                identities: [],
                capabilityErrors: []
            ),
            observedAt: observedAt
        )
    }

    func replacing(
        ports: [PortObservation]? = nil,
        services: [ServiceObservation]? = nil
    ) -> AdapterProbeContext {
        AdapterProbeContext(
            baseObservations: ObservationBatch(
                observedAt: baseObservations.observedAt,
                processes: baseObservations.processes,
                ports: ports ?? baseObservations.ports,
                services: services ?? baseObservations.services,
                worktrees: baseObservations.worktrees,
                identities: baseObservations.identities,
                capabilityErrors: baseObservations.capabilityErrors
            ),
            observedAt: observedAt
        )
    }

    func replacingProcessUID(_ uid: UInt32) -> AdapterProbeContext {
        let process = baseObservations.processes[0]
        return AdapterProbeContext(
            baseObservations: ObservationBatch(
                observedAt: baseObservations.observedAt,
                processes: [
                    ProcessObservation(
                        identity: ProcessIdentity(
                            uid: uid,
                            pid: process.identity.pid,
                            startedAt: process.identity.startedAt,
                            executablePath: process.identity.executablePath
                        ),
                        resourceID: process.resourceID,
                        parentPID: process.parentPID,
                        commandName: process.commandName,
                        cpuPercent: process.cpuPercent,
                        residentBytes: process.residentBytes,
                        workingDirectory: process.workingDirectory
                    )
                ],
                ports: baseObservations.ports,
                services: baseObservations.services,
                worktrees: baseObservations.worktrees,
                identities: [],
                capabilityErrors: []
            ),
            observedAt: observedAt
        )
    }
}
