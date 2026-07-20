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
    private let candidateExecutableBasenames: Set<String>?
    private var permissionOmissionCount = 0
    private var pathReadCount = 0
    private var bsdReadCount = 0
    private var detailedReadCount = 0

    public init(candidateExecutableBasenames: Set<String>? = nil) {
        self.candidateExecutableBasenames = candidateExecutableBasenames.map {
            Set($0.map { $0.lowercased() })
        }
    }

    public var lastPermissionOmissionCount: Int {
        lock.withLock { permissionOmissionCount }
    }

    public var lastBSDReadCount: Int {
        lock.withLock { bsdReadCount }
    }

    public var lastPathReadCount: Int {
        lock.withLock { pathReadCount }
    }

    public var lastDetailedReadCount: Int {
        lock.withLock { detailedReadCount }
    }

    public func readAll() throws -> [LibProcRecord] {
        lock.withLock {
            pathReadCount = 0
            bsdReadCount = 0
            detailedReadCount = 0
        }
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
        var executableBuffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        var omittedForPermission = 0
        for pid in processIDs.prefix(Int(count)) where pid > 0 {
            do {
                if let record = try read(pid: pid, executableBuffer: &executableBuffer) {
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

    private func read(
        pid: pid_t,
        executableBuffer: inout [CChar]
    ) throws -> LibProcRecord? {
        Self.prepareExecutablePathBuffer(&executableBuffer)
        lock.withLock { pathReadCount += 1 }
        let pathLength = executableBuffer.withUnsafeMutableBytes { buffer in
            proc_pidpath(pid, buffer.baseAddress, UInt32(buffer.count))
        }
        guard pathLength > 0 else { try throwCurrentProcessError() }
        let executablePath = Self.decodeExecutablePath(executableBuffer)
        if let candidateExecutableBasenames,
            !candidateExecutableBasenames.contains(
                Self.executableBasename(executablePath).lowercased()
            )
        {
            return nil
        }

        lock.withLock {
            detailedReadCount += 1
            bsdReadCount += 1
        }
        var bsdInfo = proc_bsdinfo()
        try readInfo(pid: pid, flavor: PROC_PIDTBSDINFO, into: &bsdInfo)
        var taskInfo = proc_taskinfo()
        try readInfo(pid: pid, flavor: PROC_PIDTASKINFO, into: &taskInfo)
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

    static func prepareExecutablePathBuffer(_ buffer: inout [CChar]) {
        buffer[0] = 0
    }

    static func decodeExecutablePath(_ buffer: [CChar]) -> String {
        buffer.withUnsafeBufferPointer { buffer in
            guard let baseAddress = buffer.baseAddress else { return "" }
            return baseAddress.withMemoryRebound(to: UInt8.self, capacity: buffer.count) {
                String(decodingCString: $0, as: UTF8.self)
            }
        }
    }

    static func executableBasename(_ path: String) -> String {
        guard let end = path.lastIndex(where: { $0 != "/" }) else { return "" }
        let prefix = path[...end]
        guard let separator = prefix.lastIndex(of: "/") else { return String(prefix) }
        return String(path[path.index(after: separator)...end])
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

    package static let productionCandidateBasenames: Set<String> = [
        "agent-browser", "agent-fixture", "chrome", "chromium", "codex", "hermes", "node",
        "openclaw", "python",
    ]

    private let reader: any LibProcReading
    private let clock: any Clock
    private let resourceIDFactory: @Sendable (ProcessIdentity) -> ResourceID
    private var previousSamples: [String: PreviousSample] = [:]
    private var resourceIDs: [String: ResourceID] = [:]

    public init(clock: any Clock = SystemClock()) {
        reader = DarwinLibProcReader(
            candidateExecutableBasenames: Self.productionCandidateBasenames
        )
        self.clock = clock
        resourceIDFactory = Self.resourceID(for:)
    }

    public init(reader: any LibProcReading, clock: any Clock = SystemClock()) {
        self.reader = reader
        self.clock = clock
        resourceIDFactory = Self.resourceID(for:)
    }

    init(
        reader: any LibProcReading,
        clock: any Clock,
        resourceIDFactory: @escaping @Sendable (ProcessIdentity) -> ResourceID
    ) {
        self.reader = reader
        self.clock = clock
        self.resourceIDFactory = resourceIDFactory
    }

    public func scan() async throws -> [ProcessObservation] {
        let observedAt = clock.now
        let records = try reader.readAll().filter { record in
            Self.productionCandidateBasenames.contains(
                DarwinLibProcReader.executableBasename(record.identity.executablePath).lowercased()
            )
        }
        var nextSamples: [String: PreviousSample] = [:]
        var nextResourceIDs: [String: ResourceID] = [:]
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
            let resourceID =
                resourceIDs[key] ?? nextResourceIDs[key]
                ?? resourceIDFactory(record.identity)
            nextResourceIDs[key] = resourceID
            return ProcessObservation(
                identity: record.identity,
                resourceID: resourceID,
                parentPID: record.parentPID,
                commandName: record.commandName,
                cpuPercent: cpuPercent,
                residentBytes: record.residentBytes,
                workingDirectory: record.workingDirectory
            )
        }
        previousSamples = nextSamples
        resourceIDs = nextResourceIDs
        return observations.sorted { $0.identity.pid < $1.identity.pid }
    }

    private static func resourceID(for identity: ProcessIdentity) -> ResourceID {
        let digest = SHA256.hash(data: Data(identity.stableKey.utf8))
        let digits = Array("0123456789abcdef".utf8)
        var encoded = [UInt8]()
        encoded.reserveCapacity(64)
        for byte in digest {
            encoded.append(digits[Int(byte >> 4)])
            encoded.append(digits[Int(byte & 0x0f)])
        }
        return ResourceID("process:" + String(decoding: encoded, as: UTF8.self))
    }
}
