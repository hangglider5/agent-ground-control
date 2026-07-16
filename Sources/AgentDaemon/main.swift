import AgentDaemonCore
import Darwin
import Dispatch
import Foundation
import SystemSupport

@main
struct AgentDaemonMain {
    static func main() async {
        let signalWaiter = SignalWaiter()
        var runtime: AgentDaemonRuntime?
        let exitCode: Int32
        do {
            let options = try Options.parse(Array(CommandLine.arguments.dropFirst()))
            let paths = try options.paths()
            let createdRuntime = try AgentDaemonRuntime(paths: paths)
            runtime = createdRuntime
            try await createdRuntime.start()
            await signalWaiter.waitForInterrupt()
            exitCode = 0
        } catch OptionsError.invalidInput {
            exitCode = 2
        } catch {
            exitCode = 70
        }
        if let runtime { await runtime.stop() }
        if exitCode != 0 { exit(exitCode) }
    }
}

private struct Options {
    let dataDirectory: URL?

    static func parse(_ arguments: [String]) throws -> Options {
        if arguments.count == 3,
            arguments[0] == "--foreground", arguments[1] == "--data-dir",
            arguments[2].hasPrefix("/")
        {
            return Options(
                dataDirectory: URL(fileURLWithPath: arguments[2], isDirectory: true)
            )
        }
        switch arguments {
        case ["--foreground"]:
            return Options(dataDirectory: nil)
        default:
            throw OptionsError.invalidInput
        }
    }

    func paths() throws -> GroundControlPaths {
        guard let dataDirectory else { return try GroundControlPaths.live() }
        return try AgentDaemonPaths.dataDirectory(dataDirectory)
    }
}

private enum OptionsError: Error { case invalidInput }

private final class SignalWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var source: DispatchSourceSignal?
    private var continuation: CheckedContinuation<Void, Never>?
    private var receivedInterrupt = false

    init() {
        signal(SIGINT, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        self.source = source
        source.setEventHandler { [weak self] in self?.receiveInterrupt() }
        source.resume()
    }

    func waitForInterrupt() async {
        await withCheckedContinuation { continuation in
            let shouldResume = lock.withLock { () -> Bool in
                guard !receivedInterrupt else { return true }
                self.continuation = continuation
                return false
            }
            if shouldResume { continuation.resume() }
        }
    }

    private func receiveInterrupt() {
        let state = lock.withLock {
            () -> (
                DispatchSourceSignal?, CheckedContinuation<Void, Never>?
            ) in
            guard !receivedInterrupt else { return (nil, nil) }
            receivedInterrupt = true
            let state = (source, continuation)
            source = nil
            continuation = nil
            return state
        }
        state.0?.cancel()
        state.1?.resume()
    }

    deinit {
        let source = lock.withLock { self.source }
        source?.cancel()
    }
}
