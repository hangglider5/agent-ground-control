import Foundation
import GroundControlModel
import XCTest

@testable import DemoLab
@testable import SystemSupport

final class DemoControllerTests: XCTestCase {
    func testStartAllAtomicallyBuildsCompleteFourScenarioSuite() async throws {
        let fixture = try FixtureHarness()
        defer { fixture.remove() }
        let roots = (101...105).map { fixture.identity(pid: Int32($0)) }
        let children = (106...108).map { fixture.browserIdentity(pid: Int32($0)) }
        let identities = roots + children
        let processes = FakeDemoProcessController()
        let controller = fixture.controller(
            launcher: FakeDemoFixtureLauncher(
                identities: roots,
                childIdentities: children,
                processes: processes
            ),
            processes: processes
        )

        let registry = try await controller.startAll()

        XCTAssertEqual(registry.runs.count, 5)
        XCTAssertEqual(
            Set(registry.runs.map { $0.runID.rawValue.split(separator: ":")[1] }),
            Set(DemoScenarioID.allCases.map { Substring($0.rawValue) })
        )
        XCTAssertEqual(
            Set(registry.runs.flatMap { $0.fixtureProcessIdentities }),
            Set(identities)
        )
        XCTAssertTrue(identities.allSatisfy(processes.isLive))
    }

    func testStartAllRollsBackEveryFixtureAndOwnedArtifactAfterLateLaunchFailure() async throws {
        let fixture = try FixtureHarness()
        defer { fixture.remove() }
        let roots = (111...115).map { fixture.identity(pid: Int32($0)) }
        let children = (116...118).map { fixture.browserIdentity(pid: Int32($0)) }
        let identities = roots + children
        let processes = FakeDemoProcessController()
        let controller = fixture.controller(
            launcher: FakeDemoFixtureLauncher(
                identities: roots,
                childIdentities: children,
                failAtLaunch: 5,
                processes: processes
            ),
            processes: processes
        )

        do {
            _ = try await controller.startAll()
            XCTFail("Expected late suite launch failure")
        } catch FakeDemoControllerError.spawnFailed {
        }

        XCTAssertFalse(identities.contains(where: processes.isLive))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.paths.demoDirectoryURL.path))
    }

    func testReconstructedControllerStopsRegistryOwnedSuiteAndRemovesOwnedRoot() async throws {
        let fixture = try FixtureHarness()
        defer { fixture.remove() }
        let identity = fixture.identity(pid: 121)
        let child = fixture.browserIdentity(pid: 122)
        let processes = FakeDemoProcessController()
        let first = fixture.controller(
            launcher: FakeDemoFixtureLauncher(
                identities: [identity],
                childIdentities: [child],
                processes: processes
            ),
            processes: processes
        )
        _ = try await first.start(.adapterTimeout)
        let reconstructed = fixture.controller(
            launcher: FakeDemoFixtureLauncher(),
            processes: processes
        )

        let reconstructedStatus = try await reconstructed.status()
        XCTAssertEqual(reconstructedStatus.runs.count, 1)
        try await reconstructed.stop()

        XCTAssertFalse(processes.isLive(identity))
        XCTAssertFalse(processes.isLive(child))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.paths.demoDirectoryURL.path))
    }

    func testStatusAndStopAreSafeWhenDemoHasNeverStarted() async throws {
        let fixture = try FixtureHarness()
        defer { fixture.remove() }
        let controller = fixture.controller()

        let status = try await controller.status()
        XCTAssertEqual(status, DemoRegistry())
        try await controller.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.paths.demoDirectoryURL.path))
    }

    func testStopRejectsSymlinkedOrNonOwnedDemoRootsWithoutTouchingTargets() async throws {
        let fixture = try FixtureHarness()
        defer { fixture.remove() }
        let outside = fixture.root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let sentinel = outside.appendingPathComponent("sentinel")
        try Data("keep".utf8).write(to: sentinel)
        try FileManager.default.createDirectory(
            at: fixture.paths.demoDirectoryURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        XCTAssertEqual(
            symlink(outside.path, fixture.paths.demoDirectoryURL.path),
            0
        )

        do {
            try await fixture.controller().stop()
            XCTFail("Expected symlinked root rejection")
        } catch DemoControllerError.untrustedDemoDirectory {
        }

        XCTAssertEqual(try Data(contentsOf: sentinel), Data("keep".utf8))
    }

    func testStartRollsBackFirstFixtureWhenSecondSpawnFails() async throws {
        let fixture = try FixtureHarness()
        defer { fixture.remove() }
        let firstIdentity = fixture.identity(pid: 41)
        let processes = FakeDemoProcessController(live: [firstIdentity])
        let launcher = FakeDemoFixtureLauncher(
            identities: [firstIdentity],
            failAtLaunch: 2,
            processes: processes,
            registersIdentities: false
        )
        let controller = DemoController(
            paths: fixture.paths,
            fixtureLauncher: launcher,
            processController: processes,
            portAllocator: FakeDemoPortAllocator(port: 49_321),
            runner: SuccessfulDemoCommandRunner(),
            clock: SystemClock(),
            fixtureExecutableURL: URL(fileURLWithPath: "/private/tmp/agent-fixture"),
            identityMatches: { _ in true }
        )

        do {
            _ = try await controller.start(.portConflict)
            XCTFail("Expected second spawn to fail")
        } catch FakeDemoControllerError.spawnFailed {
        }

        XCTAssertFalse(processes.isLive(firstIdentity))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.paths.demoDirectoryURL.path))
    }

    func testStopPreservesRegistryWhenMatchingFixtureDoesNotExit() async throws {
        let fixture = try FixtureHarness()
        defer { fixture.remove() }
        let identity = fixture.identity(pid: 42)
        let processes = FakeDemoProcessController(live: [identity], ignoresTermination: true)
        try fixture.prepareOwnedDirectory()
        try DemoRegistryStore(url: fixture.paths.demoRegistryURL).write(
            DemoRegistry(runs: [
                DemoRegistryRun(
                    runID: RunID("demo:retained"),
                    fixtureProcessIdentities: [identity],
                    intendedLifecycle: .live
                )
            ]))
        let clock = TestClock(now: Date(timeIntervalSince1970: 100))
        let controller = DemoController(
            paths: fixture.paths,
            fixtureLauncher: FakeDemoFixtureLauncher(),
            processController: processes,
            portAllocator: FakeDemoPortAllocator(port: 49_321),
            runner: FakeCommandRunner(results: [:]),
            clock: clock,
            fixtureExecutableURL: URL(fileURLWithPath: "/private/tmp/agent-fixture"),
            identityMatches: { _ in true }
        )

        let stop = Task { try await controller.stop() }
        await advance(clock, seconds: 4)

        do {
            try await stop.value
            XCTFail("Expected termination timeout")
        } catch DemoControllerError.fixtureTerminationTimedOut {
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.paths.demoRegistryURL.path))
        XCTAssertEqual(try DemoRegistryStore(url: fixture.paths.demoRegistryURL).read().runs.count, 1)
        XCTAssertTrue(processes.isLive(identity))
    }

    func testRegistrationTimeoutUsesInjectedClockAndRollsBackFixture() async throws {
        let fixture = try FixtureHarness()
        defer { fixture.remove() }
        let identity = fixture.identity(pid: 43)
        let processes = FakeDemoProcessController(live: [identity])
        let launcher = FakeDemoFixtureLauncher(
            identities: [identity],
            processes: processes
        )
        let clock = TestClock(now: Date(timeIntervalSince1970: 100))
        let controller = DemoController(
            paths: fixture.paths,
            fixtureLauncher: launcher,
            processController: processes,
            portAllocator: FakeDemoPortAllocator(port: 49_321),
            runner: FakeCommandRunner(results: [:]),
            clock: clock,
            fixtureExecutableURL: URL(fileURLWithPath: "/private/tmp/agent-fixture"),
            identityMatches: { _ in true }
        )
        let wallStart = Date()

        let start = Task { try await controller.start(.adapterTimeout) }
        await advance(clock, seconds: 12)

        do {
            _ = try await start.value
            XCTFail("Expected registration timeout")
        } catch DemoControllerError.fixtureRegistrationTimedOut {
        }
        XCTAssertLessThan(Date().timeIntervalSince(wallStart), 0.5)
        XCTAssertFalse(processes.isLive(identity))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.paths.demoDirectoryURL.path))
    }

    private func advance(_ clock: TestClock, seconds: Int) async {
        for _ in 0..<(seconds * 10) {
            clock.advance(by: .milliseconds(100))
            try? await ContinuousClock().sleep(for: .microseconds(250))
        }
    }
}

private struct SuccessfulDemoCommandRunner: CommandRunning {
    func run(_: CommandRequest) async throws -> CommandResult {
        CommandResult(exitCode: 0, stdout: Data(), stderr: Data())
    }
}

private enum FakeDemoControllerError: Error {
    case spawnFailed
}

private final class FakeDemoFixtureLauncher: DemoFixtureLaunching, @unchecked Sendable {
    private let lock = NSLock()
    private let identities: [ProcessIdentity]
    private let childIdentities: [ProcessIdentity]
    private let failAtLaunch: Int?
    private let processes: FakeDemoProcessController?
    private let registersIdentities: Bool
    private var launchCount = 0
    private var childCount = 0

    init(
        identities: [ProcessIdentity] = [],
        childIdentities: [ProcessIdentity] = [],
        failAtLaunch: Int? = nil,
        processes: FakeDemoProcessController? = nil,
        registersIdentities: Bool = true
    ) {
        self.identities = identities
        self.childIdentities = childIdentities
        self.failAtLaunch = failAtLaunch
        self.processes = processes
        self.registersIdentities = registersIdentities
    }

    func launch(_ request: DemoFixtureLaunchRequest) throws -> ProcessIdentity {
        let launch = lock.withLock { () -> Int in
            launchCount += 1
            return launchCount
        }
        if launch == failAtLaunch {
            throw FakeDemoControllerError.spawnFailed
        }
        guard identities.indices.contains(launch - 1) else {
            throw FakeDemoControllerError.spawnFailed
        }
        let identity = identities[launch - 1]
        processes?.add(identity)
        if registersIdentities {
            try DemoRegistryStore(url: request.registryURL).registerFixture(
                runID: request.runID,
                identity: identity,
                port: request.port
            )
        }
        if request.mode == "root" {
            let child = lock.withLock { () -> ProcessIdentity? in
                guard childIdentities.indices.contains(childCount) else { return nil }
                defer { childCount += 1 }
                return childIdentities[childCount]
            }
            if let child {
                processes?.add(child)
                if registersIdentities {
                    try DemoRegistryStore(url: request.registryURL).registerFixture(
                        runID: request.runID,
                        identity: child,
                        port: request.port
                    )
                }
            }
        }
        return identity
    }
}

private final class FakeDemoProcessController: DemoProcessControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var live: Set<ProcessIdentity>
    private let ignoresTermination: Bool

    init(live: Set<ProcessIdentity> = [], ignoresTermination: Bool = false) {
        self.live = live
        self.ignoresTermination = ignoresTermination
    }

    func add(_ identity: ProcessIdentity) {
        lock.withLock { _ = live.insert(identity) }
    }

    func terminateIfMatching(_ identity: ProcessIdentity) {
        lock.withLock {
            if !ignoresTermination {
                live.remove(identity)
            }
        }
    }

    func isRunningAndMatching(_ identity: ProcessIdentity) -> Bool {
        lock.withLock { live.contains(identity) }
    }

    func isLive(_ identity: ProcessIdentity) -> Bool {
        isRunningAndMatching(identity)
    }
}

private struct FakeDemoPortAllocator: DemoPortAllocating {
    let port: UInt16

    func allocate() async throws -> UInt16 { port }
}

private struct FixtureHarness {
    let root: URL
    let paths: GroundControlPaths

    init() throws {
        root = URL(fileURLWithPath: "/tmp/agc-demo-tests-\(UUID().uuidString.prefix(8))")
        paths = try GroundControlPaths(
            databaseURL: root.appendingPathComponent("db"),
            runtimeDirectoryURL: root.appendingPathComponent("runtime", isDirectory: true),
            socketURL: root.appendingPathComponent("runtime/agentd.sock"),
            demoRegistryURL: root.appendingPathComponent("demo/registry.json")
        )
    }

    func identity(pid: Int32) -> ProcessIdentity {
        ProcessIdentity(
            uid: 501,
            pid: pid,
            startedAt: Date(timeIntervalSince1970: 1_768_000_000 + Double(pid)),
            executablePath: "/private/tmp/agent-fixture"
        )
    }

    func browserIdentity(pid: Int32) -> ProcessIdentity {
        ProcessIdentity(
            uid: 501,
            pid: pid,
            startedAt: Date(timeIntervalSince1970: 1_768_100_000 + Double(pid)),
            executablePath: "/private/tmp/agent-browser"
        )
    }

    func controller(
        launcher: FakeDemoFixtureLauncher = FakeDemoFixtureLauncher(),
        processes: FakeDemoProcessController = FakeDemoProcessController()
    ) -> DemoController {
        DemoController(
            paths: paths,
            fixtureLauncher: launcher,
            processController: processes,
            portAllocator: FakeDemoPortAllocator(port: 49_321),
            runner: SuccessfulDemoCommandRunner(),
            clock: SystemClock(),
            fixtureExecutableURL: URL(fileURLWithPath: "/private/tmp/agent-fixture"),
            identityMatches: processes.isRunningAndMatching
        )
    }

    func prepareOwnedDirectory() throws {
        try DemoFixtureAuthority(
            paths: paths,
            fixtureExecutableURL: URL(fileURLWithPath: "/private/tmp/agent-fixture")
        ).prepareOwnedDirectory()
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}
