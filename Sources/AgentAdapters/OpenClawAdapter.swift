import Darwin
import Foundation
import GroundControlModel
import RuntimeObserver
import SystemSupport

protocol ExecutableTrustChecking: Sendable {
    func isTrustedDirectExecutable(_ path: String) -> Bool
    func pinTrustedDirectExecutable(
        _ path: String,
        currentUID: uid_t,
        deadline: AdapterProbeDeadline
    ) -> ExecutableTrustEvidence?
    func revalidate(_ evidence: ExecutableTrustEvidence) -> Bool
}

struct ExecutableTrustEvidence: @unchecked Sendable {
    let path: String
    let device: dev_t
    let inode: ino_t
    let pinned: PinnedExecutable?
}

extension ExecutableTrustChecking {
    func pinTrustedDirectExecutable(
        _ path: String,
        currentUID _: uid_t,
        deadline: AdapterProbeDeadline
    ) -> ExecutableTrustEvidence? {
        guard !deadline.isExpired, isTrustedDirectExecutable(path), !deadline.isExpired else {
            return nil
        }
        return ExecutableTrustEvidence(path: path, device: 0, inode: 0, pinned: nil)
    }

    func revalidate(_ evidence: ExecutableTrustEvidence) -> Bool {
        isTrustedDirectExecutable(evidence.path)
    }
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

    func pinTrustedDirectExecutable(
        _ path: String,
        currentUID: uid_t,
        deadline: AdapterProbeDeadline
    ) -> ExecutableTrustEvidence? {
        guard
            let pinned = SecurePathWalker().pinExecutable(
                at: path,
                currentUID: currentUID,
                deadline: deadline
            )
        else {
            return nil
        }
        return ExecutableTrustEvidence(
            path: path,
            device: pinned.device,
            inode: pinned.inode,
            pinned: pinned
        )
    }

    func revalidate(_ evidence: ExecutableTrustEvidence) -> Bool {
        evidence.pinned?.stillMatchesOriginalPath() == true
    }
}

private protocol TrustedCommandRunning: CommandRunning {
    func runTrusted(
        _ request: CommandRequest,
        executable: PinnedExecutable,
        deadline: AdapterProbeDeadline
    ) async throws -> CommandResult
}

private struct ObservedRuntimeRevalidator: HermesRuntimeRevalidating {
    func validate(identity _: ProcessIdentity, port _: PortObservation) async -> Bool { true }
}

extension ProcessGroupCommandRunner: TrustedCommandRunning {
    func runTrusted(
        _ request: CommandRequest,
        executable: PinnedExecutable,
        deadline: AdapterProbeDeadline
    ) async throws -> CommandResult {
        try await runPinned(request, executable: executable, deadline: deadline)
    }
}

package struct OpenClawAdapter: AgentAdapter {
    package let kind = AgentKind.openClaw
    private let runner: any CommandRunning
    private let currentUID: uid_t
    private let executableTrust: any ExecutableTrustChecking
    private let runtimeRevalidator: any HermesRuntimeRevalidating
    private let runtimeValidationGate: RuntimeValidationDeadlineGate

    package init() {
        runner = ProcessGroupCommandRunner()
        currentUID = getuid()
        executableTrust = POSIXDirectExecutableTrust()
        runtimeRevalidator = DarwinHermesRuntimeRevalidator()
        runtimeValidationGate = RuntimeValidationDeadlineGate()
    }

    init(
        runner: any CommandRunning,
        currentUID: uid_t,
        executableTrust: any ExecutableTrustChecking,
        runtimeRevalidator: any HermesRuntimeRevalidating = ObservedRuntimeRevalidator()
    ) {
        self.runner = runner
        self.currentUID = currentUID
        self.executableTrust = executableTrust
        self.runtimeRevalidator = runtimeRevalidator
        runtimeValidationGate = RuntimeValidationDeadlineGate()
    }

    package func probe(context: AdapterProbeContext) async throws -> AdapterProbeResult {
        let deadline = context.deadline ?? AdapterProbeDeadline(after: ProbeBudgets.adapterTotal)
        guard !deadline.isExpired, !Task.isCancelled else { return timedOut() }
        guard let candidate = candidate(in: context.baseObservations, deadline: deadline) else {
            if deadline.isExpired || Task.isCancelled { return timedOut() }
            return result(
                capability: .unavailable(reason: "openclaw_direct_process_not_present")
            )
        }
        guard !deadline.isExpired,
            executableTrust.revalidate(candidate.executable),
            !deadline.isExpired,
            let runtimeValid = await validateRuntime(candidate, deadline: deadline),
            runtimeValid
        else {
            if deadline.isExpired || Task.isCancelled { return timedOut() }
            return result(capability: .degraded(reason: "openclaw_runtime_identity_changed"))
        }

        guard
            let remainingCommandBudget = deadline.remaining(
                reserving: ProbeBudgets.terminationGrace
            ), !Task.isCancelled
        else { return timedOut() }

        let arguments =
            (candidate.profile.map { ["--profile", $0] } ?? [])
            + ["gateway", "status", "--json", "--no-probe"]
        let commandResult: CommandResult
        do {
            let request = CommandRequest(
                executable: candidate.process.identity.executablePath,
                arguments: arguments,
                environment: [:],
                timeout: min(ProbeBudgets.openClawCommand, remainingCommandBudget),
                maximumOutputBytes: 1_048_576
            )
            if let trustedRunner = runner as? any TrustedCommandRunning,
                let pinned = candidate.executable.pinned
            {
                commandResult = try await trustedRunner.runTrusted(
                    request,
                    executable: pinned,
                    deadline: deadline
                )
            } else {
                commandResult = try await runner.run(request)
            }
        } catch AdapterProbeRunnerError.terminationUnconfirmed {
            return result(
                capability: .degraded(reason: "adapter_probe_termination_unconfirmed")
            )
        } catch {
            if deadline.isExpired || Task.isCancelled { return timedOut() }
            return result(capability: .degraded(reason: "openclaw_status_unavailable"))
        }
        guard !deadline.isExpired,
            executableTrust.revalidate(candidate.executable),
            !deadline.isExpired,
            let runtimeStillValid = await validateRuntime(candidate, deadline: deadline),
            runtimeStillValid
        else {
            if deadline.isExpired || Task.isCancelled { return timedOut() }
            return result(capability: .degraded(reason: "openclaw_runtime_identity_changed"))
        }
        guard !deadline.isExpired,
            commandResult.exitCode == 0,
            let status = Self.decodeStatus(commandResult.stdout, candidate: candidate)
        else {
            if deadline.isExpired || Task.isCancelled { return timedOut() }
            return result(
                capability: commandResult.exitCode == 0
                    ? .degraded(reason: "openclaw_status_untrusted")
                    : .degraded(reason: "openclaw_status_unavailable")
            )
        }

        guard !deadline.isExpired, !Task.isCancelled else { return timedOut() }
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
        let executable: ExecutableTrustEvidence
    }

    private struct ReducedStatus: Sendable { let version: String? }

    private func validateRuntime(
        _ candidate: Candidate,
        deadline: AdapterProbeDeadline
    ) async -> Bool? {
        await runtimeValidationGate.perform(before: deadline) {
            if let bounded = runtimeRevalidator as? any DeadlineAwareHermesRuntimeRevalidating {
                return await bounded.validate(
                    identity: candidate.process.identity,
                    port: candidate.port,
                    deadline: deadline
                )
            }
            return await runtimeRevalidator.validate(
                identity: candidate.process.identity,
                port: candidate.port
            )
        }
    }

    private func candidate(in batch: ObservationBatch, deadline: AdapterProbeDeadline) -> Candidate? {
        guard !deadline.isExpired, batch.processes.count <= 1_024 else { return nil }
        let authorized = batch.processes.compactMap { process -> (ProcessObservation, ExecutableTrustEvidence)? in
            guard !deadline.isExpired else { return nil }
            guard process.identity.uid == currentUID,
                process.identity.executablePath.hasPrefix("/"),
                URL(fileURLWithPath: process.identity.executablePath).lastPathComponent == "openclaw",
                let evidence = executableTrust.pinTrustedDirectExecutable(
                    process.identity.executablePath,
                    currentUID: currentUID,
                    deadline: deadline
                )
            else { return nil }
            return (process, evidence)
        }
        guard !deadline.isExpired, batch.services.count <= 1_024, batch.ports.count <= 4_096 else {
            return nil
        }
        guard authorized.count == 1, let (process, executable) = authorized.first else { return nil }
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
            return Candidate(
                process: process, service: service, port: port, profile: nil,
                executable: executable
            )
        case .named(let profile):
            return Candidate(
                process: process, service: service, port: port, profile: profile,
                executable: executable
            )
        case .invalid:
            return nil
        }
    }

    private func timedOut() -> AdapterProbeResult {
        result(capability: .degraded(reason: "adapter_probe_timed_out"))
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
            let root = StrictJSON.parse(data)?.object,
            Set(root.keys).isSubset(of: allowedTopLevelKeys),
            root["extraServices"]?.array != nil,
            let service = root["service"]?.object,
            let label = service["label"]?.string,
            label == candidate.service.label,
            service["loaded"]?.bool == true,
            let runtime = service["runtime"]?.object,
            runtime["status"]?.string == "running",
            runtime["pid"]?.strictInteger == Int(candidate.process.identity.pid),
            let gateway = root["gateway"]?.object,
            gateway["port"]?.strictInteger == Int(candidate.port.port),
            let port = root["port"]?.object,
            port["port"]?.strictInteger == Int(candidate.port.port),
            port["status"]?.string == "busy"
        else { return nil }

        if let rpcValue = root["rpc"] {
            guard let rpc = rpcValue.object, rpc["ok"]?.bool == true else { return nil }
        }
        if let expectedProfile = candidate.profile {
            guard let command = service["command"]?.object,
                let environment = command["environment"]?.object,
                environment["OPENCLAW_PROFILE"]?.string == expectedProfile
            else { return nil }
        } else if let command = service["command"]?.object,
            let environment = command["environment"]?.object,
            let profile = environment["OPENCLAW_PROFILE"]?.string,
            !profile.isEmpty
        {
            return nil
        }

        let version = root["cli"]?.object?["version"]?.string
        guard version == nil || isWhitelistedVersion(version!) else { return nil }
        return ReducedStatus(version: version)
    }

    private static let allowedTopLevelKeys: Set<String> = [
        "cli", "logFile", "service", "config", "gateway", "port", "portCli", "connections",
        "lastError", "rpc", "health", "extraServices", "pluginVersionDrift",
    ]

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
