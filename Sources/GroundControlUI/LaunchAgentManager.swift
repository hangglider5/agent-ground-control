import CoreFoundation
import Darwin
import Foundation
import ServiceManagement

public enum LaunchAgentStatus: Equatable, Sendable {
    case notRegistered
    case enabled
    case requiresApproval
    case registrationRecordMissing
    case notFound

    var settingsPresentation: LaunchAgentSettingsPresentation {
        switch self {
        case .notRegistered:
            LaunchAgentSettingsPresentation(
                description: "Not registered",
                registrationActionTitle: "Enable automatic daemon startup"
            )
        case .enabled:
            LaunchAgentSettingsPresentation(
                description: "Enabled",
                registrationActionTitle: nil
            )
        case .requiresApproval:
            LaunchAgentSettingsPresentation(
                description: "Approval required",
                registrationActionTitle: nil
            )
        case .registrationRecordMissing:
            LaunchAgentSettingsPresentation(
                description: "Registration required",
                registrationActionTitle: "Register automatic daemon startup"
            )
        case .notFound:
            LaunchAgentSettingsPresentation(
                description: "Packaged service unavailable",
                registrationActionTitle: nil
            )
        }
    }
}

struct LaunchAgentSettingsPresentation: Equatable, Sendable {
    let description: String
    let registrationActionTitle: String?
}

enum LaunchAgentResourceValidation: Equatable, Sendable {
    case available
    case unavailable(String)
}

enum LaunchAgentServiceStatus: Equatable, Sendable {
    case notRegistered
    case enabled
    case requiresApproval
    case notFound
    case unknown
}

enum LaunchAgentManagerError: Error, Equatable, CustomStringConvertible {
    case packagedResourcesUnavailable(String)

    var description: String {
        switch self {
        case .packagedResourcesUnavailable(let reason):
            "Packaged LaunchAgent resources are unavailable: \(reason)"
        }
    }
}

enum LaunchAgentFileKind: Sendable {
    case directory
    case plist
    case helper
}

struct LaunchAgentFileMetadata: Equatable, Sendable {
    let mode: mode_t
    let ownerUID: uid_t
    let linkCount: nlink_t
    let device: dev_t
    let inode: ino_t

    init(
        mode: mode_t,
        ownerUID: uid_t,
        linkCount: nlink_t,
        device: dev_t = 0,
        inode: ino_t = 0
    ) {
        self.mode = mode
        self.ownerUID = ownerUID
        self.linkCount = linkCount
        self.device = device
        self.inode = inode
    }
}

struct LaunchAgentValidationHooks {
    let beforeFinalIdentityCheck: () throws -> Void

    init(beforeFinalIdentityCheck: @escaping () throws -> Void = {}) {
        self.beforeFinalIdentityCheck = beforeFinalIdentityCheck
    }
}

enum LaunchAgentBundleValidator {
    static let bundleProgram = "Contents/Resources/agentd"
    static let serviceLabel = "io.github.hangglider5.agent-ground-control.agentd"

    static func validate(
        bundleURL: URL,
        hooks: LaunchAgentValidationHooks = LaunchAgentValidationHooks()
    ) -> LaunchAgentResourceValidation {
        let currentUID = getuid()
        let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let fileFlags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC

        let bundleDescriptor = Darwin.open(bundleURL.path, directoryFlags)
        guard bundleDescriptor >= 0,
            let bundleMetadata = trustedMetadata(
                descriptor: bundleDescriptor,
                kind: .directory,
                currentUID: currentUID
            )
        else {
            if bundleDescriptor >= 0 { _ = Darwin.close(bundleDescriptor) }
            return .unavailable("App bundle directory is unavailable.")
        }
        defer { _ = Darwin.close(bundleDescriptor) }

        let contentsDescriptor = Darwin.openat(bundleDescriptor, "Contents", directoryFlags)
        guard contentsDescriptor >= 0,
            let contentsMetadata = trustedMetadata(
                descriptor: contentsDescriptor,
                kind: .directory,
                currentUID: currentUID
            )
        else {
            if contentsDescriptor >= 0 { _ = Darwin.close(contentsDescriptor) }
            return .unavailable("Contents directory is unavailable.")
        }
        defer { _ = Darwin.close(contentsDescriptor) }

        let libraryDescriptor = Darwin.openat(contentsDescriptor, "Library", directoryFlags)
        guard libraryDescriptor >= 0,
            let libraryMetadata = trustedMetadata(
                descriptor: libraryDescriptor,
                kind: .directory,
                currentUID: currentUID
            )
        else {
            if libraryDescriptor >= 0 { _ = Darwin.close(libraryDescriptor) }
            return .unavailable("Library directory is unavailable.")
        }
        defer { _ = Darwin.close(libraryDescriptor) }

        let launchAgentsDescriptor = Darwin.openat(
            libraryDescriptor,
            "LaunchAgents",
            directoryFlags
        )
        guard launchAgentsDescriptor >= 0,
            let launchAgentsMetadata = trustedMetadata(
                descriptor: launchAgentsDescriptor,
                kind: .directory,
                currentUID: currentUID
            )
        else {
            if launchAgentsDescriptor >= 0 { _ = Darwin.close(launchAgentsDescriptor) }
            return .unavailable("LaunchAgents directory is unavailable.")
        }
        defer { _ = Darwin.close(launchAgentsDescriptor) }

        errno = 0
        let plistDescriptor = Darwin.openat(
            launchAgentsDescriptor,
            LaunchAgentManager.plistName,
            fileFlags
        )
        guard plistDescriptor >= 0 else {
            return errno == ENOENT
                ? .unavailable("LaunchAgent plist is missing.")
                : .unavailable("LaunchAgent plist is not a trusted regular file.")
        }
        defer { _ = Darwin.close(plistDescriptor) }
        var plistInfo = stat()
        guard fstat(plistDescriptor, &plistInfo) == 0 else {
            return .unavailable("LaunchAgent plist is not a trusted regular file.")
        }
        let plistMetadata = metadata(from: plistInfo)
        guard isTrustedMetadata(plistMetadata, kind: .plist, currentUID: currentUID),
            plistInfo.st_size > 0,
            plistInfo.st_size <= 65_536,
            let data = readAll(descriptor: plistDescriptor)
        else {
            return .unavailable("LaunchAgent plist is not a trusted regular file.")
        }
        guard
            let plist = try? PropertyListSerialization.propertyList(
                from: data,
                options: [],
                format: nil
            ) as? [String: Any],
            plist["Label"] as? String == serviceLabel
        else {
            return .unavailable("LaunchAgent Label is invalid.")
        }
        guard plist["BundleProgram"] as? String == bundleProgram else {
            return .unavailable("BundleProgram is invalid.")
        }
        let approvedKeys: Set<String> = [
            "BundleProgram", "KeepAlive", "Label", "LimitLoadToSessionType", "ProcessType",
            "RunAtLoad", "ThrottleInterval",
        ]
        guard Set(plist.keys) == approvedKeys,
            isBoolean(plist["RunAtLoad"], equalTo: true),
            isBoolean(plist["KeepAlive"], equalTo: true),
            plist["ProcessType"] as? String == "Background",
            isInteger(plist["ThrottleInterval"], equalTo: 10),
            plist["LimitLoadToSessionType"] as? String == "Aqua"
        else {
            return .unavailable("LaunchAgent job configuration is invalid.")
        }

        let resourcesDescriptor = Darwin.openat(contentsDescriptor, "Resources", directoryFlags)
        guard resourcesDescriptor >= 0,
            let resourcesMetadata = trustedMetadata(
                descriptor: resourcesDescriptor,
                kind: .directory,
                currentUID: currentUID
            )
        else {
            if resourcesDescriptor >= 0 { _ = Darwin.close(resourcesDescriptor) }
            return .unavailable("Resources directory is unavailable.")
        }
        defer { _ = Darwin.close(resourcesDescriptor) }

        errno = 0
        let helperDescriptor = Darwin.openat(resourcesDescriptor, "agentd", fileFlags)
        guard helperDescriptor >= 0 else {
            return errno == ENOENT
                ? .unavailable("agentd helper is missing.")
                : .unavailable("agentd helper is not a regular executable.")
        }
        defer { _ = Darwin.close(helperDescriptor) }
        guard
            let helperMetadata = trustedMetadata(
                descriptor: helperDescriptor,
                kind: .helper,
                currentUID: currentUID
            )
        else {
            return .unavailable("agentd helper is not a regular executable.")
        }

        do {
            try hooks.beforeFinalIdentityCheck()
        } catch {
            return .unavailable("Packaged resource identity changed.")
        }
        var bundlePathInfo = stat()
        guard lstat(bundleURL.path, &bundlePathInfo) == 0,
            entryMatches(bundlePathInfo, metadata: bundleMetadata),
            entryMatches(
                parentDescriptor: bundleDescriptor,
                name: "Contents",
                metadata: contentsMetadata
            ),
            entryMatches(
                parentDescriptor: contentsDescriptor,
                name: "Library",
                metadata: libraryMetadata
            ),
            entryMatches(
                parentDescriptor: libraryDescriptor,
                name: "LaunchAgents",
                metadata: launchAgentsMetadata
            ),
            entryMatches(
                parentDescriptor: launchAgentsDescriptor,
                name: LaunchAgentManager.plistName,
                metadata: plistMetadata
            ),
            entryMatches(
                parentDescriptor: contentsDescriptor,
                name: "Resources",
                metadata: resourcesMetadata
            ),
            entryMatches(
                parentDescriptor: resourcesDescriptor,
                name: "agentd",
                metadata: helperMetadata
            )
        else {
            return .unavailable("Packaged resource identity changed.")
        }
        return .available
    }

    private static func isBoolean(_ value: Any?, equalTo expected: Bool) -> Bool {
        guard let number = value as? NSNumber,
            CFGetTypeID(number) == CFBooleanGetTypeID()
        else {
            return false
        }
        return number.boolValue == expected
    }

    private static func isInteger(_ value: Any?, equalTo expected: Int) -> Bool {
        guard let number = value as? NSNumber,
            CFGetTypeID(number) == CFNumberGetTypeID(),
            !CFNumberIsFloatType(number),
            number.intValue == expected
        else {
            return false
        }
        return true
    }

    static func isTrustedMetadata(
        _ metadata: LaunchAgentFileMetadata,
        kind: LaunchAgentFileKind,
        currentUID: uid_t
    ) -> Bool {
        guard metadata.ownerUID == 0 || metadata.ownerUID == currentUID,
            metadata.mode & 0o022 == 0,
            metadata.linkCount >= 1
        else {
            return false
        }
        switch kind {
        case .directory:
            return metadata.mode & S_IFMT == S_IFDIR
        case .plist:
            return metadata.mode & S_IFMT == S_IFREG && metadata.linkCount == 1
        case .helper:
            return metadata.mode & S_IFMT == S_IFREG
                && metadata.linkCount == 1
                && metadata.mode & 0o111 == 0o111
        }
    }

    private static func trustedMetadata(
        descriptor: Int32,
        kind: LaunchAgentFileKind,
        currentUID: uid_t
    ) -> LaunchAgentFileMetadata? {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return nil }
        let value = metadata(from: info)
        return isTrustedMetadata(value, kind: kind, currentUID: currentUID) ? value : nil
    }

    private static func metadata(from info: stat) -> LaunchAgentFileMetadata {
        LaunchAgentFileMetadata(
            mode: info.st_mode,
            ownerUID: info.st_uid,
            linkCount: info.st_nlink,
            device: info.st_dev,
            inode: info.st_ino
        )
    }

    private static func readAll(descriptor: Int32) -> Data? {
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count > 0 {
                result.append(contentsOf: buffer.prefix(Int(count)))
            } else if count == 0 {
                return result
            } else if errno != EINTR {
                return nil
            }
        }
    }

    private static func entryMatches(
        parentDescriptor: Int32,
        name: String,
        metadata: LaunchAgentFileMetadata
    ) -> Bool {
        var info = stat()
        guard fstatat(parentDescriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            return false
        }
        return entryMatches(info, metadata: metadata)
    }

    private static func entryMatches(
        _ info: stat,
        metadata: LaunchAgentFileMetadata
    ) -> Bool {
        info.st_dev == metadata.device
            && info.st_ino == metadata.inode
            && info.st_mode == metadata.mode
            && info.st_uid == metadata.ownerUID
            && info.st_nlink == metadata.linkCount
    }
}

@MainActor
public final class LaunchAgentManager {
    nonisolated public static let plistName =
        "io.github.hangglider5.agent-ground-control.agentd.plist"

    private let bundleURL: URL
    private let serviceStatus: () -> LaunchAgentServiceStatus
    private let registerService: () throws -> Void
    private let unregisterService: () async throws -> Void
    private let openApprovalSettingsService: () -> Void

    public init() {
        let service = SMAppService.agent(plistName: Self.plistName)
        bundleURL = Bundle.main.bundleURL
        serviceStatus = {
            switch service.status {
            case .notRegistered: .notRegistered
            case .enabled: .enabled
            case .requiresApproval: .requiresApproval
            case .notFound: .notFound
            @unknown default: .unknown
            }
        }
        registerService = { try service.register() }
        unregisterService = { try await service.unregister() }
        openApprovalSettingsService = { SMAppService.openSystemSettingsLoginItems() }
    }

    init(
        bundleURL: URL,
        serviceStatus: @escaping () -> LaunchAgentServiceStatus,
        registerService: @escaping () throws -> Void,
        unregisterService: @escaping () async throws -> Void,
        openApprovalSettings: @escaping () -> Void
    ) {
        self.bundleURL = bundleURL
        self.serviceStatus = serviceStatus
        self.registerService = registerService
        self.unregisterService = unregisterService
        openApprovalSettingsService = openApprovalSettings
    }

    public var status: LaunchAgentStatus {
        guard LaunchAgentBundleValidator.validate(bundleURL: bundleURL) == .available else {
            return .notFound
        }
        return switch serviceStatus() {
        case .notRegistered: .notRegistered
        case .enabled: .enabled
        case .requiresApproval: .requiresApproval
        case .notFound: .registrationRecordMissing
        case .unknown: .notFound
        }
    }

    public func register() throws {
        switch LaunchAgentBundleValidator.validate(bundleURL: bundleURL) {
        case .available:
            try registerService()
        case .unavailable(let reason):
            throw LaunchAgentManagerError.packagedResourcesUnavailable(reason)
        }
    }

    public func unregister() async throws {
        try await unregisterService()
    }

    public func openApprovalSettings() {
        openApprovalSettingsService()
    }
}
