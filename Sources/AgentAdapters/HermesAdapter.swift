import Darwin
import Foundation
import GroundControlModel
import RuntimeObserver

protocol HermesRuntimeRevalidating: Sendable {
    func validate(identity: ProcessIdentity, port: PortObservation) async -> Bool
}

struct DarwinHermesRuntimeRevalidator: HermesRuntimeRevalidating {
    private let processReader: any LibProcReading

    init(processReader: any LibProcReading = DarwinLibProcReader()) {
        self.processReader = processReader
    }

    func validate(identity: ProcessIdentity, port: PortObservation) async -> Bool {
        guard let record = try? processReader.readAll().first(where: { $0.identity.pid == identity.pid }),
            record.identity == identity
        else { return false }
        return port.transport == "tcp"
            && DarwinSocketOwnership.processOwnsListeningPort(
                pid: identity.pid,
                localAddress: port.localAddress,
                port: port.port
            )
    }
}

enum DarwinSocketOwnership {
    static func processOwnsListeningPort(
        pid: pid_t,
        localAddress: String,
        port: UInt16
    ) -> Bool {
        let byteCount = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard byteCount > 0 else { return false }
        var descriptors = [proc_fdinfo](
            repeating: proc_fdinfo(),
            count: Int(byteCount) / MemoryLayout<proc_fdinfo>.stride
        )
        let actualBytes = descriptors.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard actualBytes > 0 else { return false }
        let count = Int(actualBytes) / MemoryLayout<proc_fdinfo>.stride
        return descriptors.prefix(count).contains { descriptor in
            guard descriptor.proc_fdtype == PROX_FDTYPE_SOCKET else { return false }
            var socket = socket_fdinfo()
            let read = proc_pidfdinfo(
                pid,
                descriptor.proc_fd,
                PROC_PIDFDSOCKETINFO,
                &socket,
                Int32(MemoryLayout<socket_fdinfo>.size)
            )
            guard read == MemoryLayout<socket_fdinfo>.size,
                socket.psi.soi_kind == SOCKINFO_TCP,
                socket.psi.soi_proto.pri_tcp.tcpsi_state == TSI_S_LISTEN
            else { return false }
            let internet = socket.psi.soi_proto.pri_tcp.tcpsi_ini
            let observedPort = UInt16(bigEndian: UInt16(truncatingIfNeeded: internet.insi_lport))
            guard observedPort == port else { return false }
            if localAddress == "127.0.0.1", socket.psi.soi_family == AF_INET {
                return internet.insi_laddr.ina_46.i46a_addr4.s_addr == inet_addr("127.0.0.1")
            }
            if localAddress == "::1", socket.psi.soi_family == AF_INET6 {
                var observed = internet.insi_laddr.ina_6
                var expected = in6addr_loopback
                return withUnsafeBytes(of: &observed) { observedBytes in
                    withUnsafeBytes(of: &expected) { expectedBytes in
                        observedBytes.elementsEqual(expectedBytes)
                    }
                }
            }
            return false
        }
    }
}

package struct HermesAdapter: AgentAdapter {
    package let kind = AgentKind.hermes
    private let http: any LoopbackHTTPGetting
    private let currentUID: uid_t
    private let executableTrust: any ExecutableTrustChecking
    private let revalidator: any HermesRuntimeRevalidating

    package init() {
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

    package func probe(context: AdapterProbeContext) async throws -> AdapterProbeResult {
        guard let candidate = candidate(in: context.baseObservations) else {
            return result(capability: .unavailable(reason: "hermes_direct_process_not_present"))
        }
        guard executableTrust.revalidate(candidate.executable),
            await revalidator.validate(identity: candidate.process.identity, port: candidate.port)
        else { return result(capability: .degraded(reason: "hermes_runtime_identity_changed")) }

        let host = candidate.port.localAddress == "::1" ? "[::1]" : "127.0.0.1"
        guard let url = URL(string: "http://\(host):\(candidate.port.port)/health") else {
            return result(capability: .degraded(reason: "hermes_health_unavailable"))
        }
        let body: Data
        do {
            body = try await http.get(url)
        } catch {
            let executableStillValid = executableTrust.revalidate(candidate.executable)
            let runtimeStillValid = await revalidator.validate(
                identity: candidate.process.identity,
                port: candidate.port
            )
            let stillValid = executableStillValid && runtimeStillValid
            return result(
                capability: .degraded(
                    reason: stillValid
                        ? "hermes_health_unavailable" : "hermes_runtime_identity_changed"
                )
            )
        }
        guard executableTrust.revalidate(candidate.executable),
            await revalidator.validate(identity: candidate.process.identity, port: candidate.port)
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
        let executable: ExecutableTrustEvidence
    }

    private struct Health: Sendable { let version: String }

    private func candidate(in batch: ObservationBatch) -> Candidate? {
        let authorized = batch.processes.compactMap {
            process -> (ProcessObservation, ExecutableTrustEvidence)? in
            let basename = URL(fileURLWithPath: process.identity.executablePath).lastPathComponent
            guard process.identity.uid == currentUID,
                process.identity.executablePath.hasPrefix("/"),
                basename == "hermes" || basename == "hermes-agent",
                let evidence = executableTrust.pinTrustedDirectExecutable(
                    process.identity.executablePath,
                    currentUID: currentUID
                )
            else { return nil }
            return (process, evidence)
        }
        guard authorized.count == 1, let (process, executable) = authorized.first else { return nil }
        let ports = batch.ports.filter {
            $0.ownerProcessID == process.resourceID && $0.transport == "tcp"
                && ($0.localAddress == "127.0.0.1" || $0.localAddress == "::1")
        }
        guard ports.count == 1, let port = ports.first else { return nil }
        return Candidate(process: process, port: port, executable: executable)
    }

    private static func decodeHealth(_ data: Data) -> Health? {
        guard data.count <= 1_048_576,
            let root = StrictJSON.parse(data)?.object,
            Set(root.keys) == ["status", "platform", "version"],
            root["status"]?.string == "ok",
            root["platform"]?.string == "hermes-agent",
            let version = root["version"]?.string,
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
