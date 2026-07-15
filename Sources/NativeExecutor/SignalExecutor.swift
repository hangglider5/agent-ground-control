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

public struct SystemProcessIdentityReader: ProcessIdentityReading, Sendable {
    public init() {}

    public func identity(for pid: Int32) async throws -> ProcessIdentity? {
        var bsdInfo = proc_bsdinfo()
        let expectedSize = MemoryLayout<proc_bsdinfo>.size
        let bytesRead = withUnsafeMutablePointer(to: &bsdInfo) { pointer in
            proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, pointer, Int32(expectedSize))
        }
        guard bytesRead == expectedSize else {
            if errno == ESRCH || bytesRead == 0 && errno == 0 { return nil }
            if errno == EPERM || errno == EACCES { throw ProcessIdentityReaderError.permissionDenied }
            throw ProcessIdentityReaderError.unavailable(errno)
        }

        var executableBuffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let pathLength = executableBuffer.withUnsafeMutableBytes { buffer in
            proc_pidpath(pid, buffer.baseAddress, UInt32(buffer.count))
        }
        guard pathLength > 0 else {
            if errno == ESRCH { return nil }
            if errno == EPERM || errno == EACCES { throw ProcessIdentityReaderError.permissionDenied }
            throw ProcessIdentityReaderError.unavailable(errno)
        }
        let executablePath = String(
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

    public init(reader: any ProcessIdentityReading = SystemProcessIdentityReader()) {
        self.reader = reader
        signalSender = DarwinSignalSender()
        uid = getuid()
    }

    init(
        reader: any ProcessIdentityReading,
        signalSender: any SignalSending,
        uid: UInt32
    ) {
        self.reader = reader
        self.signalSender = signalSender
        self.uid = uid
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
        return OperationResult(operation: operation, succeeded: true, errorCode: nil)
    }

    private func failure(
        _ operation: PlannedOperation,
        _ code: NativeExecutionErrorCode
    ) -> OperationResult {
        OperationResult(operation: operation, succeeded: false, errorCode: code.rawValue)
    }
}
