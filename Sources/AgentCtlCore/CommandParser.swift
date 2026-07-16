import Foundation
import GroundControlModel

public enum AgentCtlCommand: Equatable, Sendable {
    case status(json: Bool)
    case runsList(json: Bool)
    case runsInspect(id: RunID, json: Bool)
    case findingsList(json: Bool)
    case receiptsList(json: Bool)

    public var requestBody: RequestBody {
        switch self {
        case .status: .status
        case .runsList: .listRuns
        case .runsInspect(let id, _): .inspectRun(id)
        case .findingsList: .listFindings
        case .receiptsList: .listReceipts(limit: 100)
        }
    }

    public var usesJSON: Bool {
        switch self {
        case .status(let json), .runsList(let json), .findingsList(let json),
            .receiptsList(let json):
            json
        case .runsInspect(_, let json): json
        }
    }
}

public enum CommandParserError: Error, Equatable, Sendable { case invalidInput }

public enum CommandParser {
    public static func parse(_ arguments: [String]) throws -> AgentCtlCommand {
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
        default: throw CommandParserError.invalidInput
        }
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
