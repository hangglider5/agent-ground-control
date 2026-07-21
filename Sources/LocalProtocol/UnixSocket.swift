import Darwin
import Foundation

public enum UnixSocketError: Error, Equatable, Sendable {
    case invalidRuntimeDirectory
    case daemonUnavailable
    case untrustedExistingPath
    case pathChanged
    case alreadyRunning
    case socketPathTooLong
    case systemCallFailed
    case disconnected
}

private let socketCreationLock = NSLock()

struct UnixSocketHooks: Sendable {
    let beforeStaleQuarantine: @Sendable (URL) throws -> Void
    let beforeOwnedSocketCleanup: @Sendable (URL) throws -> Void
    let afterSubscriptionCommittedBeforeWriter: @Sendable () -> Void

    init(
        beforeStaleQuarantine: @escaping @Sendable (URL) throws -> Void = { _ in },
        beforeOwnedSocketCleanup: @escaping @Sendable (URL) throws -> Void = { _ in },
        afterSubscriptionCommittedBeforeWriter: @escaping @Sendable () -> Void = {}
    ) {
        self.beforeStaleQuarantine = beforeStaleQuarantine
        self.beforeOwnedSocketCleanup = beforeOwnedSocketCleanup
        self.afterSubscriptionCommittedBeforeWriter = afterSubscriptionCommittedBeforeWriter
    }
}

public final class UnixSocketConnection: @unchecked Sendable {
    private let descriptorLock = NSLock()
    private var descriptor: Int32
    private var codec = FrameCodec()
    private var pendingFrames: [Data] = []

    init(acceptedDescriptor: Int32) throws {
        descriptor = acceptedDescriptor
        do {
            try Self.configure(descriptor)
        } catch {
            _ = Darwin.close(descriptor)
            throw error
        }
    }

    public static func connect(to socketURL: URL) throws -> UnixSocketConnection {
        try validateRuntimeDirectory(socketURL.deletingLastPathComponent())
        try validateSocketPath(socketURL)
        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw UnixSocketError.systemCallFailed }
        do {
            try configure(descriptor)
            var address = try socketAddress(socketURL.path)
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard result == 0 else { throw socketPathError(for: errno) }
            return UnixSocketConnection(configuredDescriptor: descriptor)
        } catch {
            _ = Darwin.close(descriptor)
            throw error
        }
    }

    private init(configuredDescriptor: Int32) {
        descriptor = configuredDescriptor
    }

    public func writeAll(_ data: Data) throws {
        let fd = try openDescriptor()
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < rawBuffer.count {
                let result = Darwin.write(fd, base.advanced(by: offset), rawBuffer.count - offset)
                if result > 0 {
                    offset += result
                } else if result < 0, errno == EINTR {
                    continue
                } else {
                    throw UnixSocketError.disconnected
                }
            }
        }
    }

    public func readFrame() throws -> Data {
        if !pendingFrames.isEmpty { return pendingFrames.removeFirst() }
        let fd = try openDescriptor()
        var bytes = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = Darwin.read(fd, &bytes, bytes.count)
            if count > 0 {
                let frames = try codec.append(Data(bytes[0..<count]))
                if let first = frames.first {
                    pendingFrames.append(contentsOf: frames.dropFirst())
                    return first
                }
            } else if count == 0 {
                throw UnixSocketError.disconnected
            } else if errno == EINTR {
                continue
            } else {
                throw UnixSocketError.disconnected
            }
        }
    }

    public func close() {
        let fd = descriptorLock.withLock { () -> Int32 in
            let result = descriptor
            descriptor = -1
            return result
        }
        guard fd >= 0 else { return }
        _ = shutdown(fd, SHUT_RDWR)
        _ = Darwin.close(fd)
    }

    deinit { close() }

    private func openDescriptor() throws -> Int32 {
        try descriptorLock.withLock {
            guard descriptor >= 0 else { throw UnixSocketError.disconnected }
            return descriptor
        }
    }

    fileprivate static func configure(_ descriptor: Int32) throws {
        guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else {
            throw UnixSocketError.systemCallFailed
        }
        var enabled: Int32 = 1
        guard
            setsockopt(
                descriptor,
                SOL_SOCKET,
                SO_NOSIGPIPE,
                &enabled,
                socklen_t(MemoryLayout<Int32>.size)
            ) == 0
        else {
            throw UnixSocketError.systemCallFailed
        }
    }
}

final class UnixSocketListener: @unchecked Sendable {
    let descriptor: Int32
    private let socketURL: URL
    private let identity: SocketIdentity
    private let instanceLock: UnixSocketInstanceLock
    private let hooks: UnixSocketHooks
    private let closeLock = NSLock()
    private var isClosed = false

    init(socketURL: URL, hooks: UnixSocketHooks) throws {
        self.socketURL = socketURL
        self.hooks = hooks
        try prepareRuntimeDirectory(socketURL.deletingLastPathComponent())
        let instanceLock = try UnixSocketInstanceLock.acquire(for: socketURL)

        var descriptor: Int32 = -1
        var boundIdentity: SocketIdentity?
        do {
            try removeTrustedStaleSocket(socketURL, hooks: hooks)
            descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard descriptor >= 0 else { throw UnixSocketError.systemCallFailed }
            try UnixSocketConnection.configure(descriptor)
            var address = try socketAddress(socketURL.path)
            let bindResult: Int32 = socketCreationLock.withLock {
                let oldMask = umask(0o177)
                defer { _ = umask(oldMask) }
                return withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.bind(
                            descriptor,
                            $0,
                            socklen_t(MemoryLayout<sockaddr_un>.size)
                        )
                    }
                }
            }
            guard bindResult == 0 else { throw UnixSocketError.systemCallFailed }
            let identity = try trustedSocketIdentity(socketURL)
            boundIdentity = identity
            var boundInfo = stat()
            guard lstat(socketURL.path, &boundInfo) == 0, boundInfo.st_mode & 0o777 == 0o600
            else {
                throw UnixSocketError.systemCallFailed
            }
            guard Darwin.listen(descriptor, 128) == 0 else {
                throw UnixSocketError.systemCallFailed
            }
            self.descriptor = descriptor
            self.identity = identity
            self.instanceLock = instanceLock
        } catch {
            if descriptor >= 0 { _ = Darwin.close(descriptor) }
            if let boundIdentity {
                removeOwnedSocket(socketURL, identity: boundIdentity, hooks: hooks)
            }
            instanceLock.close()
            throw error
        }
    }

    func acceptConnection() throws -> UnixSocketConnection {
        while true {
            let accepted = Darwin.accept(descriptor, nil, nil)
            if accepted >= 0 { return try UnixSocketConnection(acceptedDescriptor: accepted) }
            if errno == EINTR { continue }
            throw UnixSocketError.disconnected
        }
    }

    func closeAndRemove() {
        let shouldClose = closeLock.withLock { () -> Bool in
            guard !isClosed else { return false }
            isClosed = true
            return true
        }
        guard shouldClose else { return }
        _ = shutdown(descriptor, SHUT_RDWR)
        _ = Darwin.close(descriptor)
        removeOwnedSocket(socketURL, identity: identity, hooks: hooks)
        instanceLock.close()
    }

    deinit { closeAndRemove() }
}

private struct SocketIdentity: Equatable {
    let device: dev_t
    let inode: ino_t
}

private final class UnixSocketInstanceLock: @unchecked Sendable {
    private let descriptor: Int32
    private let closeLock = NSLock()
    private var isClosed = false

    private init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    static func acquire(for socketURL: URL) throws -> UnixSocketInstanceLock {
        let lockURL = socketURL.deletingLastPathComponent()
            .appendingPathComponent(".agentd.lock")
        let descriptor = Darwin.open(
            lockURL.path,
            O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC,
            0o600
        )
        guard descriptor >= 0 else { throw UnixSocketError.untrustedExistingPath }
        do {
            var descriptorInfo = stat()
            guard fstat(descriptor, &descriptorInfo) == 0,
                descriptorInfo.st_mode & S_IFMT == S_IFREG,
                descriptorInfo.st_uid == getuid(),
                descriptorInfo.st_nlink == 1,
                fchmod(descriptor, 0o600) == 0
            else {
                throw UnixSocketError.untrustedExistingPath
            }
            let identity = SocketIdentity(
                device: descriptorInfo.st_dev,
                inode: descriptorInfo.st_ino
            )
            guard trustedLockIdentity(lockURL) == identity else {
                throw UnixSocketError.pathChanged
            }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                if errno == EWOULDBLOCK || errno == EAGAIN {
                    throw UnixSocketError.alreadyRunning
                }
                throw UnixSocketError.systemCallFailed
            }
            guard trustedLockIdentity(lockURL) == identity else {
                _ = flock(descriptor, LOCK_UN)
                throw UnixSocketError.pathChanged
            }
            return UnixSocketInstanceLock(descriptor: descriptor)
        } catch {
            _ = Darwin.close(descriptor)
            throw error
        }
    }

    func close() {
        let shouldClose = closeLock.withLock { () -> Bool in
            guard !isClosed else { return false }
            isClosed = true
            return true
        }
        guard shouldClose else { return }
        _ = flock(descriptor, LOCK_UN)
        _ = Darwin.close(descriptor)
    }

    deinit { close() }
}

private func socketAddress(_ path: String) throws -> sockaddr_un {
    let bytes = Array(path.utf8CString)
    guard bytes.count <= MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
        throw UnixSocketError.socketPathTooLong
    }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    bytes.withUnsafeBufferPointer { source in
        withUnsafeMutablePointer(to: &address.sun_path.0) { destination in
            destination.update(from: source.baseAddress!, count: bytes.count)
        }
    }
    return address
}

private func prepareRuntimeDirectory(_ url: URL) throws {
    if mkdir(url.path, 0o700) != 0, errno != EEXIST {
        throw UnixSocketError.invalidRuntimeDirectory
    }
    let descriptor = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else { throw UnixSocketError.invalidRuntimeDirectory }
    defer { _ = Darwin.close(descriptor) }
    var info = stat()
    guard fstat(descriptor, &info) == 0,
        info.st_mode & S_IFMT == S_IFDIR,
        info.st_uid == getuid(),
        fchmod(descriptor, 0o700) == 0
    else {
        throw UnixSocketError.invalidRuntimeDirectory
    }
}

private func validateRuntimeDirectory(_ url: URL) throws {
    let descriptor = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else { throw UnixSocketError.invalidRuntimeDirectory }
    defer { _ = Darwin.close(descriptor) }
    var info = stat()
    guard fstat(descriptor, &info) == 0,
        info.st_mode & S_IFMT == S_IFDIR,
        info.st_uid == getuid(),
        info.st_mode & 0o077 == 0
    else {
        throw UnixSocketError.invalidRuntimeDirectory
    }
}

private func validateSocketPath(_ url: URL) throws {
    _ = try trustedSocketIdentity(url)
}

struct SocketPathMetadata: Equatable {
    let mode: mode_t
    let ownerUID: uid_t
}

func validateTrustedSocketMetadata(
    _ metadata: SocketPathMetadata,
    currentUID: uid_t
) throws {
    guard metadata.mode & S_IFMT == S_IFSOCK,
        metadata.ownerUID == currentUID
    else {
        throw UnixSocketError.untrustedExistingPath
    }
}

private func trustedSocketIdentity(_ url: URL) throws -> SocketIdentity {
    var info = stat()
    guard lstat(url.path, &info) == 0 else {
        throw socketPathError(for: errno)
    }
    try validateTrustedSocketMetadata(
        SocketPathMetadata(mode: info.st_mode, ownerUID: info.st_uid),
        currentUID: getuid()
    )
    return SocketIdentity(device: info.st_dev, inode: info.st_ino)
}

func socketPathError(for errorNumber: Int32) -> UnixSocketError {
    switch errorNumber {
    case ENOENT:
        .daemonUnavailable
    case EACCES, ELOOP:
        .untrustedExistingPath
    default:
        .systemCallFailed
    }
}

private func trustedLockIdentity(_ url: URL) -> SocketIdentity? {
    var info = stat()
    guard lstat(url.path, &info) == 0,
        info.st_mode & S_IFMT == S_IFREG,
        info.st_uid == getuid(),
        info.st_nlink == 1
    else {
        return nil
    }
    return SocketIdentity(device: info.st_dev, inode: info.st_ino)
}

private func activeSocketIsReachable(_ url: URL) throws -> Bool {
    let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else { throw UnixSocketError.systemCallFailed }
    defer { _ = Darwin.close(descriptor) }
    try UnixSocketConnection.configure(descriptor)
    let flags = fcntl(descriptor, F_GETFL)
    guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
        throw UnixSocketError.systemCallFailed
    }
    var address = try socketAddress(url.path)
    let result = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    if result == 0 { return true }
    if errno == ECONNREFUSED || errno == ENOENT { return false }
    guard errno == EINPROGRESS || errno == EAGAIN || errno == EWOULDBLOCK else {
        throw UnixSocketError.systemCallFailed
    }

    var descriptorPoll = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
    var pollResult: Int32
    repeat {
        pollResult = Darwin.poll(&descriptorPoll, 1, 100)
    } while pollResult < 0 && errno == EINTR
    if pollResult == 0 { return true }
    guard pollResult > 0 else { throw UnixSocketError.systemCallFailed }

    var socketError: Int32 = 0
    var socketErrorSize = socklen_t(MemoryLayout<Int32>.size)
    guard
        getsockopt(
            descriptor,
            SOL_SOCKET,
            SO_ERROR,
            &socketError,
            &socketErrorSize
        ) == 0
    else {
        throw UnixSocketError.systemCallFailed
    }
    if socketError == 0 { return true }
    if socketError == ECONNREFUSED || socketError == ENOENT { return false }
    throw UnixSocketError.systemCallFailed
}

private func removeOwnedSocket(
    _ url: URL,
    identity: SocketIdentity,
    hooks: UnixSocketHooks
) {
    guard let current = try? trustedSocketIdentity(url), current == identity else { return }
    do {
        try hooks.beforeOwnedSocketCleanup(url)
    } catch {
        return
    }
    let quarantine = url.deletingLastPathComponent().appendingPathComponent(
        ".closed-socket-\(UUID().uuidString)"
    )
    guard
        renameatx_np(
            AT_FDCWD,
            url.path,
            AT_FDCWD,
            quarantine.path,
            UInt32(RENAME_EXCL)
        ) == 0
    else {
        return
    }
    if let quarantined = try? trustedSocketIdentity(quarantine), quarantined == identity {
        _ = unlink(quarantine.path)
        return
    }
    _ = renameatx_np(
        AT_FDCWD,
        quarantine.path,
        AT_FDCWD,
        url.path,
        UInt32(RENAME_EXCL)
    )
}

private func removeTrustedStaleSocket(_ url: URL, hooks: UnixSocketHooks) throws {
    var first = stat()
    guard lstat(url.path, &first) == 0 else {
        if errno == ENOENT { return }
        throw UnixSocketError.systemCallFailed
    }
    guard first.st_mode & S_IFMT == S_IFSOCK, first.st_uid == getuid() else {
        throw UnixSocketError.untrustedExistingPath
    }
    if try activeSocketIsReachable(url) { throw UnixSocketError.alreadyRunning }
    try hooks.beforeStaleQuarantine(url)

    let quarantine = url.deletingLastPathComponent().appendingPathComponent(
        ".stale-socket-\(UUID().uuidString)"
    )
    guard
        renameatx_np(
            AT_FDCWD,
            url.path,
            AT_FDCWD,
            quarantine.path,
            UInt32(RENAME_EXCL)
        ) == 0
    else {
        throw UnixSocketError.pathChanged
    }

    var quarantined = stat()
    let unchanged =
        lstat(quarantine.path, &quarantined) == 0
        && first.st_dev == quarantined.st_dev
        && first.st_ino == quarantined.st_ino
        && quarantined.st_mode & S_IFMT == S_IFSOCK
        && quarantined.st_uid == getuid()
    guard unchanged else {
        let restored =
            renameatx_np(
                AT_FDCWD,
                quarantine.path,
                AT_FDCWD,
                url.path,
                UInt32(RENAME_EXCL)
            ) == 0
        guard restored else { throw UnixSocketError.pathChanged }
        throw UnixSocketError.pathChanged
    }
    guard unlink(quarantine.path) == 0 else { throw UnixSocketError.systemCallFailed }
}
