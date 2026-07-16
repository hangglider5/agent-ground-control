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
    let reset: @Sendable (ResetPhase) throws -> Void

    init(
        beforePreflightCopy: @escaping @Sendable (URL) throws -> Void = { _ in },
        reset: @escaping @Sendable (ResetPhase) throws -> Void = { _ in }
    ) {
        self.beforePreflightCopy = beforePreflightCopy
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
    enum StartupDisposition: Equatable {
        case created
        case existing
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
        let canonicalParent = try Self.canonicalPath(requestedParent)
        guard canonicalParent == requestedParent.path else {
            throw PersistenceError.untrustedStorage
        }
        let trustedParent = URL(fileURLWithPath: canonicalParent, isDirectory: true)
        files = SQLiteFileSet(
            databaseURL: trustedParent.appendingPathComponent(requestedDatabase.lastPathComponent)
        )
        self.hooks = hooks
    }

    func prepareForStartup() throws -> StartupDisposition {
        let states = try files.urls.map(Self.regularFileState)
        guard states[0] || (!states[1] && !states[2]) else {
            throw PersistenceError.integrityFailed
        }
        guard states[0] else {
            try Self.createExclusiveRegularFile(files.databaseURL)
            return .created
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
            try Self.removePrivateDirectory(preflightDirectory)

            guard version <= Migrations.currentVersion else {
                throw PersistenceError.unsupportedSchema(
                    found: version,
                    supported: Migrations.currentVersion
                )
            }
            return .existing
        } catch {
            do {
                if try Self.pathExists(preflightDirectory) {
                    try Self.removePrivateDirectory(preflightDirectory)
                }
            } catch {
                throw PersistenceError.cleanupFailed
            }
            if error is PersistenceError { throw error }
            throw PersistenceError.integrityFailed
        }
    }

    static func preparePrivateParent(_ url: URL) throws {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            guard errno == ENOENT, mkdir(url.path, 0o700) == 0 else {
                throw PersistenceError.untrustedStorage
            }
            guard lstat(url.path, &info) == 0 else { throw PersistenceError.untrustedStorage }
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_mode & S_IFMT != S_IFLNK else {
            throw PersistenceError.untrustedStorage
        }
        guard chmod(url.path, 0o700) == 0 else { throw PersistenceError.untrustedStorage }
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
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return false }
            throw PersistenceError.integrityFailed
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o777 == 0o600 else {
            throw PersistenceError.untrustedStorage
        }
        return true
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

    static func removePrivateDirectory(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0,
            info.st_mode & S_IFMT == S_IFDIR,
            info.st_mode & 0o777 == 0o700
        else {
            throw PersistenceError.untrustedStorage
        }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            throw PersistenceError.cleanupFailed
        }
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
}
