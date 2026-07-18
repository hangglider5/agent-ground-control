import Foundation
import GroundControlModel

enum PersistencePrivacyValidator {
    private enum FieldTrust: Equatable {
        case canonical
        case freeform
    }

    private struct Candidate {
        let value: String
        let trust: FieldTrust
    }

    private static let prohibitedCategories: Set<String> = [
        "prompt", "reasoning", "transcript", "message history", "chat history",
        "assistant reply", "model reply", "reply", "raw response", "stdout", "stderr",
        "tool output", "file contents", "token usage", "environment", "environment variables",
        "raw adapter payload", "api key", "api token", "auth token", "authorization",
        "credential", "password", "secret", "confirmation token",
    ]

    private static let rawPayloadKeys: Set<String> = prohibitedCategories.union([
        "messages", "history", "content", "role", "response", "output",
    ])

    private static let credentialRegexes = compile([
        #"(?i)authorization\s*:\s*bearer\b"#,
        #"(?i)\bbearer\s+[a-z0-9._-]{8,}"#,
        #"(?i)\b(sk-|ghp_|xox[baprs]-)[a-z0-9_-]{8,}"#,
    ])

    private static let freeformContentRegexes = compile([
        #"(?i)\b(user|developer|system)\s+(asked|requested|said|prompted)\b"#,
        #"(?i)\b(assistant|model)\s+(replied|responded|answered|said)\b"#,
    ])

    private static let confirmationTokenRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_-])[A-Za-z0-9_-]{43}(?![A-Za-z0-9_-])"#
    )
    private static let camelCaseBoundaryRegex = try! NSRegularExpression(
        pattern: #"([a-z0-9])([A-Z])"#
    )
    private static let nonNameCharacterRegex = try! NSRegularExpression(
        pattern: #"[^a-z0-9]+"#
    )

    static var regexObjectIdentitiesForTesting: [ObjectIdentifier] {
        (credentialRegexes + freeformContentRegexes + [
            confirmationTokenRegex, camelCaseBoundaryRegex, nonNameCharacterRegex,
        ]).map(ObjectIdentifier.init)
    }

    static func validate(_ snapshot: RuntimeSnapshot) throws {
        var candidates = [Candidate]()
        appendCanonical(snapshot.id.rawValue, to: &candidates)
        for run in snapshot.runs {
            appendCanonical(
                [
                    run.id.rawValue,
                    run.externalID,
                    run.displayName,
                    run.workingDirectory,
                ].compactMap { $0 },
                to: &candidates
            )
            appendCanonical(run.resourceIDs.map(\.rawValue), to: &candidates)
            appendCanonical(run.findingIDs.map(\.rawValue), to: &candidates)
            switch run.capability {
            case .available:
                break
            case .degraded(let reason), .unavailable(let reason):
                appendFreeform(reason, to: &candidates)
            }
        }
        for resource in snapshot.resources {
            appendCanonical(resource.id.rawValue, to: &candidates)
            switch resource {
            case .process(let process):
                appendCanonical(
                    [
                        process.identity.executablePath,
                        process.commandName,
                        process.workingDirectory,
                    ].compactMap { $0 },
                    to: &candidates
                )
            case .port(let port):
                appendCanonical(
                    [port.transport, port.localAddress, port.ownerProcessID.rawValue],
                    to: &candidates
                )
            case .service(let service):
                appendCanonical(service.label, to: &candidates)
                appendFreeform(service.status, to: &candidates)
            case .browser(let browser):
                appendCanonical(
                    [
                        browser.processID.rawValue,
                        browser.family,
                        browser.externalSessionID,
                    ].compactMap { $0 },
                    to: &candidates
                )
            case .worktree(let worktree):
                appendCanonical(worktree.rootPath, to: &candidates)
            }
        }
        for edge in snapshot.edges {
            appendCanonical(
                [edge.runID.rawValue, edge.resourceID.rawValue, edge.kind],
                to: &candidates
            )
            append(edge.evidence, to: &candidates)
        }
        for finding in snapshot.findings {
            appendCanonical([finding.id.rawValue, finding.ruleVersion], to: &candidates)
            appendCanonical(finding.runIDs.map(\.rawValue), to: &candidates)
            appendCanonical(finding.resourceIDs.map(\.rawValue), to: &candidates)
            append(finding.evidence, to: &candidates)
        }
        for error in snapshot.capabilityErrors {
            appendCanonical([error.capability, error.code], to: &candidates)
            appendFreeform(error.message, to: &candidates)
        }
        for metadata in snapshot.adapterMetadata {
            appendCanonical(metadata.kind.rawValue, to: &candidates)
            if let detectedVersion = metadata.detectedVersion {
                appendFreeform(detectedVersion, to: &candidates)
            }
            switch metadata.capability {
            case .available:
                break
            case .degraded(let reason), .unavailable(let reason):
                appendFreeform(reason, to: &candidates)
            }
        }
        try validate(candidates)
    }

    static func validate(_ plan: ActionPlan) throws {
        var candidates = [Candidate]()
        appendCanonical(
            [plan.id.rawValue, plan.snapshotID.rawValue, plan.findingID.rawValue],
            to: &candidates
        )
        appendCanonical(plan.affectedRunIDs.map(\.rawValue), to: &candidates)
        appendCanonical(plan.affectedResourceIDs.map(\.rawValue), to: &candidates)
        for operation in plan.operations {
            append(operation, to: &candidates)
        }
        for blocker in plan.blockers {
            appendFreeform(blocker.message, to: &candidates)
            append(blocker.evidence, to: &candidates)
        }
        try validate(candidates)
    }

    static func validate(_ receipt: ActionReceipt) throws {
        var candidates = [Candidate]()
        appendCanonical(
            [
                receipt.id.rawValue,
                receipt.planID.rawValue,
                receipt.findingID.rawValue,
                receipt.postActionSnapshotID?.rawValue,
            ].compactMap { $0 },
            to: &candidates
        )
        for blocker in receipt.preconditionResults {
            appendFreeform(blocker.message, to: &candidates)
            append(blocker.evidence, to: &candidates)
        }
        for result in receipt.operationResults {
            append(result.operation, to: &candidates)
            if let errorCode = result.errorCode { appendFreeform(errorCode, to: &candidates) }
        }
        try validate(candidates)
    }

    private static func append(_ operation: PlannedOperation, to candidates: inout [Candidate]) {
        switch operation {
        case .agentControl(let agent, let action, let profile, let identity):
            appendCanonical(
                [agent.rawValue, action, profile, identity.executablePath].compactMap { $0 },
                to: &candidates
            )
        case .launchctl(let label, let action):
            appendCanonical([label, action], to: &candidates)
        case .terminate(let identity):
            appendCanonical(identity.executablePath, to: &candidates)
        }
    }

    private static func append(
        _ evidence: [EvidenceReference],
        to candidates: inout [Candidate]
    ) {
        for item in evidence {
            appendFreeform([item.source, item.key], to: &candidates)
        }
    }

    private static func appendCanonical(_ value: String, to candidates: inout [Candidate]) {
        candidates.append(Candidate(value: value, trust: .canonical))
    }

    private static func appendCanonical(_ values: [String], to candidates: inout [Candidate]) {
        candidates += values.map { Candidate(value: $0, trust: .canonical) }
    }

    private static func appendFreeform(_ value: String, to candidates: inout [Candidate]) {
        candidates.append(Candidate(value: value, trust: .freeform))
    }

    private static func appendFreeform(_ values: [String], to candidates: inout [Candidate]) {
        candidates += values.map { Candidate(value: $0, trust: .freeform) }
    }

    private static func validate(_ candidates: [Candidate]) throws {
        for candidate in candidates {
            let value = candidate.value
            if credentialRegexes.contains(where: { matches($0, in: value) })
                || containsProhibitedMarker(value) || containsRawPayload(value)
            {
                throw PersistenceError.privacyViolation
            }
            guard candidate.trust == .freeform else { continue }
            if matches(confirmationTokenRegex, in: value)
                || freeformContentRegexes.contains(where: { matches($0, in: value) })
            {
                throw PersistenceError.privacyViolation
            }
        }
    }

    private static func containsProhibitedMarker(_ value: String) -> Bool {
        guard let delimiter = value.firstIndex(where: { $0 == ":" || $0 == "=" }) else {
            return false
        }
        let label = normalizeName(String(value[..<delimiter]))
        return prohibitedCategories.contains(where: {
            label == $0 || label.hasSuffix(" \($0)")
        })
    }

    private static func containsRawPayload(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{") || trimmed.hasPrefix("[") else { return false }
        guard let data = trimmed.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data)
        else {
            return true
        }
        return containsProhibitedRawKey(object)
    }

    private static func containsProhibitedRawKey(_ object: Any) -> Bool {
        if let dictionary = object as? [String: Any] {
            for (key, value) in dictionary {
                if rawPayloadKeys.contains(normalizeName(key))
                    || containsProhibitedRawKey(value)
                {
                    return true
                }
            }
        } else if let array = object as? [Any] {
            return array.contains(where: containsProhibitedRawKey)
        }
        return false
    }

    private static func normalizeName(_ value: String) -> String {
        let camelSeparated = camelCaseBoundaryRegex.stringByReplacingMatches(
            in: value,
            range: NSRange(value.startIndex..<value.endIndex, in: value),
            withTemplate: "$1 $2"
        )
        let lowercased = camelSeparated.lowercased()
        return nonNameCharacterRegex.stringByReplacingMatches(
            in: lowercased,
            range: NSRange(lowercased.startIndex..<lowercased.endIndex, in: lowercased),
            withTemplate: " "
        ).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func compile(_ patterns: [String]) -> [NSRegularExpression] {
        patterns.map { try! NSRegularExpression(pattern: $0) }
    }

    private static func matches(_ regex: NSRegularExpression, in value: String) -> Bool {
        regex.firstMatch(
            in: value,
            range: NSRange(value.startIndex..<value.endIndex, in: value)
        ) != nil
    }
}
