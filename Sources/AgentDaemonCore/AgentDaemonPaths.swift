import Darwin
import Foundation
import SystemSupport

public enum AgentDaemonPaths {
    public static func dataDirectory(_ requestedDirectory: URL) throws -> GroundControlPaths {
        let canonicalDirectory = try canonicalizingSystemRootAlias(requestedDirectory)
        let live = try GroundControlPaths.live()
        return try GroundControlPaths(
            databaseURL: canonicalDirectory.appendingPathComponent("ground-control.sqlite3"),
            runtimeDirectoryURL: live.runtimeDirectoryURL,
            socketURL: live.socketURL,
            demoRegistryURL:
                canonicalDirectory
                .appendingPathComponent("demo", isDirectory: true)
                .appendingPathComponent("registry.json")
        )
    }

    private static func canonicalizingSystemRootAlias(_ requestedDirectory: URL) throws -> URL {
        let standardized = requestedDirectory.standardizedFileURL
        for alias in ["/tmp", "/var"]
        where standardized.path == alias || standardized.path.hasPrefix(alias + "/") {
            guard let resolved = Darwin.realpath(alias, nil) else {
                throw AgentDaemonPathsError.invalidDataDirectory
            }
            defer { free(resolved) }
            var canonical = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
            let suffix = standardized.path.dropFirst(alias.count)
            for component in suffix.split(separator: "/") {
                canonical.appendPathComponent(String(component), isDirectory: true)
            }
            return canonical
        }
        return standardized
    }
}

public enum AgentDaemonPathsError: Error, Equatable, Sendable {
    case invalidDataDirectory
}
