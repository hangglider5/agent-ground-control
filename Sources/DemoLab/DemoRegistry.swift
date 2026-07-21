import Darwin
import Foundation
import GroundControlModel

public enum DemoScenarioID: String, Codable, CaseIterable, Sendable {
    case orphanBrowser
    case portConflict
    case dirtyWorktree
    case adapterTimeout
}

public struct DemoRegistryRun: Codable, Sendable, Equatable {
    public let runID: RunID
    public var fixtureProcessIdentities: [ProcessIdentity]
    public var ports: [UInt16]
    public var worktreePaths: [String]
    public let intendedLifecycle: RunLifecycle

    public init(
        runID: RunID,
        fixtureProcessIdentities: [ProcessIdentity] = [],
        ports: [UInt16] = [],
        worktreePaths: [String] = [],
        intendedLifecycle: RunLifecycle
    ) {
        self.runID = runID
        self.fixtureProcessIdentities = fixtureProcessIdentities
        self.ports = ports
        self.worktreePaths = worktreePaths
        self.intendedLifecycle = intendedLifecycle
    }
}

public struct DemoRegistry: Codable, Sendable, Equatable {
    public var runs: [DemoRegistryRun]

    public init(runs: [DemoRegistryRun] = []) {
        self.runs = runs
    }
}

public struct DemoRegistryStore: Sendable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public func read() throws -> DemoRegistry {
        try withFileLock {
            guard FileManager.default.fileExists(atPath: url.path) else {
                return DemoRegistry()
            }
            return try JSONDecoder.groundControl.decode(
                DemoRegistry.self,
                from: Data(contentsOf: url)
            )
        }
    }

    public func write(_ registry: DemoRegistry) throws {
        try withFileLock {
            try writeUnlocked(registry)
        }
    }

    public func appendRuns(_ runs: [DemoRegistryRun]) throws {
        try withFileLock {
            var registry = try readUnlocked()
            let existing = Set(registry.runs.map(\.runID))
            guard existing.isDisjoint(with: Set(runs.map(\.runID))) else {
                throw DemoRegistryStoreError.duplicateRun
            }
            registry.runs.append(contentsOf: runs)
            registry.runs.sort { $0.runID.rawValue < $1.runID.rawValue }
            try writeUnlocked(registry)
        }
    }

    public func registerFixture(
        runID: RunID,
        identity: ProcessIdentity,
        port: UInt16?
    ) throws {
        try withFileLock {
            var registry: DemoRegistry
            if FileManager.default.fileExists(atPath: url.path) {
                registry = try JSONDecoder.groundControl.decode(
                    DemoRegistry.self,
                    from: Data(contentsOf: url)
                )
            } else {
                registry = DemoRegistry()
            }

            let index: Int
            if let existing = registry.runs.firstIndex(where: { $0.runID == runID }) {
                index = existing
            } else {
                registry.runs.append(
                    DemoRegistryRun(runID: runID, intendedLifecycle: .live)
                )
                index = registry.runs.index(before: registry.runs.endIndex)
            }
            if !registry.runs[index].fixtureProcessIdentities.contains(identity) {
                registry.runs[index].fixtureProcessIdentities.append(identity)
            }
            if let port, !registry.runs[index].ports.contains(port) {
                registry.runs[index].ports.append(port)
            }
            registry.runs[index].fixtureProcessIdentities.sort { $0.pid < $1.pid }
            registry.runs[index].ports.sort()
            try writeUnlocked(registry)
        }
    }

    private func withFileLock<T>(_ operation: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let descriptor = open(url.path + ".lock", O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { flock(descriptor, LOCK_UN) }
        return try operation()
    }

    private func writeUnlocked(_ registry: DemoRegistry) throws {
        let data = try JSONEncoder.groundControl.encode(registry)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: url.path
        )
    }

    private func readUnlocked() throws -> DemoRegistry {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return DemoRegistry()
        }
        return try JSONDecoder.groundControl.decode(
            DemoRegistry.self,
            from: Data(contentsOf: url)
        )
    }
}

public enum DemoRegistryStoreError: Error, Equatable {
    case duplicateRun
}

public enum DemoProcessIdentityError: Error, Equatable {
    case unavailable(Int32)
}

public enum DemoProcessIdentity {
    public static func current() throws -> ProcessIdentity {
        try read(pid: getpid())
    }

    public static func stillMatches(_ expected: ProcessIdentity) -> Bool {
        guard let actual = try? read(pid: expected.pid) else { return false }
        return actual == expected
    }

    static func read(pid: pid_t) throws -> ProcessIdentity {
        var bsdInfo = proc_bsdinfo()
        let expectedSize = MemoryLayout<proc_bsdinfo>.size
        let bytesRead = withUnsafeMutablePointer(to: &bsdInfo) { pointer in
            proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, pointer, Int32(expectedSize))
        }
        guard bytesRead == expectedSize else {
            throw DemoProcessIdentityError.unavailable(errno)
        }

        var executableBuffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let pathLength = executableBuffer.withUnsafeMutableBytes { buffer in
            proc_pidpath(pid, buffer.baseAddress, UInt32(buffer.count))
        }
        guard pathLength > 0 else {
            throw DemoProcessIdentityError.unavailable(errno)
        }
        let path = String(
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
            executablePath: path
        )
    }
}
