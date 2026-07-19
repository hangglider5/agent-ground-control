import Darwin
import Foundation
import GroundControlModel
import SystemSupport
import XCTest

@testable import LocalProtocol

final class UnixSocketTests: XCTestCase {
    func testMissingSocketIsOrdinaryDaemonUnavailableNotUntrustedPath() throws {
        let paths = try makePaths()
        defer { try? FileManager.default.removeItem(at: paths.databaseURL.deletingLastPathComponent()) }

        XCTAssertThrowsError(try UnixSocketConnection.connect(to: paths.socketURL)) { error in
            XCTAssertEqual(error as? UnixSocketError, .daemonUnavailable)
            XCTAssertNotEqual(error as? UnixSocketError, .untrustedExistingPath)
        }
    }

    func testSocketLookupErrorsPreserveUnavailableAndFailClosedSemantics() {
        XCTAssertEqual(socketPathError(for: ENOENT), .daemonUnavailable)
        XCTAssertEqual(socketPathError(for: EACCES), .untrustedExistingPath)
        XCTAssertEqual(socketPathError(for: ELOOP), .untrustedExistingPath)
        XCTAssertEqual(socketPathError(for: EIO), .systemCallFailed)
    }

    func testClientRejectsExistingRegularAndSymlinkSocketPathsAsUntrusted() throws {
        let regularPaths = try makePaths()
        defer {
            try? FileManager.default.removeItem(
                at: regularPaths.databaseURL.deletingLastPathComponent()
            )
        }
        FileManager.default.createFile(
            atPath: regularPaths.socketURL.path,
            contents: Data("not a socket".utf8)
        )
        XCTAssertThrowsError(
            try UnixSocketConnection.connect(to: regularPaths.socketURL)
        ) { error in
            XCTAssertEqual(error as? UnixSocketError, .untrustedExistingPath)
        }

        let symlinkPaths = try makePaths()
        defer {
            try? FileManager.default.removeItem(
                at: symlinkPaths.databaseURL.deletingLastPathComponent()
            )
        }
        let target = symlinkPaths.runtimeDirectoryURL.appendingPathComponent("target")
        FileManager.default.createFile(atPath: target.path, contents: Data())
        try FileManager.default.createSymbolicLink(
            at: symlinkPaths.socketURL,
            withDestinationURL: target
        )
        XCTAssertThrowsError(
            try UnixSocketConnection.connect(to: symlinkPaths.socketURL)
        ) { error in
            XCTAssertEqual(error as? UnixSocketError, .untrustedExistingPath)
        }
    }

    func testSocketMetadataWithWrongOwnerRemainsUntrusted() {
        let metadata = SocketPathMetadata(mode: S_IFSOCK | 0o600, ownerUID: getuid() + 1)

        XCTAssertThrowsError(
            try validateTrustedSocketMetadata(metadata, currentUID: getuid())
        ) { error in
            XCTAssertEqual(error as? UnixSocketError, .untrustedExistingPath)
        }
    }

    func testSocketDirectoryAndFileArePrivateAndCleanupRemovesOwnSocket() async throws {
        let paths = try makePaths()
        let server = try DaemonServer(socketURL: paths.socketURL)
        try await server.start { request in
            .success(requestID: request.requestID, body: .status(.empty))
        }

        XCTAssertEqual(try mode(paths.runtimeDirectoryURL), 0o700)
        XCTAssertEqual(try mode(paths.socketURL), 0o600)
        XCTAssertEqual(try fileType(paths.socketURL), S_IFSOCK)
        let lockURL = paths.runtimeDirectoryURL.appendingPathComponent(".agentd.lock")
        XCTAssertEqual(try mode(lockURL), 0o600)
        XCTAssertEqual(try fileType(lockURL), S_IFREG)

        await server.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.socketURL.path))
        XCTAssertEqual(try mode(lockURL), 0o600)
        XCTAssertEqual(try fileType(lockURL), S_IFREG)
    }

    func testServerReplacesOnlyOwnedStaleSocketAndRejectsRegularFileAndSymlink() async throws {
        let stalePaths = try makePaths()
        try createStaleSocket(at: stalePaths.socketURL)
        let staleLockURL = stalePaths.runtimeDirectoryURL.appendingPathComponent(".agentd.lock")
        FileManager.default.createFile(atPath: staleLockURL.path, contents: Data())
        let server = try DaemonServer(socketURL: stalePaths.socketURL)
        try await server.start { request in
            .success(requestID: request.requestID, body: .subscribed)
        }
        await server.stop()
        XCTAssertEqual(try mode(staleLockURL), 0o600)
        XCTAssertEqual(try fileType(staleLockURL), S_IFREG)

        let filePaths = try makePaths()
        FileManager.default.createFile(atPath: filePaths.socketURL.path, contents: Data("keep".utf8))
        let fileServer = try DaemonServer(socketURL: filePaths.socketURL)
        await XCTAssertThrowsErrorAsync(
            try await fileServer.start { _ in
                .success(requestID: "unused", body: .subscribed)
            })
        XCTAssertEqual(try Data(contentsOf: filePaths.socketURL), Data("keep".utf8))

        let linkPaths = try makePaths()
        let target = linkPaths.runtimeDirectoryURL.appendingPathComponent("target")
        FileManager.default.createFile(atPath: target.path, contents: Data("keep".utf8))
        try FileManager.default.createSymbolicLink(at: linkPaths.socketURL, withDestinationURL: target)
        let linkServer = try DaemonServer(socketURL: linkPaths.socketURL)
        await XCTAssertThrowsErrorAsync(
            try await linkServer.start { _ in
                .success(requestID: "unused", body: .subscribed)
            })
        XCTAssertEqual(try Data(contentsOf: target), Data("keep".utf8))
    }

    func testSecondServerCannotReplaceActiveListenerAndFirstStillResponds() async throws {
        let paths = try makePaths()
        let firstStatus = DaemonStatus(
            connected: true,
            snapshotID: nil,
            observedAt: nil,
            readOnlyReason: "first"
        )
        let first = try DaemonServer(socketURL: paths.socketURL)
        try await first.start { request in
            .success(requestID: request.requestID, body: .status(firstStatus))
        }

        let second = try DaemonServer(socketURL: paths.socketURL)
        var secondStartError: Error?
        do {
            try await second.start { request in
                .success(
                    requestID: request.requestID,
                    body: .status(
                        DaemonStatus(
                            connected: true,
                            snapshotID: nil,
                            observedAt: nil,
                            readOnlyReason: "second"
                        )
                    )
                )
            }
        } catch {
            secondStartError = error
        }

        let response = try await rawRequest(
            WireRequest(requestID: "owner", body: .status),
            socketURL: paths.socketURL
        )
        await second.stop()
        await first.stop()

        XCTAssertNotNil(secondStartError)
        XCTAssertEqual(response.body, .status(firstStatus))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.socketURL.path))
    }

    func testSecondServerCannotReplaceActiveListenerAfterLockPathReplacement() async throws {
        let paths = try makePaths()
        let firstStatus = DaemonStatus(
            connected: true,
            snapshotID: nil,
            observedAt: nil,
            readOnlyReason: "first-after-lock-replacement"
        )
        let first = try DaemonServer(socketURL: paths.socketURL)
        try await first.start { request in
            .success(requestID: request.requestID, body: .status(firstStatus))
        }
        let lockURL = paths.runtimeDirectoryURL.appendingPathComponent(".agentd.lock")
        let displaced = paths.runtimeDirectoryURL.appendingPathComponent("displaced-active.lock")
        try FileManager.default.moveItem(at: lockURL, to: displaced)
        FileManager.default.createFile(
            atPath: lockURL.path,
            contents: Data("replacement".utf8)
        )

        let second = try DaemonServer(socketURL: paths.socketURL)
        var secondStartError: Error?
        do {
            try await second.start { request in
                .success(requestID: request.requestID, body: .status(.empty))
            }
        } catch {
            secondStartError = error
        }
        let response = try await rawRequest(
            WireRequest(requestID: "owner-after-replacement", body: .status),
            socketURL: paths.socketURL
        )

        await second.stop()
        await first.stop()

        XCTAssertNotNil(secondStartError)
        XCTAssertEqual(response.body, .status(firstStatus))
        XCTAssertEqual(try Data(contentsOf: lockURL), Data("replacement".utf8))
        XCTAssertEqual(try fileType(displaced), S_IFREG)
    }

    func testActiveNonProtocolListenerIsNeverClassifiedAsStale() async throws {
        let paths = try makePaths()
        let descriptor = try createListeningSocket(at: paths.socketURL)
        defer {
            _ = close(descriptor)
            _ = unlink(paths.socketURL.path)
        }
        let originalInode = try inode(paths.socketURL)
        let server = try DaemonServer(socketURL: paths.socketURL)

        await XCTAssertThrowsErrorAsync(
            try await server.start { request in
                .success(requestID: request.requestID, body: .subscribed)
            })

        XCTAssertEqual(try inode(paths.socketURL), originalInode)
        XCTAssertEqual(try fileType(paths.socketURL), S_IFSOCK)
    }

    func testStalePathSwapIsRejectedWithoutUnlinkingReplacement() async throws {
        let paths = try makePaths()
        try createStaleSocket(at: paths.socketURL)
        let displaced = paths.runtimeDirectoryURL.appendingPathComponent("displaced.sock")
        let server = try DaemonServer(
            socketURL: paths.socketURL,
            hooks: UnixSocketHooks(beforeStaleQuarantine: { socketURL in
                try FileManager.default.moveItem(at: socketURL, to: displaced)
                FileManager.default.createFile(
                    atPath: socketURL.path,
                    contents: Data("replacement".utf8)
                )
            })
        )
        await XCTAssertThrowsErrorAsync(
            try await server.start { _ in
                .success(requestID: "unused", body: .subscribed)
            })
        XCTAssertEqual(try Data(contentsOf: paths.socketURL), Data("replacement".utf8))
        XCTAssertEqual(try fileType(displaced), S_IFSOCK)
    }

    func testCleanupDoesNotRemoveAReplacementAtTheBoundPath() async throws {
        let paths = try makePaths()
        let server = try DaemonServer(socketURL: paths.socketURL)
        try await server.start { request in
            .success(requestID: request.requestID, body: .subscribed)
        }
        let displaced = paths.runtimeDirectoryURL.appendingPathComponent("bound.sock")
        try FileManager.default.moveItem(at: paths.socketURL, to: displaced)
        FileManager.default.createFile(
            atPath: paths.socketURL.path,
            contents: Data("replacement".utf8)
        )
        await server.stop()
        XCTAssertEqual(try Data(contentsOf: paths.socketURL), Data("replacement".utf8))
        XCTAssertEqual(try fileType(displaced), S_IFSOCK)
    }

    func testCleanupPathSwapPreservesReplacementAndDisplacedOwnedSocket() async throws {
        let paths = try makePaths()
        let displaced = paths.runtimeDirectoryURL.appendingPathComponent("cleanup-displaced.sock")
        let server = try DaemonServer(
            socketURL: paths.socketURL,
            hooks: UnixSocketHooks(beforeOwnedSocketCleanup: { socketURL in
                try FileManager.default.moveItem(at: socketURL, to: displaced)
                FileManager.default.createFile(
                    atPath: socketURL.path,
                    contents: Data("cleanup-replacement".utf8)
                )
            })
        )
        try await server.start { request in
            .success(requestID: request.requestID, body: .subscribed)
        }

        await server.stop()

        XCTAssertEqual(
            try Data(contentsOf: paths.socketURL),
            Data("cleanup-replacement".utf8)
        )
        XCTAssertEqual(try fileType(displaced), S_IFSOCK)
    }

    func testCleanupDoesNotRemoveAReplacementAtTheInstanceLockPath() async throws {
        let paths = try makePaths()
        let server = try DaemonServer(socketURL: paths.socketURL)
        try await server.start { request in
            .success(requestID: request.requestID, body: .subscribed)
        }
        let lockURL = paths.runtimeDirectoryURL.appendingPathComponent(".agentd.lock")
        let displaced = paths.runtimeDirectoryURL.appendingPathComponent("displaced.lock")
        try FileManager.default.moveItem(at: lockURL, to: displaced)
        FileManager.default.createFile(
            atPath: lockURL.path,
            contents: Data("replacement".utf8)
        )

        await server.stop()

        XCTAssertEqual(try Data(contentsOf: lockURL), Data("replacement".utf8))
        XCTAssertEqual(try fileType(displaced), S_IFREG)
    }

    func testSlowSubscriberIsDisconnectedWhenItsBoundedQueueFills() async throws {
        let paths = try makePaths()
        let server = try DaemonServer(socketURL: paths.socketURL)
        try await server.start { request in
            .success(requestID: request.requestID, body: .subscribed)
        }
        let connection = try UnixSocketConnection.connect(to: paths.socketURL)
        try connection.writeAll(
            FrameCodec().encode(WireRequest(requestID: "subscribe", body: .subscribe))
        )
        _ = try connection.readFrame()
        try await waitUntil { server.subscriberCount == 1 }

        let largeID = SnapshotID("snapshot:" + String(repeating: "x", count: 65_536))
        for _ in 0..<256 { await server.publish(.snapshotChanged(largeID)) }
        try await waitUntil { server.subscriberCount == 0 }
        connection.close()
        await server.stop()
    }

    func testClientEventBufferOverflowFailsAndClosesTheSubscription() async throws {
        let paths = try makePaths()
        let server = try DaemonServer(socketURL: paths.socketURL)
        try await server.start { request in
            .success(requestID: request.requestID, body: .subscribed)
        }
        let stream = DaemonClient(socketURL: paths.socketURL).events()
        try await waitUntil { server.subscriberCount == 1 }
        for index in 0..<80 {
            await server.publish(.snapshotChanged(SnapshotID("snapshot:\(index)")))
            try await Task.sleep(for: .milliseconds(1))
        }

        do {
            for try await _ in stream {}
            XCTFail("Expected bounded client buffer overflow")
        } catch {
            XCTAssertEqual(error as? DaemonClientError, .eventBufferOverflow)
        }
        try await waitUntil { server.subscriberCount == 0 }
        await server.stop()
    }

    func testOversizedHandlerResponseReturnsExactlyOneTypedInternalFailure() async throws {
        let paths = try makePaths()
        let server = try DaemonServer(socketURL: paths.socketURL)
        try await server.start { request in
            .success(
                requestID: request.requestID,
                body: .status(
                    DaemonStatus(
                        connected: true,
                        snapshotID: nil,
                        observedAt: nil,
                        readOnlyReason: String(repeating: "x", count: 1_048_576)
                    )
                )
            )
        }
        let response = try await rawRequest(
            WireRequest(requestID: "oversized", body: .status),
            socketURL: paths.socketURL
        )
        XCTAssertEqual(response.requestID, "oversized")
        XCTAssertEqual(response.failure?.code, .internalError)
        await server.stop()
    }

    func testProtocolMismatchIsRejectedBeforeDispatch() async throws {
        let paths = try makePaths()
        let calls = LockedCounter()
        let server = try DaemonServer(socketURL: paths.socketURL)
        try await server.start { request in
            calls.increment()
            return .success(requestID: request.requestID, body: .subscribed)
        }
        defer { Task { await server.stop() } }

        let response = try await rawRequest(
            WireRequest(protocolVersion: 2, requestID: "mismatch", body: .status),
            socketURL: paths.socketURL
        )
        XCTAssertEqual(response.failure?.code, .protocolMismatch)
        XCTAssertEqual(calls.value, 0)
    }

    func testInvalidTypedRequestWithRecoverableIDReturnsInvalidInputOtherwiseCloses() async throws {
        let paths = try makePaths()
        let server = try DaemonServer(socketURL: paths.socketURL)
        try await server.start { request in
            .success(requestID: request.requestID, body: .subscribed)
        }
        defer { Task { await server.stop() } }

        let connection = try UnixSocketConnection.connect(to: paths.socketURL)
        try connection.writeAll(Data("{\"protocolVersion\":1,\"requestID\":\"bad\",\"body\":{}}\n".utf8))
        let responseFrame = try connection.readFrame()
        let response = try FrameCodec().decode(WireResponse.self, from: responseFrame)
        XCTAssertEqual(response.requestID, "bad")
        XCTAssertEqual(response.failure?.code, .invalidInput)
        connection.close()

        let invalid = try UnixSocketConnection.connect(to: paths.socketURL)
        try invalid.writeAll(Data("not-json\n".utf8))
        XCTAssertThrowsError(try invalid.readFrame())
        invalid.close()
    }

    func testDaemonClientCorrelatesResponseAndEventCancellationClosesConnection() async throws {
        let paths = try makePaths()
        let server = try DaemonServer(socketURL: paths.socketURL)
        try await server.start { request in
            switch request.body {
            case .status: .success(requestID: request.requestID, body: .status(.empty))
            case .subscribe: .success(requestID: request.requestID, body: .subscribed)
            default:
                WireResponse(
                    requestID: request.requestID,
                    failure: WireFailure(code: .invalidInput, message: "Unsupported request", retryable: false)
                )
            }
        }
        let client = DaemonClient(socketURL: paths.socketURL)
        let response = try await client.send(.status)
        XCTAssertEqual(response.body, .status(.empty))

        let eventTask = Task { () -> WireEvent? in
            for try await event in client.events() { return event }
            return nil
        }
        try await waitUntil { server.subscriberCount == 1 }
        await server.publish(.snapshotChanged(SnapshotID("snapshot:one")))
        let event = try await eventTask.value
        XCTAssertEqual(event, .snapshotChanged(SnapshotID("snapshot:one")))
        eventTask.cancel()
        try await waitUntil { server.subscriberCount == 0 }
        await server.stop()
    }

    func testReadyEventStreamCancellationClosesConnection() async throws {
        let paths = try makePaths()
        let server = try DaemonServer(socketURL: paths.socketURL)
        try await server.start { request in
            .success(requestID: request.requestID, body: .subscribed)
        }
        let client = DaemonClient(socketURL: paths.socketURL)
        let stream = try await client.subscribedEvents()
        let eventTask = Task {
            for try await _ in stream {}
        }

        try await waitUntil { server.subscriberCount == 1 }
        eventTask.cancel()
        _ = try await eventTask.value
        try await waitUntil { server.subscriberCount == 0 }
        await server.stop()
    }

    func testSubscriptionCommitMakesImmediatePublishFollowAcknowledgment() async throws {
        let paths = try makePaths()
        let transitionReached = DispatchSemaphore(value: 0)
        let publishCompleted = DispatchSemaphore(value: 0)
        let server = try DaemonServer(
            socketURL: paths.socketURL,
            hooks: UnixSocketHooks(
                afterSubscriptionCommittedBeforeWriter: {
                    transitionReached.signal()
                    _ = publishCompleted.wait(timeout: .now() + 2)
                }
            )
        )
        try await server.start { request in
            .success(requestID: request.requestID, body: .subscribed)
        }
        let client = DaemonClient(socketURL: paths.socketURL)
        let subscription = Task { try await client.subscribedEvents() }

        XCTAssertEqual(transitionReached.wait(timeout: .now() + 2), .success)
        let expected = WireEvent.snapshotChanged(SnapshotID("snapshot:immediate"))
        await server.publish(expected)
        publishCompleted.signal()

        let stream = try await subscription.value
        let received = expectation(description: "immediate event delivered after acknowledgment")
        let eventTask = Task {
            for try await event in stream {
                XCTAssertEqual(event, expected)
                received.fulfill()
                return
            }
        }
        await fulfillment(of: [received], timeout: 2)
        eventTask.cancel()
        await server.stop()
    }

    func testCancellingNeverAcknowledgedSubscriptionClosesHandshakeConnection() async throws {
        let paths = try makePaths()
        let listener = try createListeningSocket(at: paths.socketURL)
        let accepted = DispatchSemaphore(value: 0)
        let peerClosed = DispatchSemaphore(value: 0)
        let acceptedDescriptor = LockedDescriptor()
        let serverTask = Task.detached {
            let peer = Darwin.accept(listener, nil, nil)
            guard peer >= 0 else { return }
            acceptedDescriptor.set(peer)
            var bytes = [UInt8](repeating: 0, count: 16_384)
            _ = Darwin.read(peer, &bytes, bytes.count)
            accepted.signal()
            if Darwin.read(peer, &bytes, bytes.count) <= 0 {
                peerClosed.signal()
            }
            acceptedDescriptor.close()
        }
        let subscription = Task {
            try await DaemonClient(socketURL: paths.socketURL).subscribedEvents()
        }

        let acceptResult = await waitForSemaphore(accepted, timeout: .now() + 2)
        XCTAssertEqual(acceptResult, .success)
        subscription.cancel()
        let closeResult = await waitForSemaphore(peerClosed, timeout: .now() + 0.5)
        if closeResult != .success {
            acceptedDescriptor.close()
        }

        XCTAssertEqual(closeResult, .success)
        do {
            _ = try await subscription.value
            XCTFail("Expected the cancelled handshake to terminate")
        } catch {
            // Cancellation closes the blocking socket; the exact transport error is not public API.
        }
        await serverTask.value
        _ = Darwin.close(listener)
        _ = unlink(paths.socketURL.path)
    }

    func testCancellationBeforeConnectionRegistrationClosesLaterConnection() async throws {
        let paths = try makePaths()
        let listener = try createListeningSocket(at: paths.socketURL)
        let hookReached = DispatchSemaphore(value: 0)
        let releaseConnect = DispatchSemaphore(value: 0)
        let peerClosed = DispatchSemaphore(value: 0)
        let acceptedDescriptor = LockedDescriptor()
        let serverTask = Task.detached {
            let peer = Darwin.accept(listener, nil, nil)
            guard peer >= 0 else { return }
            acceptedDescriptor.set(peer)
            var byte: UInt8 = 0
            if Darwin.read(peer, &byte, 1) <= 0 {
                peerClosed.signal()
            }
            acceptedDescriptor.close()
        }
        let client = DaemonClient(
            socketURL: paths.socketURL,
            hooks: DaemonClientHooks(
                beforeSubscriptionConnect: {
                    hookReached.signal()
                    _ = releaseConnect.wait(timeout: .now() + 2)
                }
            )
        )
        let subscription = Task { try await client.subscribedEvents() }

        let hookResult = await waitForSemaphore(hookReached, timeout: .now() + 2)
        XCTAssertEqual(hookResult, .success)
        subscription.cancel()
        releaseConnect.signal()
        let closeResult = await waitForSemaphore(peerClosed, timeout: .now() + 2)
        if closeResult != .success {
            acceptedDescriptor.close()
        }

        XCTAssertEqual(closeResult, .success)
        do {
            _ = try await subscription.value
            XCTFail("Expected cancellation before registration to terminate")
        } catch {
            // Cancellation is the contract; the exact transport error is intentionally private.
        }
        await serverTask.value
        _ = Darwin.close(listener)
        _ = unlink(paths.socketURL.path)
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0
    var value: Int { lock.withLock { storage } }
    func increment() { lock.withLock { storage += 1 } }
}

private final class LockedDescriptor: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptor: Int32 = -1

    func set(_ descriptor: Int32) {
        let shouldClose = lock.withLock { () -> Bool in
            guard self.descriptor == -1 else { return true }
            self.descriptor = descriptor
            return false
        }
        if shouldClose {
            _ = Darwin.close(descriptor)
        }
    }

    func close() {
        let descriptor = lock.withLock { () -> Int32 in
            let result = self.descriptor
            self.descriptor = -2
            return result
        }
        guard descriptor >= 0 else { return }
        _ = shutdown(descriptor, SHUT_RDWR)
        _ = Darwin.close(descriptor)
    }
}

private func makePaths() throws -> GroundControlPaths {
    let root = URL(
        fileURLWithPath: "/tmp/agc-\(UUID().uuidString.prefix(8))",
        isDirectory: true
    )
    return try GroundControlPaths(
        databaseURL: root.appendingPathComponent("db.sqlite3"),
        runtimeDirectoryURL: root.appendingPathComponent("runtime", isDirectory: true),
        socketURL: root.appendingPathComponent("runtime/agentd.sock"),
        demoRegistryURL: root.appendingPathComponent("demo/registry.json")
    )
}

private func mode(_ url: URL) throws -> mode_t {
    var info = stat()
    guard lstat(url.path, &info) == 0 else { throw POSIXError(.ENOENT) }
    return info.st_mode & 0o777
}

private func fileType(_ url: URL) throws -> mode_t {
    var info = stat()
    guard lstat(url.path, &info) == 0 else { throw POSIXError(.ENOENT) }
    return info.st_mode & S_IFMT
}

private func inode(_ url: URL) throws -> ino_t {
    var info = stat()
    guard lstat(url.path, &info) == 0 else { throw POSIXError(.ENOENT) }
    return info.st_ino
}

private func createStaleSocket(at url: URL) throws {
    let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else { throw POSIXError(.EIO) }
    defer { close(descriptor) }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(url.path.utf8CString)
    bytes.withUnsafeBufferPointer { source in
        withUnsafeMutablePointer(to: &address.sun_path.0) { destination in
            destination.update(from: source.baseAddress!, count: bytes.count)
        }
    }
    let result = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

private func createListeningSocket(at url: URL) throws -> Int32 {
    let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else { throw POSIXError(.EIO) }
    do {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(url.path.utf8CString)
        bytes.withUnsafeBufferPointer { source in
            withUnsafeMutablePointer(to: &address.sun_path.0) { destination in
                destination.update(from: source.baseAddress!, count: bytes.count)
            }
        }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0, listen(descriptor, 1) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return descriptor
    } catch {
        _ = close(descriptor)
        throw error
    }
}

private func rawRequest(_ request: WireRequest, socketURL: URL) async throws -> WireResponse {
    let connection = try UnixSocketConnection.connect(to: socketURL)
    defer { connection.close() }
    try connection.writeAll(FrameCodec().encode(request))
    return try FrameCodec().decode(WireResponse.self, from: connection.readFrame())
}

private func waitUntil(
    timeout: Duration = .seconds(2),
    condition: @escaping @Sendable () async -> Bool
) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
        if await condition() { return }
        try await clock.sleep(for: .milliseconds(10))
    }
    XCTFail("Timed out waiting for condition")
}

private func waitForSemaphore(
    _ semaphore: DispatchSemaphore,
    timeout: DispatchTime
) async -> DispatchTimeoutResult {
    await withCheckedContinuation { continuation in
        DispatchQueue.global().async {
            continuation.resume(returning: semaphore.wait(timeout: timeout))
        }
    }
}

private func XCTAssertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        _ = try await expression()
        XCTFail("Expected error", file: file, line: line)
    } catch {}
}
