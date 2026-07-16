import Darwin
import Foundation

enum SecurePathWalkError: Error {
    case absent
    case untrusted
}

final class PinnedExecutable: @unchecked Sendable {
    let originalPath: String
    let device: dev_t
    let inode: ino_t
    fileprivate let descriptor: Int32
    fileprivate let parentDescriptor: Int32
    fileprivate let finalName: String

    fileprivate init(
        originalPath: String,
        descriptor: Int32,
        parentDescriptor: Int32,
        finalName: String,
        metadata: stat
    ) {
        self.originalPath = originalPath
        self.descriptor = descriptor
        self.parentDescriptor = parentDescriptor
        self.finalName = finalName
        device = metadata.st_dev
        inode = metadata.st_ino
    }

    deinit {
        Darwin.close(descriptor)
        Darwin.close(parentDescriptor)
    }

    func stillMatchesOriginalPath() -> Bool {
        var held = stat()
        var current = stat()
        guard fstat(descriptor, &held) == 0,
            fstatat(parentDescriptor, finalName, &current, AT_SYMLINK_NOFOLLOW) == 0
        else { return false }
        return Self.sameVnode(held, current)
    }

    func makeExecutionLink(stagingArea: PinnedStagingArea) throws -> PinnedExecutionLink {
        try stagingArea.createExecutionLink(for: self)
    }

    private static func sameVnode(_ lhs: stat, _ rhs: stat) -> Bool {
        lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino
            && (rhs.st_mode & S_IFMT) == S_IFREG
    }
}

final class PinnedExecutionLink: @unchecked Sendable {
    let path: String
    private let lock = NSLock()
    private let baseDescriptor: Int32
    private let directoryName: String
    private let directoryDescriptor: Int32
    private var cleaned = false

    fileprivate init(
        path: String,
        baseDescriptor: Int32,
        directoryName: String,
        directoryDescriptor: Int32
    ) {
        self.path = path
        self.baseDescriptor = baseDescriptor
        self.directoryName = directoryName
        self.directoryDescriptor = directoryDescriptor
    }

    deinit { cleanup() }

    private func cleanup() {
        lock.withLock {
            guard !cleaned else { return }
            _ = unlinkat(directoryDescriptor, "probe", 0)
            _ = unlinkat(directoryDescriptor, PinnedStagingArea.markerName, 0)
            Darwin.close(directoryDescriptor)
            _ = unlinkat(baseDescriptor, directoryName, AT_REMOVEDIR)
            Darwin.close(baseDescriptor)
            cleaned = true
        }
    }
}

struct PinnedStagingArea: Sendable {
    static let markerName = ".agent-ground-control-owner"
    static let markerContents = Data("agent-ground-control-exec-v1\n".utf8)

    let baseURL: URL
    let currentUID: uid_t

    init(
        baseURL: URL = URL(fileURLWithPath: "/private/tmp/agent-ground-control-exec-\(getuid())"),
        currentUID: uid_t = getuid()
    ) {
        self.baseURL = baseURL
        self.currentUID = currentUID
    }

    func prepareAndScavenge() throws {
        let descriptor = try openPreparedBase()
        defer { Darwin.close(descriptor) }
        try scavenge(baseDescriptor: descriptor)
    }

    fileprivate func createExecutionLink(for executable: PinnedExecutable) throws
        -> PinnedExecutionLink
    {
        guard executable.stillMatchesOriginalPath() else { throw SecurePathWalkError.untrusted }
        let baseDescriptor = try openPreparedBase()
        do {
            try scavenge(baseDescriptor: baseDescriptor)
            let directoryName = "probe-\(UUID().uuidString.lowercased())"
            guard mkdirat(baseDescriptor, directoryName, 0o700) == 0 else {
                throw SecurePathWalkError.untrusted
            }
            let directoryDescriptor = openat(
                baseDescriptor,
                directoryName,
                O_RDONLY | O_DIRECTORY | O_NOFOLLOW
            )
            guard directoryDescriptor >= 0 else {
                _ = unlinkat(baseDescriptor, directoryName, AT_REMOVEDIR)
                throw SecurePathWalkError.untrusted
            }
            do {
                try createMarker(in: directoryDescriptor)
                guard
                    linkat(
                        executable.parentDescriptor,
                        executable.finalName,
                        directoryDescriptor,
                        "probe",
                        0
                    ) == 0
                else { throw SecurePathWalkError.untrusted }
                var staged = stat()
                guard fstatat(directoryDescriptor, "probe", &staged, AT_SYMLINK_NOFOLLOW) == 0,
                    staged.st_dev == executable.device,
                    staged.st_ino == executable.inode,
                    (staged.st_mode & S_IFMT) == S_IFREG
                else { throw SecurePathWalkError.untrusted }
                return PinnedExecutionLink(
                    path: baseURL.appendingPathComponent(directoryName + "/probe").path,
                    baseDescriptor: baseDescriptor,
                    directoryName: directoryName,
                    directoryDescriptor: directoryDescriptor
                )
            } catch {
                _ = unlinkat(directoryDescriptor, "probe", 0)
                _ = unlinkat(directoryDescriptor, Self.markerName, 0)
                Darwin.close(directoryDescriptor)
                _ = unlinkat(baseDescriptor, directoryName, AT_REMOVEDIR)
                throw error
            }
        } catch {
            Darwin.close(baseDescriptor)
            throw error
        }
    }

    private func openPreparedBase() throws -> Int32 {
        guard baseURL.path.hasPrefix("/private/tmp/"),
            baseURL.deletingLastPathComponent().path == "/private/tmp",
            !baseURL.lastPathComponent.isEmpty
        else { throw SecurePathWalkError.untrusted }
        let temporary = open("/private/tmp", O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard temporary >= 0 else { throw SecurePathWalkError.untrusted }
        defer { Darwin.close(temporary) }
        let name = baseURL.lastPathComponent
        var created = false
        if mkdirat(temporary, name, 0o700) == 0 {
            created = true
        } else if errno != EEXIST {
            throw SecurePathWalkError.untrusted
        }
        let descriptor = openat(temporary, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard descriptor >= 0 else { throw SecurePathWalkError.untrusted }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0,
            (metadata.st_mode & S_IFMT) == S_IFDIR,
            metadata.st_uid == currentUID,
            (metadata.st_mode & 0o777) == 0o700
        else {
            Darwin.close(descriptor)
            throw SecurePathWalkError.untrusted
        }
        do {
            if created { try createMarker(in: descriptor) }
            try validateMarker(in: descriptor)
            return descriptor
        } catch {
            Darwin.close(descriptor)
            throw error
        }
    }

    private func createMarker(in descriptor: Int32) throws {
        let marker = openat(
            descriptor,
            Self.markerName,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW,
            0o600
        )
        guard marker >= 0 else { throw SecurePathWalkError.untrusted }
        defer { Darwin.close(marker) }
        let wrote = Self.markerContents.withUnsafeBytes {
            Darwin.write(marker, $0.baseAddress, $0.count)
        }
        guard wrote == Self.markerContents.count, fsync(marker) == 0 else {
            throw SecurePathWalkError.untrusted
        }
    }

    private func validateMarker(in descriptor: Int32) throws {
        let marker = openat(descriptor, Self.markerName, O_RDONLY | O_NOFOLLOW)
        guard marker >= 0 else { throw SecurePathWalkError.untrusted }
        defer { Darwin.close(marker) }
        var metadata = stat()
        guard fstat(marker, &metadata) == 0,
            (metadata.st_mode & S_IFMT) == S_IFREG,
            metadata.st_uid == currentUID,
            (metadata.st_mode & 0o777) == 0o600,
            metadata.st_nlink == 1,
            metadata.st_size == Self.markerContents.count
        else { throw SecurePathWalkError.untrusted }
        var bytes = [UInt8](repeating: 0, count: Self.markerContents.count)
        guard Darwin.read(marker, &bytes, bytes.count) == bytes.count,
            Data(bytes) == Self.markerContents
        else { throw SecurePathWalkError.untrusted }
    }

    private func scavenge(baseDescriptor: Int32) throws {
        let entries = try directoryEntries(descriptor: baseDescriptor)
            .filter { $0 != Self.markerName }
        var validated = [(name: String, descriptor: Int32, hasProbe: Bool)]()
        do {
            for name in entries {
                guard name.hasPrefix("probe-"), UUID(uuidString: String(name.dropFirst(6))) != nil
                else { throw SecurePathWalkError.untrusted }
                let directory = openat(baseDescriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                guard directory >= 0 else { throw SecurePathWalkError.untrusted }
                do {
                    var metadata = stat()
                    guard fstat(directory, &metadata) == 0,
                        (metadata.st_mode & S_IFMT) == S_IFDIR,
                        metadata.st_uid == currentUID,
                        (metadata.st_mode & 0o777) == 0o700
                    else { throw SecurePathWalkError.untrusted }
                    try validateMarker(in: directory)
                    let inner = try directoryEntries(descriptor: directory)
                        .filter { $0 != Self.markerName }
                    guard inner.isEmpty || inner == ["probe"] else {
                        throw SecurePathWalkError.untrusted
                    }
                    if inner == ["probe"] {
                        var probe = stat()
                        guard fstatat(directory, "probe", &probe, AT_SYMLINK_NOFOLLOW) == 0,
                            (probe.st_mode & S_IFMT) == S_IFREG,
                            probe.st_uid == currentUID,
                            (probe.st_mode & 0o022) == 0,
                            probe.st_nlink >= 2
                        else { throw SecurePathWalkError.untrusted }
                    }
                    validated.append((name, directory, inner == ["probe"]))
                } catch {
                    Darwin.close(directory)
                    throw error
                }
            }
        } catch {
            validated.forEach { Darwin.close($0.descriptor) }
            throw error
        }
        for residue in validated {
            if residue.hasProbe { _ = unlinkat(residue.descriptor, "probe", 0) }
            _ = unlinkat(residue.descriptor, Self.markerName, 0)
            Darwin.close(residue.descriptor)
            guard unlinkat(baseDescriptor, residue.name, AT_REMOVEDIR) == 0 else {
                throw SecurePathWalkError.untrusted
            }
        }
    }

    private func directoryEntries(descriptor: Int32) throws -> [String] {
        let duplicate = dup(descriptor)
        guard duplicate >= 0, let directory = fdopendir(duplicate) else {
            if duplicate >= 0 { Darwin.close(duplicate) }
            throw SecurePathWalkError.untrusted
        }
        defer { closedir(directory) }
        var names = [String]()
        while let entry = readdir(directory) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                    String(cString: $0)
                }
            }
            if name != "." && name != ".." { names.append(name) }
        }
        return names.sorted()
    }
}

struct SecurePathWalker: Sendable {
    func pinExecutable(at path: String, currentUID: uid_t) -> PinnedExecutable? {
        do {
            let parent = try walkToParent(of: path)
            let descriptor = openat(parent.descriptor, parent.finalName, O_RDONLY | O_NOFOLLOW)
            guard descriptor >= 0 else {
                Darwin.close(parent.descriptor)
                return nil
            }
            var metadata = stat()
            guard fstat(descriptor, &metadata) == 0,
                (metadata.st_mode & S_IFMT) == S_IFREG,
                metadata.st_uid == currentUID,
                (metadata.st_mode & 0o111) != 0,
                (metadata.st_mode & 0o022) == 0
            else {
                Darwin.close(descriptor)
                Darwin.close(parent.descriptor)
                return nil
            }
            return PinnedExecutable(
                originalPath: path,
                descriptor: descriptor,
                parentDescriptor: parent.descriptor,
                finalName: parent.finalName,
                metadata: metadata
            )
        } catch {
            return nil
        }
    }

    func inspectPrivateUnixSocket(
        at path: String,
        currentUID: uid_t,
        privateDirectoryCount: Int
    ) -> CodexControlSocketStatus {
        do {
            let parent = try walkToParent(of: path, recordMetadata: true)
            defer { Darwin.close(parent.descriptor) }
            guard
                parent.directoryMetadata.suffix(privateDirectoryCount).allSatisfy({ metadata in
                    metadata.st_uid == currentUID && (metadata.st_mode & 0o777) == 0o700
                })
            else { return .untrusted }
            var socket = stat()
            guard fstatat(parent.descriptor, parent.finalName, &socket, AT_SYMLINK_NOFOLLOW) == 0
            else { return errno == ENOENT ? .absent : .untrusted }
            guard (socket.st_mode & S_IFMT) == S_IFSOCK,
                socket.st_uid == currentUID,
                (socket.st_mode & 0o777) == 0o600,
                socket.st_nlink == 1
            else { return .untrusted }
            return .trusted
        } catch SecurePathWalkError.absent {
            return .absent
        } catch {
            return .untrusted
        }
    }

    private struct ParentWalk {
        let descriptor: Int32
        let finalName: String
        let directoryMetadata: [stat]
    }

    private func walkToParent(of path: String, recordMetadata: Bool = false) throws -> ParentWalk {
        guard path.hasPrefix("/"), !path.contains("//") else {
            throw SecurePathWalkError.untrusted
        }
        let components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !components.isEmpty,
            components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
            path == "/" + components.joined(separator: "/")
        else { throw SecurePathWalkError.untrusted }

        var current = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard current >= 0 else { throw SecurePathWalkError.untrusted }
        var metadataHistory: [stat] = []
        for component in components.dropLast() {
            let next = openat(current, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard next >= 0 else {
                let saved = errno
                Darwin.close(current)
                throw saved == ENOENT ? SecurePathWalkError.absent : SecurePathWalkError.untrusted
            }
            Darwin.close(current)
            current = next
            var metadata = stat()
            guard fstat(current, &metadata) == 0,
                (metadata.st_mode & S_IFMT) == S_IFDIR,
                Self.isSafeDirectory(metadata)
            else {
                Darwin.close(current)
                throw SecurePathWalkError.untrusted
            }
            if recordMetadata { metadataHistory.append(metadata) }
        }
        return ParentWalk(
            descriptor: current,
            finalName: components.last!,
            directoryMetadata: metadataHistory
        )
    }

    private static func isSafeDirectory(_ metadata: stat) -> Bool {
        if (metadata.st_mode & 0o022) == 0 { return true }
        return metadata.st_uid == 0 && (metadata.st_mode & S_ISVTX) != 0
    }
}
