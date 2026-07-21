import CSQLite
import Darwin
import Foundation
import GroundControlModel
import SystemSupport
import XCTest

@testable import Persistence

enum PersistenceFixtures {
    static let now = Date(timeIntervalSince1970: 4_000_000)

    static func paths(_ name: String = #function) throws -> GroundControlPaths {
        _ = name
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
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
        createdAt: Date = now,
        outcome: ActionOutcome = .succeeded,
        errorCode: String? = nil
    ) -> ActionReceipt {
        ActionReceipt(
            id: ActionReceiptID(id),
            planID: ActionPlanID("plan:fixture"),
            findingID: FindingID("finding:eligible"),
            createdAt: createdAt,
            outcome: outcome,
            preconditionResults: [],
            operationResults: errorCode.map {
                [
                    OperationResult(
                        operation: .terminate(
                            identity: ProcessIdentity(
                                uid: 501,
                                pid: 42,
                                startedAt: Date(timeIntervalSince1970: 3_999_000),
                                executablePath: "/usr/bin/fixture"
                            )),
                        succeeded: false,
                        errorCode: $0
                    )
                ]
            } ?? [],
            postActionSnapshotID: SnapshotID("snapshot:post")
        )
    }

    static func snapshotWithCapabilityMessage(_ message: String) -> RuntimeSnapshot {
        let value = snapshot()
        return RuntimeSnapshot(
            id: value.id,
            observedAt: value.observedAt,
            runs: value.runs,
            resources: value.resources,
            edges: value.edges,
            findings: value.findings,
            capabilityErrors: [
                CapabilityError(capability: "adapter", code: "rejected", message: message)
            ]
        )
    }

    static func envelopeWithBlocker(
        _ message: String,
        evidenceKey: String = "safe"
    ) -> PlanEnvelope {
        let value = envelope(confirmationToken: "safe-token")
        return PlanEnvelope(
            plan: ActionPlan(
                id: value.plan.id,
                snapshotID: value.plan.snapshotID,
                findingID: value.plan.findingID,
                createdAt: value.plan.createdAt,
                expiresAt: value.plan.expiresAt,
                operations: value.plan.operations,
                blockers: [
                    PlanBlocker(
                        code: .capabilityUnavailable,
                        message: message,
                        evidence: [
                            EvidenceReference(
                                source: "fixture",
                                key: evidenceKey,
                                confidence: .verified,
                                observedAt: now
                            )
                        ]
                    )
                ],
                affectedRunIDs: value.plan.affectedRunIDs,
                affectedResourceIDs: value.plan.affectedResourceIDs
            ),
            confirmationToken: value.confirmationToken
        )
    }

    static func snapshotWithCapabilityReason(_ reason: String) -> RuntimeSnapshot {
        let value = snapshot()
        let run = value.runs[0]
        let replaced = AgentRun(
            id: run.id,
            agentKind: run.agentKind,
            externalID: run.externalID,
            displayName: run.displayName,
            lifecycle: run.lifecycle,
            state: run.state,
            startedAt: run.startedAt,
            lastObservedAt: run.lastObservedAt,
            workingDirectory: run.workingDirectory,
            resourceIDs: run.resourceIDs,
            findingIDs: run.findingIDs,
            capability: .degraded(reason: reason)
        )
        return RuntimeSnapshot(
            id: value.id,
            observedAt: value.observedAt,
            runs: [replaced],
            resources: value.resources,
            edges: value.edges,
            findings: value.findings,
            capabilityErrors: value.capabilityErrors
        )
    }
}

class PersistenceTestCase: XCTestCase {
    private var temporaryRoots: [URL] = []

    func makePaths(_ name: String = #function) throws -> GroundControlPaths {
        let paths = try PersistenceFixtures.paths(name)
        temporaryRoots.append(paths.databaseURL.deletingLastPathComponent())
        return paths
    }

    override func tearDown() {
        for root in temporaryRoots {
            try? FileManager.default.removeItem(at: root)
        }
        temporaryRoots.removeAll()
        super.tearDown()
    }
}

struct FileArtifactSnapshot: Equatable {
    let data: Data
    let mode: mode_t
    let uid: uid_t
    let gid: gid_t
    let size: off_t
    let inode: ino_t
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int

    init(url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw ArtifactError.stat }
        data = try Data(contentsOf: url)
        mode = info.st_mode & 0o777
        uid = info.st_uid
        gid = info.st_gid
        size = info.st_size
        inode = info.st_ino
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanoseconds = info.st_mtimespec.tv_nsec
    }

    enum ArtifactError: Error {
        case stat
    }
}

struct DirectoryArtifactSnapshot: Equatable {
    let mode: mode_t
    let uid: uid_t
    let gid: gid_t
    let size: off_t
    let inode: ino_t
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int

    init(url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw FileArtifactSnapshot.ArtifactError.stat
        }
        mode = info.st_mode & 0o777
        uid = info.st_uid
        gid = info.st_gid
        size = info.st_size
        inode = info.st_ino
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanoseconds = info.st_mtimespec.tv_nsec
    }
}

final class OneShotResetCleanupFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var shouldFail = true

    func handle(_ phase: ResetPhase) throws {
        guard phase == .beforeQuarantineCleanup else { return }
        let fail = lock.withLock {
            defer { shouldFail = false }
            return shouldFail
        }
        if fail { throw Failure.expected }
    }

    private enum Failure: Error {
        case expected
    }
}

func artifactSnapshots(_ urls: [URL]) throws -> [String: FileArtifactSnapshot] {
    try Dictionary(
        uniqueKeysWithValues: urls.map { ($0.lastPathComponent, try FileArtifactSnapshot(url: $0)) }
    )
}

func posixMode(_ url: URL) throws -> mode_t {
    var info = stat()
    guard lstat(url.path, &info) == 0 else { throw FileArtifactSnapshot.ArtifactError.stat }
    return info.st_mode & 0o777
}

final class CountingClock: Clock, @unchecked Sendable {
    private let lock = NSLock()
    private let value: Date
    private var count = 0

    init(now: Date) {
        value = now
    }

    var now: Date {
        lock.withLock {
            count += 1
            return value
        }
    }

    var readCount: Int {
        lock.withLock { count }
    }

    func sleep(for duration: Duration) async throws {
        _ = duration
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

    static func double(_ url: URL, _ sql: String) throws -> Double {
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
        return sqlite3_column_double(statement, 0)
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

func XCTAssertPersistenceErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    _ expected: PersistenceError,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        _ = try await expression()
        XCTFail("Expected persistence error", file: file, line: line)
    } catch {
        XCTAssertEqual(error as? PersistenceError, expected, file: file, line: line)
    }
}
