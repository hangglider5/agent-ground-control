import Darwin
import Foundation
import GroundControlModel

public protocol ProcessIdentityReading: Sendable {
    func identity(for pid: Int32) async throws -> ProcessIdentity?
}

enum ProcessIdentityReaderError: Error {
    case permissionDenied
    case unavailable(Int32)
}

struct ProcessBSDIdentity: Equatable, Sendable {
    let uid: UInt32
    let pid: Int32
    let startSeconds: UInt64
    let startMicroseconds: UInt64
}

protocol ProcessIdentitySystemCalling: Sendable {
    func bsdIdentity(for pid: Int32) throws -> ProcessBSDIdentity?
    func executablePath(for pid: Int32) throws -> String?
}

private struct DarwinProcessIdentitySyscalls: ProcessIdentitySystemCalling {
    func bsdIdentity(for pid: Int32) throws -> ProcessBSDIdentity? {
        var bsdInfo = proc_bsdinfo()
        let expectedSize = MemoryLayout<proc_bsdinfo>.size
        errno = 0
        let bytesRead = withUnsafeMutablePointer(to: &bsdInfo) { pointer in
            proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, pointer, Int32(expectedSize))
        }
        guard bytesRead == expectedSize else {
            if errno == ESRCH || bytesRead == 0 && errno == 0 { return nil }
            if errno == EPERM || errno == EACCES { throw ProcessIdentityReaderError.permissionDenied }
            throw ProcessIdentityReaderError.unavailable(errno)
        }
        return ProcessBSDIdentity(
            uid: bsdInfo.pbi_uid,
            pid: Int32(bsdInfo.pbi_pid),
            startSeconds: bsdInfo.pbi_start_tvsec,
            startMicroseconds: bsdInfo.pbi_start_tvusec
        )
    }

    func executablePath(for pid: Int32) throws -> String? {
        var executableBuffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        errno = 0
        let pathLength = executableBuffer.withUnsafeMutableBytes { buffer in
            proc_pidpath(pid, buffer.baseAddress, UInt32(buffer.count))
        }
        guard pathLength > 0 else {
            if errno == ESRCH || errno == 0 { return nil }
            if errno == EPERM || errno == EACCES { throw ProcessIdentityReaderError.permissionDenied }
            throw ProcessIdentityReaderError.unavailable(errno)
        }
        return String(
            decoding: executableBuffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) },
            as: UTF8.self
        )
    }
}

public struct SystemProcessIdentityReader: ProcessIdentityReading, Sendable {
    private let syscalls: any ProcessIdentitySystemCalling

    public init() {
        syscalls = DarwinProcessIdentitySyscalls()
    }

    init(syscalls: any ProcessIdentitySystemCalling) {
        self.syscalls = syscalls
    }

    public func identity(for pid: Int32) async throws -> ProcessIdentity? {
        guard let before = try syscalls.bsdIdentity(for: pid),
            let executablePath = try syscalls.executablePath(for: pid),
            let after = try syscalls.bsdIdentity(for: pid),
            before == after
        else { return nil }
        return ProcessIdentity(
            uid: before.uid,
            pid: before.pid,
            startedAt: Date(
                timeIntervalSince1970: TimeInterval(before.startSeconds)
                    + TimeInterval(before.startMicroseconds) / 1_000_000
            ),
            executablePath: executablePath
        )
    }
}

protocol SignalSending: Sendable {
    func send(_ signal: Int32, to pid: Int32) -> Int32
}

private struct DarwinSignalSender: SignalSending {
    func send(_ signal: Int32, to pid: Int32) -> Int32 {
        kill(pid, signal)
    }
}

public struct SignalExecutor: OperationExecuting, Sendable {
    private let reader: any ProcessIdentityReading
    private let signalSender: any SignalSending
    private let uid: UInt32
    private let waitForExit: @Sendable (ProcessIdentity) async -> Void

    public init() {
        let identityReader = SystemProcessIdentityReader()
        reader = identityReader
        signalSender = DarwinSignalSender()
        uid = getuid()
        waitForExit = { expectedIdentity in
            for _ in 0..<40 {
                guard !Task.isCancelled else { return }
                try? await Task.sleep(for: .milliseconds(25))
                let currentIdentity = try? await identityReader.identity(
                    for: expectedIdentity.pid
                )
                guard currentIdentity == expectedIdentity else { return }
            }
        }
    }

    init(
        reader: any ProcessIdentityReading,
        signalSender: any SignalSending,
        uid: UInt32,
        waitForExit: @escaping @Sendable (ProcessIdentity) async -> Void = { _ in }
    ) {
        self.reader = reader
        self.signalSender = signalSender
        self.uid = uid
        self.waitForExit = waitForExit
    }

    public func execute(_ operation: PlannedOperation) async -> OperationResult {
        guard case .terminate(let plannedIdentity) = operation else {
            return failure(operation, .notAllowListed)
        }
        guard plannedIdentity.uid == uid else {
            return failure(operation, .processIdentityChanged)
        }
        let currentIdentity: ProcessIdentity?
        do {
            currentIdentity = try await reader.identity(for: plannedIdentity.pid)
        } catch {
            return failure(operation, .processIdentityUnavailable)
        }
        guard currentIdentity == plannedIdentity else {
            return failure(operation, .processIdentityChanged)
        }
        guard signalSender.send(SIGTERM, to: plannedIdentity.pid) == 0 else {
            return failure(operation, .signalFailed)
        }
        await waitForExit(plannedIdentity)
        return OperationResult(operation: operation, succeeded: true, errorCode: nil)
    }

    private func failure(
        _ operation: PlannedOperation,
        _ code: NativeExecutionErrorCode
    ) -> OperationResult {
        OperationResult(operation: operation, succeeded: false, errorCode: code.rawValue)
    }
}
