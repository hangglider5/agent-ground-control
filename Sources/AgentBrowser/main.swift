import Darwin
import DemoLab
import Foundation
import Network

@main
struct AgentBrowserMain {
    static func main() async throws {
        let options = try FixtureOptions.parse(CommandLine.arguments)
        guard options.mode == .browser, let port = options.listenPort,
            let networkPort = NWEndpoint.Port(rawValue: port)
        else { throw FixtureError.invalidArguments }

        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: networkPort)
        let listener = try NWListener(using: parameters)
        let gate = BrowserListenerGate()
        listener.newConnectionHandler = { connection in connection.cancel() }
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: gate.resume(.success(()))
            case .failed(let error): gate.resume(.failure(error))
            default: break
            }
        }
        listener.start(queue: DispatchQueue(label: "agent-ground-control.fixture.browser"))
        try await gate.value()
        try DemoRegistryStore(url: options.registryURL).registerFixture(
            runID: options.runID,
            identity: DemoProcessIdentity.current(),
            port: port
        )
        await waitForTermination { listener.cancel() }
    }

    private static func waitForTermination(cleanup: @escaping @Sendable () -> Void) async {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        await withCheckedContinuation { continuation in
            source.setEventHandler {
                cleanup()
                continuation.resume(returning: ())
            }
            source.resume()
        }
        source.cancel()
    }
}

private final class BrowserListenerGate: @unchecked Sendable {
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
            if let immediate { continuation.resume(with: immediate) }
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
