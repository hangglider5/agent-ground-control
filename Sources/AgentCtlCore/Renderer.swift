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

    public static func canonicalPlanData(from response: WireResponse) throws -> Data {
        try response.canonicalPlanData()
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
        case (.cleanupDryRun, .plan(let envelope)):
            data = try encodeEnvelope(command: "cleanup.dry-run", data: envelope)
        case (.cleanupConfirm, .receipt(let receipt)):
            data = try encodeEnvelope(command: "cleanup.confirm", data: receipt)
        case (.demo(let command, _), .demoStatus(let status)):
            data = try encodeEnvelope(
                command: "demo.\(command.rawValue)",
                data: DemoStatusOutput(status: status)
            )
        case (.dataReset, .resetAcknowledged):
            data = try encodeEnvelope(
                command: "data.reset",
                data: ResetOutput(reset: true)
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
            let sorted = receipts.sorted {
                ($0.createdAt, $0.id.rawValue) > ($1.createdAt, $1.id.rawValue)
            }
            var lines: [String] = []
            for receipt in sorted {
                lines.append("\(receipt.id.rawValue)\t\(receipt.outcome.rawValue)")
                lines.append(
                    contentsOf: receipt.operationResults.enumerated().map { index, result in
                        "operation.\(index + 1)\t\(receipt.id.rawValue)\t\(result.status.rawValue)\t\(describe(result.operation))"
                    }
                )
            }
            return lines.joined(separator: "\n")
        case (.cleanupDryRun(let findingID, _), .plan(let envelope)):
            var lines = [
                "plan\t\(envelope.plan.id.rawValue)",
                "expires\t\(envelope.plan.expiresAt.timeIntervalSince1970)",
                "blockers\t\(envelope.plan.blockers.map { $0.code.rawValue }.joined(separator: ","))",
                "resources\t\(envelope.plan.affectedResourceIDs.map(\.rawValue).joined(separator: ","))",
            ]
            lines.append(
                contentsOf: envelope.plan.operations.enumerated().map { index, operation in
                    "operation.\(index + 1)\t\(describe(operation))"
                })
            if let token = envelope.confirmationToken {
                lines.append(
                    "confirm\tagentctl cleanup \(findingID.rawValue) --confirm \(token)"
                )
            }
            return lines.joined(separator: "\n")
        case (.cleanupConfirm, .receipt(let receipt)):
            var lines = [
                "receipt\t\(receipt.id.rawValue)",
                "plan\t\(receipt.planID.rawValue)",
                "outcome\t\(receipt.outcome.rawValue)",
            ]
            lines.append(
                contentsOf: receipt.operationResults.enumerated().map { index, result in
                    "operation.\(index + 1)\t\(result.status.rawValue)\t\(describe(result.operation))"
                }
            )
            return lines.joined(separator: "\n")
        case (.demo, .demoStatus(let status)):
            return sanitize(status)
        case (.dataReset, .resetAcknowledged):
            return "reset\tacknowledged"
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

    private static func describe(_ operation: PlannedOperation) -> String {
        switch operation {
        case .agentControl(let agent, let action, let profile, let identity):
            return [
                "agent", agent.rawValue, action, profile ?? "default", "pid=\(identity.pid)",
            ].joined(separator: ":")
        case .launchctl(let label, let action):
            return "launchctl:\(action):\(sanitize(label))"
        case .terminate(let identity):
            return "sigterm:pid=\(identity.pid)"
        }
    }
}

public extension WireResponse {
    func canonicalPlanData() throws -> Data {
        guard failure == nil, case .plan(let envelope)? = body else {
            throw RendererError.unexpectedResponse
        }
        do {
            return try JSONEncoder.groundControl.encode(envelope.plan)
        } catch {
            throw RendererError.encodingFailed
        }
    }
}

private struct Envelope<T: Encodable>: Encodable {
    let schemaVersion: Int
    let command: String
    let data: T
}

private struct DemoStatusOutput: Encodable { let status: String }
private struct ResetOutput: Encodable { let reset: Bool }
