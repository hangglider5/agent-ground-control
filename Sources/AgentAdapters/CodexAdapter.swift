import Darwin
import Foundation
import GroundControlModel

enum CodexControlSocketStatus: Equatable, Sendable {
    case absent
    case untrusted
    case trusted
}

protocol CodexControlSocketInspecting: Sendable {
    func inspect(_ socketURL: URL, currentUID: uid_t) -> CodexControlSocketStatus
}

protocol DeadlineAwareCodexControlSocketInspecting: CodexControlSocketInspecting {
    func inspect(
        _ socketURL: URL,
        currentUID: uid_t,
        deadline: AdapterProbeDeadline
    ) -> CodexControlSocketStatus
}

protocol CodexSocketOpening: Sendable {
    func open(_ socketURL: URL) async throws
}

struct POSIXCodexSocketInspector: CodexControlSocketInspecting {
    func inspect(_ socketURL: URL, currentUID: uid_t) -> CodexControlSocketStatus {
        inspect(
            socketURL,
            currentUID: currentUID,
            deadline: AdapterProbeDeadline(after: ProbeBudgets.adapterTotal)
        )
    }

    func inspect(
        _ socketURL: URL,
        currentUID: uid_t,
        deadline: AdapterProbeDeadline
    ) -> CodexControlSocketStatus {
        SecurePathWalker().inspectPrivateUnixSocket(
            at: socketURL.path,
            currentUID: currentUID,
            privateDirectoryCount: 2,
            deadline: deadline
        )
    }
}

extension POSIXCodexSocketInspector: DeadlineAwareCodexControlSocketInspecting {}

private struct DisabledCodexSocketOpener: CodexSocketOpening {
    func open(_: URL) async throws {
        preconditionFailure("Pinned Codex observer transport must remain disabled")
    }
}

package struct CodexAdapter: AgentAdapter {
    static let pinnedCommit = "800715d201651a2a07c2706dca10400109dae3d3"
    static let observerTransportEnabled = false
    static let missingObserverCapabilities = [
        "noAutoSubscribe", "projectedContentFreeMetadataRPC",
    ]

    package let kind = AgentKind.codex
    private let socketURL: URL
    private let currentUID: uid_t
    private let inspector: any CodexControlSocketInspecting
    private let opener: any CodexSocketOpening
    private let configuredPathIsTrusted: Bool

    package init() {
        let environment = ProcessInfo.processInfo.environment
        let configuredHome = environment["CODEX_HOME"]
        let homePath =
            configuredHome
            ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex", isDirectory: true).path
        configuredPathIsTrusted = configuredHome == nil || homePath.hasPrefix("/")
        socketURL = URL(fileURLWithPath: homePath, isDirectory: true)
            .appendingPathComponent("app-server-control", isDirectory: true)
            .appendingPathComponent("app-server-control.sock")
        currentUID = getuid()
        inspector = POSIXCodexSocketInspector()
        opener = DisabledCodexSocketOpener()
    }

    init(
        socketURL: URL,
        currentUID: uid_t,
        inspector: any CodexControlSocketInspecting,
        opener: any CodexSocketOpening
    ) {
        self.socketURL = socketURL
        self.currentUID = currentUID
        self.inspector = inspector
        self.opener = opener
        configuredPathIsTrusted = socketURL.path.hasPrefix("/")
    }

    package func probe(context: AdapterProbeContext) async throws -> AdapterProbeResult {
        _ = opener
        let deadline = context.deadline ?? AdapterProbeDeadline(after: ProbeBudgets.adapterTotal)
        guard !deadline.isExpired, !Task.isCancelled else {
            return unavailable("adapter_probe_timed_out")
        }
        guard configuredPathIsTrusted else {
            return unavailable("codex_control_socket_untrusted")
        }
        let status: CodexControlSocketStatus
        if let bounded = inspector as? any DeadlineAwareCodexControlSocketInspecting {
            status = bounded.inspect(socketURL, currentUID: currentUID, deadline: deadline)
        } else {
            status = inspector.inspect(socketURL, currentUID: currentUID)
        }
        guard !deadline.isExpired, !Task.isCancelled else {
            return unavailable("adapter_probe_timed_out")
        }
        switch status {
        case .absent:
            return unavailable("codex_control_socket_not_present")
        case .untrusted:
            return unavailable("codex_control_socket_untrusted")
        case .trusted:
            return unavailable("codex_observer_protocol_unsupported")
        }
    }

    private func unavailable(_ reason: String) -> AdapterProbeResult {
        AdapterProbeResult(
            adapter: .codex,
            capability: .unavailable(reason: reason),
            identities: [],
            detectedVersion: nil
        )
    }
}
