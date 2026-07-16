import AgentCtlCore
import Darwin
import Foundation
import LocalProtocol
import SystemSupport

@main
struct AgentCtlMain {
    static func main() async {
        do {
            let command = try CommandParser.parse(Array(CommandLine.arguments.dropFirst()))
            let client = DaemonClient(socketURL: try GroundControlPaths.live().socketURL)
            let response = try await client.send(command.requestBody)
            let result = try CommandExecution.result(command: command, response: response)
            print(result.output)
            if result.exitCode != 0 { exit(result.exitCode) }
        } catch CommandParserError.invalidInput {
            exit(2)
        } catch RendererError.wireFailure(let code) {
            exit(ExitCode.forWireError(code))
        } catch DaemonClientError.protocolMismatch {
            exit(7)
        } catch is UnixSocketError {
            exit(3)
        } catch {
            exit(70)
        }
    }
}
