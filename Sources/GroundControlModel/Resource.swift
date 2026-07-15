public struct ProcessResource: Codable, Equatable, Sendable {
    public let id: ResourceID
    public let identity: ProcessIdentity
    public let parentPID: Int32
    public let commandName: String
    public let cpuPercent: Double
    public let residentBytes: UInt64
    public let workingDirectory: String?

    public init(
        id: ResourceID,
        identity: ProcessIdentity,
        parentPID: Int32,
        commandName: String,
        cpuPercent: Double,
        residentBytes: UInt64,
        workingDirectory: String?
    ) {
        self.id = id
        self.identity = identity
        self.parentPID = parentPID
        self.commandName = commandName
        self.cpuPercent = cpuPercent
        self.residentBytes = residentBytes
        self.workingDirectory = workingDirectory
    }
}

public struct PortResource: Codable, Equatable, Sendable {
    public let id: ResourceID
    public let transport: String
    public let localAddress: String
    public let port: UInt16
    public let ownerProcessID: ResourceID

    public init(
        id: ResourceID,
        transport: String,
        localAddress: String,
        port: UInt16,
        ownerProcessID: ResourceID
    ) {
        self.id = id
        self.transport = transport
        self.localAddress = localAddress
        self.port = port
        self.ownerProcessID = ownerProcessID
    }
}

public struct ServiceResource: Codable, Equatable, Sendable {
    public let id: ResourceID
    public let label: String
    public let status: String
    public let ownerPID: Int32?

    public init(id: ResourceID, label: String, status: String, ownerPID: Int32?) {
        self.id = id
        self.label = label
        self.status = status
        self.ownerPID = ownerPID
    }
}

public struct BrowserResource: Codable, Equatable, Sendable {
    public let id: ResourceID
    public let processID: ResourceID
    public let family: String
    public let externalSessionID: String?

    public init(id: ResourceID, processID: ResourceID, family: String, externalSessionID: String?) {
        self.id = id
        self.processID = processID
        self.family = family
        self.externalSessionID = externalSessionID
    }
}

public struct WorktreeResource: Codable, Equatable, Sendable {
    public let id: ResourceID
    public let rootPath: String
    public let isDirty: Bool

    public init(id: ResourceID, rootPath: String, isDirty: Bool) {
        self.id = id
        self.rootPath = rootPath
        self.isDirty = isDirty
    }
}

public enum Resource: Codable, Equatable, Sendable {
    case process(ProcessResource)
    case port(PortResource)
    case service(ServiceResource)
    case browser(BrowserResource)
    case worktree(WorktreeResource)

    public var id: ResourceID {
        switch self {
        case .process(let resource): resource.id
        case .port(let resource): resource.id
        case .service(let resource): resource.id
        case .browser(let resource): resource.id
        case .worktree(let resource): resource.id
        }
    }

    public var portNumber: UInt16? {
        switch self {
        case .port(let resource): resource.port
        case .process, .service, .browser, .worktree: nil
        }
    }
}
