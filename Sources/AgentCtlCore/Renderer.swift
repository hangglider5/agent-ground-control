import Foundation
import GroundControlModel

public enum RendererError: Error, Equatable, Sendable {
    case wireFailure(WireErrorCode)
    case unexpectedResponse
    case encodingFailed
}

public enum Renderer {
    public static func render(command: AgentCtlCommand, response: WireResponse) throws -> String {
        if let failure = response.failure { throw RendererError.wireFailure(failure.code) }
        guard let body = response.body else { throw RendererError.unexpectedResponse }
        return command.usesJSON
            ? try renderJSON(command: command, body: body)
            : try renderHuman(command: command, body: body)
    }

    private static func renderJSON(command: AgentCtlCommand, body: ResponseBody) throws -> String {
        let data: Data
        switch (command, body) {
        case (.status, .status(let value)):
            data = try encodeEnvelope(command: "status", data: value)
        case (.runsList, .runs(let values)):
            data = try encodeEnvelope(
                command: "runs.list",
                data: values.sorted { $0.id.rawValue < $1.id.rawValue }
            )
        case (.runsInspect, .run(let value)):
            data = try encodeEnvelope(command: "runs.inspect", data: value)
        case (.findingsList, .findings(let values)):
            data = try encodeEnvelope(
                command: "findings.list",
                data: values.sorted { $0.id.rawValue < $1.id.rawValue }
            )
        case (.receiptsList, .receipts(let values)):
            data = try encodeEnvelope(
                command: "receipts.list",
                data: values.sorted {
                    ($0.createdAt, $0.id.rawValue) > ($1.createdAt, $1.id.rawValue)
                }
            )
        default: throw RendererError.unexpectedResponse
        }
        guard let result = String(data: data, encoding: .utf8) else {
            throw RendererError.encodingFailed
        }
        return result
    }

    private static func renderHuman(command: AgentCtlCommand, body: ResponseBody) throws -> String {
        switch (command, body) {
        case (.status, .status(let status)):
            return [
                "connected\t\(status.connected)",
                "snapshot\t\(status.snapshotID?.rawValue ?? "none")",
                "read-only\t\(sanitize(status.readOnlyReason ?? "none"))",
            ].joined(separator: "\n")
        case (.runsList, .runs(let runs)):
            return runs.sorted { $0.id.rawValue < $1.id.rawValue }.map {
                "\($0.id.rawValue)\t\($0.state.rawValue)\t\(sanitize($0.displayName))"
            }.joined(separator: "\n")
        case (.runsInspect, .run(let run)):
            guard let run else { return "not found" }
            return [
                "id\t\(run.id.rawValue)", "state\t\(run.state.rawValue)",
                "name\t\(sanitize(run.displayName))",
            ].joined(separator: "\n")
        case (.findingsList, .findings(let findings)):
            return findings.sorted { $0.id.rawValue < $1.id.rawValue }.map {
                "\($0.id.rawValue)\t\($0.severity.rawValue)\t\($0.actionability.rawValue)\t\($0.kind.rawValue)"
            }.joined(separator: "\n")
        case (.receiptsList, .receipts(let receipts)):
            return receipts.sorted {
                ($0.createdAt, $0.id.rawValue) > ($1.createdAt, $1.id.rawValue)
            }.map { "\($0.id.rawValue)\t\($0.outcome.rawValue)" }.joined(separator: "\n")
        default: throw RendererError.unexpectedResponse
        }
    }

    private static func encodeEnvelope<T: Encodable>(command: String, data: T) throws -> Data {
        do {
            return try JSONEncoder.groundControl.encode(
                Envelope(schemaVersion: 1, command: command, data: data)
            )
        } catch {
            throw RendererError.encodingFailed
        }
    }

    private static func sanitize(_ value: String) -> String {
        value.unicodeScalars.map { scalar in
            CharacterSet.controlCharacters.contains(scalar) ? " " : String(scalar)
        }.joined()
    }
}

private struct Envelope<T: Encodable>: Encodable {
    let schemaVersion: Int
    let command: String
    let data: T
}
