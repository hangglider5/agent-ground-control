import Foundation
import XCTest

@testable import GroundControlModel
@testable import RuntimeObserver
@testable import SystemSupport

final class ProcessObserverTests: XCTestCase {
    func testProductionReaderRejectsNoncandidateCommandsBeforeDetailedProcReads() throws {
        let reader = DarwinLibProcReader(candidateExecutableBasenames: [
            "agc-command-that-cannot-exist-\(UUID().uuidString.lowercased())"
        ])

        let records = try reader.readAll()

        XCTAssertTrue(records.isEmpty)
        XCTAssertGreaterThan(reader.lastPathReadCount, 0)
        XCTAssertEqual(reader.lastBSDReadCount, 0)
        XCTAssertEqual(reader.lastDetailedReadCount, 0)
    }

    func testExecutableBasenameExtractionIsPureAndDoesNotResolveFilesystemPaths() {
        XCTAssertEqual(DarwinLibProcReader.executableBasename("/usr/local/bin/codex"), "codex")
        XCTAssertEqual(DarwinLibProcReader.executableBasename("/tmp/missing/agent-browser"), "agent-browser")
        XCTAssertEqual(DarwinLibProcReader.executableBasename("node"), "node")
        XCTAssertEqual(DarwinLibProcReader.executableBasename("/"), "")
        XCTAssertEqual(DarwinLibProcReader.executableBasename("/usr/local/bin/codex/"), "codex")
        XCTAssertEqual(DarwinLibProcReader.executableBasename("//usr//local///bin///node//"), "node")
    }

    func testReusableExecutablePathBufferDecodesCurrentCStringWithoutOldTail() {
        var buffer = [CChar](repeating: 0, count: 64)
        writeCString("/previously/longer/path", to: &buffer)
        XCTAssertEqual(DarwinLibProcReader.decodeExecutablePath(buffer), "/previously/longer/path")

        DarwinLibProcReader.prepareExecutablePathBuffer(&buffer)
        XCTAssertEqual(DarwinLibProcReader.decodeExecutablePath(buffer), "")

        writeCString("/tmp/codex", to: &buffer)
        XCTAssertEqual(DarwinLibProcReader.decodeExecutablePath(buffer), "/tmp/codex")
    }

    func testProductionCandidateFilterCoversSupportedAgentsAndDemoChildren() async throws {
        let expected = [
            "agent-browser", "agent-fixture", "chrome", "chromium", "codex", "hermes", "node",
            "openclaw", "python",
        ]
        XCTAssertEqual(ProcessObserver.productionCandidateBasenames, Set(expected))
        let records =
            expected.enumerated().map { index, basename in
                LibProcRecord(
                    uid: 501,
                    pid: Int32(100 + index),
                    parentPID: basename == "agent-browser" ? 101 : 1,
                    startSeconds: 1_768_000_000,
                    startMicroseconds: UInt64(index),
                    executablePath: "/fixture/\(basename)",
                    commandName: basename,
                    residentBytes: 65_536,
                    userNanos: 0,
                    systemNanos: 0,
                    workingDirectory: "/Users/test/Project"
                )
            } + [record(pid: 999, executable: "/fixture/unrelated")]

        let rows = try await ProcessObserver(reader: FakeLibProcReader(records: records)).scan()

        XCTAssertEqual(rows.map(\.commandName), expected)
        XCTAssertEqual(rows.first { $0.commandName == "agent-browser" }?.parentPID, 101)
        XCTAssertFalse(rows.contains { $0.identity.pid == 999 })
    }

    func testProcessObserverUsesMicrosecondStartTimeAndNeverReadsArguments() async throws {
        let reader = FakeLibProcReader(records: [
            .init(
                uid: 501,
                pid: 42,
                parentPID: 1,
                startSeconds: 1_768_000_000,
                startMicroseconds: 123_456,
                executablePath: "/usr/local/bin/codex",
                commandName: "codex",
                residentBytes: 65_536,
                userNanos: 10,
                systemNanos: 4,
                workingDirectory: "/Users/test/Project"
            )
        ])
        let rows = try await ProcessObserver(reader: reader).scan()
        XCTAssertEqual(
            rows[0].identity.startedAt.timeIntervalSince1970,
            1_768_000_000.123_456,
            accuracy: 0.000_001
        )
        XCTAssertEqual(rows[0].identity.pid, 42)
        XCTAssertEqual(rows[0].commandName, "codex")
        XCTAssertEqual(
            rows[0].resourceID.rawValue,
            "process:38761ded0929e68753c94189aed9b1c4d369ae46071f08a397514aaf346d9ac0"
        )
        XCTAssertEqual(
            reader.requestedFields,
            [.bsdInfo, .taskInfo, .executablePath, .workingDirectory]
        )
    }

    func testProcessObserverMatchesOnlyKnownExecutableBasenames() async throws {
        let reader = FakeLibProcReader(records: [
            record(pid: 42, executable: "/usr/local/bin/codex"),
            record(pid: 43, executable: "/tmp/random-codex-helper"),
            record(pid: 44, executable: "/usr/local/bin/node"),
        ])

        let rows = try await ProcessObserver(reader: reader).scan()

        XCTAssertEqual(rows.map(\.identity.pid), [42, 44])
    }

    func testProcessObserverComputesCPUFromCounterDeltaAndElapsedWallTime() async throws {
        let clock = TestClock(now: Date(timeIntervalSince1970: 100))
        let reader = FakeLibProcReader(records: [record(pid: 42, executable: "/usr/bin/codex")])
        let observer = ProcessObserver(reader: reader, clock: clock)

        let first = try await observer.scan()
        XCTAssertEqual(first[0].cpuPercent, 0)

        reader.replace(records: [
            record(
                pid: 42,
                executable: "/usr/bin/codex",
                userNanos: 500_000_000,
                systemNanos: 500_000_000
            )
        ])
        clock.advance(by: .seconds(2))
        let second = try await observer.scan()

        XCTAssertEqual(second[0].cpuPercent, 50, accuracy: 0.000_001)
        XCTAssertEqual(first[0].resourceID, second[0].resourceID)
    }

    func testProcessObserverCachesResourceIDOnlyForUnchangedIdentity() async throws {
        let clock = TestClock(now: Date(timeIntervalSince1970: 100))
        let reader = FakeLibProcReader(records: [record(pid: 42, executable: "/usr/bin/codex")])
        let factory = ResourceIDFactorySpy()
        let observer = ProcessObserver(
            reader: reader,
            clock: clock,
            resourceIDFactory: factory.make
        )

        let first = try await observer.scan()
        clock.advance(by: .seconds(1))
        let second = try await observer.scan()

        XCTAssertEqual(factory.callCount, 1)
        XCTAssertEqual(first[0].resourceID, second[0].resourceID)
    }

    func testProcessObserverRehashesChangedIdentityAndEvictsAbsentIdentity() async throws {
        let clock = TestClock(now: Date(timeIntervalSince1970: 100))
        let reader = FakeLibProcReader(records: [record(pid: 42, executable: "/usr/bin/codex")])
        let factory = ResourceIDFactorySpy()
        let observer = ProcessObserver(
            reader: reader,
            clock: clock,
            resourceIDFactory: factory.make
        )

        let first = try await observer.scan()
        reader.replace(records: [
            LibProcRecord(
                uid: 501,
                pid: 42,
                parentPID: 1,
                startSeconds: 1_768_000_001,
                startMicroseconds: 123_456,
                executablePath: "/usr/bin/codex",
                commandName: "codex",
                residentBytes: 65_536,
                userNanos: 0,
                systemNanos: 0,
                workingDirectory: "/Users/test/Project"
            )
        ])
        clock.advance(by: .seconds(1))
        let changed = try await observer.scan()

        reader.replace(records: [])
        clock.advance(by: .seconds(1))
        _ = try await observer.scan()
        reader.replace(records: [record(pid: 42, executable: "/usr/bin/codex")])
        clock.advance(by: .seconds(1))
        let reappeared = try await observer.scan()

        XCTAssertEqual(factory.callCount, 3)
        XCTAssertNotEqual(first[0].resourceID, changed[0].resourceID)
        XCTAssertNotEqual(changed[0].resourceID, reappeared[0].resourceID)
    }

    private func record(
        pid: Int32,
        executable: String,
        userNanos: UInt64 = 0,
        systemNanos: UInt64 = 0
    ) -> LibProcRecord {
        LibProcRecord(
            uid: 501,
            pid: pid,
            parentPID: 1,
            startSeconds: 1_768_000_000,
            startMicroseconds: 123_456,
            executablePath: executable,
            commandName: URL(fileURLWithPath: executable).lastPathComponent,
            residentBytes: 65_536,
            userNanos: userNanos,
            systemNanos: systemNanos,
            workingDirectory: "/Users/test/Project"
        )
    }

    private func writeCString(_ string: String, to buffer: inout [CChar]) {
        let bytes = Array(string.utf8) + [0]
        for (index, byte) in bytes.enumerated() {
            buffer[index] = CChar(bitPattern: byte)
        }
    }
}

private final class ResourceIDFactorySpy: @unchecked Sendable {
    private let lock = NSLock()
    private var nextID = 0

    var callCount: Int {
        lock.withLock { nextID }
    }

    func make(_ identity: ProcessIdentity) -> ResourceID {
        let identifier = lock.withLock { () -> Int in
            nextID += 1
            return nextID
        }
        return ResourceID("test:\(identity.stableKey):\(identifier)")
    }
}
