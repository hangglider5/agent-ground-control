import Foundation
import GroundControlModel
import SystemSupport
import XCTest

@testable import Persistence

final class PrivacyAuditTests: PersistenceTestCase {
    func testModeledSensitiveValuesAreRejectedBeforeAnyPersistence() async throws {
        let paths = try makePaths()
        let store = try GroundControlStore(paths: paths, clock: TestClock(now: PersistenceFixtures.now))
        try await store.saveSnapshot(PersistenceFixtures.snapshot())
        try await store.savePlanMetadata(PersistenceFixtures.envelope(confirmationToken: "safe-token"))
        try await store.saveReceipt(PersistenceFixtures.receipt())

        let modeledPoison = [
            "prompt=AGC_PRIVATE_MARKER",
            "reasoning: AGC_PRIVATE_MARKER",
            "transcript: AGC_PRIVATE_MARKER",
            "message history: AGC_PRIVATE_MARKER",
            "assistant reply: AGC_PRIVATE_MARKER",
            "raw response: AGC_PRIVATE_MARKER",
            "stdout: AGC_PRIVATE_MARKER",
            "stderr: AGC_PRIVATE_MARKER",
            "tool output: AGC_PRIVATE_MARKER",
            "file contents: AGC_PRIVATE_MARKER",
            "token usage: AGC_PRIVATE_MARKER",
            "api_key=AGC_PRIVATE_MARKER",
            "Authorization: Bearer AGC_PRIVATE_MARKER",
            "credential=AGC_PRIVATE_MARKER",
            "password=AGC_PRIVATE_MARKER",
            "secret=AGC_PRIVATE_MARKER",
            "environment=AGC_PRIVATE_MARKER",
            "raw adapter payload: {\"content\":\"AGC_PRIVATE_MARKER\"}",
        ]

        for value in modeledPoison {
            do {
                try await store.saveSnapshot(PersistenceFixtures.snapshotWithCapabilityMessage(value))
                XCTFail("Expected privacy rejection")
            } catch {
                XCTAssertEqual(error as? PersistenceError, .privacyViolation)
                XCTAssertFalse(String(describing: error).lowercased().contains("agc_private_marker"))
            }
        }
        await XCTAssertPersistenceErrorAsync(
            try await store.savePlanMetadata(
                PersistenceFixtures.envelopeWithBlocker("tool output: AGC_PRIVATE_MARKER")
            ),
            .privacyViolation
        )
        await XCTAssertPersistenceErrorAsync(
            try await store.saveReceipt(
                PersistenceFixtures.receipt(errorCode: "stderr: AGC_PRIVATE_MARKER")
            ),
            .privacyViolation
        )

        try assertEveryPersistedArtifactUnder(paths: paths, excludes: ["agc_private_marker"])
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
