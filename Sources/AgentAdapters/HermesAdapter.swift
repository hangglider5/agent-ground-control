import Darwin
import Foundation
import GroundControlModel
import RuntimeObserver

protocol HermesRuntimeRevalidating: Sendable {
    func validate(identity: ProcessIdentity, port: PortObservation) async -> Bool
}

private struct DarwinHermesRuntimeRevalidator: HermesRuntimeRevalidating {
    private let processReader: any LibProcReading
    private let portObserver: any PortObserving

    init(
        processReader: any LibProcReading = DarwinLibProcReader(),
        portObserver: any PortObserving = PortObserver(runner: ProcessGroupCommandRunner())
    ) {
        self.processReader = processReader
        self.portObserver = portObserver
    }

    func validate(identity: ProcessIdentity, port: PortObservation) async -> Bool {
        guard let record = try? processReader.readAll().first(where: { $0.identity.pid == identity.pid }),
            record.identity == identity
        else { return false }
        let process = ProcessObservation(
            identity: record.identity,
            resourceID: port.ownerProcessID,
            parentPID: record.parentPID,
            commandName: record.commandName,
            cpuPercent: 0,
            residentBytes: record.residentBytes,
            workingDirectory: record.workingDirectory
        )
        guard let ports = try? await portObserver.scan(processes: [process]) else { return false }
        return ports.contains {
            $0.transport == port.transport && $0.localAddress == port.localAddress
                && $0.port == port.port && $0.ownerProcessID == port.ownerProcessID
        }
    }
}

public struct HermesAdapter: AgentAdapter {
    public let kind = AgentKind.hermes
    private let http: any LoopbackHTTPGetting
    private let currentUID: uid_t
    private let executableTrust: any ExecutableTrustChecking
    private let revalidator: any HermesRuntimeRevalidating

    public init() {
        http = LoopbackHTTPClient()
        currentUID = getuid()
        executableTrust = POSIXDirectExecutableTrust()
        revalidator = DarwinHermesRuntimeRevalidator()
    }

    init(
        http: any LoopbackHTTPGetting,
        currentUID: uid_t,
        executableTrust: any ExecutableTrustChecking,
        revalidator: any HermesRuntimeRevalidating
    ) {
        self.http = http
        self.currentUID = currentUID
        self.executableTrust = executableTrust
        self.revalidator = revalidator
    }

    public func probe(context: AdapterProbeContext) async throws -> AdapterProbeResult {
        guard let candidate = candidate(in: context.baseObservations) else {
            return result(capability: .unavailable(reason: "hermes_direct_process_not_present"))
        }
        guard await revalidator.validate(identity: candidate.process.identity, port: candidate.port)
        else { return result(capability: .degraded(reason: "hermes_runtime_identity_changed")) }

        let host = candidate.port.localAddress == "::1" ? "[::1]" : "127.0.0.1"
        guard let url = URL(string: "http://\(host):\(candidate.port.port)/health") else {
            return result(capability: .degraded(reason: "hermes_health_unavailable"))
        }
        let body: Data
        do {
            body = try await http.get(url)
        } catch {
            let stillValid = await revalidator.validate(
                identity: candidate.process.identity,
                port: candidate.port
            )
            return result(
                capability: .degraded(
                    reason: stillValid
                        ? "hermes_health_unavailable" : "hermes_runtime_identity_changed"
                )
            )
        }
        guard await revalidator.validate(identity: candidate.process.identity, port: candidate.port)
        else { return result(capability: .degraded(reason: "hermes_runtime_identity_changed")) }
        guard let health = Self.decodeHealth(body) else {
            return result(capability: .degraded(reason: "hermes_health_untrusted"))
        }

        let identity = AgentIdentityObservation(
            agentKind: .hermes,
            externalID:
                "process:\(candidate.process.identity.pid):\(candidate.process.identity.startedAtMicroseconds)",
            displayName: "Hermes Agent",
            lifecycle: .live,
            rootProcessIdentity: candidate.process.identity,
            workingDirectory: nil,
            evidence: [
                EvidenceReference(
                    source: "hermes_process_runtime",
                    key: "pid:\(candidate.process.identity.pid)",
                    confidence: .verified,
                    observedAt: context.observedAt
                ),
                EvidenceReference(
                    source: "hermes_health",
                    key: "port:\(candidate.port.port)",
                    confidence: .corroborated,
                    observedAt: context.observedAt
                ),
            ]
        )
        return result(
            capability: .available,
            identities: [identity],
            detectedVersion: health.version
        )
    }

    private struct Candidate: Sendable {
        let process: ProcessObservation
        let port: PortObservation
    }

    private struct Health: Sendable { let version: String }

    private func candidate(in batch: ObservationBatch) -> Candidate? {
        let processes = batch.processes.filter { process in
            let basename = URL(fileURLWithPath: process.identity.executablePath).lastPathComponent
            return process.identity.uid == currentUID
                && process.identity.executablePath.hasPrefix("/")
                && (basename == "hermes" || basename == "hermes-agent")
                && executableTrust.isTrustedDirectExecutable(process.identity.executablePath)
        }
        guard processes.count == 1, let process = processes.first else { return nil }
        let ports = batch.ports.filter {
            $0.ownerProcessID == process.resourceID && $0.transport == "tcp"
                && ($0.localAddress == "127.0.0.1" || $0.localAddress == "::1")
        }
        guard ports.count == 1, let port = ports.first else { return nil }
        return Candidate(process: process, port: port)
    }

    private static func decodeHealth(_ data: Data) -> Health? {
        guard data.count <= 1_048_576,
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            Set(root.keys) == ["status", "platform", "version"],
            root["status"] as? String == "ok",
            root["platform"] as? String == "hermes-agent",
            let version = root["version"] as? String,
            isWhitelistedVersion(version)
        else { return nil }
        return Health(version: version)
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
            adapter: .hermes,
            capability: capability,
            identities: identities,
            detectedVersion: detectedVersion
        )
    }
}
