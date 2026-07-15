import Darwin
import Foundation
import GroundControlModel
import Network
import SystemSupport

public enum DemoControllerError: Error, Equatable {
    case fixtureUnavailable
    case fixtureRegistrationTimedOut
    case portAllocationFailed
}

public actor DemoController {
    private let paths: GroundControlPaths
    private let fixtureExecutableURL: URL
    private let runner: any CommandRunning
    private let clock: any Clock
    private var createdDemoDirectory = false

    public init(
        paths: GroundControlPaths,
        fixtureExecutableURL: URL? = nil,
        runner: any CommandRunning = CommandRunner(),
        clock: any Clock = SystemClock()
    ) {
        self.paths = paths
        self.fixtureExecutableURL =
            fixtureExecutableURL
            ?? URL(fileURLWithPath: CommandLine.arguments[0])
            .deletingLastPathComponent()
            .appendingPathComponent("agent-fixture")
        self.runner = runner
        self.clock = clock
    }

    @discardableResult
    public func start(_ scenario: DemoScenarioID) async throws -> DemoRegistry {
        try await stop()
        guard FileManager.default.isExecutableFile(atPath: fixtureExecutableURL.path) else {
            throw DemoControllerError.fixtureUnavailable
        }

        let demoDirectory = paths.demoDirectoryURL
        createdDemoDirectory = !FileManager.default.fileExists(atPath: demoDirectory.path)
        try FileManager.default.createDirectory(
            at: demoDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let store = DemoRegistryStore(url: paths.demoRegistryURL)
        let nonce = UUID().uuidString.lowercased()
        let expectedIdentityCount: Int
        let registry: DemoRegistry

        switch scenario {
        case .orphanBrowser:
            let port = try await allocateLoopbackPort()
            let runID = RunID("demo:orphanBrowser:\(nonce)")
            registry = DemoRegistry(runs: [
                DemoRegistryRun(
                    runID: runID,
                    ports: [port],
                    intendedLifecycle: .ended
                )
            ])
            try store.write(registry)
            try spawn(
                mode: "root",
                runID: runID,
                arguments: ["--child-port", "\(port)", "--exit-after", "1"]
            )
            expectedIdentityCount = 2

        case .portConflict:
            let port = try await allocateLoopbackPort()
            let firstRun = RunID("demo:portConflict:first:\(nonce)")
            let secondRun = RunID("demo:portConflict:second:\(nonce)")
            registry = DemoRegistry(runs: [
                DemoRegistryRun(runID: firstRun, ports: [port], intendedLifecycle: .live),
                DemoRegistryRun(runID: secondRun, ports: [port], intendedLifecycle: .live),
            ])
            try store.write(registry)
            try spawn(
                mode: "listener",
                runID: firstRun,
                arguments: ["--listen", "\(port)", "--reuse-port"]
            )
            try spawn(
                mode: "listener",
                runID: secondRun,
                arguments: ["--listen", "\(port)", "--reuse-port"]
            )
            expectedIdentityCount = 2

        case .dirtyWorktree:
            let port = try await allocateLoopbackPort()
            let worktree = demoDirectory.appendingPathComponent("dirty-worktree", isDirectory: true)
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
            registry = DemoRegistry(runs: [
                DemoRegistryRun(
                    runID: runID,
                    ports: [port],
                    worktreePaths: [worktree.path],
                    intendedLifecycle: .ended
                )
            ])
            try store.write(registry)
            try spawn(
                mode: "root",
                runID: runID,
                arguments: ["--child-port", "\(port)", "--exit-after", "1"],
                workingDirectory: worktree
            )
            expectedIdentityCount = 2

        case .adapterTimeout:
            let port = try await allocateLoopbackPort()
            let runID = RunID("demo:adapterTimeout:\(nonce)")
            registry = DemoRegistry(runs: [
                DemoRegistryRun(runID: runID, ports: [port], intendedLifecycle: .live)
            ])
            try store.write(registry)
            try spawn(mode: "root", runID: runID, arguments: ["--child-port", "\(port)"])
            expectedIdentityCount = 2
        }

        return try await waitForRegistrations(count: expectedIdentityCount, store: store)
    }

    public func stop() async throws {
        let store = DemoRegistryStore(url: paths.demoRegistryURL)
        let registry =
            FileManager.default.fileExists(atPath: paths.demoRegistryURL.path)
            ? ((try? store.read()) ?? DemoRegistry()) : DemoRegistry()
        let identities = registry.runs.flatMap(\.fixtureProcessIdentities)
        for identity in identities where DemoProcessIdentity.stillMatches(identity) {
            _ = kill(identity.pid, SIGTERM)
        }

        let deadline = clock.now.addingTimeInterval(3)
        while clock.now < deadline,
            identities.contains(where: DemoProcessIdentity.stillMatches)
        {
            try await clock.sleep(for: .milliseconds(25))
        }

        if createdDemoDirectory,
            FileManager.default.fileExists(atPath: paths.demoDirectoryURL.path)
        {
            try FileManager.default.removeItem(at: paths.demoDirectoryURL)
        }
        createdDemoDirectory = false
    }

    public func status() throws -> DemoRegistry {
        try DemoRegistryStore(url: paths.demoRegistryURL).read()
    }

    private func spawn(
        mode: String,
        runID: RunID,
        arguments: [String],
        workingDirectory: URL? = nil
    ) throws {
        let process = Process()
        process.executableURL = fixtureExecutableURL
        process.arguments =
            [
                mode,
                "--run-id",
                runID.rawValue,
                "--registry",
                paths.demoRegistryURL.path,
            ] + arguments
        process.environment = ["LC_ALL": "C"]
        process.currentDirectoryURL = workingDirectory
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    private func waitForRegistrations(
        count: Int,
        store: DemoRegistryStore
    ) async throws -> DemoRegistry {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            let registry = try store.read()
            if registry.runs.flatMap(\.fixtureProcessIdentities).count >= count {
                return registry
            }
            try await clock.sleep(for: .milliseconds(25))
        }
        throw DemoControllerError.fixtureRegistrationTimedOut
    }

    private func allocateLoopbackPort() async throws -> UInt16 {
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
