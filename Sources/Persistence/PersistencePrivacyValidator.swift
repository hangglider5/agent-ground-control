import Foundation
import GroundControlModel

enum PersistencePrivacyValidator {
    private static let prohibitedPatterns = [
        #"(?i)(^|[^a-z0-9])(prompt|reasoning|transcript|message\s+history|chat\s+history|assistant\s+reply|model\s+reply|raw\s+response|stdout|stderr|tool\s+output|file\s+contents|token\s+usage|environment|raw\s+adapter\s+payload)\s*[:=]"#,
        #"(?i)(api[_ -]?key|credential|password|secret)\s*[:=]"#,
        #"(?i)authorization\s*:\s*bearer\b"#,
        #"(?i)\bbearer\s+[a-z0-9._-]{8,}"#,
        #"(?i)\b(sk-|ghp_|xox[baprs]-)[a-z0-9_-]{8,}"#,
    ]

    private static let rawPayloadKeys = [
        "\"prompt\"", "\"reasoning\"", "\"messages\"", "\"history\"",
        "\"content\"", "\"tool_output\"", "\"token_usage\"", "\"environment\"",
    ]

    static func validate(_ snapshot: RuntimeSnapshot) throws {
        var values = [snapshot.id.rawValue]
        for run in snapshot.runs {
            values += [
                run.id.rawValue,
                run.externalID,
                run.displayName,
                run.workingDirectory,
            ].compactMap { $0 }
            values += run.resourceIDs.map(\.rawValue)
            values += run.findingIDs.map(\.rawValue)
            switch run.capability {
            case .available:
                break
            case .degraded(let reason), .unavailable(let reason):
                values.append(reason)
            }
        }
        for resource in snapshot.resources {
            values.append(resource.id.rawValue)
            switch resource {
            case .process(let process):
                values += [
                    process.identity.executablePath,
                    process.commandName,
                    process.workingDirectory,
                ].compactMap { $0 }
            case .port(let port):
                values += [port.transport, port.localAddress, port.ownerProcessID.rawValue]
            case .service(let service):
                values += [service.label, service.status]
            case .browser(let browser):
                values += [
                    browser.processID.rawValue,
                    browser.family,
                    browser.externalSessionID,
                ].compactMap { $0 }
            case .worktree(let worktree):
                values.append(worktree.rootPath)
            }
        }
        for edge in snapshot.edges {
            values += [edge.runID.rawValue, edge.resourceID.rawValue, edge.kind]
            append(edge.evidence, to: &values)
        }
        for finding in snapshot.findings {
            values += [finding.id.rawValue, finding.ruleVersion]
            values += finding.runIDs.map(\.rawValue)
            values += finding.resourceIDs.map(\.rawValue)
            append(finding.evidence, to: &values)
        }
        for error in snapshot.capabilityErrors {
            values += [error.capability, error.code, error.message]
        }
        try validate(values)
    }

    static func validate(_ plan: ActionPlan) throws {
        var values = [
            plan.id.rawValue,
            plan.snapshotID.rawValue,
            plan.findingID.rawValue,
        ]
        values += plan.affectedRunIDs.map(\.rawValue)
        values += plan.affectedResourceIDs.map(\.rawValue)
        for operation in plan.operations {
            append(operation, to: &values)
        }
        for blocker in plan.blockers {
            values.append(blocker.message)
            append(blocker.evidence, to: &values)
        }
        try validate(values)
    }

    static func validate(_ receipt: ActionReceipt) throws {
        var values = [
            receipt.id.rawValue,
            receipt.planID.rawValue,
            receipt.findingID.rawValue,
            receipt.postActionSnapshotID?.rawValue,
        ].compactMap { $0 }
        for blocker in receipt.preconditionResults {
            values.append(blocker.message)
            append(blocker.evidence, to: &values)
        }
        for result in receipt.operationResults {
            append(result.operation, to: &values)
            if let errorCode = result.errorCode { values.append(errorCode) }
        }
        try validate(values)
    }

    private static func append(_ operation: PlannedOperation, to values: inout [String]) {
        switch operation {
        case .agentControl(let agent, let action, let profile, let identity):
            values += [agent.rawValue, action, profile, identity.executablePath].compactMap { $0 }
        case .launchctl(let label, let action):
            values += [label, action]
        case .terminate(let identity):
            values.append(identity.executablePath)
        }
    }

    private static func append(_ evidence: [EvidenceReference], to values: inout [String]) {
        for item in evidence {
            values += [item.source, item.key]
        }
    }

    private static func validate(_ values: [String]) throws {
        for value in values {
            let lowercased = value.lowercased()
            if prohibitedPatterns.contains(where: {
                value.range(of: $0, options: .regularExpression) != nil
            }) {
                throw PersistenceError.privacyViolation
            }
            let trimmed = lowercased.trimmingCharacters(in: .whitespacesAndNewlines)
            if (trimmed.hasPrefix("{") || trimmed.hasPrefix("[")),
                rawPayloadKeys.contains(where: trimmed.contains)
            {
                throw PersistenceError.privacyViolation
            }
        }
    }
}
