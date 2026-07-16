import XCTest

@testable import GroundControlModel

final class ModelRoundTripTests: XCTestCase {
    func testSnapshotRoundTripsWithoutTranscriptFields() throws {
        let process = ProcessResource(
            id: ResourceID("process:501:42:2026-07-15T07:00:00Z"),
            identity: ProcessIdentity(
                uid: 501,
                pid: 42,
                startedAt: Date(timeIntervalSince1970: 1_768_000_000.123_456),
                executablePath: "/usr/local/bin/codex"
            ),
            parentPID: 1,
            commandName: "codex",
            cpuPercent: 1.5,
            residentBytes: 64_000_000,
            workingDirectory: "/Users/test/Project"
        )
        let run = AgentRun(
            id: RunID("codex:thr_123"),
            agentKind: .codex,
            externalID: "thr_123",
            displayName: "Codex · Project",
            lifecycle: .ended,
            state: .active,
            startedAt: process.identity.startedAt,
            lastObservedAt: process.identity.startedAt,
            workingDirectory: process.workingDirectory,
            resourceIDs: [process.id],
            findingIDs: [],
            capability: .available
        )
        let snapshot = RuntimeSnapshot(
            id: SnapshotID("snapshot_1"),
            observedAt: process.identity.startedAt,
            runs: [run],
            resources: [.process(process)],
            edges: [],
            findings: [],
            capabilityErrors: []
        )

        let data = try JSONEncoder.groundControl.encode(snapshot)
        let decoded = try JSONDecoder.groundControl.decode(RuntimeSnapshot.self, from: data)
        XCTAssertEqual(decoded, snapshot)
        XCTAssertEqual(decoded.runs[0].lifecycle, .ended)
        XCTAssertEqual(decoded.runs[0].state, .active)
        XCTAssertEqual(
            decoded.runs[0].startedAt!.timeIntervalSince1970,
            1_768_000_000.123_456,
            accuracy: 0.000_001
        )
        let json = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(json.contains("prompt"))
        XCTAssertFalse(json.contains("messageHistory"))
        XCTAssertFalse(json.contains("environment"))
    }

    func testPIDReuseChangesStableProcessIdentity() {
        let first = ProcessIdentity(
            uid: 501,
            pid: 42,
            startedAt: Date(timeIntervalSince1970: 10),
            executablePath: "/bin/a"
        )
        let reused = ProcessIdentity(
            uid: 501,
            pid: 42,
            startedAt: Date(timeIntervalSince1970: 20),
            executablePath: "/bin/b"
        )
        XCTAssertNotEqual(first.stableKey, reused.stableKey)
    }

    func testAgentControlWireContractBindsFullExecutableIdentity() throws {
        let identity = ProcessIdentity(
            uid: 501,
            pid: 44,
            startedAt: Date(timeIntervalSince1970: 12.25),
            executablePath: "/opt/homebrew/bin/openclaw"
        )
        let operation = PlannedOperation.agentControl(
            agent: .openClaw,
            action: "gateway_stop",
            profile: "personal",
            executableIdentity: identity
        )

        let data = try JSONEncoder.groundControl.encode(operation)
        let decoded = try JSONDecoder.groundControl.decode(PlannedOperation.self, from: data)
        let json = String(decoding: data, as: UTF8.self)

        XCTAssertEqual(decoded, operation)
        XCTAssertTrue(json.contains("/opt/homebrew/bin/openclaw"))
        XCTAssertTrue(json.contains("executableIdentity"))
    }
}
