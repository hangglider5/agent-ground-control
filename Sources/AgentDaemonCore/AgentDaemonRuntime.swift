import Foundation
import GroundControlModel
import LocalProtocol
import SystemSupport

public final class AgentDaemonRuntime: @unchecked Sendable {
    private let server: DaemonServer
    private let service: AgentDaemonService
    private let forwarder: EventForwarder

    public init(paths: GroundControlPaths) throws {
        let forwarder = EventForwarder()
        let service = AgentDaemonService(paths: paths) { event in
            await forwarder.publish(event)
        }
        let server = try DaemonServer(socketURL: paths.socketURL)
        forwarder.attach(server)
        self.forwarder = forwarder
        self.service = service
        self.server = server
    }

    public func start() async throws {
        try await server.start { [service] request in
            await service.handle(request)
        }
        _ = try? await service.scanNow(reason: .manual)
        await service.startPeriodicScan()
    }

    public func stop() async {
        await service.stopPeriodicScan()
        await server.stop()
        forwarder.detach()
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
