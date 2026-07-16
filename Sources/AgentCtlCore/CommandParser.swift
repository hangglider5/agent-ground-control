import Foundation
import GroundControlModel

public enum AgentCtlCommand: Equatable, Sendable {
    case status(json: Bool)
    case runsList(json: Bool)
    case runsInspect(id: RunID, json: Bool)
    case findingsList(json: Bool)
    case receiptsList(json: Bool)
    case cleanupDryRun(findingID: FindingID, json: Bool)
    case cleanupConfirm(findingID: FindingID, token: String, json: Bool)
    case demo(DemoCommand, json: Bool)
    case dataReset(json: Bool)

    public var requestBody: RequestBody {
        switch self {
        case .status: .status
        case .runsList: .listRuns
        case .runsInspect(let id, _): .inspectRun(id)
        case .findingsList: .listFindings
        case .receiptsList: .listReceipts(limit: 100)
        case .cleanupDryRun(let findingID, _): .planCleanup(findingID)
        case .cleanupConfirm(let findingID, let token, _):
            .confirmCleanup(findingID: findingID, confirmationToken: token)
        case .demo(let command, _): .demo(command)
        case .dataReset: .resetLocalData
        }
    }

    public var usesJSON: Bool {
        switch self {
        case .status(let json), .runsList(let json), .findingsList(let json),
            .receiptsList(let json):
            json
        case .runsInspect(_, let json): json
        case .cleanupDryRun(_, let json), .cleanupConfirm(_, _, let json), .demo(_, let json),
            .dataReset(let json):
            json
        }
    }
}

public enum CommandParserError: Error, Equatable, Sendable { case invalidInput }

public enum CommandParser {
    public static func parse(_ arguments: [String]) throws -> AgentCtlCommand {
        if arguments.count == 3 || arguments.count == 4,
            arguments[0] == "cleanup",
            Self.isValue(arguments[1]),
            arguments[2] == "--dry-run",
            arguments.count == 3 || arguments[3] == "--json"
        {
            return .cleanupDryRun(
                findingID: FindingID(arguments[1]),
                json: arguments.count == 4
            )
        }
        if arguments.count == 4 || arguments.count == 5,
            arguments[0] == "cleanup",
            Self.isValue(arguments[1]),
            arguments[2] == "--confirm",
            Self.isValue(arguments[3]),
            arguments.count == 4 || arguments[4] == "--json"
        {
            return .cleanupConfirm(
                findingID: FindingID(arguments[1]),
                token: arguments[3],
                json: arguments.count == 5
            )
        }
        if arguments.count == 3,
            arguments[0] == "runs", arguments[1] == "inspect", !arguments[2].isEmpty,
            !arguments[2].hasPrefix("-")
        {
            return .runsInspect(id: RunID(arguments[2]), json: false)
        }
        if arguments.count == 4,
            arguments[0] == "runs", arguments[1] == "inspect", !arguments[2].isEmpty,
            !arguments[2].hasPrefix("-"),
            arguments[3] == "--json"
        {
            return .runsInspect(id: RunID(arguments[2]), json: true)
        }
        switch arguments {
        case ["status"]: return .status(json: false)
        case ["status", "--json"]: return .status(json: true)
        case ["runs", "list"]: return .runsList(json: false)
        case ["runs", "list", "--json"]: return .runsList(json: true)
        case ["findings", "list"]: return .findingsList(json: false)
        case ["findings", "list", "--json"]: return .findingsList(json: true)
        case ["receipts", "list"]: return .receiptsList(json: false)
        case ["receipts", "list", "--json"]: return .receiptsList(json: true)
        case ["demo", "start"]: return .demo(.start, json: false)
        case ["demo", "start", "--json"]: return .demo(.start, json: true)
        case ["demo", "stop"]: return .demo(.stop, json: false)
        case ["demo", "stop", "--json"]: return .demo(.stop, json: true)
        case ["demo", "status"]: return .demo(.status, json: false)
        case ["demo", "status", "--json"]: return .demo(.status, json: true)
        case ["data", "reset", "--confirm"]: return .dataReset(json: false)
        case ["data", "reset", "--confirm", "--json"]: return .dataReset(json: true)
        default: throw CommandParserError.invalidInput
        }
    }

    private static func isValue(_ value: String) -> Bool {
        !value.isEmpty && !value.hasPrefix("-")
    }
}

public enum ExitCode {
    public static func forWireError(_ error: WireErrorCode) -> Int32 {
        switch error {
        case .invalidInput: 2
        case .daemonUnavailable: 3
        case .planBlocked: 4
        case .staleConfirmation: 5
        case .actionFailed: 6
        case .protocolMismatch: 7
        case .internalError: 70
        }
    }
}
