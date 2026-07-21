import Foundation
import GroundControlModel

public protocol DaemonClientProtocol: Sendable {
    func send(_ body: RequestBody) async throws -> WireResponse
    func events() -> AsyncThrowingStream<WireEvent, Error>
    func subscribedEvents() async throws -> AsyncThrowingStream<WireEvent, Error>
}

extension DaemonClientProtocol {
    public func subscribedEvents() async throws -> AsyncThrowingStream<WireEvent, Error> {
        events()
    }
}

struct DaemonClientHooks: Sendable {
    let beforeSubscriptionConnect: @Sendable () -> Void

    init(beforeSubscriptionConnect: @escaping @Sendable () -> Void = {}) {
        self.beforeSubscriptionConnect = beforeSubscriptionConnect
    }
}

public final class DaemonClient: DaemonClientProtocol, @unchecked Sendable {
    private let socketURL: URL
    private let hooks: DaemonClientHooks

    public init(socketURL: URL) {
        self.socketURL = socketURL
        hooks = DaemonClientHooks()
    }

    init(socketURL: URL, hooks: DaemonClientHooks) {
        self.socketURL = socketURL
        self.hooks = hooks
    }

    public func send(_ body: RequestBody) async throws -> WireResponse {
        let socketURL = self.socketURL
        return try await Task.detached {
            let connection = try UnixSocketConnection.connect(to: socketURL)
            defer { connection.close() }
            let requestID = UUID().uuidString.lowercased()
            let request = WireRequest(requestID: requestID, body: body)
            try connection.writeAll(FrameCodec().encode(request))
            let response = try FrameCodec().decode(
                WireResponse.self,
                from: connection.readFrame()
            )
            guard response.requestID == requestID else { throw DaemonClientError.correlationMismatch }
            guard response.protocolVersion == WireResponse.currentProtocolVersion else {
                throw DaemonClientError.protocolMismatch
            }
            return response
        }.value
    }

    public func events() -> AsyncThrowingStream<WireEvent, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(64)) { continuation in
            let task = Task {
                do {
                    let stream = try await self.subscribedEvents()
                    for try await event in stream {
                        switch continuation.yield(event) {
                        case .enqueued:
                            break
                        case .dropped:
                            throw DaemonClientError.eventBufferOverflow
                        case .terminated:
                            return
                        @unknown default:
                            throw DaemonClientError.eventBufferOverflow
                        }
                    }
                    continuation.finish()
                } catch {
                    if Task.isCancelled {
                        continuation.finish()
                    } else {
                        continuation.finish(throwing: error)
                    }
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func subscribedEvents() async throws -> AsyncThrowingStream<WireEvent, Error> {
        let socketURL = self.socketURL
        let hooks = self.hooks
        let holder = EventTaskHolder()
        let handshakeTask = Task.detached {
            hooks.beforeSubscriptionConnect()
            let opened = try UnixSocketConnection.connect(to: socketURL)
            guard holder.setConnection(opened) else {
                throw CancellationError()
            }
            do {
                try Task.checkCancellation()
                let requestID = UUID().uuidString.lowercased()
                try opened.writeAll(
                    FrameCodec().encode(WireRequest(requestID: requestID, body: .subscribe))
                )
                let acknowledgment = try FrameCodec().decode(
                    WireResponse.self,
                    from: opened.readFrame()
                )
                guard acknowledgment.requestID == requestID,
                    acknowledgment.protocolVersion == WireResponse.currentProtocolVersion,
                    acknowledgment.body == .subscribed
                else {
                    throw DaemonClientError.invalidSubscriptionAcknowledgment
                }
                return opened
            } catch {
                opened.close()
                holder.clearConnection()
                throw error
            }
        }
        let connection = try await withTaskCancellationHandler {
            let connection = try await handshakeTask.value
            try Task.checkCancellation()
            return connection
        } onCancel: {
            handshakeTask.cancel()
            holder.cancel()
        }

        return AsyncThrowingStream(bufferingPolicy: .bufferingNewest(64)) { continuation in
            let task = Task.detached {
                do {
                    while !Task.isCancelled {
                        let event = try FrameCodec().decode(
                            WireEvent.self,
                            from: connection.readFrame()
                        )
                        switch continuation.yield(event) {
                        case .enqueued:
                            break
                        case .dropped:
                            throw DaemonClientError.eventBufferOverflow
                        case .terminated:
                            return
                        @unknown default:
                            throw DaemonClientError.eventBufferOverflow
                        }
                    }
                    continuation.finish()
                } catch {
                    if Task.isCancelled {
                        continuation.finish()
                    } else {
                        continuation.finish(throwing: error)
                    }
                }
                connection.close()
                holder.clearConnection()
            }
            holder.setTask(task)
            continuation.onTermination = { _ in holder.cancel() }
        }
    }
}

public enum DaemonClientError: Error, Equatable, Sendable {
    case correlationMismatch
    case protocolMismatch
    case invalidSubscriptionAcknowledgment
    case eventBufferOverflow
}

private final class EventTaskHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var connection: UnixSocketConnection?
    private var isCancelled = false

    func setTask(_ task: Task<Void, Never>) {
        let cancelNow = lock.withLock { () -> Bool in
            guard !isCancelled else { return true }
            self.task = task
            return false
        }
        if cancelNow { task.cancel() }
    }

    func setConnection(_ connection: UnixSocketConnection) -> Bool {
        let closeNow = lock.withLock { () -> Bool in
            guard !isCancelled else { return true }
            self.connection = connection
            return false
        }
        if closeNow { connection.close() }
        return !closeNow
    }

    func clearConnection() { lock.withLock { connection = nil } }

    func cancel() {
        let state = lock.withLock { () -> (Task<Void, Never>?, UnixSocketConnection?) in
            isCancelled = true
            return (task, connection)
        }
        state.0?.cancel()
        state.1?.close()
    }
}
