import Darwin
import Foundation
import GroundControlModel
import RuntimeObserver
import XCTest

@testable import AgentAdapters

final class CodexAdapterTests: XCTestCase {
    func testPinnedProtocolNeverOpensTrustedSocketOrRetainsPoison() async throws {
        let opener = RecordingCodexSocketOpener()
        let adapter = CodexAdapter(
            socketURL: URL(fileURLWithPath: "/private/tmp/codex.sock"),
            currentUID: 501,
            inspector: FixedCodexSocketInspector(.trusted),
            opener: opener
        )

        let result = try await adapter.probe(context: .empty)
        XCTAssertEqual(
            result.capability,
            .unavailable(reason: "codex_observer_protocol_unsupported")
        )
        XCTAssertEqual(result.identities, [])
        let openCount = await opener.openCount
        XCTAssertEqual(openCount, 0)
        XCTAssertFalse(
            String(decoding: try JSONEncoder.groundControl.encode(result), as: UTF8.self)
                .contains("AGC_CODEX_SOCKET_POISON"))
    }

    func testAbsentAndUntrustedSocketsReturnExactFailClosedReasons() async throws {
        for (status, reason) in [
            (CodexControlSocketStatus.absent, "codex_control_socket_not_present"),
            (.untrusted, "codex_control_socket_untrusted"),
        ] {
            let result = try await CodexAdapter(
                socketURL: URL(fileURLWithPath: "/private/tmp/codex.sock"),
                currentUID: 501,
                inspector: FixedCodexSocketInspector(status),
                opener: RecordingCodexSocketOpener()
            ).probe(context: .empty)
            XCTAssertEqual(result.capability, .unavailable(reason: reason))
            XCTAssertEqual(result.identities, [])
        }
    }

    func testMetadataInspectorRejectsRegularFilesAndSymlinksWithoutFollowingThem() throws {
        let root = URL(fileURLWithPath: "/private/tmp/agc-codex-\(UUID().uuidString)")
        let control = root.appendingPathComponent("app-server-control", isDirectory: true)
        let regular = control.appendingPathComponent("app-server-control.sock")
        try FileManager.default.createDirectory(at: control, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: control.path)
        try Data("AGC_CODEX_SOCKET_POISON".utf8).write(to: regular)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: regular.path)
        defer { try? FileManager.default.removeItem(at: root) }

        let inspector = POSIXCodexSocketInspector()
        XCTAssertEqual(inspector.inspect(regular, currentUID: getuid()), .untrusted)

        try FileManager.default.removeItem(at: regular)
        try FileManager.default.createSymbolicLink(
            at: regular,
            withDestinationURL: URL(fileURLWithPath: "/private/tmp/nonexistent-codex.sock")
        )
        XCTAssertEqual(inspector.inspect(regular, currentUID: getuid()), .untrusted)
    }

    func testSourcePinGateCannotEnableCurrentUnsafeTransport() {
        XCTAssertEqual(CodexAdapter.pinnedCommit, "800715d201651a2a07c2706dca10400109dae3d3")
        XCTAssertFalse(CodexAdapter.observerTransportEnabled)
        XCTAssertEqual(
            CodexAdapter.missingObserverCapabilities,
            ["noAutoSubscribe", "projectedContentFreeMetadataRPC"]
        )
    }

    func testMetadataInspectorRejectsSymlinkedCodexHomeAncestor() throws {
        let root = URL(fileURLWithPath: "/private/tmp/agc-codex-home-\(UUID().uuidString)")
        let realHome = root.appendingPathComponent("real-home", isDirectory: true)
        let control = realHome.appendingPathComponent("app-server-control", isDirectory: true)
        try FileManager.default.createDirectory(at: control, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: realHome.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: control.path)
        let linkedHome = root.appendingPathComponent("linked-home", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkedHome, withDestinationURL: realHome)
        defer { try? FileManager.default.removeItem(at: root) }

        let socket = linkedHome.appendingPathComponent("app-server-control/app-server-control.sock")
        XCTAssertEqual(POSIXCodexSocketInspector().inspect(socket, currentUID: getuid()), .untrusted)
    }
}

private actor RecordingCodexSocketOpener: CodexSocketOpening {
    private(set) var openCount = 0
    func open(_: URL) async throws {
        openCount += 1
        throw CodexSocketTestError.poisonWouldHaveBeenRead
    }
}

private struct FixedCodexSocketInspector: CodexControlSocketInspecting {
    let status: CodexControlSocketStatus
    init(_ status: CodexControlSocketStatus) { self.status = status }
    func inspect(_: URL, currentUID _: uid_t) -> CodexControlSocketStatus { status }
}

private enum CodexSocketTestError: Error { case poisonWouldHaveBeenRead }

private extension AdapterProbeContext {
    static var empty: AdapterProbeContext {
        let now = Date(timeIntervalSince1970: 1_000)
        return AdapterProbeContext(
            baseObservations: ObservationBatch(
                observedAt: now,
                processes: [],
                ports: [],
                services: [],
                worktrees: [],
                identities: [],
                capabilityErrors: []
            ),
            observedAt: now
        )
    }
}
