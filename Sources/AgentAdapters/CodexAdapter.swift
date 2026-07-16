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

protocol CodexSocketOpening: Sendable {
    func open(_ socketURL: URL) async throws
}

struct POSIXCodexSocketInspector: CodexControlSocketInspecting {
    func inspect(_ socketURL: URL, currentUID: uid_t) -> CodexControlSocketStatus {
        let parentURL = socketURL.deletingLastPathComponent()
        var parent = stat()
        guard lstat(parentURL.path, &parent) == 0 else {
            return errno == ENOENT ? .absent : .untrusted
        }
        guard (parent.st_mode & S_IFMT) == S_IFDIR,
            parent.st_uid == currentUID,
            (parent.st_mode & 0o777) == 0o700
        else { return .untrusted }

        var socket = stat()
        guard lstat(socketURL.path, &socket) == 0 else {
            return errno == ENOENT ? .absent : .untrusted
        }
        guard (socket.st_mode & S_IFMT) == S_IFSOCK,
            socket.st_uid == currentUID,
            (socket.st_mode & 0o777) == 0o600,
            socket.st_nlink == 1
        else { return .untrusted }
        return .trusted
    }
}

private struct DisabledCodexSocketOpener: CodexSocketOpening {
    func open(_: URL) async throws {
        preconditionFailure("Pinned Codex observer transport must remain disabled")
    }
}

public struct CodexAdapter: AgentAdapter {
    static let pinnedCommit = "800715d201651a2a07c2706dca10400109dae3d3"
    static let observerTransportEnabled = false
    static let missingObserverCapabilities = [
        "noAutoSubscribe", "projectedContentFreeMetadataRPC",
    ]

    public let kind = AgentKind.codex
    private let socketURL: URL
    private let currentUID: uid_t
    private let inspector: any CodexControlSocketInspecting
    private let opener: any CodexSocketOpening
    private let configuredPathIsTrusted: Bool

    public init() {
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

    public func probe(context _: AdapterProbeContext) async throws -> AdapterProbeResult {
        _ = opener
        guard configuredPathIsTrusted else {
            return unavailable("codex_control_socket_untrusted")
        }
        switch inspector.inspect(socketURL, currentUID: currentUID) {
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
