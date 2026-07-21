import Foundation

public enum DemoCommand: String, Codable, Sendable {
    case start, stop, status
}

public enum RequestBody: Codable, Equatable, Sendable {
    case status
    case snapshot
    case listRuns
    case inspectRun(RunID)
    case listFindings
    case dismissFinding(FindingID)
    case planCleanup(FindingID)
    case confirmCleanup(findingID: FindingID, confirmationToken: String)
    case listReceipts(limit: Int)
    case demo(DemoCommand)
    case resetLocalData
    case subscribe
}

public struct DaemonStatus: Codable, Equatable, Sendable {
    public let connected: Bool
    public let snapshotID: SnapshotID?
    public let observedAt: Date?
    public let readOnlyReason: String?

    public static let empty = DaemonStatus(
        connected: true,
        snapshotID: nil,
        observedAt: nil,
        readOnlyReason: nil
    )

    public init(connected: Bool, snapshotID: SnapshotID?, observedAt: Date?, readOnlyReason: String?) {
        self.connected = connected
        self.snapshotID = snapshotID
        self.observedAt = observedAt
        self.readOnlyReason = readOnlyReason
    }
}

public enum ResponseBody: Codable, Equatable, Sendable {
    case status(DaemonStatus)
    case snapshot(RuntimeSnapshot)
    case runs([AgentRun])
    case run(AgentRun?)
    case findings([Finding])
    case findingDismissed(FindingID)
    case plan(PlanEnvelope)
    case receipt(ActionReceipt)
    case receipts([ActionReceipt])
    case demoStatus(String)
    case resetAcknowledged
    case subscribed
}

public enum WireEvent: Codable, Equatable, Sendable {
    case snapshotChanged(SnapshotID)
    case daemonStatusChanged(DaemonStatus)
    case receiptCreated(ActionReceiptID)
}

public enum WireErrorCode: String, Codable, Sendable {
    case daemonUnavailable = "daemon_unavailable"
    case invalidInput = "invalid_input"
    case planBlocked = "plan_blocked"
    case staleConfirmation = "stale_confirmation"
    case actionFailed = "action_failed"
    case protocolMismatch = "protocol_mismatch"
    case internalError = "internal_error"
}

public struct WireFailure: Error, Codable, Equatable, Sendable {
    public let code: WireErrorCode
    public let message: String
    public let retryable: Bool

    public init(code: WireErrorCode, message: String, retryable: Bool) {
        self.code = code
        self.message = message
        self.retryable = retryable
    }
}

public struct WireRequest: Codable, Equatable, Sendable {
    public static let currentProtocolVersion = 1

    public let protocolVersion: Int
    public let requestID: String
    public let body: RequestBody

    public init(
        protocolVersion: Int = Self.currentProtocolVersion,
        requestID: String,
        body: RequestBody
    ) {
        self.protocolVersion = protocolVersion
        self.requestID = requestID
        self.body = body
    }
}

public struct WireResponse: Codable, Equatable, Sendable {
    public static let currentProtocolVersion = 1

    public static func success(
        protocolVersion: Int = Self.currentProtocolVersion,
        requestID: String,
        body: ResponseBody
    ) -> Self {
        Self.init(protocolVersion: protocolVersion, requestID: requestID, payload: .body(body))
    }

    public let protocolVersion: Int
    public let requestID: String
    private let payload: Payload

    public var body: ResponseBody? {
        guard case .body(let body) = payload else { return nil }
        return body
    }

    public var failure: WireFailure? {
        guard case .failure(let failure) = payload else { return nil }
        return failure
    }

    public init(
        protocolVersion: Int = Self.currentProtocolVersion,
        requestID: String,
        failure: WireFailure
    ) {
        self.init(protocolVersion: protocolVersion, requestID: requestID, payload: .failure(failure))
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let protocolVersion = try container.decode(Int.self, forKey: .protocolVersion)
        let requestID = try container.decode(String.self, forKey: .requestID)

        switch (container.contains(.body), container.contains(.failure)) {
        case (true, false):
            let body = try container.decode(ResponseBody.self, forKey: .body)
            self.init(protocolVersion: protocolVersion, requestID: requestID, payload: .body(body))
        case (false, true):
            let failure = try container.decode(WireFailure.self, forKey: .failure)
            self.init(protocolVersion: protocolVersion, requestID: requestID, payload: .failure(failure))
        case (true, true), (false, false):
            throw DecodingError.dataCorruptedError(
                forKey: .body,
                in: container,
                debugDescription: "WireResponse must contain exactly one of body or failure"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(protocolVersion, forKey: .protocolVersion)
        try container.encode(requestID, forKey: .requestID)

        switch payload {
        case .body(let body):
            try container.encode(body, forKey: .body)
        case .failure(let failure):
            try container.encode(failure, forKey: .failure)
        }
    }

    private init(protocolVersion: Int, requestID: String, payload: Payload) {
        self.protocolVersion = protocolVersion
        self.requestID = requestID
        self.payload = payload
    }

    private enum CodingKeys: String, CodingKey {
        case protocolVersion
        case requestID
        case body
        case failure
    }

    private enum Payload: Equatable, Sendable {
        case body(ResponseBody)
        case failure(WireFailure)
    }
}
