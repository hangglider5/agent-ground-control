import Foundation
import GroundControlModel

public final class DaemonServer: @unchecked Sendable {
    public typealias Handler = @Sendable (WireRequest) async -> WireResponse

    private let socketURL: URL
    private let hooks: UnixSocketHooks
    private let lock = NSLock()
    private var listener: UnixSocketListener?
    private var acceptTask: Task<Void, Never>?
    private var peers: [ObjectIdentifier: Peer] = [:]

    public init(socketURL: URL) throws {
        self.socketURL = socketURL
        hooks = UnixSocketHooks()
    }

    init(socketURL: URL, hooks: UnixSocketHooks) throws {
        self.socketURL = socketURL
        self.hooks = hooks
    }

    public var subscriberCount: Int {
        lock.withLock { peers.values.filter(\.isSubscribed).count }
    }

    public func start(handler: @escaping Handler) async throws {
        let listener = try UnixSocketListener(socketURL: socketURL, hooks: hooks)
        let started = lock.withLock { () -> Bool in
            guard self.listener == nil else { return false }
            self.listener = listener
            acceptTask = Task.detached { [weak self] in
                self?.acceptLoop(listener: listener, handler: handler)
            }
            return true
        }
        guard started else {
            listener.closeAndRemove()
            throw UnixSocketError.systemCallFailed
        }
    }

    public func publish(_ event: WireEvent) async {
        guard let frame = try? FrameCodec().encode(event) else { return }
        let subscribers = lock.withLock { peers.values.filter(\.isSubscribed) }
        for peer in subscribers { peer.enqueue(frame) }
    }

    public func stop() async {
        let state = lock.withLock { () -> (UnixSocketListener?, Task<Void, Never>?, [Peer]) in
            let result = (listener, acceptTask, Array(peers.values))
            listener = nil
            acceptTask = nil
            peers.removeAll()
            return result
        }
        state.0?.closeAndRemove()
        state.1?.cancel()
        state.2.forEach { $0.close() }
        await state.1?.value
    }

    private func acceptLoop(listener: UnixSocketListener, handler: @escaping Handler) {
        while !Task.isCancelled {
            do {
                let connection = try listener.acceptConnection()
                let peer = Peer(connection: connection) { [weak self] peer in
                    self?.remove(peer)
                }
                lock.withLock { peers[ObjectIdentifier(peer)] = peer }
                Task.detached { [weak self, weak peer] in
                    guard let self, let peer else { return }
                    await self.handle(peer: peer, handler: handler)
                }
            } catch {
                if Task.isCancelled { return }
                if lock.withLock({ self.listener == nil }) { return }
            }
        }
    }

    private func handle(peer: Peer, handler: @escaping Handler) async {
        var seenRequestIDs: Set<String> = []
        defer { peer.close() }
        while !Task.isCancelled {
            let frame: Data
            do {
                frame = try peer.connection.readFrame()
            } catch {
                return
            }

            let request: WireRequest
            do {
                request = try FrameCodec().decode(WireRequest.self, from: frame)
            } catch {
                guard let requestID = recoverRequestID(frame) else { return }
                peer.enqueue(
                    failure(
                        requestID: requestID,
                        code: .invalidInput,
                        message: "Invalid request"
                    )
                )
                continue
            }

            guard seenRequestIDs.count < 64 else { return }
            guard seenRequestIDs.insert(request.requestID).inserted else {
                peer.enqueue(
                    failure(
                        requestID: request.requestID,
                        code: .invalidInput,
                        message: "Duplicate request"
                    )
                )
                continue
            }
            guard !request.requestID.isEmpty, request.requestID.utf8.count <= 256 else {
                peer.enqueue(
                    failure(
                        requestID: String(request.requestID.prefix(256)),
                        code: .invalidInput,
                        message: "Invalid request identifier"
                    )
                )
                continue
            }
            guard request.protocolVersion == WireRequest.currentProtocolVersion else {
                peer.enqueue(
                    failure(
                        requestID: request.requestID,
                        code: .protocolMismatch,
                        message: "Unsupported protocol version"
                    )
                )
                continue
            }

            let response = await handler(request)
            guard response.requestID == request.requestID,
                response.protocolVersion == WireResponse.currentProtocolVersion
            else {
                peer.enqueue(
                    failure(
                        requestID: request.requestID,
                        code: .internalError,
                        message: "Invalid handler response"
                    )
                )
                continue
            }
            do {
                let frame = try FrameCodec().encode(response)
                if request.body == .subscribe, response.body == .subscribed {
                    peer.commitSubscription(
                        acknowledgment: frame,
                        afterCommitBeforeWriter: hooks.afterSubscriptionCommittedBeforeWriter
                    )
                } else {
                    peer.enqueue(frame)
                }
            } catch {
                peer.enqueue(
                    failure(
                        requestID: request.requestID,
                        code: .internalError,
                        message: "Response encoding failed"
                    )
                )
            }
        }
    }

    private func failure(requestID: String, code: WireErrorCode, message: String) -> Data {
        let response = WireResponse(
            requestID: requestID,
            failure: WireFailure(code: code, message: message, retryable: false)
        )
        return (try? FrameCodec().encode(response)) ?? Data()
    }

    private func remove(_ peer: Peer) {
        _ = lock.withLock { peers.removeValue(forKey: ObjectIdentifier(peer)) }
    }
}

private final class Peer: @unchecked Sendable {
    let connection: UnixSocketConnection
    private let lock = NSLock()
    private let onClose: @Sendable (Peer) -> Void
    private var queue: [Data] = []
    private var writerRunning = false
    private var closed = false
    private var subscribed = false

    init(connection: UnixSocketConnection, onClose: @escaping @Sendable (Peer) -> Void) {
        self.connection = connection
        self.onClose = onClose
    }

    var isSubscribed: Bool {
        lock.withLock { subscribed }
    }

    func commitSubscription(
        acknowledgment: Data,
        afterCommitBeforeWriter: @Sendable () -> Void
    ) {
        let action = lock.withLock { () -> Int in
            guard !closed else { return 0 }
            guard queue.count < 64 else { return -1 }
            subscribed = true
            queue.append(acknowledgment)
            guard !writerRunning else { return 0 }
            writerRunning = true
            return 1
        }
        if action < 0 {
            close()
        } else {
            afterCommitBeforeWriter()
            if action > 0 {
                Task.detached { [weak self] in self?.writeLoop() }
            }
        }
    }

    func enqueue(_ frame: Data) {
        let action = lock.withLock { () -> Int in
            guard !closed else { return 0 }
            guard queue.count < 64 else { return -1 }
            queue.append(frame)
            guard !writerRunning else { return 0 }
            writerRunning = true
            return 1
        }
        if action < 0 {
            close()
        } else if action > 0 {
            Task.detached { [weak self] in self?.writeLoop() }
        }
    }

    func close() {
        let shouldClose = lock.withLock { () -> Bool in
            guard !closed else { return false }
            closed = true
            queue.removeAll()
            return true
        }
        guard shouldClose else { return }
        connection.close()
        onClose(self)
    }

    private func writeLoop() {
        while true {
            let frame = lock.withLock { () -> Data? in
                guard !closed else { return nil }
                guard let first = queue.first else {
                    writerRunning = false
                    return nil
                }
                return first
            }
            guard let frame else { return }
            do {
                try connection.writeAll(frame)
            } catch {
                close()
                return
            }
            lock.withLock {
                if !queue.isEmpty { queue.removeFirst() }
            }
        }
    }
}

private func recoverRequestID(_ frame: Data) -> String? {
    guard String(data: frame, encoding: .utf8) != nil,
        let object = try? JSONSerialization.jsonObject(with: frame),
        let dictionary = object as? [String: Any],
        let requestID = dictionary["requestID"] as? String,
        !requestID.isEmpty,
        requestID.utf8.count <= 256
    else {
        return nil
    }
    return requestID
}
