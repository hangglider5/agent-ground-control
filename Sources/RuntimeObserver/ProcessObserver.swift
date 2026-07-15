import CryptoKit
import Darwin
import Foundation
import GroundControlModel
import SystemSupport

public struct LibProcRecord: Sendable, Equatable {
    public let identity: ProcessIdentity
    public let parentPID: Int32
    public let commandName: String
    public let residentBytes: UInt64
    public let userSystemNanoseconds: UInt64
    public let workingDirectory: String?

    public init(
        identity: ProcessIdentity,
        parentPID: Int32,
        commandName: String,
        residentBytes: UInt64,
        userSystemNanoseconds: UInt64,
        workingDirectory: String?
    ) {
        self.identity = identity
        self.parentPID = parentPID
        self.commandName = commandName
        self.residentBytes = residentBytes
        self.userSystemNanoseconds = userSystemNanoseconds
        self.workingDirectory = workingDirectory
    }

    public init(
        uid: UInt32,
        pid: Int32,
        parentPID: Int32,
        startSeconds: UInt64,
        startMicroseconds: UInt64,
        executablePath: String,
        commandName: String,
        residentBytes: UInt64,
        userNanos: UInt64,
        systemNanos: UInt64,
        workingDirectory: String?
    ) {
        identity = ProcessIdentity(
            uid: uid,
            pid: pid,
            startedAt: Date(
                timeIntervalSince1970: TimeInterval(startSeconds)
                    + TimeInterval(startMicroseconds) / 1_000_000
            ),
            executablePath: executablePath
        )
        self.parentPID = parentPID
        self.commandName = commandName
        self.residentBytes = residentBytes
        userSystemNanoseconds =
            userNanos.addingReportingOverflow(systemNanos).overflow
            ? UInt64.max : userNanos + systemNanos
        self.workingDirectory = workingDirectory
    }
}

public protocol LibProcReading: Sendable {
    func readAll() throws -> [LibProcRecord]
}

public enum LibProcReaderError: Error, Equatable {
    case processListUnavailable(Int32)
}

public final class DarwinLibProcReader: LibProcReading, @unchecked Sendable {
    private let lock = NSLock()
    private var permissionOmissionCount = 0

    public init() {}

    public var lastPermissionOmissionCount: Int {
        lock.withLock { permissionOmissionCount }
    }

    public func readAll() throws -> [LibProcRecord] {
        let estimatedCount = proc_listallpids(nil, 0)
        guard estimatedCount >= 0 else {
            throw LibProcReaderError.processListUnavailable(errno)
        }

        var processIDs = [pid_t](repeating: 0, count: Int(estimatedCount) + 64)
        let byteCount = processIDs.count * MemoryLayout<pid_t>.stride
        let count = processIDs.withUnsafeMutableBytes { buffer in
            proc_listallpids(buffer.baseAddress, Int32(byteCount))
        }
        guard count >= 0 else {
            throw LibProcReaderError.processListUnavailable(errno)
        }

        var records: [LibProcRecord] = []
        var omittedForPermission = 0
        for pid in processIDs.prefix(Int(count)) where pid > 0 {
            do {
                if let record = try read(pid: pid) {
                    records.append(record)
                }
            } catch LibProcReadError.permissionDenied {
                omittedForPermission += 1
            } catch LibProcReadError.processExited {
                continue
            } catch {
                continue
            }
        }
        lock.withLock { permissionOmissionCount = omittedForPermission }
        return records
    }

    private func read(pid: pid_t) throws -> LibProcRecord? {
        var bsdInfo = proc_bsdinfo()
        try readInfo(pid: pid, flavor: PROC_PIDTBSDINFO, into: &bsdInfo)

        var taskInfo = proc_taskinfo()
        try readInfo(pid: pid, flavor: PROC_PIDTASKINFO, into: &taskInfo)

        var executableBuffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let pathLength = executableBuffer.withUnsafeMutableBytes { buffer in
            proc_pidpath(pid, buffer.baseAddress, UInt32(buffer.count))
        }
        guard pathLength > 0 else { try throwCurrentProcessError() }
        let executablePath = String(
            decoding: executableBuffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) },
            as: UTF8.self
        )

        var vnodeInfo = proc_vnodepathinfo()
        let workingDirectory: String?
        do {
            try readInfo(pid: pid, flavor: PROC_PIDVNODEPATHINFO, into: &vnodeInfo)
            workingDirectory = withUnsafeBytes(of: &vnodeInfo.pvi_cdir.vip_path) { bytes in
                String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
            }
        } catch LibProcReadError.processExited {
            throw LibProcReadError.processExited
        } catch LibProcReadError.permissionDenied {
            throw LibProcReadError.permissionDenied
        } catch {
            workingDirectory = nil
        }

        let commandName = withUnsafeBytes(of: &bsdInfo.pbi_comm) { bytes in
            String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        return LibProcRecord(
            uid: bsdInfo.pbi_uid,
            pid: Int32(bsdInfo.pbi_pid),
            parentPID: Int32(bsdInfo.pbi_ppid),
            startSeconds: bsdInfo.pbi_start_tvsec,
            startMicroseconds: bsdInfo.pbi_start_tvusec,
            executablePath: executablePath,
            commandName: commandName,
            residentBytes: taskInfo.pti_resident_size,
            userNanos: taskInfo.pti_total_user,
            systemNanos: taskInfo.pti_total_system,
            workingDirectory: workingDirectory
        )
    }

    private func readInfo<T>(pid: pid_t, flavor: Int32, into value: inout T) throws {
        let expectedSize = MemoryLayout<T>.size
        let bytesRead = withUnsafeMutablePointer(to: &value) { pointer in
            proc_pidinfo(pid, flavor, 0, pointer, Int32(expectedSize))
        }
        guard bytesRead == expectedSize else { try throwCurrentProcessError() }
    }

    private func throwCurrentProcessError() throws -> Never {
        switch errno {
        case ESRCH:
            throw LibProcReadError.processExited
        case EPERM, EACCES:
            throw LibProcReadError.permissionDenied
        default:
            throw LibProcReadError.unavailable(errno)
        }
    }
}

private enum LibProcReadError: Error {
    case processExited
    case permissionDenied
    case unavailable(Int32)
}

public actor ProcessObserver: ProcessObserving {
    private struct PreviousSample: Sendable {
        let observedAt: Date
        let nanoseconds: UInt64
    }

    private static let candidateBasenames: Set<String> = [
        "agent-browser", "agent-fixture", "chrome", "chromium", "codex", "hermes", "node",
        "openclaw", "python",
    ]

    private let reader: any LibProcReading
    private let clock: any Clock
    private var previousSamples: [String: PreviousSample] = [:]

    public init(reader: any LibProcReading = DarwinLibProcReader(), clock: any Clock = SystemClock()) {
        self.reader = reader
        self.clock = clock
    }

    public func scan() async throws -> [ProcessObservation] {
        let observedAt = clock.now
        let records = try reader.readAll().filter { record in
            Self.candidateBasenames.contains(
                URL(fileURLWithPath: record.identity.executablePath).lastPathComponent.lowercased()
            )
        }
        var nextSamples: [String: PreviousSample] = [:]
        let observations = records.map { record in
            let key = record.identity.stableKey
            let cpuPercent: Double
            if let previous = previousSamples[key],
                observedAt > previous.observedAt,
                record.userSystemNanoseconds >= previous.nanoseconds
            {
                let elapsed = observedAt.timeIntervalSince(previous.observedAt)
                let cpuNanoseconds = record.userSystemNanoseconds - previous.nanoseconds
                cpuPercent = Double(cpuNanoseconds) / (elapsed * 1_000_000_000) * 100
            } else {
                cpuPercent = 0
            }
            nextSamples[key] = PreviousSample(
                observedAt: observedAt,
                nanoseconds: record.userSystemNanoseconds
            )
            return ProcessObservation(
                identity: record.identity,
                resourceID: Self.resourceID(for: record.identity),
                parentPID: record.parentPID,
                commandName: record.commandName,
                cpuPercent: cpuPercent,
                residentBytes: record.residentBytes,
                workingDirectory: record.workingDirectory
            )
        }
        previousSamples = nextSamples
        return observations.sorted { $0.identity.pid < $1.identity.pid }
    }

    private static func resourceID(for identity: ProcessIdentity) -> ResourceID {
        let digest = SHA256.hash(data: Data(identity.stableKey.utf8))
        return ResourceID("process:" + digest.map { String(format: "%02x", $0) }.joined())
    }
}
