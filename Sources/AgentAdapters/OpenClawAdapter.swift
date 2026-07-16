import Darwin
import Foundation
import GroundControlModel
import RuntimeObserver
import SystemSupport

protocol ExecutableTrustChecking: Sendable {
    func isTrustedDirectExecutable(_ path: String) -> Bool
}

struct POSIXDirectExecutableTrust: ExecutableTrustChecking {
    func isTrustedDirectExecutable(_ path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        var metadata = stat()
        guard lstat(path, &metadata) == 0,
            (metadata.st_mode & S_IFMT) == S_IFREG,
            (metadata.st_mode & 0o111) != 0,
            (metadata.st_mode & 0o022) == 0
        else { return false }
        return true
    }
}

public struct OpenClawAdapter: AgentAdapter {
    public let kind = AgentKind.openClaw
    private let runner: any CommandRunning
    private let currentUID: uid_t
    private let executableTrust: any ExecutableTrustChecking

    public init() {
        runner = ProcessGroupCommandRunner()
        currentUID = getuid()
        executableTrust = POSIXDirectExecutableTrust()
    }

    init(
        runner: any CommandRunning,
        currentUID: uid_t,
        executableTrust: any ExecutableTrustChecking
    ) {
        self.runner = runner
        self.currentUID = currentUID
        self.executableTrust = executableTrust
    }

    public func probe(context: AdapterProbeContext) async throws -> AdapterProbeResult {
        guard let candidate = candidate(in: context.baseObservations) else {
            return result(
                capability: .unavailable(reason: "openclaw_direct_process_not_present")
            )
        }

        let arguments =
            (candidate.profile.map { ["--profile", $0] } ?? [])
            + ["gateway", "status", "--json", "--no-probe"]
        let commandResult: CommandResult
        do {
            commandResult = try await runner.run(
                CommandRequest(
                    executable: candidate.process.identity.executablePath,
                    arguments: arguments,
                    environment: [:],
                    timeout: .milliseconds(500),
                    maximumOutputBytes: 1_048_576
                ))
        } catch AdapterProbeRunnerError.terminationUnconfirmed {
            return result(
                capability: .degraded(reason: "adapter_probe_termination_unconfirmed")
            )
        } catch {
            return result(capability: .degraded(reason: "openclaw_status_unavailable"))
        }
        guard commandResult.exitCode == 0,
            let status = Self.decodeStatus(commandResult.stdout, candidate: candidate)
        else {
            return result(
                capability: commandResult.exitCode == 0
                    ? .degraded(reason: "openclaw_status_untrusted")
                    : .degraded(reason: "openclaw_status_unavailable")
            )
        }

        let identity = AgentIdentityObservation(
            agentKind: .openClaw,
            externalID: candidate.profile ?? "default",
            displayName: candidate.profile.map { "OpenClaw · \($0)" } ?? "OpenClaw",
            lifecycle: .live,
            rootProcessIdentity: candidate.process.identity,
            workingDirectory: nil,
            evidence: [
                EvidenceReference(
                    source: "openclaw_status",
                    key: candidate.service.label,
                    confidence: .verified,
                    observedAt: context.observedAt
                ),
                EvidenceReference(
                    source: "openclaw_status",
                    key: "pid:\(candidate.process.identity.pid)",
                    confidence: .verified,
                    observedAt: context.observedAt
                ),
                EvidenceReference(
                    source: "openclaw_status",
                    key: "port:\(candidate.port.port)",
                    confidence: .verified,
                    observedAt: context.observedAt
                ),
            ]
        )
        return result(
            capability: .available,
            identities: [identity],
            detectedVersion: status.version
        )
    }

    private struct Candidate: Sendable {
        let process: ProcessObservation
        let service: ServiceObservation
        let port: PortObservation
        let profile: String?
    }

    private struct ReducedStatus: Sendable { let version: String? }

    private func candidate(in batch: ObservationBatch) -> Candidate? {
        let processes = batch.processes.filter {
            $0.identity.uid == currentUID
                && $0.identity.executablePath.hasPrefix("/")
                && URL(fileURLWithPath: $0.identity.executablePath).lastPathComponent == "openclaw"
                && executableTrust.isTrustedDirectExecutable($0.identity.executablePath)
        }
        guard processes.count == 1, let process = processes.first else { return nil }
        let services = batch.services.filter {
            $0.ownerPID == process.identity.pid && Self.profile(for: $0.label) != .invalid
                && $0.status == "running"
        }
        guard services.count == 1, let service = services.first else { return nil }
        let ports = batch.ports.filter {
            $0.ownerProcessID == process.resourceID && $0.transport == "tcp"
        }
        guard ports.count == 1, let port = ports.first else { return nil }
        switch Self.profile(for: service.label) {
        case .defaultProfile:
            return Candidate(process: process, service: service, port: port, profile: nil)
        case .named(let profile):
            return Candidate(process: process, service: service, port: port, profile: profile)
        case .invalid:
            return nil
        }
    }

    private enum Profile: Equatable { case defaultProfile, named(String), invalid }

    private static func profile(for label: String) -> Profile {
        if label == "ai.openclaw.gateway" { return .defaultProfile }
        let prefix = "ai.openclaw."
        guard label.hasPrefix(prefix) else { return .invalid }
        let profile = String(label.dropFirst(prefix.count))
        guard !profile.isEmpty, profile != "gateway", profile.count <= 64,
            profile.allSatisfy({ $0.isLetter || $0.isNumber || "._-".contains($0) })
        else { return .invalid }
        return .named(profile)
    }

    private static func decodeStatus(_ data: Data, candidate: Candidate) -> ReducedStatus? {
        guard data.count <= 1_048_576,
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            Set(root.keys).isSubset(of: allowedTopLevelKeys),
            root["extraServices"] is [Any],
            let service = root["service"] as? [String: Any],
            let label = service["label"] as? String,
            label == candidate.service.label,
            service["loaded"] as? Bool == true,
            let runtime = service["runtime"] as? [String: Any],
            runtime["status"] as? String == "running",
            integer(runtime["pid"]) == Int(candidate.process.identity.pid),
            let gateway = root["gateway"] as? [String: Any],
            integer(gateway["port"]) == Int(candidate.port.port),
            let port = root["port"] as? [String: Any],
            integer(port["port"]) == Int(candidate.port.port),
            port["status"] as? String == "busy"
        else { return nil }

        if let rpc = root["rpc"] as? [String: Any], rpc["ok"] as? Bool != true {
            return nil
        }
        if let expectedProfile = candidate.profile {
            guard let command = service["command"] as? [String: Any],
                let environment = command["environment"] as? [String: Any],
                environment["OPENCLAW_PROFILE"] as? String == expectedProfile
            else { return nil }
        } else if let command = service["command"] as? [String: Any],
            let environment = command["environment"] as? [String: Any],
            let profile = environment["OPENCLAW_PROFILE"] as? String,
            !profile.isEmpty
        {
            return nil
        }

        let version = (root["cli"] as? [String: Any])?["version"] as? String
        guard version == nil || isWhitelistedVersion(version!) else { return nil }
        return ReducedStatus(version: version)
    }

    private static let allowedTopLevelKeys: Set<String> = [
        "cli", "logFile", "service", "config", "gateway", "port", "portCli", "connections",
        "lastError", "rpc", "health", "extraServices", "pluginVersionDrift",
    ]

    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return nil
        }
        let integer = number.intValue
        return number.doubleValue == Double(integer) ? integer : nil
    }

    private static func isWhitelistedVersion(_ value: String) -> Bool {
        guard (1...64).contains(value.count), let first = value.first,
            first.isLetter || first.isNumber
        else { return false }
        return value.allSatisfy { $0.isLetter || $0.isNumber || ".+-_".contains($0) }
    }

    private func result(
        capability: AdapterCapability,
        identities: [AgentIdentityObservation] = [],
        detectedVersion: String? = nil
    ) -> AdapterProbeResult {
        AdapterProbeResult(
            adapter: .openClaw,
            capability: capability,
            identities: identities,
            detectedVersion: detectedVersion
        )
    }
}
