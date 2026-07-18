import Darwin
import Foundation

enum ResetPhase: Equatable, Sendable, CustomStringConvertible {
    case beforeReplacementIntegrityCheck
    case replacementValidated
    case beforeQuarantineMove(Int)
    case beforeInstallReplacement(Int)
    case beforeOpeningInstalled
    case beforeQuarantineCleanup
    case beforeRestore(Int)

    var description: String {
        switch self {
        case .beforeReplacementIntegrityCheck: "beforeReplacementIntegrityCheck"
        case .replacementValidated: "replacementValidated"
        case .beforeQuarantineMove(let index): "beforeQuarantineMove(\(index))"
        case .beforeInstallReplacement(let index): "beforeInstallReplacement(\(index))"
        case .beforeOpeningInstalled: "beforeOpeningInstalled"
        case .beforeQuarantineCleanup: "beforeQuarantineCleanup"
        case .beforeRestore(let index): "beforeRestore(\(index))"
        }
    }
}

struct PersistenceHooks: Sendable {
    let beforePreflightCopy: @Sendable (URL) throws -> Void
    let beforeOpeningOriginal: @Sendable (SQLiteFileSet) throws -> Void
    let beforeSnapshotCommit: @Sendable () throws -> Void
    let reset: @Sendable (ResetPhase) throws -> Void

    init(
        beforePreflightCopy: @escaping @Sendable (URL) throws -> Void = { _ in },
        beforeOpeningOriginal: @escaping @Sendable (SQLiteFileSet) throws -> Void = { _ in },
        beforeSnapshotCommit: @escaping @Sendable () throws -> Void = {},
        reset: @escaping @Sendable (ResetPhase) throws -> Void = { _ in }
    ) {
        self.beforePreflightCopy = beforePreflightCopy
        self.beforeOpeningOriginal = beforeOpeningOriginal
        self.beforeSnapshotCommit = beforeSnapshotCommit
        self.reset = reset
    }
}

struct SQLiteFileSet: Sendable {
    let databaseURL: URL

    var parentURL: URL { databaseURL.deletingLastPathComponent() }

    var urls: [URL] {
        [
            databaseURL,
            URL(fileURLWithPath: databaseURL.path + "-wal"),
            URL(fileURLWithPath: databaseURL.path + "-shm"),
        ]
    }

    func mapped(into directory: URL, databaseName: String? = nil) -> SQLiteFileSet {
        let name = databaseName ?? databaseURL.lastPathComponent
        return SQLiteFileSet(databaseURL: directory.appendingPathComponent(name))
    }
}

struct SecureSQLiteStorage {
    enum StartupDisposition: Equatable, Sendable {
        case created
        case existing
    }

    struct StartupPreparation: Sendable {
        let disposition: StartupDisposition
        let identities: [FileNodeIdentity?]
    }

    struct FileNodeIdentity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
    }

    private struct FileIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
        let mode: mode_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int

        init(_ value: stat) {
            device = value.st_dev
            inode = value.st_ino
            mode = value.st_mode
            size = value.st_size
            modifiedSeconds = value.st_mtimespec.tv_sec
            modifiedNanoseconds = value.st_mtimespec.tv_nsec
        }
    }

    let files: SQLiteFileSet
    let hooks: PersistenceHooks

    init(databaseURL: URL, hooks: PersistenceHooks) throws {
        let requestedDatabase = URL(fileURLWithPath: databaseURL.path)
        let requestedParent = requestedDatabase.deletingLastPathComponent()
        try Self.preparePrivateParent(requestedParent)
        files = SQLiteFileSet(
            databaseURL: requestedParent.appendingPathComponent(requestedDatabase.lastPathComponent)
        )
        self.hooks = hooks
    }

    func prepareForStartup() throws -> StartupPreparation {
        var identities = try Self.captureFileIdentities(files)
        let states = identities.map { $0 != nil }
        guard states[0] || (!states[1] && !states[2]) else {
            throw PersistenceError.integrityFailed
        }
        guard states[0] else {
            try Self.createExclusiveRegularFile(files.databaseURL)
            identities = try Self.captureFileIdentities(files)
            return StartupPreparation(disposition: .created, identities: identities)
        }

        let preflightDirectory = try Self.createPrivateDirectory(
            parent: files.parentURL,
            prefix: ".sqlite-preflight"
        )
        let copied = files.mapped(into: preflightDirectory)
        do {
            for (source, destination) in zip(files.urls, copied.urls)
            where try Self.regularFileState(source) {
                do {
                    try hooks.beforePreflightCopy(source)
                    try Self.copyExactRegularFile(from: source, to: destination)
                } catch let error as PersistenceError {
                    throw error
                } catch {
                    throw PersistenceError.integrityFailed
                }
            }

            let copyDatabase = try SQLiteDatabase(
                url: copied.databaseURL,
                createIfMissing: false,
                configureForUse: false,
                runQuickCheck: true
            )
            let versionResult: Result<Int, Error>
            do {
                versionResult = .success(try Migrations.schemaVersion(in: copyDatabase))
            } catch {
                versionResult = .failure(error)
            }
            do {
                try copyDatabase.closeChecked()
            } catch {
                throw PersistenceError.recoveryRequired
            }
            let version = try versionResult.get()
            try Self.removePrivateDirectory(
                preflightDirectory,
                databaseName: files.databaseURL.lastPathComponent
            )

            guard version <= Migrations.currentVersion else {
                throw PersistenceError.unsupportedSchema(
                    found: version,
                    supported: Migrations.currentVersion
                )
            }
            return StartupPreparation(disposition: .existing, identities: identities)
        } catch {
            do {
                if try Self.pathExists(preflightDirectory) {
                    try Self.removePrivateDirectory(
                        preflightDirectory,
                        databaseName: files.databaseURL.lastPathComponent
                    )
                }
            } catch {
                throw PersistenceError.cleanupFailed
            }
            if error is PersistenceError { throw error }
            throw PersistenceError.integrityFailed
        }
    }

    static func preparePrivateParent(_ url: URL) throws {
        let path = url.path
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        guard path.hasPrefix("/"), !components.contains("."), !components.contains("..") else {
            throw PersistenceError.untrustedStorage
        }

        switch try openDirectoryChain(path) {
        case .existing(let descriptor):
            guard try canonicalPath(url) == path else {
                _ = close(descriptor)
                throw PersistenceError.untrustedStorage
            }
            let modeSet = fchmod(descriptor, 0o700) == 0
            let closed = close(descriptor) == 0
            guard modeSet, closed else { throw PersistenceError.untrustedStorage }

        case .missingFinal(let parentDescriptor, let name):
            let existingParent = url.deletingLastPathComponent()
            guard try canonicalPath(existingParent) == existingParent.path else {
                _ = close(parentDescriptor)
                throw PersistenceError.untrustedStorage
            }
            guard mkdirat(parentDescriptor, name, 0o700) == 0 else {
                _ = close(parentDescriptor)
                throw PersistenceError.untrustedStorage
            }
            let descriptor = openat(
                parentDescriptor,
                name,
                O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
            )
            let parentClosed = close(parentDescriptor) == 0
            guard descriptor >= 0, parentClosed else {
                if descriptor >= 0 { _ = close(descriptor) }
                throw PersistenceError.untrustedStorage
            }
            let modeSet = fchmod(descriptor, 0o700) == 0
            let closed = close(descriptor) == 0
            guard modeSet, closed else { throw PersistenceError.untrustedStorage }
        }
    }

    static func captureFileIdentities(_ files: SQLiteFileSet) throws -> [FileNodeIdentity?] {
        try files.urls.map(fileNodeIdentity)
    }

    static func validateExpectedIdentities(
        _ expected: [FileNodeIdentity?],
        files: SQLiteFileSet
    ) throws {
        guard expected.count == files.urls.count else {
            throw PersistenceError.untrustedStorage
        }
        for (url, expectedIdentity) in zip(files.urls, expected) {
            guard let expectedIdentity else { continue }
            guard try fileNodeIdentity(url) == expectedIdentity else {
                throw PersistenceError.untrustedStorage
            }
        }
    }

    static func createPrivateDirectory(parent: URL, prefix: String) throws -> URL {
        let url = parent.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        guard url.deletingLastPathComponent().standardizedFileURL == parent.standardizedFileURL,
            mkdir(url.path, 0o700) == 0
        else {
            throw PersistenceError.untrustedStorage
        }
        return url
    }

    static func createExclusiveRegularFile(_ url: URL) throws {
        guard
            try canonicalPath(url.deletingLastPathComponent())
                == url.deletingLastPathComponent().path
        else {
            throw PersistenceError.untrustedStorage
        }
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw PersistenceError.untrustedStorage }

        var openedInfo = stat()
        let regular =
            fstat(descriptor, &openedInfo) == 0
            && openedInfo.st_mode & S_IFMT == S_IFREG
        let modeSet = regular && fchmod(descriptor, 0o600) == 0
        let synchronized = modeSet && fsync(descriptor) == 0
        let closed = close(descriptor) == 0
        guard regular, modeSet, synchronized, closed else {
            var currentInfo = stat()
            if lstat(url.path, &currentInfo) == 0,
                currentInfo.st_dev == openedInfo.st_dev,
                currentInfo.st_ino == openedInfo.st_ino
            {
                guard unlink(url.path) == 0 else { throw PersistenceError.cleanupFailed }
            }
            throw PersistenceError.integrityFailed
        }
    }

    static func enforcePrivateRegularFileMode(_ url: URL) throws {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard descriptor >= 0 else { throw PersistenceError.integrityFailed }

        var info = stat()
        let valid = fstat(descriptor, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
        let modeSet = valid && fchmod(descriptor, 0o600) == 0
        let closeSucceeded = close(descriptor) == 0
        guard valid, modeSet, closeSucceeded else {
            throw PersistenceError.untrustedStorage
        }
    }

    static func regularFileState(_ url: URL) throws -> Bool {
        try fileNodeIdentity(url) != nil
    }

    static func validateRegularFile(_ url: URL) throws {
        guard try regularFileState(url) else { throw PersistenceError.integrityFailed }
    }

    static func pathExists(_ url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 { return true }
        if errno == ENOENT { return false }
        throw PersistenceError.integrityFailed
    }

    static func moveRegularFile(from source: URL, to destination: URL) throws {
        try validateRegularFile(source)
        let destinationExists = try pathExists(destination)
        guard !destinationExists,
            source.deletingLastPathComponent().standardizedFileURL
                == destination.deletingLastPathComponent().standardizedFileURL
                || source.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL
                    == destination.deletingLastPathComponent().standardizedFileURL
                || destination.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL
                    == source.deletingLastPathComponent().standardizedFileURL
        else {
            throw PersistenceError.untrustedStorage
        }
        guard rename(source.path, destination.path) == 0 else {
            throw PersistenceError.resetFailed
        }
    }

    static func removeRegularFile(_ url: URL) throws {
        try validateRegularFile(url)
        guard unlink(url.path) == 0 else { throw PersistenceError.cleanupFailed }
    }

    func scavengePrivateCopies(currentQuarantineLast: URL? = nil) throws {
        let directories = try validatedPrivateCopyDirectories()
        let ordered =
            directories.filter { $0 != currentQuarantineLast }
            + directories.filter { $0 == currentQuarantineLast }
        for directory in ordered {
            try Self.removePrivateDirectory(
                directory,
                databaseName: files.databaseURL.lastPathComponent
            )
        }
    }

    private func validatedPrivateCopyDirectories() throws -> [URL] {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: files.parentURL.path)
        } catch {
            throw PersistenceError.cleanupFailed
        }
        let prefixes = [".reset-quarantine-", ".sqlite-preflight-"]
        var directories: [URL] = []
        for name in names.sorted() where prefixes.contains(where: name.hasPrefix) {
            guard
                let prefix = prefixes.first(where: name.hasPrefix),
                UUID(uuidString: String(name.dropFirst(prefix.count))) != nil
            else {
                throw PersistenceError.untrustedStorage
            }
            let directory = files.parentURL.appendingPathComponent(name, isDirectory: true)
            try Self.validatePrivateDirectory(
                directory,
                databaseName: files.databaseURL.lastPathComponent
            )
            directories.append(directory)
        }
        return directories
    }

    static func removePrivateDirectory(_ url: URL, databaseName: String) throws {
        let names = try validatePrivateDirectory(url, databaseName: databaseName)
        for name in names.sorted() {
            let member = url.appendingPathComponent(name)
            try validateRegularFile(member)
            guard unlink(member.path) == 0 else { throw PersistenceError.cleanupFailed }
        }
        guard rmdir(url.path) == 0 else { throw PersistenceError.cleanupFailed }
    }

    @discardableResult
    private static func validatePrivateDirectory(_ url: URL, databaseName: String) throws
        -> [String]
    {
        var info = stat()
        guard lstat(url.path, &info) == 0,
            info.st_mode & S_IFMT == S_IFDIR,
            info.st_mode & 0o777 == 0o700
        else {
            throw PersistenceError.untrustedStorage
        }
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: url.path)
        } catch {
            throw PersistenceError.cleanupFailed
        }
        let allowed = Set([databaseName, databaseName + "-wal", databaseName + "-shm"])
        guard names.allSatisfy(allowed.contains) else {
            throw PersistenceError.untrustedStorage
        }
        try names.forEach { try validateRegularFile(url.appendingPathComponent($0)) }
        return names
    }

    private static func copyExactRegularFile(from source: URL, to destination: URL) throws {
        var before = stat()
        guard lstat(source.path, &before) == 0,
            before.st_mode & S_IFMT == S_IFREG,
            before.st_mode & 0o777 == 0o600
        else {
            throw PersistenceError.untrustedStorage
        }
        let sourceDescriptor = open(source.path, O_RDONLY | O_NOFOLLOW)
        guard sourceDescriptor >= 0 else { throw PersistenceError.integrityFailed }
        let destinationDescriptor = open(
            destination.path,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW,
            0o600
        )
        guard destinationDescriptor >= 0 else {
            guard close(sourceDescriptor) == 0 else {
                throw PersistenceError.recoveryRequired
            }
            throw PersistenceError.integrityFailed
        }

        var copySucceeded = true
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while copySucceeded {
            let readCount = read(sourceDescriptor, &buffer, buffer.count)
            if readCount == 0 { break }
            if readCount < 0 {
                copySucceeded = false
                break
            }
            var written = 0
            while written < readCount {
                let result = buffer.withUnsafeBytes { bytes in
                    write(
                        destinationDescriptor,
                        bytes.baseAddress!.advanced(by: written),
                        readCount - written
                    )
                }
                if result <= 0 {
                    copySucceeded = false
                    break
                }
                written += result
            }
        }

        var after = stat()
        var copied = stat()
        let metadataSucceeded =
            fstat(sourceDescriptor, &after) == 0
            && fstat(destinationDescriptor, &copied) == 0
        let syncSucceeded = fsync(destinationDescriptor) == 0
        let sourceCloseSucceeded = close(sourceDescriptor) == 0
        let destinationCloseSucceeded = close(destinationDescriptor) == 0
        guard copySucceeded, metadataSucceeded, syncSucceeded,
            sourceCloseSucceeded, destinationCloseSucceeded,
            FileIdentity(before) == FileIdentity(after),
            copied.st_size == before.st_size,
            copied.st_mode & 0o777 == 0o600
        else {
            throw PersistenceError.integrityFailed
        }
    }

    private static func canonicalPath(_ url: URL) throws -> String {
        guard let resolved = realpath(url.path, nil) else {
            throw PersistenceError.untrustedStorage
        }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private enum DirectoryChain {
        case existing(Int32)
        case missingFinal(parentDescriptor: Int32, name: String)
    }

    private static func openDirectoryChain(_ path: String) throws -> DirectoryChain {
        let components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !components.isEmpty else {
            let descriptor = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { throw PersistenceError.untrustedStorage }
            return .existing(descriptor)
        }

        var descriptor = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw PersistenceError.untrustedStorage }
        for (index, component) in components.enumerated() {
            let next = openat(
                descriptor,
                component,
                O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
            )
            if next < 0 {
                let failure = errno
                if failure == ENOENT, index == components.indices.last {
                    return .missingFinal(parentDescriptor: descriptor, name: component)
                }
                _ = close(descriptor)
                throw PersistenceError.untrustedStorage
            }
            guard close(descriptor) == 0 else {
                _ = close(next)
                throw PersistenceError.recoveryRequired
            }
            descriptor = next
        }
        return .existing(descriptor)
    }

    private static func fileNodeIdentity(_ url: URL) throws -> FileNodeIdentity? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw PersistenceError.integrityFailed
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o777 == 0o600 else {
            throw PersistenceError.untrustedStorage
        }
        return FileNodeIdentity(device: info.st_dev, inode: info.st_ino)
    }
}
