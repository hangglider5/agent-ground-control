import Darwin
import Foundation
import GroundControlModel
import Network
import SystemSupport

public enum DemoControllerError: Error, Equatable {
    case fixtureUnavailable
    case fixtureRegistrationTimedOut
    case fixtureTerminationTimedOut
    case portAllocationFailed
    case rollbackFailed
    case untrustedDemoDirectory
}

struct DemoFixtureLaunchRequest: Sendable {
    let mode: String
    let runID: RunID
    let registryURL: URL
    let port: UInt16?
    let arguments: [String]
    let workingDirectory: URL?
}

protocol DemoFixtureLaunching: Sendable {
    func launch(_ request: DemoFixtureLaunchRequest) throws -> ProcessIdentity
}

protocol DemoProcessControlling: Sendable {
    func terminateIfMatching(_ identity: ProcessIdentity)
    func isRunningAndMatching(_ identity: ProcessIdentity) -> Bool
}

protocol DemoPortAllocating: Sendable {
    func allocate() async throws -> UInt16
}

public actor DemoController {
    private let paths: GroundControlPaths
    private let fixtureLauncher: any DemoFixtureLaunching
    private let processController: any DemoProcessControlling
    private let portAllocator: any DemoPortAllocating
    private let runner: any CommandRunning
    private let clock: any Clock
    private let authority: DemoFixtureAuthority
    private var launchedIdentities: Set<ProcessIdentity> = []

    public init(
        paths: GroundControlPaths,
        fixtureExecutableURL: URL? = nil,
        runner: any CommandRunning = CommandRunner(),
        clock: any Clock = SystemClock()
    ) {
        let executableURL =
            fixtureExecutableURL
            ?? URL(fileURLWithPath: CommandLine.arguments[0])
            .resolvingSymlinksInPath()
            .deletingLastPathComponent()
            .appendingPathComponent("agent-fixture")
        self.init(
            paths: paths,
            fixtureLauncher: ProcessDemoFixtureLauncher(executableURL: executableURL),
            processController: DarwinDemoProcessController(),
            portAllocator: NWDemoPortAllocator(),
            runner: runner,
            clock: clock,
            fixtureExecutableURL: executableURL
        )
    }

    init(
        paths: GroundControlPaths,
        fixtureLauncher: any DemoFixtureLaunching,
        processController: any DemoProcessControlling,
        portAllocator: any DemoPortAllocating,
        runner: any CommandRunning,
        clock: any Clock,
        fixtureExecutableURL: URL,
        identityMatches: @escaping @Sendable (ProcessIdentity) -> Bool =
            DemoProcessIdentity.stillMatches
    ) {
        self.paths = paths
        self.fixtureLauncher = fixtureLauncher
        self.processController = processController
        self.portAllocator = portAllocator
        self.runner = runner
        self.clock = clock
        authority = DemoFixtureAuthority(
            paths: paths,
            fixtureExecutableURL: fixtureExecutableURL,
            identityMatches: identityMatches
        )
    }

    @discardableResult
    public func start(_ scenario: DemoScenarioID) async throws -> DemoRegistry {
        try await startAtomically(scenarios: [scenario])
    }

    @discardableResult
    public func startAll() async throws -> DemoRegistry {
        try await startAtomically(scenarios: DemoScenarioID.allCases)
    }

    private func startAtomically(scenarios: [DemoScenarioID]) async throws -> DemoRegistry {
        try await stop()

        try authority.prepareOwnedDirectory()

        do {
            for scenario in scenarios {
                _ = try await startScenario(scenario)
            }
            return try DemoRegistryStore(url: paths.demoRegistryURL).read()
        } catch {
            do {
                try await stop()
            } catch {
                throw DemoControllerError.rollbackFailed
            }
            throw error
        }
    }

    public func stop() async throws {
        let ownsDirectory = try demoRootExists()
        if ownsDirectory { try authority.validateOwnedDirectory() }
        let store = DemoRegistryStore(url: paths.demoRegistryURL)
        let registry =
            ownsDirectory && FileManager.default.fileExists(atPath: paths.demoRegistryURL.path)
            ? try store.read() : DemoRegistry()
        let identities = Set(registry.runs.flatMap(\.fixtureProcessIdentities))
            .union(launchedIdentities)
        let authorized = identities.filter(authority.isAuthorizedCurrentIdentity)
        for identity in authorized {
            processController.terminateIfMatching(identity)
        }

        let deadline = clock.now.addingTimeInterval(3)
        while clock.now < deadline,
            authorized.contains(where: processController.isRunningAndMatching)
        {
            try await clock.sleep(for: .milliseconds(25))
        }
        guard !authorized.contains(where: processController.isRunningAndMatching) else {
            throw DemoControllerError.fixtureTerminationTimedOut
        }

        launchedIdentities.removeAll()
        if ownsDirectory { try authority.removeOwnedDirectory() }
    }

    public func status() throws -> DemoRegistry {
        guard try demoRootExists() else { return DemoRegistry() }
        try authority.validateOwnedDirectory()
        return try DemoRegistryStore(url: paths.demoRegistryURL).read()
    }

    private func demoRootExists() throws -> Bool {
        var info = stat()
        if lstat(paths.demoDirectoryURL.path, &info) == 0 { return true }
        if errno == ENOENT { return false }
        throw DemoControllerError.untrustedDemoDirectory
    }

    private func startScenario(_ scenario: DemoScenarioID) async throws -> DemoRegistry {
        let store = DemoRegistryStore(url: paths.demoRegistryURL)
        let nonce = UUID().uuidString.lowercased()
        let expectedIdentityCount: Int
        let expectedRunIDs: [RunID]

        switch scenario {
        case .orphanBrowser:
            let port = try await portAllocator.allocate()
            let runID = RunID("demo:orphanBrowser:\(nonce)")
            try store.appendRuns([
                DemoRegistryRun(
                    runID: runID,
                    ports: [port],
                    intendedLifecycle: .ended
                )
            ])
            try launch(
                mode: "root",
                runID: runID,
                port: port,
                arguments: ["--child-port", "\(port)", "--exit-after", "1"]
            )
            expectedIdentityCount = 2
            expectedRunIDs = [runID]

        case .portConflict:
            let port = try await portAllocator.allocate()
            let firstRun = RunID("demo:portConflict:first:\(nonce)")
            let secondRun = RunID("demo:portConflict:second:\(nonce)")
            try store.appendRuns([
                DemoRegistryRun(runID: firstRun, ports: [port], intendedLifecycle: .live),
                DemoRegistryRun(runID: secondRun, ports: [port], intendedLifecycle: .live),
            ])
            try launch(
                mode: "listener",
                runID: firstRun,
                port: port,
                arguments: ["--listen", "\(port)", "--reuse-port"]
            )
            try launch(
                mode: "listener",
                runID: secondRun,
                port: port,
                arguments: ["--listen", "\(port)", "--reuse-port"]
            )
            expectedIdentityCount = 2
            expectedRunIDs = [firstRun, secondRun]

        case .dirtyWorktree:
            let port = try await portAllocator.allocate()
            let worktree = paths.demoDirectoryURL.appendingPathComponent(
                "dirty-worktree", isDirectory: true)
            try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
            _ = try await runner.run(
                CommandRequest(
                    executable: "/usr/bin/git",
                    arguments: ["-C", worktree.path, "init", "--quiet"],
                    environment: [:],
                    timeout: .seconds(2),
                    maximumOutputBytes: 1_024 * 1_024
                ))
            try Data("inert demo fixture\n".utf8).write(
                to: worktree.appendingPathComponent("untracked-demo.txt")
            )
            let runID = RunID("demo:dirtyWorktree:\(nonce)")
            try store.appendRuns([
                DemoRegistryRun(
                    runID: runID,
                    ports: [port],
                    worktreePaths: [worktree.path],
                    intendedLifecycle: .ended
                )
            ])
            try launch(
                mode: "root",
                runID: runID,
                port: port,
                arguments: ["--child-port", "\(port)", "--exit-after", "1"],
                workingDirectory: worktree
            )
            expectedIdentityCount = 2
            expectedRunIDs = [runID]

        case .adapterTimeout:
            let port = try await portAllocator.allocate()
            let runID = RunID("demo:adapterTimeout:\(nonce)")
            try store.appendRuns([
                DemoRegistryRun(runID: runID, ports: [port], intendedLifecycle: .live)
            ])
            try launch(
                mode: "root",
                runID: runID,
                port: port,
                arguments: ["--child-port", "\(port)"]
            )
            expectedIdentityCount = 2
            expectedRunIDs = [runID]
        }

        return try await waitForRegistrations(
            runIDs: expectedRunIDs,
            count: expectedIdentityCount,
            store: store
        )
    }

    private func launch(
        mode: String,
        runID: RunID,
        port: UInt16,
        arguments: [String],
        workingDirectory: URL? = nil
    ) throws {
        let identity = try fixtureLauncher.launch(
            DemoFixtureLaunchRequest(
                mode: mode,
                runID: runID,
                registryURL: paths.demoRegistryURL,
                port: port,
                arguments: arguments,
                workingDirectory: workingDirectory ?? paths.demoDirectoryURL
            ))
        launchedIdentities.insert(identity)
    }

    private func waitForRegistrations(
        runIDs: [RunID],
        count: Int,
        store: DemoRegistryStore
    ) async throws -> DemoRegistry {
        let deadline = clock.now.addingTimeInterval(5)
        while clock.now < deadline {
            let registry = try store.read()
            let registered = registry.runs
                .filter { runIDs.contains($0.runID) }
                .flatMap(\.fixtureProcessIdentities)
            if registered.count >= count {
                return registry
            }
            try await clock.sleep(for: .milliseconds(25))
        }
        throw DemoControllerError.fixtureRegistrationTimedOut
    }
}

private struct ProcessDemoFixtureLauncher: DemoFixtureLaunching {
    let executableURL: URL

    func launch(_ request: DemoFixtureLaunchRequest) throws -> ProcessIdentity {
        guard FileManager.default.isExecutableFile(atPath: executableURL.path) else {
            throw DemoControllerError.fixtureUnavailable
        }
        let process = Process()
        process.executableURL = executableURL
        process.arguments =
            [
                request.mode,
                "--run-id",
                request.runID.rawValue,
                "--registry",
                request.registryURL.path,
            ] + request.arguments
        process.environment = ["LC_ALL": "C"]
        process.currentDirectoryURL = request.workingDirectory
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        do {
            return try DemoProcessIdentity.read(pid: process.processIdentifier)
        } catch {
            if process.isRunning {
                process.terminate()
            }
            throw error
        }
    }
}

private struct DarwinDemoProcessController: DemoProcessControlling {
    func terminateIfMatching(_ identity: ProcessIdentity) {
        if DemoProcessIdentity.stillMatches(identity) {
            _ = kill(identity.pid, SIGTERM)
        }
    }

    func isRunningAndMatching(_ identity: ProcessIdentity) -> Bool {
        DemoProcessIdentity.stillMatches(identity)
    }
}

private struct NWDemoPortAllocator: DemoPortAllocating {
    func allocate() async throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let gate = ListenerStartGate()
        listener.newConnectionHandler = { connection in connection.cancel() }
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                if let port = listener.port {
                    gate.resume(.success(port.rawValue))
                } else {
                    gate.resume(.failure(DemoControllerError.portAllocationFailed))
                }
            case .failed:
                gate.resume(.failure(DemoControllerError.portAllocationFailed))
            default:
                break
            }
        }
        listener.start(queue: DispatchQueue(label: "agent-ground-control.demo.port-allocation"))
        defer { listener.cancel() }
        return try await gate.value()
    }
}

private final class ListenerStartGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<UInt16, Error>?
    private var result: Result<UInt16, Error>?

    func value() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            let immediate = lock.withLock { () -> Result<UInt16, Error>? in
                if let result { return result }
                self.continuation = continuation
                return nil
            }
            if let immediate {
                continuation.resume(with: immediate)
            }
        }
    }

    func resume(_ result: Result<UInt16, Error>) {
        let continuation = lock.withLock { () -> CheckedContinuation<UInt16, Error>? in
            guard self.result == nil else { return nil }
            self.result = result
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume(with: result)
    }
}
