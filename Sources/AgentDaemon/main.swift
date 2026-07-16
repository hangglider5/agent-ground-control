import AgentDaemonCore
import Darwin
import Dispatch
import Foundation
import SystemSupport

@main
struct AgentDaemonMain {
    static func main() async {
        do {
            let options = try Options.parse(Array(CommandLine.arguments.dropFirst()))
            let paths = try options.paths()
            let runtime = try AgentDaemonRuntime(paths: paths)
            try await runtime.start()
            await SignalWaiter().waitForInterrupt()
            await runtime.stop()
        } catch OptionsError.invalidInput {
            exit(2)
        } catch {
            exit(70)
        }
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
    private var source: DispatchSourceSignal?

    func waitForInterrupt() async {
        signal(SIGINT, SIG_IGN)
        await withCheckedContinuation { continuation in
            let source = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
            source.setEventHandler { [weak self] in
                self?.source?.cancel()
                self?.source = nil
                continuation.resume()
            }
            self.source = source
            source.resume()
        }
    }
}
