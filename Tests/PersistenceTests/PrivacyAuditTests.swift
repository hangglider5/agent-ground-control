import Foundation
import GroundControlModel
import SystemSupport
import XCTest

@testable import Persistence

final class PrivacyAuditTests: PersistenceTestCase {
    func testPrivacyValidatorReusesPrecompiledRegexObjectsAcrossValidations() throws {
        let before = PersistencePrivacyValidator.regexObjectIdentitiesForTesting

        try PersistencePrivacyValidator.validate(PersistenceFixtures.snapshot())
        try PersistencePrivacyValidator.validate(
            PersistenceFixtures.snapshotWithCapabilityMessage(
                "openclaw observer unavailable; retryable"
            )
        )
        let after = PersistencePrivacyValidator.regexObjectIdentitiesForTesting

        XCTAssertEqual(before.count, 8)
        XCTAssertEqual(after, before)
    }

    func testModeledSensitiveValuesAreRejectedBeforeAnyPersistence() async throws {
        let paths = try makePaths()
        let store = try GroundControlStore(paths: paths, clock: TestClock(now: PersistenceFixtures.now))
        try await store.saveSnapshot(PersistenceFixtures.snapshot())
        try await store.savePlanMetadata(PersistenceFixtures.envelope(confirmationToken: "safe-token"))
        try await store.saveReceipt(PersistenceFixtures.receipt())

        let confirmationToken = String(repeating: "T", count: 42) + "0"
        XCTAssertEqual(confirmationToken.count, 43)
        let modeledPoison = [
            "prompt=AGC_PRIVATE_MARKER",
            "reasoning: AGC_PRIVATE_MARKER",
            "transcript: AGC_PRIVATE_MARKER",
            "message_history: AGC_PRIVATE_MARKER",
            "message-history: AGC_PRIVATE_MARKER",
            "messageHistory=AGC_PRIVATE_MARKER",
            "assistantReply: AGC_PRIVATE_MARKER",
            "model-reply: AGC_PRIVATE_MARKER",
            "raw_response: AGC_PRIVATE_MARKER",
            "stdout: AGC_PRIVATE_MARKER",
            "stderr: AGC_PRIVATE_MARKER",
            "tool_output: AGC_PRIVATE_MARKER",
            "fileContents: AGC_PRIVATE_MARKER",
            "token-usage: AGC_PRIVATE_MARKER",
            "api_key=AGC_PRIVATE_MARKER",
            "apiToken=AGC_PRIVATE_MARKER",
            "Authorization: Bearer AGC_PRIVATE_MARKER",
            "credential=AGC_PRIVATE_MARKER",
            "password=AGC_PRIVATE_MARKER",
            "secret=AGC_PRIVATE_MARKER",
            "environment=AGC_PRIVATE_MARKER",
            "rawAdapterPayload: AGC_PRIVATE_MARKER",
            "confirmation_token=AGC_PRIVATE_MARKER",
            "confirmationToken: AGC_PRIVATE_MARKER",
            confirmationToken,
            "user asked to refactor the private implementation",
            "assistant replied that the hidden tests pass",
            "{\"role\":\"user\",\"content\":\"private request\"}",
            "{\"messageHistory\":[{\"role\":\"user\"}]}",
            "{\"tool_output\":\"private output\"}",
            "{\"raw-response\":\"private response\"}",
            "{\"apiToken\":\"private-token\"}",
        ]

        for value in modeledPoison {
            do {
                try await store.saveSnapshot(PersistenceFixtures.snapshotWithCapabilityMessage(value))
                XCTFail("Expected privacy rejection")
            } catch {
                XCTAssertEqual(error as? PersistenceError, .privacyViolation)
                XCTAssertFalse(String(describing: error).lowercased().contains("agc_private_marker"))
                XCTAssertFalse(String(describing: error).contains(confirmationToken))
            }
            try assertEveryPersistedArtifactUnder(paths: paths, excludes: [value])
        }
        await XCTAssertPersistenceErrorAsync(
            try await store.savePlanMetadata(
                PersistenceFixtures.envelopeWithBlocker(
                    "capability unavailable",
                    evidenceKey: confirmationToken
                )
            ),
            .privacyViolation
        )
        await XCTAssertPersistenceErrorAsync(
            try await store.saveSnapshot(
                PersistenceFixtures.snapshotWithCapabilityReason(confirmationToken)
            ),
            .privacyViolation
        )
        await XCTAssertPersistenceErrorAsync(
            try await store.saveReceipt(PersistenceFixtures.receipt(errorCode: confirmationToken)),
            .privacyViolation
        )

        try assertEveryPersistedArtifactUnder(
            paths: paths,
            excludes: ["agc_private_marker", confirmationToken]
        )
    }

    func testLegitimateMetadataAndTokenShapedCanonicalValuesAreAccepted() async throws {
        let paths = try makePaths()
        let store = try GroundControlStore(paths: paths, clock: TestClock(now: PersistenceFixtures.now))
        let tokenShapedID = String(repeating: "I", count: 42) + "0"
        let legitimate = PersistenceFixtures.snapshot(
            id: tokenShapedID,
            rootPath: "/repo/\(tokenShapedID)"
        )

        try await store.saveSnapshot(legitimate)
        try await store.saveSnapshot(
            PersistenceFixtures.snapshotWithCapabilityMessage(
                "environment observer unavailable; retryable"
            )
        )

        let latest = try await store.latestSnapshot()
        XCTAssertNotNil(latest)
    }

    func testAdapterMetadataIsPrivacyValidatedBeforePersistence() async throws {
        let paths = try makePaths()
        let store = try GroundControlStore(paths: paths, clock: TestClock(now: PersistenceFixtures.now))
        let base = PersistenceFixtures.snapshot()

        for metadata in [
            AdapterSnapshotMetadata(
                kind: .codex,
                capability: .unavailable(reason: "rawAdapterPayload=AGC_ADAPTER_POISON"),
                detectedVersion: nil
            ),
            AdapterSnapshotMetadata(
                kind: .hermes,
                capability: .available,
                detectedVersion: "transcript=AGC_ADAPTER_POISON"
            ),
        ] {
            let poisoned = RuntimeSnapshot(
                id: base.id,
                observedAt: base.observedAt,
                runs: base.runs,
                resources: base.resources,
                edges: base.edges,
                findings: base.findings,
                capabilityErrors: base.capabilityErrors,
                adapterMetadata: [metadata]
            )
            await XCTAssertPersistenceErrorAsync(
                try await store.saveSnapshot(poisoned),
                .privacyViolation
            )
        }

        try await store.saveSnapshot(
            RuntimeSnapshot(
                id: base.id,
                observedAt: base.observedAt,
                runs: base.runs,
                resources: base.resources,
                edges: base.edges,
                findings: base.findings,
                capabilityErrors: base.capabilityErrors,
                adapterMetadata: [
                    AdapterSnapshotMetadata(
                        kind: .openClaw,
                        capability: .degraded(reason: "openclaw_status_unknown_schema"),
                        detectedVersion: "2026.7.16"
                    )
                ]
            )
        )
    }

    func testConfirmationTokenIsExcludedAndAllLiveSQLiteMembersAreAudited() async throws {
        let paths = try makePaths()
        let store = try GroundControlStore(paths: paths, clock: TestClock(now: PersistenceFixtures.now))
        let token = "AGC_SINGLE_USE_CONFIRMATION_TOKEN_VALUE"
        try await store.saveSnapshot(PersistenceFixtures.snapshot())
        try await store.savePlanMetadata(
            PersistenceFixtures.envelope(confirmationToken: token)
        )
        try await store.saveReceipt(PersistenceFixtures.receipt())

        let urls = store.persistedSQLiteURLs()
        for url in urls {
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: url.path),
                "live SQLite member missing before checkpoint: \(url.lastPathComponent)"
            )
        }
        try assertEach(urls, excludes: [token.lowercased()])

        try await store.checkpointForTesting()

        let existing = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        XCTAssertFalse(existing.isEmpty)
        try assertEach(existing, excludes: [token.lowercased()])
    }

    private func assertEach(_ urls: [URL], excludes: [String]) throws {
        for url in urls {
            let text = String(decoding: try Data(contentsOf: url), as: UTF8.self).lowercased()
            for value in excludes {
                XCTAssertFalse(
                    text.contains(value.lowercased()),
                    "forbidden value found in \(url.lastPathComponent)"
                )
            }
        }
    }

    private func assertEveryPersistedArtifactUnder(
        paths: GroundControlPaths,
        excludes: [String]
    ) throws {
        let root = paths.databaseURL.deletingLastPathComponent()
        guard
            let enumerator = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey]
            )
        else {
            XCTFail("Unable to enumerate persistence artifacts")
            return
        }
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey])
            guard values.isRegularFile == true else { continue }
            let text = String(decoding: try Data(contentsOf: url), as: UTF8.self).lowercased()
            for value in excludes {
                XCTAssertFalse(text.contains(value.lowercased()), url.lastPathComponent)
            }
        }
    }
}
