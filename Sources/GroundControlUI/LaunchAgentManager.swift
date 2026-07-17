import Foundation
import ServiceManagement

public enum LaunchAgentStatus: Equatable, Sendable {
    case notRegistered
    case enabled
    case requiresApproval
    case notFound
}

@MainActor
public final class LaunchAgentManager {
    public static let plistName = "io.github.hangglider5.agent-ground-control.agentd.plist"

    private let service: SMAppService

    public init() {
        service = SMAppService.agent(plistName: Self.plistName)
    }

    public var status: LaunchAgentStatus {
        switch service.status {
        case .notRegistered: .notRegistered
        case .enabled: .enabled
        case .requiresApproval: .requiresApproval
        case .notFound: .notFound
        @unknown default: .notFound
        }
    }

    public func register() throws {
        try service.register()
    }

    public func unregister() async throws {
        try await service.unregister()
    }

    public func openApprovalSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
