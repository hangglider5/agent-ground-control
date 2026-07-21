import Darwin
import DemoLab
import Foundation
import GroundControlModel
import Network

@main
struct AgentFixtureMain {
    static func main() async throws {
        let options = try FixtureOptions.parse(CommandLine.arguments)
        switch options.mode {
        case .root:
            try await runRoot(options)
        case .browser, .listener:
            try await runListener(options)
        }
    }

    private static func runRoot(_ options: FixtureOptions) async throws {
        guard let childPort = options.childPort else { throw FixtureError.invalidArguments }
        let identity = try DemoProcessIdentity.current()
        try DemoRegistryStore(url: options.registryURL).registerFixture(
            runID: options.runID,
            identity: identity,
            port: nil
        )

        let fixtureExecutableURL = URL(
            fileURLWithPath: CommandLine.arguments[0],
            relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        ).standardizedFileURL
        let browserExecutableURL = fixtureExecutableURL.deletingLastPathComponent()
            .appendingPathComponent("agent-browser")
        guard FileManager.default.isExecutableFile(atPath: browserExecutableURL.path) else {
            throw FixtureError.invalidArguments
        }
        let child = Process()
        child.executableURL = browserExecutableURL
        child.arguments = [
            "browser",
            "--run-id",
            options.runID.rawValue,
            "--registry",
            options.registryURL.path,
            "--listen",
            "\(childPort)",
        ]
        child.environment = ["LC_ALL": "C"]
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        let childBox = FixtureProcessBox(child)

        if let exitAfter = options.exitAfter {
            let signalSource = exitOnTerminationSource {
                childBox.terminateIfRunning()
            }
            try await ContinuousClock().sleep(for: .seconds(exitAfter))
            signalSource.cancel()
            return
        }
        await waitForTermination {
            childBox.terminateIfRunning()
        }
    }

    private static func runListener(_ options: FixtureOptions) async throws {
        guard let port = options.listenPort else { throw FixtureError.invalidArguments }

        if options.reusePort {
            let listener = try ReusePortListener(port: port)
            try DemoRegistryStore(url: options.registryURL).registerFixture(
                runID: options.runID,
                identity: DemoProcessIdentity.current(),
                port: port
            )
            await waitForTermination {
                listener.cancel()
            }
            return
        }

        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw FixtureError.invalidArguments
        }

        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: nwPort)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { connection in connection.cancel() }
        let gate = ListenerReadyGate()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                gate.resume(.success(()))
            case .failed(let error):
                gate.resume(.failure(error))
            default:
                break
            }
        }
        listener.start(queue: DispatchQueue(label: "agent-ground-control.fixture.listener"))
        try await gate.value()

        try DemoRegistryStore(url: options.registryURL).registerFixture(
            runID: options.runID,
            identity: DemoProcessIdentity.current(),
            port: port
        )
        await waitForTermination {
            listener.cancel()
        }
    }

    private static func waitForTermination(
        cleanup: @escaping @Sendable () -> Void
    ) async {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        await withCheckedContinuation { continuation in
            source.setEventHandler {
                cleanup()
                continuation.resume(returning: ())
                Darwin.exit(EXIT_SUCCESS)
            }
            source.resume()
        }
        source.cancel()
    }

    private static func exitOnTerminationSource(
        cleanup: @escaping @Sendable () -> Void
    ) -> DispatchSourceSignal {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler {
            cleanup()
            Darwin.exit(EXIT_SUCCESS)
        }
        source.resume()
        return source
    }
}

private final class ListenerReadyGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var result: Result<Void, Error>?

    func value() async throws {
        try await withCheckedThrowingContinuation { continuation in
            let immediate = lock.withLock { () -> Result<Void, Error>? in
                if let result { return result }
                self.continuation = continuation
                return nil
            }
            if let immediate {
                continuation.resume(with: immediate)
            }
        }
    }

    func resume(_ result: Result<Void, Error>) {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            guard self.result == nil else { return nil }
            self.result = result
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume(with: result)
    }
}

private final class FixtureProcessBox: @unchecked Sendable {
    private let process: Process

    init(_ process: Process) {
        self.process = process
    }

    func terminateIfRunning() {
        if process.isRunning {
            process.terminate()
        }
    }
}

private final class ReusePortListener: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptor: Int32

    init(port: UInt16) throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard descriptor >= 0 else { throw Self.currentPOSIXError() }

        var reuse: Int32 = 1
        guard
            setsockopt(
                descriptor,
                SOL_SOCKET,
                SO_REUSEPORT,
                &reuse,
                socklen_t(MemoryLayout.size(ofValue: reuse))
            ) == 0
        else {
            let error = Self.currentPOSIXError()
            close(descriptor)
            throw error
        }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0, listen(descriptor, SOMAXCONN) == 0 else {
            let error = Self.currentPOSIXError()
            close(descriptor)
            throw error
        }
        self.descriptor = descriptor
    }

    func cancel() {
        let descriptor = lock.withLock { () -> Int32 in
            let current = self.descriptor
            self.descriptor = -1
            return current
        }
        if descriptor >= 0 {
            close(descriptor)
        }
    }

    deinit {
        cancel()
    }

    private static func currentPOSIXError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
