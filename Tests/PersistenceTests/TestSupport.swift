import CSQLite
import Foundation
import GroundControlModel
import Persistence
import SystemSupport
import XCTest

enum PersistenceFixtures {
    static let now = Date(timeIntervalSince1970: 4_000_000)

    static func paths(_ name: String = #function) throws -> GroundControlPaths {
        _ = name
        let root = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("agc-p-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let runtime = root.appendingPathComponent("runtime", isDirectory: true)
        return try GroundControlPaths(
            databaseURL: root.appendingPathComponent("ground-control.sqlite3"),
            runtimeDirectoryURL: runtime,
            socketURL: runtime.appendingPathComponent("agentd.sock"),
            demoRegistryURL:
                root
                .appendingPathComponent("demo", isDirectory: true)
                .appendingPathComponent("registry.json")
        )
    }

    static func snapshot(
        id: String = "snapshot:eligible",
        observedAt: Date = now,
        rootPath: String = "/repo"
    ) -> RuntimeSnapshot {
        let processID = ResourceID("process:fixture")
        let runID = RunID("generic:fixture")
        let findingID = FindingID("finding:eligible")
        let process = ProcessResource(
            id: processID,
            identity: ProcessIdentity(
                uid: 501,
                pid: 42,
                startedAt: Date(timeIntervalSince1970: 3_999_000),
                executablePath: "/usr/bin/fixture"
            ),
            parentPID: 1,
            commandName: "fixture",
            cpuPercent: 1.25,
            residentBytes: 4_096,
            workingDirectory: rootPath
        )
        let worktree = WorktreeResource(
            id: ResourceID("worktree:fixture"),
            rootPath: rootPath,
            isDirty: false
        )
        let evidence = EvidenceReference(
            source: "fixture",
            key: "eligible",
            confidence: .verified,
            observedAt: observedAt
        )
        let finding = Finding(
            id: findingID,
            kind: .orphanProcessTree,
            severity: .warning,
            actionability: .eligible,
            runIDs: [runID],
            resourceIDs: [processID],
            ruleVersion: "orphan/v1",
            evidence: [evidence],
            firstObservedAt: observedAt,
            lastObservedAt: observedAt,
            dismissed: false
        )
        let run = AgentRun(
            id: runID,
            agentKind: .generic,
            externalID: "fixture",
            displayName: "Fixture",
            lifecycle: .ended,
            state: .orphaned,
            startedAt: process.identity.startedAt,
            lastObservedAt: observedAt,
            workingDirectory: rootPath,
            resourceIDs: [processID, worktree.id],
            findingIDs: [findingID],
            capability: .available
        )
        return RuntimeSnapshot(
            id: SnapshotID(id),
            observedAt: observedAt,
            runs: [run],
            resources: [.process(process), .worktree(worktree)],
            edges: [
                OwnershipEdge(
                    runID: runID,
                    resourceID: processID,
                    kind: "ownedBy",
                    confidence: .verified,
                    evidence: [evidence]
                )
            ],
            findings: [finding],
            capabilityErrors: []
        )
    }

    static func envelope(
        id: String = "plan:fixture",
        createdAt: Date = now,
        confirmationToken: String? = "single-use-confirmation-token"
    ) -> PlanEnvelope {
        PlanEnvelope(
            plan: ActionPlan(
                id: ActionPlanID(id),
                snapshotID: SnapshotID("snapshot:eligible"),
                findingID: FindingID("finding:eligible"),
                createdAt: createdAt,
                expiresAt: createdAt.addingTimeInterval(30),
                operations: [
                    .terminate(
                        identity: ProcessIdentity(
                            uid: 501,
                            pid: 42,
                            startedAt: Date(timeIntervalSince1970: 3_999_000),
                            executablePath: "/usr/bin/fixture"
                        ))
                ],
                blockers: [],
                affectedRunIDs: [RunID("generic:fixture")],
                affectedResourceIDs: [ResourceID("process:fixture")]
            ),
            confirmationToken: confirmationToken
        )
    }

    static func receipt(
        id: String = "receipt:fixture",
        createdAt: Date = now
    ) -> ActionReceipt {
        ActionReceipt(
            id: ActionReceiptID(id),
            planID: ActionPlanID("plan:fixture"),
            findingID: FindingID("finding:eligible"),
            createdAt: createdAt,
            outcome: .succeeded,
            preconditionResults: [],
            operationResults: [],
            postActionSnapshotID: SnapshotID("snapshot:post")
        )
    }

    static func poisonedSnapshotData() throws -> Data {
        let canonical = try JSONEncoder.groundControl.encode(snapshot())
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: canonical) as? [String: Any]
        )
        let poison: [String: String] = [
            "prompt": "AGC_POISON_PROMPT_VALUE",
            "reasoning": "AGC_POISON_REASONING_VALUE",
            "transcript": "AGC_POISON_TRANSCRIPT_VALUE",
            "message": "AGC_POISON_MESSAGE_VALUE",
            "history": "AGC_POISON_HISTORY_VALUE",
            "content": "AGC_POISON_CONTENT_VALUE",
            "toolOutput": "AGC_POISON_TOOL_OUTPUT_VALUE",
            "tokenUsage": "AGC_POISON_TOKEN_USAGE_VALUE",
            "secret": "AGC_POISON_SECRET_VALUE",
            "apiKey": "AGC_POISON_API_KEY_VALUE",
            "api_key": "AGC_POISON_API_KEY_UNDERSCORE_VALUE",
            "environment": "AGC_POISON_ENVIRONMENT_VALUE",
        ]
        for (key, value) in poison {
            object[key] = value
        }
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }
}

enum SQLiteProbe {
    static func execute(_ url: URL, _ sql: String) throws {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
            let handle
        else {
            throw ProbeError.open
        }
        defer { sqlite3_close(handle) }
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
            throw ProbeError.execute
        }
    }

    static func int(_ url: URL, _ sql: String) throws -> Int {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
            let handle
        else {
            throw ProbeError.open
        }
        defer { sqlite3_close(handle) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK,
            let statement
        else {
            throw ProbeError.prepare
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw ProbeError.step }
        return Int(sqlite3_column_int64(statement, 0))
    }

    static func texts(_ url: URL, _ sql: String) throws -> [String] {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
            let handle
        else {
            throw ProbeError.open
        }
        defer { sqlite3_close(handle) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK,
            let statement
        else {
            throw ProbeError.prepare
        }
        defer { sqlite3_finalize(statement) }
        var values: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let bytes = sqlite3_column_text(statement, 0) else { continue }
            values.append(String(cString: bytes))
        }
        return values
    }

    static func blob(_ url: URL, _ sql: String) throws -> Data {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
            let handle
        else {
            throw ProbeError.open
        }
        defer { sqlite3_close(handle) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK,
            let statement
        else {
            throw ProbeError.prepare
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw ProbeError.step }
        let count = Int(sqlite3_column_bytes(statement, 0))
        guard count == 0 || sqlite3_column_blob(statement, 0) != nil else {
            throw ProbeError.step
        }
        return Data(bytes: sqlite3_column_blob(statement, 0), count: count)
    }

    enum ProbeError: Error {
        case open, execute, prepare, step
    }
}

func XCTAssertPersistenceError<T>(
    _ expression: @autoclosure () throws -> T,
    _ expected: PersistenceError,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    XCTAssertThrowsError(try expression(), file: file, line: line) { error in
        XCTAssertEqual(error as? PersistenceError, expected, file: file, line: line)
    }
}
