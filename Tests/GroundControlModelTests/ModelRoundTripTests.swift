import XCTest

@testable import GroundControlModel

final class ModelRoundTripTests: XCTestCase {
    func testOperationResultStatusRoundTripsAndLegacySucceededPayloadStillDecodes() throws {
        let operation = PlannedOperation.terminate(
            identity: ProcessIdentity(
                uid: 501,
                pid: 42,
                startedAt: Date(timeIntervalSince1970: 10),
                executablePath: "/tmp/fixture"
            )
        )
        let skipped = OperationResult(
            operation: operation,
            status: .skipped,
            errorCode: "prior_operation_failed"
        )
        let encoded = try JSONEncoder.groundControl.encode(skipped)
        XCTAssertEqual(try JSONDecoder.groundControl.decode(OperationResult.self, from: encoded), skipped)
        XCTAssertTrue(String(decoding: encoded, as: UTF8.self).contains("\"status\":\"skipped\""))

        var legacyObject = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: JSONEncoder.groundControl.encode(
                    OperationResult(operation: operation, succeeded: false, errorCode: "failed")
                )
            ) as? [String: Any]
        )
        legacyObject.removeValue(forKey: "status")
        let legacyData = try JSONSerialization.data(withJSONObject: legacyObject, options: [.sortedKeys])
        let legacy = try JSONDecoder.groundControl.decode(OperationResult.self, from: legacyData)
        XCTAssertEqual(legacy.status, .failed)
        XCTAssertFalse(legacy.succeeded)

        var contradictory = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        contradictory["succeeded"] = true
        let contradictoryData = try JSONSerialization.data(
            withJSONObject: contradictory,
            options: [.sortedKeys]
        )
        XCTAssertThrowsError(
            try JSONDecoder.groundControl.decode(OperationResult.self, from: contradictoryData)
        )
    }

    func testAdapterMetadataInitializerNormalizesAndDecoderRejectsDuplicateKinds() throws {
        let available = AdapterSnapshotMetadata(
            kind: .codex,
            capability: .available,
            detectedVersion: "2"
        )
        let degraded = AdapterSnapshotMetadata(
            kind: .codex,
            capability: .degraded(reason: "z"),
            detectedVersion: "1"
        )
        let first = RuntimeSnapshot(
            id: SnapshotID("snapshot:duplicates"),
            observedAt: Date(timeIntervalSince1970: 1),
            runs: [], resources: [], edges: [], findings: [], capabilityErrors: [],
            adapterMetadata: [available, degraded]
        )
        let second = RuntimeSnapshot(
            id: SnapshotID("snapshot:duplicates"),
            observedAt: Date(timeIntervalSince1970: 1),
            runs: [], resources: [], edges: [], findings: [], capabilityErrors: [],
            adapterMetadata: [degraded, available]
        )
        XCTAssertEqual(first.adapterMetadata, second.adapterMetadata)
        XCTAssertEqual(first.adapterMetadata.count, 1)
        XCTAssertEqual(
            first.adapterMetadata[0].capability,
            .degraded(reason: "adapter_metadata_conflict")
        )
        XCTAssertNil(first.adapterMetadata[0].detectedVersion)

        let duplicateAvailable = RuntimeSnapshot(
            id: SnapshotID("snapshot:duplicate-available"),
            observedAt: Date(timeIntervalSince1970: 1),
            runs: [], resources: [], edges: [], findings: [], capabilityErrors: [],
            adapterMetadata: [available, available]
        )
        XCTAssertEqual(
            duplicateAvailable.adapterMetadata[0].capability,
            .degraded(reason: "adapter_metadata_conflict")
        )
        XCTAssertEqual(duplicateAvailable.adapterMetadata[0].detectedVersion, "2")

        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder.groundControl.encode(first))
                as? [String: Any]
        )
        let metadata = try XCTUnwrap(object["adapterMetadata"] as? [[String: Any]])
        object["adapterMetadata"] = metadata + metadata
        let duplicateData = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        XCTAssertThrowsError(try JSONDecoder.groundControl.decode(RuntimeSnapshot.self, from: duplicateData))
    }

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

    func testAdapterMetadataIsSortedAndOldSchemaVersionOneSnapshotsDefaultToEmpty() throws {
        let snapshot = RuntimeSnapshot(
            id: SnapshotID("snapshot:adapters"),
            observedAt: Date(timeIntervalSince1970: 10),
            runs: [],
            resources: [],
            edges: [],
            findings: [],
            capabilityErrors: [],
            adapterMetadata: [
                AdapterSnapshotMetadata(
                    kind: .openClaw,
                    capability: .available,
                    detectedVersion: "2026.7.16"
                ),
                AdapterSnapshotMetadata(
                    kind: .codex,
                    capability: .unavailable(reason: "codex_control_socket_not_present"),
                    detectedVersion: nil
                ),
            ]
        )

        XCTAssertEqual(snapshot.adapterMetadata.map(\.kind), [.codex, .openClaw])
        let encoded = try JSONEncoder.groundControl.encode(snapshot)
        XCTAssertEqual(
            try JSONDecoder.groundControl.decode(RuntimeSnapshot.self, from: encoded), snapshot)

        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        object.removeValue(forKey: "adapterMetadata")
        let legacy = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        let decodedLegacy = try JSONDecoder.groundControl.decode(RuntimeSnapshot.self, from: legacy)
        XCTAssertEqual(decodedLegacy.adapterMetadata, [])
        XCTAssertEqual(decodedLegacy.schemaVersion, 1)
    }
}
