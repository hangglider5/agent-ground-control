import AgentDaemonCore
import Darwin
import Foundation
import SystemSupport

@main
struct AgentDaemonMain {
    static func main() async {
        let signalWaiter = SignalWaiter()
        var runtime: AgentDaemonRuntime?
        let exitCode: Int32
        do {
            let options = try AgentDaemonOptions.parse(Array(CommandLine.arguments.dropFirst()))
            let paths = try options.paths()
            let createdRuntime = try AgentDaemonRuntime(paths: paths)
            runtime = createdRuntime
            try await createdRuntime.start()
            await signalWaiter.waitForInterrupt()
            exitCode = 0
        } catch AgentDaemonOptionsError.invalidInput {
            exitCode = 2
        } catch {
            exitCode = 70
        }
        if let runtime { await runtime.stop() }
        if exitCode != 0 { exit(exitCode) }
    }
}
