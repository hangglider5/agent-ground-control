import Foundation
import GroundControlModel
import SystemSupport
import XCTest

@testable import Persistence

final class PrivacyAuditTests: XCTestCase {
    func testDatabaseWalAndShmNeverContainConfirmationTokenOrProhibitedPayloadCategories() async throws {
        let paths = try PersistenceFixtures.paths()
        let store = try GroundControlStore(paths: paths, clock: TestClock(now: PersistenceFixtures.now))
        let decodedPoison = try JSONDecoder.groundControl.decode(
            RuntimeSnapshot.self,
            from: PersistenceFixtures.poisonedSnapshotData()
        )
        let token = "AGC_SINGLE_USE_CONFIRMATION_TOKEN_VALUE"
        try await store.saveSnapshot(decodedPoison)
        try await store.savePlanMetadata(
            PersistenceFixtures.envelope(confirmationToken: token)
        )
        try await store.saveReceipt(PersistenceFixtures.receipt())

        let expectedURLs = [
            paths.databaseURL,
            URL(fileURLWithPath: paths.databaseURL.path + "-wal"),
            URL(fileURLWithPath: paths.databaseURL.path + "-shm"),
        ]
        XCTAssertEqual(store.persistedSQLiteURLs(), expectedURLs)
        try assertPrivate(store.persistedSQLiteURLs(), token: token)

        try await store.checkpointForTesting()

        try assertPrivate(store.persistedSQLiteURLs(), token: token)
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.databaseURL.path))
    }

    private func assertPrivate(_ urls: [URL], token: String) throws {
        let bytes =
            try urls
            .filter { FileManager.default.fileExists(atPath: $0.path) }
            .map { try Data(contentsOf: $0) }
            .reduce(into: Data()) { $0.append($1) }
        let text = String(decoding: bytes, as: UTF8.self).lowercased()
        let forbidden = [
            "prompt", "reasoning", "transcript", "message", "history", "content",
            "tooloutput", "tokenusage", "secret", "apikey", "api_key", "environment",
            "agc_poison_", token.lowercased(),
        ]
        for value in forbidden {
            XCTAssertFalse(text.contains(value), "found forbidden persisted value: \(value)")
        }
    }
}
