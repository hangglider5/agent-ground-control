import Darwin
import Foundation
import SystemSupport
import XCTest

@testable import AgentAdapters

final class SecurePathTests: XCTestCase {
    func testPinnedExecutableRunsOnlyWhilePathStillNamesHeldVnode() async throws {
        let executable = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/arm64-apple-macosx/debug/agentctl")
        let stagingBase = URL(fileURLWithPath: "/private/tmp/agc-staging-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: stagingBase) }

        let pinned = try XCTUnwrap(
            SecurePathWalker().pinExecutable(at: executable.path, currentUID: getuid())
        )
        let runner = ProcessGroupCommandRunner(stagingBaseURL: stagingBase)
        let request = CommandRequest(
            executable: executable.path,
            arguments: ["--definitely-invalid"],
            environment: [:],
            timeout: .seconds(2),
            maximumOutputBytes: 1_024
        )
        do {
            _ = try await runner.runPinned(request, executable: pinned)
            XCTFail("Expected native fixture to reject invalid argv")
        } catch {
            XCTAssertEqual(error as? CommandRunnerError, .nonZeroExit(2))
        }
    }

    func testSecureWalkerRejectsSymlinkedAncestor() throws {
        let root = URL(fileURLWithPath: "/private/tmp/agc-walk-\(UUID().uuidString)")
        let real = root.appendingPathComponent("real", isDirectory: true)
        let binary = real.appendingPathComponent("bin", isDirectory: true)
        let tool = binary.appendingPathComponent("openclaw")
        try FileManager.default.createDirectory(at: binary, withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        let linked = root.appendingPathComponent("linked", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: real)
        defer { try? FileManager.default.removeItem(at: root) }

        XCTAssertNil(
            SecurePathWalker().pinExecutable(
                at: linked.appendingPathComponent("bin/openclaw").path,
                currentUID: getuid()
            )
        )
    }

    func testStagingScavengesOnlyStrictOwnedCrashResidueAndPreservesAnomaly() throws {
        let base = URL(fileURLWithPath: "/private/tmp/agc-staging-residue-\(UUID().uuidString)")
        let source = URL(fileURLWithPath: "/private/tmp/agc-staging-source-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: source)
        }
        let staging = PinnedStagingArea(baseURL: base, currentUID: getuid())
        try staging.prepareAndScavenge()

        let residue = base.appendingPathComponent("probe-11111111-1111-1111-1111-111111111111")
        try FileManager.default.createDirectory(at: residue, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: residue.path)
        let marker = residue.appendingPathComponent(PinnedStagingArea.markerName)
        try PinnedStagingArea.markerContents.write(to: marker)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: marker.path)
        try Data("fixture".utf8).write(to: source)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: source.path)
        let probe = residue.appendingPathComponent("probe")
        try FileManager.default.linkItem(at: source, to: probe)

        try staging.prepareAndScavenge()
        XCTAssertFalse(FileManager.default.fileExists(atPath: residue.path))

        let anomaly = base.appendingPathComponent("unexpected")
        try Data("do-not-delete".utf8).write(to: anomaly)
        XCTAssertThrowsError(try staging.prepareAndScavenge())
        XCTAssertTrue(FileManager.default.fileExists(atPath: anomaly.path))
    }
}
