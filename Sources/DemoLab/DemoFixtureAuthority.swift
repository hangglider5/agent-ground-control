import Darwin
import Foundation
import GroundControlModel
import SystemSupport

public struct DemoFixtureAuthority: Sendable {
    private static let markerName = ".agent-ground-control-demo-owner"
    private let registryURL: URL
    private let demoDirectoryURL: URL
    private let fixturePath: String?
    private let browserPath: String?
    private let identityMatches: @Sendable (ProcessIdentity) -> Bool

    public init(paths: GroundControlPaths, fixtureExecutableURL: URL) {
        self.init(
            registryURL: paths.demoRegistryURL,
            fixtureExecutableURL: fixtureExecutableURL,
            identityMatches: DemoProcessIdentity.stillMatches
        )
    }

    public init(registryURL: URL, fixtureExecutableURL: URL) {
        self.init(
            registryURL: registryURL,
            fixtureExecutableURL: fixtureExecutableURL,
            identityMatches: DemoProcessIdentity.stillMatches
        )
    }

    init(
        paths: GroundControlPaths,
        fixtureExecutableURL: URL,
        identityMatches: @escaping @Sendable (ProcessIdentity) -> Bool
    ) {
        self.init(
            registryURL: paths.demoRegistryURL,
            fixtureExecutableURL: fixtureExecutableURL,
            identityMatches: identityMatches
        )
    }

    private init(
        registryURL: URL,
        fixtureExecutableURL: URL,
        identityMatches: @escaping @Sendable (ProcessIdentity) -> Bool
    ) {
        let canonicalRegistryPath = Self.canonicalSystemAliasPath(registryURL)
        self.registryURL = URL(fileURLWithPath: canonicalRegistryPath)
        demoDirectoryURL = self.registryURL.deletingLastPathComponent()
        self.identityMatches = identityMatches
        guard let canonicalFixturePath = Self.canonicalExecutablePath(fixtureExecutableURL) else {
            fixturePath = nil
            browserPath = nil
            return
        }
        let fixture = URL(fileURLWithPath: canonicalFixturePath)
        guard fixture.lastPathComponent == "agent-fixture" else {
            fixturePath = nil
            browserPath = nil
            return
        }
        fixturePath = canonicalFixturePath
        browserPath = Self.canonicalExecutablePath(
            fixture.deletingLastPathComponent().appendingPathComponent("agent-browser")
        )
    }

    public func isAuthorizedCurrentIdentity(_ identity: ProcessIdentity) -> Bool {
        isAuthorizedPath(identity) && identityMatches(identity)
    }

    public func isAuthorizedPath(_ identity: ProcessIdentity) -> Bool {
        guard identity.uid == getuid() else { return false }
        guard
            let canonicalExecutablePath = Self.canonicalExecutablePath(
                URL(fileURLWithPath: identity.executablePath)
            )
        else { return false }
        let executable = URL(fileURLWithPath: canonicalExecutablePath)
        switch executable.lastPathComponent {
        case "agent-fixture":
            return canonicalExecutablePath == fixturePath
        case "agent-browser":
            return canonicalExecutablePath == browserPath
        default:
            return false
        }
    }

    public func isFixture(_ identity: ProcessIdentity) -> Bool {
        isAuthorizedPath(identity)
            && URL(fileURLWithPath: identity.executablePath).lastPathComponent == "agent-fixture"
    }

    public func isBrowser(_ identity: ProcessIdentity) -> Bool {
        isAuthorizedPath(identity)
            && URL(fileURLWithPath: identity.executablePath).lastPathComponent == "agent-browser"
    }

    public func isOwnedWorktreePath(_ path: String) -> Bool {
        URL(fileURLWithPath: path).standardizedFileURL.path
            == demoDirectoryURL.appendingPathComponent(
                "dirty-worktree",
                isDirectory: true
            ).standardizedFileURL.path
    }

    func prepareOwnedDirectory() throws {
        guard fixturePath != nil, browserPath != nil else {
            throw DemoControllerError.untrustedDemoDirectory
        }
        let directory = demoDirectoryURL
        var info = stat()
        if lstat(directory.path, &info) == 0 {
            try validateOwnedDirectory()
            return
        }
        guard errno == ENOENT else { throw DemoControllerError.untrustedDemoDirectory }
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        guard chmod(directory.path, 0o700) == 0 else {
            throw DemoControllerError.untrustedDemoDirectory
        }
        let marker = markerURL
        try expectedMarkerData.write(to: marker, options: .withoutOverwriting)
        guard chmod(marker.path, 0o600) == 0 else {
            throw DemoControllerError.untrustedDemoDirectory
        }
        try validateOwnedDirectory()
    }

    func validateOwnedDirectory() throws {
        try validateNode(demoDirectoryURL, type: S_IFDIR, mode: 0o700)
        try validateNode(markerURL, type: S_IFREG, mode: 0o600)
        guard try Data(contentsOf: markerURL) == expectedMarkerData else {
            throw DemoControllerError.untrustedDemoDirectory
        }
        if try pathExists(registryURL) {
            try validateNode(registryURL, type: S_IFREG, mode: 0o600)
        }
        let lock = URL(fileURLWithPath: registryURL.path + ".lock")
        if try pathExists(lock) {
            try validateNode(lock, type: S_IFREG, mode: 0o600)
        }
    }

    func removeOwnedDirectory() throws {
        try validateOwnedDirectory()
        let allowed = Set([
            Self.markerName,
            registryURL.lastPathComponent,
            registryURL.lastPathComponent + ".lock",
            "dirty-worktree",
        ])
        let names = try FileManager.default.contentsOfDirectory(
            atPath: demoDirectoryURL.path
        )
        guard names.allSatisfy(allowed.contains) else {
            throw DemoControllerError.untrustedDemoDirectory
        }
        let dirty = demoDirectoryURL.appendingPathComponent(
            "dirty-worktree",
            isDirectory: true
        )
        if try pathExists(dirty) {
            try validateOwnedTree(dirty)
        }
        try FileManager.default.removeItem(at: demoDirectoryURL)
    }

    private var markerURL: URL {
        demoDirectoryURL.appendingPathComponent(Self.markerName)
    }

    private var expectedMarkerData: Data {
        Data(
            [
                "agent-ground-control-demo/v1",
                "registry=\(registryURL.path)",
                "fixture=\(fixturePath ?? "invalid")",
                "browser=\(browserPath ?? "invalid")",
                "",
            ].joined(separator: "\n")
                .utf8
        )
    }

    private func validateOwnedTree(_ root: URL) throws {
        try validateNode(root, type: S_IFDIR, mode: nil)
        let children = try FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil
        )
        for child in children {
            var info = stat()
            guard lstat(child.path, &info) == 0, info.st_uid == getuid() else {
                throw DemoControllerError.untrustedDemoDirectory
            }
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                try validateOwnedTree(child)
            case S_IFREG:
                guard info.st_nlink == 1 else {
                    throw DemoControllerError.untrustedDemoDirectory
                }
            default:
                throw DemoControllerError.untrustedDemoDirectory
            }
        }
    }

    private func validateNode(_ url: URL, type: mode_t, mode: mode_t?) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0,
            info.st_mode & S_IFMT == type,
            info.st_uid == getuid(),
            mode.map({ info.st_mode & 0o777 == $0 }) ?? true,
            type != S_IFREG || info.st_nlink == 1
        else {
            throw DemoControllerError.untrustedDemoDirectory
        }
    }

    private func pathExists(_ url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 { return true }
        if errno == ENOENT { return false }
        throw DemoControllerError.untrustedDemoDirectory
    }

    private static func canonicalExecutablePath(_ url: URL) -> String? {
        let path = canonicalSystemAliasPath(url)
        var current = URL(fileURLWithPath: "/", isDirectory: true)
        for component in URL(fileURLWithPath: path).pathComponents.dropFirst() {
            current.appendPathComponent(component)
            var info = stat()
            if lstat(current.path, &info) == 0 {
                guard info.st_mode & S_IFMT != S_IFLNK else { return nil }
            } else if errno != ENOENT {
                return nil
            }
        }
        return path
    }

    private static func canonicalSystemAliasPath(_ url: URL) -> String {
        let path = url.standardizedFileURL.path
        if path == "/tmp" || path.hasPrefix("/tmp/") {
            return "/private" + path
        }
        if path == "/var" || path.hasPrefix("/var/") {
            return "/private" + path
        }
        return path
    }
}
