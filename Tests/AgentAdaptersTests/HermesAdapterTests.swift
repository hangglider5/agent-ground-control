import Darwin
import Foundation
import GroundControlModel
import RuntimeObserver
import XCTest

@testable import AgentAdapters

final class HermesAdapterTests: XCTestCase {
    func testTargetedDarwinProcessReaderReadsExactPIDAndRejectsExpiredDeadline() throws {
        let reader = DarwinTargetedProcessIdentityReader()

        let identity = try XCTUnwrap(
            reader.readIdentity(
                pid: getpid(),
                deadline: AdapterProbeDeadline(after: .milliseconds(500))
            )
        )

        XCTAssertEqual(identity.pid, getpid())
        XCTAssertEqual(identity.uid, getuid())
        XCTAssertTrue(identity.executablePath.hasPrefix("/"))
        XCTAssertNil(
            reader.readIdentity(
                pid: getpid(),
                deadline: AdapterProbeDeadline(after: .zero)
            )
        )
    }

    func testEndpointPolicyAcceptsOnlyLiteralLoopbackHTTPWithExplicitPort() throws {
        let policy = LoopbackHTTPClient.EndpointPolicy()
        XCTAssertNoThrow(try policy.validate(URL(string: "http://127.0.0.1:8642/health")!))
        XCTAssertNoThrow(try policy.validate(URL(string: "http://[::1]:8642/health")!))

        for raw in [
            "https://127.0.0.1:8642/health",
            "http://localhost:8642/health",
            "http://127.0.0.2:8642/health",
            "http://10.0.0.1:8642/health",
            "http://user:pass@127.0.0.1:8642/health",
            "http://127.0.0.1/health",
            "http://127.0.0.1:8642/health#fragment",
            "http://[::1%25lo0]:8642/health",
            "http://127.0.0.1:8642/other",
            "http://127.0.0.1:8642/%68ealth",
            "http://127.0.0.1:8642/health?probe=1",
            "http://127.0.0.1:8642/health%0d%0aX-Evil:yes",
        ] {
            XCTAssertThrowsError(try policy.validate(URL(string: raw)!), raw)
        }
    }

    func testLoopbackClientRejectsRedirectPeerMismatchAndOversize() async throws {
        let url = URL(string: "http://127.0.0.1:8642/health")!
        for response in [
            LoopbackHTTPResponse(statusCode: 302, body: Data(), peerHost: "127.0.0.1"),
            LoopbackHTTPResponse(statusCode: 200, body: Data(), peerHost: "127.0.0.2"),
            LoopbackHTTPResponse(
                statusCode: 200,
                body: Data(repeating: 0, count: 1_048_577),
                peerHost: "127.0.0.1"
            ),
        ] {
            let client = LoopbackHTTPClient(transport: FixedLoopbackTransport(response: response))
            await XCTAssertThrowsErrorAsync(try await client.get(url))
        }
    }

    func testPOSIXLoopbackClientReadsBoundedConnectionCloseResponse() async throws {
        let fixture = try OneShotHTTPFixture(
            response:
                "HTTP/1.1 200 OK\r\nContent-Length: 55\r\nContent-Type: application/json; charset=utf-8\r\nConnection: close\r\n\r\n"
                + #"{"status":"ok","platform":"hermes-agent","version":"1"}"#
        )
        defer { fixture.stop() }
        let body = try await LoopbackHTTPClient().get(
            URL(string: "http://127.0.0.1:\(fixture.port)/health")!
        )
        XCTAssertEqual(
            String(decoding: body, as: UTF8.self),
            #"{"status":"ok","platform":"hermes-agent","version":"1"}"#
        )
    }

    func testPOSIXLoopbackClientRejectsMissingOrDuplicateJSONTypeAndAnyTransferEncoding() async throws {
        let body = #"{"status":"ok","platform":"hermes-agent","version":"1"}"#
        for headers in [
            "Content-Length: 55\r\n",
            "Content-Length: 55\r\nContent-Type: application/json\r\nContent-Type: application/json\r\n",
            "Content-Length: 55\r\nContent-Type: text/plain\r\n",
            "Content-Length: 55\r\nContent-Type: application/json\r\nTransfer-Encoding: identity\r\n",
        ] {
            let fixture = try OneShotHTTPFixture(
                response: "HTTP/1.1 200 OK\r\n\(headers)Connection: close\r\n\r\n\(body)"
            )
            defer { fixture.stop() }
            await XCTAssertThrowsErrorAsync(
                try await LoopbackHTTPClient().get(
                    URL(string: "http://127.0.0.1:\(fixture.port)/health")!
                )
            )
        }
    }

    func testPOSIXLoopbackClientWaitsForEOFAndRejectsSplitTrailingBytes() async throws {
        let body = #"{"status":"ok","platform":"hermes-agent","version":"1"}"#
        let response =
            "HTTP/1.1 200 OK\r\nContent-Length: 55\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n\(body)"
        let heldOpen = try OneShotHTTPFixture(response: response, closeDelayMicroseconds: 650_000)
        defer { heldOpen.stop() }
        await XCTAssertThrowsErrorAsync(
            try await LoopbackHTTPClient().get(
                URL(string: "http://127.0.0.1:\(heldOpen.port)/health")!
            )
        )

        let trailing = try OneShotHTTPFixture(
            chunks: [Data(response.utf8), Data("TRAILING".utf8)],
            interChunkDelayMicroseconds: 20_000
        )
        defer { trailing.stop() }
        await XCTAssertThrowsErrorAsync(
            try await LoopbackHTTPClient().get(
                URL(string: "http://127.0.0.1:\(trailing.port)/health")!
            )
        )
    }

    func testPOSIXLoopbackClientRejectsMalformedStatusHeadersAndPrematureEOF() async throws {
        let body = #"{"status":"ok","platform":"hermes-agent","version":"1"}"#
        let invalidResponses = [
            "HTTP/1.1 200 OK\r\nContent-Length: 55\r\nContent-Length: 55\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n\(body)",
            "HTTP/1.1 200 OK\r\nHTTP/1.1 200 OK\r\nContent-Length: 55\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n\(body)",
            "HTTP/1.1 200 OK\r\nX-Fill: \(String(repeating: "a", count: 16_385))\r\nContent-Length: 55\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n\(body)",
            "HTTP/1.1 200 OK\r\nContent-Length: 56\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n\(body)",
            "HTTP/1.1 200 OK\r\nBroken\r\nContent-Length: 55\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n\(body)",
            "HTTP/1.1 200 OK\r\nContent-Length: +55\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n\(body)",
        ]
        for response in invalidResponses {
            let fixture = try OneShotHTTPFixture(response: response)
            defer { fixture.stop() }
            await XCTAssertThrowsErrorAsync(
                try await LoopbackHTTPClient().get(
                    URL(string: "http://127.0.0.1:\(fixture.port)/health")!
                )
            )
        }

        var invalidUTF8 = Data("HTTP/1.1 200 OK\r\nX-Bad: ".utf8)
        invalidUTF8.append(0xFF)
        invalidUTF8.append(
            Data("\r\nContent-Length: 0\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n".utf8))
        let fixture = try OneShotHTTPFixture(
            chunks: [invalidUTF8],
            interChunkDelayMicroseconds: 0
        )
        defer { fixture.stop() }
        await XCTAssertThrowsErrorAsync(
            try await LoopbackHTTPClient().get(
                URL(string: "http://127.0.0.1:\(fixture.port)/health")!
            )
        )
    }

    func testHealthOnlyCorroboratesExistingDirectProcessRuntimeIdentity() async throws {
        let http = RecordingHermesHTTP(
            result: .success(
                Data(#"{"status":"ok","platform":"hermes-agent","version":"0.3.1"}"#.utf8)
            )
        )
        let revalidator = SequenceHermesRevalidator([true, true])
        let result = try await HermesAdapter(
            http: http,
            currentUID: 501,
            executableTrust: AlwaysTrustedHermesExecutable(),
            revalidator: revalidator
        ).probe(context: .hermes)

        XCTAssertEqual(result.capability, .available)
        XCTAssertEqual(result.identities.map(\.externalID), ["process:501:1234"])
        XCTAssertEqual(result.detectedVersion, "0.3.1")
        let requestedPaths = await http.requestedURLs.map(\.path)
        let revalidationCount = await revalidator.callCount
        XCTAssertEqual(requestedPaths, ["/health"])
        XCTAssertEqual(revalidationCount, 2)
    }

    func testPythonNodeWrapperAndUntrustedCandidatesMakeZeroRequests() async throws {
        let http = RecordingHermesHTTP(result: .failure(.expected))
        for (path, trusted) in [
            ("/usr/bin/python3", true),
            ("/opt/homebrew/bin/node", true),
            ("/opt/agc/hermes-wrapper", true),
            ("hermes", true),
            ("/opt/agc/hermes", false),
        ] {
            let result = try await HermesAdapter(
                http: http,
                currentUID: 501,
                executableTrust: FixedHermesExecutableTrust(trusted),
                revalidator: SequenceHermesRevalidator([true, true])
            ).probe(context: .hermes(executablePath: path))
            XCTAssertEqual(result.identities, [])
        }
        let requestCount = await http.requestCount
        XCTAssertEqual(requestCount, 0)
    }

    func testPIDReusePortRebindingSpoofedHealthAndTimeoutFailClosed() async throws {
        let health = Data(#"{"status":"ok","platform":"hermes-agent","version":"0.3.1"}"#.utf8)
        let cases: [(RecordingHermesHTTP, SequenceHermesRevalidator)] = [
            (RecordingHermesHTTP(result: .success(health)), SequenceHermesRevalidator([false])),
            (RecordingHermesHTTP(result: .success(health)), SequenceHermesRevalidator([true, false])),
            (
                RecordingHermesHTTP(
                    result: .success(Data(#"{"status":"ok","platform":"spoof","version":"0.3.1"}"#.utf8))
                ),
                SequenceHermesRevalidator([true, true])
            ),
            (RecordingHermesHTTP(result: .failure(.expected)), SequenceHermesRevalidator([true, true])),
        ]

        for (http, revalidator) in cases {
            let result = try await HermesAdapter(
                http: http,
                currentUID: 501,
                executableTrust: AlwaysTrustedHermesExecutable(),
                revalidator: revalidator
            ).probe(context: .hermes)
            XCTAssertEqual(result.identities, [])
        }
    }

    func testPoisonHealthUnknownFieldsFailClosedAndNeverReachResult() async throws {
        let poison = "AGC_PRIVATE_PREVIEW_TITLE_PATH_MODEL_TOKEN_TRANSCRIPT"
        let body = Data(
            "{\"status\":\"ok\",\"platform\":\"hermes-agent\",\"version\":\"0.3.1\",\"preview\":\"\(poison)\"}".utf8
        )
        let result = try await HermesAdapter(
            http: RecordingHermesHTTP(result: .success(body)),
            currentUID: 501,
            executableTrust: AlwaysTrustedHermesExecutable(),
            revalidator: SequenceHermesRevalidator([true, true])
        ).probe(context: .hermes)
        XCTAssertEqual(result.identities, [])
        XCTAssertEqual(result.capability, .degraded(reason: "hermes_health_untrusted"))
        XCTAssertFalse(
            String(decoding: try JSONEncoder.groundControl.encode(result), as: UTF8.self)
                .contains(poison)
        )
    }

    func testDeeplyNestedHealthDegradesWithoutCrashing() async throws {
        let deep = String(repeating: "[", count: 65) + "0" + String(repeating: "]", count: 65)
        let body = Data(
            "{\"status\":\"ok\",\"platform\":\"hermes-agent\",\"version\":\"1\",\"deep\":\(deep)}".utf8
        )
        let result = try await HermesAdapter(
            http: RecordingHermesHTTP(result: .success(body)),
            currentUID: 501,
            executableTrust: AlwaysTrustedHermesExecutable(),
            revalidator: SequenceHermesRevalidator([true, true])
        ).probe(context: .hermes)

        XCTAssertEqual(result.identities, [])
        XCTAssertEqual(result.capability, .degraded(reason: "hermes_health_untrusted"))
    }

    func testExecutableVnodeIsRevalidatedAfterHealthBeforeIdentityEmission() async throws {
        let trust = SequenceHermesExecutableTrust([true, true, false])
        let result = try await HermesAdapter(
            http: RecordingHermesHTTP(
                result: .success(
                    Data(#"{"status":"ok","platform":"hermes-agent","version":"1"}"#.utf8)
                )
            ),
            currentUID: 501,
            executableTrust: trust,
            revalidator: SequenceHermesRevalidator([true, true])
        ).probe(context: .hermes)
        XCTAssertEqual(result.identities, [])
        XCTAssertEqual(result.capability, .degraded(reason: "hermes_runtime_identity_changed"))
    }

    func testDirectDarwinSocketOwnershipMatchesExactCurrentProcessLoopbackPort() throws {
        let fixture = try OneShotHTTPFixture(
            response:
                "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n"
        )
        defer { fixture.stop() }
        XCTAssertTrue(
            DarwinSocketOwnership.processOwnsListeningPort(
                pid: getpid(),
                localAddress: "127.0.0.1",
                port: fixture.port
            )
        )
        XCTAssertFalse(
            DarwinSocketOwnership.processOwnsListeningPort(
                pid: getpid(),
                localAddress: "127.0.0.1",
                port: fixture.port &+ 1
            )
        )
    }

    func testWholeAdapterDeadlineIncludesDelayedRevalidationAndHTTP() async throws {
        let body = #"{"status":"ok","platform":"hermes-agent","version":"1"}"#
        let fixture = try OneShotHTTPFixture(
            response:
                "HTTP/1.1 200 OK\r\nContent-Length: 55\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n\(body)",
            closeDelayMicroseconds: 650_000
        )
        defer { fixture.stop() }
        let adapter = HermesAdapter(
            http: LoopbackHTTPClient(),
            currentUID: 501,
            executableTrust: AlwaysTrustedHermesExecutable(),
            revalidator: DelayedSequenceHermesRevalidator(
                delays: [.milliseconds(100), .zero],
                values: [true, true]
            )
        )
        let clock = ContinuousClock()
        let started = clock.now

        _ = try await adapter.probe(
            context: .hermes(port: fixture.port).withDeadline(after: .milliseconds(450))
        )

        XCTAssertLessThanOrEqual(started.duration(to: clock.now), .milliseconds(500))
    }

    func testWholeAdapterDeadlinePreventsLateHTTPConnect() async throws {
        let http = RecordingHermesHTTP(
            result: .success(
                Data(#"{"status":"ok","platform":"hermes-agent","version":"1"}"#.utf8)
            )
        )
        let adapter = HermesAdapter(
            http: http,
            currentUID: 501,
            executableTrust: AlwaysTrustedHermesExecutable(),
            revalidator: DelayedSequenceHermesRevalidator(
                delays: [.milliseconds(550)],
                values: [true]
            )
        )
        let coordinator = try AdapterCoordinator(
            validatingAdapters: [adapter],
            deadline: .milliseconds(450)
        )
        let clock = ContinuousClock()
        let started = clock.now

        _ = await coordinator.probeAll(context: .hermes)

        XCTAssertLessThanOrEqual(started.duration(to: clock.now), .milliseconds(500))
        try await Task.sleep(for: .milliseconds(100))
        let requestCount = await http.requestCount
        XCTAssertEqual(requestCount, 0)
    }

    func testBlockingRuntimeValidationHonorsDeadlineWithoutAccumulatingOrConnectingLate() async throws {
        let http = RecordingHermesHTTP(
            result: .success(
                Data(#"{"status":"ok","platform":"hermes-agent","version":"1"}"#.utf8)
            )
        )
        let revalidator = BlockingHermesRevalidator(delayMicroseconds: 800_000)
        let adapter = HermesAdapter(
            http: http,
            currentUID: 501,
            executableTrust: AlwaysTrustedHermesExecutable(),
            revalidator: revalidator
        )
        let coordinator = try AdapterCoordinator(
            validatingAdapters: [adapter],
            deadline: .milliseconds(450)
        )
        let clock = ContinuousClock()
        let firstStarted = clock.now

        let first = await coordinator.probeAll(context: .hermes)

        XCTAssertLessThanOrEqual(firstStarted.duration(to: clock.now), .milliseconds(500))
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(first.first?.identities, [])
        let secondStarted = clock.now

        let second = await coordinator.probeAll(context: .hermes)

        XCTAssertLessThanOrEqual(secondStarted.duration(to: clock.now), .milliseconds(100))
        XCTAssertEqual(second.count, 1)
        XCTAssertEqual(second.first?.identities, [])
        XCTAssertEqual(revalidator.callCount, 1)
        try await Task.sleep(for: .milliseconds(450))
        let requestCount = await http.requestCount
        XCTAssertEqual(requestCount, 0)

        let thirdStarted = clock.now
        let third = await coordinator.probeAll(context: .hermes)

        XCTAssertLessThanOrEqual(thirdStarted.duration(to: clock.now), .milliseconds(500))
        XCTAssertEqual(third.first?.identities, [])
        XCTAssertEqual(revalidator.callCount, 2)
        try await Task.sleep(for: .milliseconds(400))
        let finalRequestCount = await http.requestCount
        XCTAssertEqual(finalRequestCount, 0)
    }
}

private final class SequenceHermesExecutableTrust: ExecutableTrustChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Bool]
    init(_ values: [Bool]) { self.values = values }
    func isTrustedDirectExecutable(_: String) -> Bool {
        lock.withLock { values.isEmpty ? false : values.removeFirst() }
    }
}

private struct FixedLoopbackTransport: LoopbackHTTPTransporting {
    let response: LoopbackHTTPResponse
    func get(host _: String, port _: UInt16, path _: String, timeout _: Duration) async throws
        -> LoopbackHTTPResponse
    { response }
}

private actor RecordingHermesHTTP: LoopbackHTTPGetting {
    private let result: Result<Data, HermesTestError>
    private(set) var requestedURLs: [URL] = []
    init(result: Result<Data, HermesTestError>) { self.result = result }
    var requestCount: Int { requestedURLs.count }
    func get(_ url: URL) async throws -> Data {
        requestedURLs.append(url)
        return try result.get()
    }
}

private actor SequenceHermesRevalidator: HermesRuntimeRevalidating {
    private var values: [Bool]
    private(set) var callCount = 0
    init(_ values: [Bool]) { self.values = values }
    func validate(identity _: ProcessIdentity, port _: PortObservation) async -> Bool {
        callCount += 1
        return values.isEmpty ? false : values.removeFirst()
    }
}

private actor DelayedSequenceHermesRevalidator: HermesRuntimeRevalidating {
    private var delays: [Duration]
    private var values: [Bool]
    init(delays: [Duration], values: [Bool]) {
        self.delays = delays
        self.values = values
    }
    func validate(identity _: ProcessIdentity, port _: PortObservation) async -> Bool {
        let delay = delays.isEmpty ? .zero : delays.removeFirst()
        try? await Task.sleep(for: delay)
        return values.isEmpty ? false : values.removeFirst()
    }
}

private final class BlockingHermesRevalidator: HermesRuntimeRevalidating, @unchecked Sendable {
    private let lock = NSLock()
    private let delayMicroseconds: useconds_t
    private var calls = 0

    init(delayMicroseconds: useconds_t) { self.delayMicroseconds = delayMicroseconds }

    var callCount: Int { lock.withLock { calls } }

    func validate(identity _: ProcessIdentity, port _: PortObservation) async -> Bool {
        lock.withLock { calls += 1 }
        usleep(delayMicroseconds)
        return true
    }
}

private struct AlwaysTrustedHermesExecutable: ExecutableTrustChecking {
    func isTrustedDirectExecutable(_: String) -> Bool { true }
}

private struct FixedHermesExecutableTrust: ExecutableTrustChecking {
    let trusted: Bool
    init(_ trusted: Bool) { self.trusted = trusted }
    func isTrustedDirectExecutable(_: String) -> Bool { trusted }
}

private enum HermesTestError: Error { case expected }

private final class OneShotHTTPFixture: @unchecked Sendable {
    let port: UInt16
    private let descriptor: Int32
    private var task: Task<Void, Never>?

    convenience init(response: String, closeDelayMicroseconds: useconds_t = 0) throws {
        try self.init(
            chunks: [Data(response.utf8)],
            interChunkDelayMicroseconds: 0,
            closeDelayMicroseconds: closeDelayMicroseconds
        )
    }

    init(
        chunks: [Data],
        interChunkDelayMicroseconds: useconds_t,
        closeDelayMicroseconds: useconds_t = 0
    ) throws {
        let server = socket(AF_INET, SOCK_STREAM, 0)
        guard server >= 0 else { throw HermesTestError.expected }
        descriptor = server
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(server, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(server, 1) == 0 else {
            Darwin.close(server)
            throw HermesTestError.expected
        }
        var local = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(server, $0, &length)
            }
        }
        guard named == 0 else {
            Darwin.close(server)
            throw HermesTestError.expected
        }
        port = UInt16(bigEndian: local.sin_port)
        task = Task.detached {
            let client = accept(server, nil, nil)
            guard client >= 0 else { return }
            defer { Darwin.close(client) }
            var request = [UInt8](repeating: 0, count: 2_048)
            _ = Darwin.read(client, &request, request.count)
            for (index, bytes) in chunks.enumerated() {
                if index > 0, interChunkDelayMicroseconds > 0 {
                    usleep(interChunkDelayMicroseconds)
                }
                bytes.withUnsafeBytes { buffer in
                    _ = Darwin.write(client, buffer.baseAddress, buffer.count)
                }
            }
            if closeDelayMicroseconds > 0 { usleep(closeDelayMicroseconds) }
        }
    }

    func stop() {
        Darwin.close(descriptor)
        task?.cancel()
    }
}

private extension AdapterProbeContext {
    static var hermes: AdapterProbeContext { hermes(executablePath: "/opt/agc/hermes") }

    static func hermes(executablePath: String = "/opt/agc/hermes", port: UInt16 = 8642)
        -> AdapterProbeContext
    {
        let observedAt = Date(timeIntervalSince1970: 2)
        let processID = ResourceID("process:hermes")
        let identity = ProcessIdentity(
            uid: 501,
            pid: 501,
            startedAt: Date(timeIntervalSince1970: 0.001234),
            executablePath: executablePath
        )
        return AdapterProbeContext(
            baseObservations: ObservationBatch(
                observedAt: observedAt,
                processes: [
                    ProcessObservation(
                        identity: identity,
                        resourceID: processID,
                        parentPID: 1,
                        commandName: "hermes",
                        cpuPercent: 0,
                        residentBytes: 1,
                        workingDirectory: "/PRIVATE_PATH"
                    )
                ],
                ports: [
                    PortObservation(
                        transport: "tcp",
                        localAddress: "127.0.0.1",
                        port: port,
                        ownerProcessID: processID
                    )
                ],
                services: [],
                worktrees: [],
                identities: [],
                capabilityErrors: []
            ),
            observedAt: observedAt
        )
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
