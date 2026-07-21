import Foundation
import GroundControlModel
import LocalProtocol
import SystemSupport

public final class AgentDaemonRuntime: @unchecked Sendable {
    private let server: DaemonServer
    private let service: AgentDaemonService
    private let detachEvents: @Sendable () -> Void
    private let lifecycleLock = NSLock()
    private var initialScanTask: Task<Void, Never>?
    private var initialScanID: UUID?
    private var isStopped = false

    public convenience init(paths: GroundControlPaths) throws {
        let forwarder = EventForwarder()
        let service = AgentDaemonService(paths: paths) { event in
            await forwarder.publish(event)
        }
        let server = try DaemonServer(socketURL: paths.socketURL)
        forwarder.attach(server)
        self.init(server: server, service: service) {
            forwarder.detach()
        }
    }

    init(
        server: DaemonServer,
        service: AgentDaemonService,
        detachEvents: @escaping @Sendable () -> Void
    ) {
        self.server = server
        self.service = service
        self.detachEvents = detachEvents
    }

    public func start() async throws {
        try await server.start { [service] request in
            await service.handle(request)
        }
        let id = UUID()
        let shouldStartInitialScan = lifecycleLock.withLock { () -> Bool in
            guard !isStopped else { return false }
            initialScanID = id
            return true
        }
        guard shouldStartInitialScan else {
            await server.stop()
            return
        }
        let task = Task { [weak self, service] in
            _ = try? await service.scanNow(reason: .manual)
            guard !Task.isCancelled, let self, self.canStartPeriodicScan(id: id) else {
                return
            }
            await service.startPeriodicScan()
            guard self.canStartPeriodicScan(id: id) else {
                await service.stopPeriodicScan()
                return
            }
            self.clearInitialScan(id: id)
        }
        let shouldKeepRunning = lifecycleLock.withLock { () -> Bool in
            guard !isStopped else { return false }
            if initialScanID == id { initialScanTask = task }
            return true
        }
        if !shouldKeepRunning {
            task.cancel()
            await server.stop()
        }
    }

    public func stop() async {
        let initialScanTask = lifecycleLock.withLock { () -> Task<Void, Never>? in
            guard !isStopped else { return nil }
            isStopped = true
            initialScanID = nil
            let task = self.initialScanTask
            self.initialScanTask = nil
            return task
        }
        initialScanTask?.cancel()
        await service.stopPeriodicScan()
        await server.stop()
        detachEvents()
    }

    private func canStartPeriodicScan(id: UUID) -> Bool {
        lifecycleLock.withLock { !isStopped && initialScanID == id }
    }

    private func clearInitialScan(id: UUID) {
        lifecycleLock.withLock {
            guard initialScanID == id else { return }
            initialScanID = nil
            initialScanTask = nil
        }
    }
}

private final class EventForwarder: @unchecked Sendable {
    private let lock = NSLock()
    private weak var server: DaemonServer?

    func attach(_ server: DaemonServer) { lock.withLock { self.server = server } }
    func detach() { lock.withLock { server = nil } }
    func publish(_ event: WireEvent) async {
        let server = lock.withLock { self.server }
        await server?.publish(event)
    }
}
