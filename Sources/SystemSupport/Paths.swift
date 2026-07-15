import Darwin
import Foundation

public enum GroundControlPathsError: Error, Equatable {
    case socketPathTooLong
}

public struct GroundControlPaths: Sendable, Equatable {
    public let databaseURL: URL
    public let runtimeDirectoryURL: URL
    public let socketURL: URL
    public let demoRegistryURL: URL

    public var demoDirectoryURL: URL {
        demoRegistryURL.deletingLastPathComponent()
    }

    public init(
        databaseURL: URL,
        runtimeDirectoryURL: URL,
        socketURL: URL,
        demoRegistryURL: URL
    ) throws {
        let maximumSocketPathBytes = MemoryLayout<sockaddr_un>.size - 2
        guard socketURL.path.utf8.count < maximumSocketPathBytes else {
            throw GroundControlPathsError.socketPathTooLong
        }

        try FileManager.default.createDirectory(
            at: runtimeDirectoryURL,
            withIntermediateDirectories: true
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: runtimeDirectoryURL.path
        )

        self.databaseURL = databaseURL
        self.runtimeDirectoryURL = runtimeDirectoryURL
        self.socketURL = socketURL
        self.demoRegistryURL = demoRegistryURL
    }

    public static func live() throws -> GroundControlPaths {
        let applicationSupport = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ).appendingPathComponent("AgentGroundControl", isDirectory: true)
        let runtimeDirectory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("agent-ground-control-\(getuid())", isDirectory: true)

        return try GroundControlPaths(
            databaseURL: applicationSupport.appendingPathComponent("ground-control.sqlite3"),
            runtimeDirectoryURL: runtimeDirectory,
            socketURL: runtimeDirectory.appendingPathComponent("agentd.sock"),
            demoRegistryURL:
                applicationSupport
                .appendingPathComponent("demo", isDirectory: true)
                .appendingPathComponent("registry.json")
        )
    }
}
