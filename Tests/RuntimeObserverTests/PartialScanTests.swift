import XCTest

@testable import RuntimeObserver
@testable import SystemSupport

final class PartialScanTests: XCTestCase {
    func testScannerReturnsProcessesWhenPortObserverTimesOut() async throws {
        let clock = TestClock(now: Date(timeIntervalSince1970: 1_768_000_000))
        let scanner = RuntimeScanner(
            processes: FakeProcessObserver.oneCodex,
            ports: FailingPortObserver.timeout,
            launchd: FakeLaunchdObserver.empty,
            worktrees: FakeWorktreeObserver.empty,
            clock: clock
        )
        let batch = await scanner.scan()
        XCTAssertEqual(batch.observedAt, clock.now)
        XCTAssertEqual(batch.processes.count, 1)
        XCTAssertTrue(batch.capabilityErrors.contains { $0.capability == "ports" })
    }

    func testScannerReturnsGlobalCapabilityErrorWhenProcessDiscoveryFails() async throws {
        let scanner = RuntimeScanner(
            processes: FakeProcessObserver(result: .failure(FakeError.failed)),
            ports: FakePortObserver.empty,
            launchd: FakeLaunchdObserver.empty,
            worktrees: FakeWorktreeObserver.empty
        )

        let batch = await scanner.scan()

        XCTAssertTrue(batch.processes.isEmpty)
        XCTAssertEqual(batch.capabilityErrors.map(\.capability), ["processes"])
    }
}
