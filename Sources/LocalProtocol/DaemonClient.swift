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

public final class DaemonClient: DaemonClientProtocol, @unchecked Sendable {
    private let socketURL: URL

    public init(socketURL: URL) {
        self.socketURL = socketURL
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
        let connection = try await Task.detached {
            let opened = try UnixSocketConnection.connect(to: socketURL)
            do {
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
                throw error
            }
        }.value

        let holder = EventTaskHolder()
        return AsyncThrowingStream(bufferingPolicy: .bufferingNewest(64)) { continuation in
            let task = Task.detached {
                do {
                    holder.setConnection(connection)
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

    func setTask(_ task: Task<Void, Never>) { lock.withLock { self.task = task } }
    func setConnection(_ connection: UnixSocketConnection) {
        lock.withLock { self.connection = connection }
    }
    func clearConnection() { lock.withLock { connection = nil } }
    func cancel() {
        let state = lock.withLock { (task, connection) }
        state.0?.cancel()
        state.1?.close()
    }
}
