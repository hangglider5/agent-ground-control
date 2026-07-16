import Darwin
import Foundation
import GroundControlModel
import RuntimeObserver

protocol HermesRuntimeRevalidating: Sendable {
    func validate(identity: ProcessIdentity, port: PortObservation) async -> Bool
}

protocol DeadlineAwareHermesRuntimeRevalidating: HermesRuntimeRevalidating {
    func validate(
        identity: ProcessIdentity,
        port: PortObservation,
        deadline: AdapterProbeDeadline
    ) async -> Bool
}

protocol TargetedProcessIdentityReading: Sendable {
    func readIdentity(pid: pid_t, deadline: AdapterProbeDeadline) -> ProcessIdentity?
}

struct DarwinTargetedProcessIdentityReader: TargetedProcessIdentityReading {
    func readIdentity(pid: pid_t, deadline: AdapterProbeDeadline) -> ProcessIdentity? {
        guard pid > 0, !deadline.isExpired else { return nil }
        var bsdInfo = proc_bsdinfo()
        let bytesRead = proc_pidinfo(
            pid,
            PROC_PIDTBSDINFO,
            0,
            &bsdInfo,
            Int32(MemoryLayout<proc_bsdinfo>.size)
        )
        guard bytesRead == MemoryLayout<proc_bsdinfo>.size,
            bsdInfo.pbi_pid == pid,
            !deadline.isExpired
        else { return nil }

        var executableBuffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let pathLength = executableBuffer.withUnsafeMutableBytes { buffer in
            proc_pidpath(pid, buffer.baseAddress, UInt32(buffer.count))
        }
        guard pathLength > 0, !deadline.isExpired else { return nil }
        let executablePath = String(
            decoding: executableBuffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) },
            as: UTF8.self
        )
        return ProcessIdentity(
            uid: bsdInfo.pbi_uid,
            pid: Int32(bsdInfo.pbi_pid),
            startedAt: Date(
                timeIntervalSince1970: TimeInterval(bsdInfo.pbi_start_tvsec)
                    + TimeInterval(bsdInfo.pbi_start_tvusec) / 1_000_000
            ),
            executablePath: executablePath
        )
    }
}

struct DarwinHermesRuntimeRevalidator: HermesRuntimeRevalidating {
    private let processReader: any TargetedProcessIdentityReading

    init(processReader: any TargetedProcessIdentityReading = DarwinTargetedProcessIdentityReader()) {
        self.processReader = processReader
    }

    func validate(identity: ProcessIdentity, port: PortObservation) async -> Bool {
        await validate(
            identity: identity,
            port: port,
            deadline: AdapterProbeDeadline(after: ProbeBudgets.adapterTotal)
        )
    }

    func validate(
        identity: ProcessIdentity,
        port: PortObservation,
        deadline: AdapterProbeDeadline
    ) async -> Bool {
        guard !deadline.isExpired else { return false }
        guard processReader.readIdentity(pid: identity.pid, deadline: deadline) == identity,
            !deadline.isExpired
        else { return false }
        return port.transport == "tcp"
            && DarwinSocketOwnership.processOwnsListeningPort(
                pid: identity.pid,
                localAddress: port.localAddress,
                port: port.port,
                deadline: deadline
            )
    }
}

extension DarwinHermesRuntimeRevalidator: DeadlineAwareHermesRuntimeRevalidating {}

enum DarwinSocketOwnership {
    static func processOwnsListeningPort(
        pid: pid_t,
        localAddress: String,
        port: UInt16,
        deadline: AdapterProbeDeadline? = nil
    ) -> Bool {
        guard deadline?.isExpired != true else { return false }
        let byteCount = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        let maximumDescriptorCount = 4_096
        guard byteCount > 0,
            Int(byteCount) <= maximumDescriptorCount * MemoryLayout<proc_fdinfo>.stride
        else { return false }
        var descriptors = [proc_fdinfo](
            repeating: proc_fdinfo(),
            count: Int(byteCount) / MemoryLayout<proc_fdinfo>.stride
        )
        let actualBytes = descriptors.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard actualBytes > 0 else { return false }
        let count = Int(actualBytes) / MemoryLayout<proc_fdinfo>.stride
        for descriptor in descriptors.prefix(count) {
            if deadline?.isExpired == true { return false }
            guard descriptor.proc_fdtype == PROX_FDTYPE_SOCKET else { continue }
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
            else { continue }
            let internet = socket.psi.soi_proto.pri_tcp.tcpsi_ini
            let observedPort = UInt16(bigEndian: UInt16(truncatingIfNeeded: internet.insi_lport))
            guard observedPort == port else { continue }
            if localAddress == "127.0.0.1", socket.psi.soi_family == AF_INET {
                if internet.insi_laddr.ina_46.i46a_addr4.s_addr == inet_addr("127.0.0.1") {
                    return true
                }
            }
            if localAddress == "::1", socket.psi.soi_family == AF_INET6 {
                var observed = internet.insi_laddr.ina_6
                var expected = in6addr_loopback
                let matches = withUnsafeBytes(
                    of: &observed,
                    { observedBytes in
                        withUnsafeBytes(
                            of: &expected,
                            { expectedBytes in
                                observedBytes.elementsEqual(expectedBytes)
                            })
                    })
                if matches { return true }
            }
        }
        return false
    }
}

package struct HermesAdapter: AgentAdapter {
    package let kind = AgentKind.hermes
    private let http: any LoopbackHTTPGetting
    private let currentUID: uid_t
    private let executableTrust: any ExecutableTrustChecking
    private let revalidator: any HermesRuntimeRevalidating
    private let runtimeValidationGate: RuntimeValidationDeadlineGate

    package init() {
        http = LoopbackHTTPClient()
        currentUID = getuid()
        executableTrust = POSIXDirectExecutableTrust()
        revalidator = DarwinHermesRuntimeRevalidator()
        runtimeValidationGate = RuntimeValidationDeadlineGate()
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
        runtimeValidationGate = RuntimeValidationDeadlineGate()
    }

    package func probe(context: AdapterProbeContext) async throws -> AdapterProbeResult {
        let deadline = context.deadline ?? AdapterProbeDeadline(after: ProbeBudgets.adapterTotal)
        guard !deadline.isExpired, !Task.isCancelled else { return timedOut() }
        guard let candidate = candidate(in: context.baseObservations, deadline: deadline) else {
            if deadline.isExpired || Task.isCancelled { return timedOut() }
            return result(capability: .unavailable(reason: "hermes_direct_process_not_present"))
        }
        guard !deadline.isExpired,
            executableTrust.revalidate(candidate.executable),
            !deadline.isExpired,
            let runtimeValid = await validateRuntime(candidate, deadline: deadline),
            runtimeValid
        else {
            if deadline.isExpired || Task.isCancelled { return timedOut() }
            return result(capability: .degraded(reason: "hermes_runtime_identity_changed"))
        }

        let host = candidate.port.localAddress == "::1" ? "[::1]" : "127.0.0.1"
        guard let url = URL(string: "http://\(host):\(candidate.port.port)/health") else {
            return result(capability: .degraded(reason: "hermes_health_unavailable"))
        }
        let body: Data
        do {
            guard let remaining = deadline.remaining(), !Task.isCancelled else {
                return timedOut()
            }
            if let boundedHTTP = http as? any DeadlineAwareLoopbackHTTPGetting {
                body = try await boundedHTTP.get(url, timeout: remaining)
            } else {
                body = try await http.get(url)
            }
        } catch {
            if deadline.isExpired || Task.isCancelled { return timedOut() }
            let executableStillValid = executableTrust.revalidate(candidate.executable)
            let runtimeStillValid = await validateRuntime(candidate, deadline: deadline) ?? false
            let stillValid = executableStillValid && runtimeStillValid
            return result(
                capability: .degraded(
                    reason: stillValid
                        ? "hermes_health_unavailable" : "hermes_runtime_identity_changed"
                )
            )
        }
        guard !deadline.isExpired,
            executableTrust.revalidate(candidate.executable),
            !deadline.isExpired,
            let runtimeStillValid = await validateRuntime(candidate, deadline: deadline),
            runtimeStillValid
        else {
            if deadline.isExpired || Task.isCancelled { return timedOut() }
            return result(capability: .degraded(reason: "hermes_runtime_identity_changed"))
        }
        guard !deadline.isExpired, let health = Self.decodeHealth(body) else {
            if deadline.isExpired || Task.isCancelled { return timedOut() }
            return result(capability: .degraded(reason: "hermes_health_untrusted"))
        }

        guard !deadline.isExpired, !Task.isCancelled else { return timedOut() }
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

    private func candidate(in batch: ObservationBatch, deadline: AdapterProbeDeadline) -> Candidate? {
        guard !deadline.isExpired, batch.processes.count <= 1_024 else { return nil }
        let authorized = batch.processes.compactMap {
            process -> (ProcessObservation, ExecutableTrustEvidence)? in
            guard !deadline.isExpired else { return nil }
            let basename = URL(fileURLWithPath: process.identity.executablePath).lastPathComponent
            guard process.identity.uid == currentUID,
                process.identity.executablePath.hasPrefix("/"),
                basename == "hermes" || basename == "hermes-agent",
                let evidence = executableTrust.pinTrustedDirectExecutable(
                    process.identity.executablePath,
                    currentUID: currentUID,
                    deadline: deadline
                )
            else { return nil }
            return (process, evidence)
        }
        guard !deadline.isExpired, batch.ports.count <= 4_096 else { return nil }
        guard authorized.count == 1, let (process, executable) = authorized.first else { return nil }
        let ports = batch.ports.filter {
            $0.ownerProcessID == process.resourceID && $0.transport == "tcp"
                && ($0.localAddress == "127.0.0.1" || $0.localAddress == "::1")
        }
        guard ports.count == 1, let port = ports.first else { return nil }
        return Candidate(process: process, port: port, executable: executable)
    }

    private func validateRuntime(
        _ candidate: Candidate,
        deadline: AdapterProbeDeadline
    ) async -> Bool? {
        await runtimeValidationGate.perform(before: deadline) {
            if let bounded = revalidator as? any DeadlineAwareHermesRuntimeRevalidating {
                return await bounded.validate(
                    identity: candidate.process.identity,
                    port: candidate.port,
                    deadline: deadline
                )
            }
            return await revalidator.validate(
                identity: candidate.process.identity,
                port: candidate.port
            )
        }
    }

    private func timedOut() -> AdapterProbeResult {
        result(capability: .degraded(reason: "adapter_probe_timed_out"))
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
