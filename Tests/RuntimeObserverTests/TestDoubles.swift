import Foundation
import GroundControlModel

@testable import RuntimeObserver
@testable import SystemSupport

enum FakeError: Error {
    case failed
    case timeout
}

struct CommandKey: Hashable {
    let executable: String
    let arguments: [String]
}

final class FakeCommandRunner: CommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var results: [CommandKey: Result<CommandResult, Error>]
    private var recordedRequests: [CommandRequest] = []

    init(results: [CommandKey: Result<CommandResult, Error>]) {
        self.results = results
    }

    var requests: [CommandRequest] {
        lock.withLock { recordedRequests }
    }

    func run(_ request: CommandRequest) async throws -> CommandResult {
        let result = lock.withLock { () -> Result<CommandResult, Error> in
            recordedRequests.append(request)
            return results[CommandKey(executable: request.executable, arguments: request.arguments)]
                ?? .failure(FakeError.failed)
        }
        return try result.get()
    }
}

enum LibProcRequestedField: Equatable {
    case bsdInfo
    case taskInfo
    case executablePath
    case workingDirectory
}

final class FakeLibProcReader: LibProcReading, @unchecked Sendable {
    private let lock = NSLock()
    private var currentRecords: [LibProcRecord]
    private var fields: [LibProcRequestedField] = []

    init(records: [LibProcRecord]) {
        currentRecords = records
    }

    var requestedFields: [LibProcRequestedField] {
        lock.withLock { fields }
    }

    func replace(records: [LibProcRecord]) {
        lock.withLock { currentRecords = records }
    }

    func readAll() throws -> [LibProcRecord] {
        lock.withLock {
            fields = [.bsdInfo, .taskInfo, .executablePath, .workingDirectory]
            return currentRecords
        }
    }
}

struct FakeProcessObserver: ProcessObserving {
    let result: Result<[ProcessObservation], Error>

    func scan() async throws -> [ProcessObservation] {
        try result.get()
    }

    static let oneCodex = FakeProcessObserver(result: .success([.codex]))
}

struct FakePortObserver: PortObserving {
    let result: Result<[PortObservation], Error>

    func scan(processes _: [ProcessObservation]) async throws -> [PortObservation] {
        try result.get()
    }

    static let empty = FakePortObserver(result: .success([]))
}

struct FailingPortObserver: PortObserving {
    func scan(processes _: [ProcessObservation]) async throws -> [PortObservation] {
        throw FakeError.timeout
    }

    static let timeout = FailingPortObserver()
}

struct FakeLaunchdObserver: LaunchdObserving {
    let result: Result<[ServiceObservation], Error>

    func scan() async throws -> [ServiceObservation] {
        try result.get()
    }

    static let empty = FakeLaunchdObserver(result: .success([]))
}

struct FakeWorktreeObserver: WorktreeObserving {
    let result: Result<[WorktreeObservation], Error>

    func scan(processes _: [ProcessObservation]) async throws -> [WorktreeObservation] {
        try result.get()
    }

    static let empty = FakeWorktreeObserver(result: .success([]))
}

extension ProcessObservation {
    static let codex = ProcessObservation(
        identity: ProcessIdentity(
            uid: 501,
            pid: 42,
            startedAt: Date(timeIntervalSince1970: 1_768_000_000.123_456),
            executablePath: "/usr/local/bin/codex"
        ),
        resourceID: ResourceID("process:codex"),
        parentPID: 1,
        commandName: "codex",
        cpuPercent: 0,
        residentBytes: 65_536,
        workingDirectory: "/Users/test/Project"
    )
}

extension CommandResult {
    static func success(_ stdout: String = "", stderr: String = "") -> CommandResult {
        CommandResult(
            exitCode: 0,
            stdout: Data(stdout.utf8),
            stderr: Data(stderr.utf8)
        )
    }
}
