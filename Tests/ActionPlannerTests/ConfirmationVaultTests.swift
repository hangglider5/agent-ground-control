import Foundation
import GroundControlModel
import SystemSupport
import XCTest

@testable import ActionPlanner

final class ConfirmationVaultTests: XCTestCase {
    func testTokenHasThirtyTwoBytesOfBase64URLEntropyWithoutPadding() async {
        let vault = ConfirmationVault(
            clock: TestClock(now: PlannerFixtures.now),
            randomBytes: { Data((0..<32).map(UInt8.init)) }
        )

        let token = await vault.issue(
            planID: ActionPlanID("plan:entropy"),
            expiresAt: PlannerFixtures.now.addingTimeInterval(30)
        )

        XCTAssertEqual(token.count, 43)
        XCTAssertFalse(token.contains("+"))
        XCTAssertFalse(token.contains("/"))
        XCTAssertFalse(token.contains("="))
    }

    func testTokenIsSingleUse() async {
        let vault = makeVault(byte: 7)
        let planID = ActionPlanID("plan:single-use")
        let token = await vault.issue(
            planID: planID,
            expiresAt: PlannerFixtures.now.addingTimeInterval(30)
        )

        let first = await vault.consume(token: token, planID: planID, now: PlannerFixtures.now)
        let second = await vault.consume(token: token, planID: planID, now: PlannerFixtures.now)
        XCTAssertTrue(first)
        XCTAssertFalse(second)
    }

    func testExpiredTokenCannotBeConsumed() async {
        let vault = makeVault(byte: 9)
        let planID = ActionPlanID("plan:expired")
        let token = await vault.issue(
            planID: planID,
            expiresAt: PlannerFixtures.now.addingTimeInterval(30)
        )

        let expired = await vault.consume(
            token: token,
            planID: planID,
            now: PlannerFixtures.now.addingTimeInterval(31)
        )
        let replay = await vault.consume(token: token, planID: planID, now: PlannerFixtures.now)
        XCTAssertFalse(expired)
        XCTAssertFalse(replay)
    }

    func testWrongPlanDoesNotConsumeTokenForCorrectPlan() async {
        let vault = makeVault(byte: 11)
        let planID = ActionPlanID("plan:correct")
        let token = await vault.issue(
            planID: planID,
            expiresAt: PlannerFixtures.now.addingTimeInterval(30)
        )

        let wrongPlan = await vault.consume(
            token: token,
            planID: ActionPlanID("plan:wrong"),
            now: PlannerFixtures.now
        )
        let correctPlan = await vault.consume(
            token: token,
            planID: planID,
            now: PlannerFixtures.now
        )
        XCTAssertFalse(wrongPlan)
        XCTAssertTrue(correctPlan)
    }

    func testConcurrentConsumptionAllowsExactlyOneSuccess() async {
        let vault = makeVault(byte: 13)
        let planID = ActionPlanID("plan:concurrent")
        let token = await vault.issue(
            planID: planID,
            expiresAt: PlannerFixtures.now.addingTimeInterval(30)
        )

        let outcomes = await withTaskGroup(of: Bool.self, returning: [Bool].self) { group in
            for _ in 0..<32 {
                group.addTask {
                    await vault.consume(token: token, planID: planID, now: PlannerFixtures.now)
                }
            }
            var values: [Bool] = []
            for await value in group { values.append(value) }
            return values
        }

        XCTAssertEqual(outcomes.filter { $0 }.count, 1)
    }

    private func makeVault(byte: UInt8) -> ConfirmationVault {
        ConfirmationVault(
            clock: TestClock(now: PlannerFixtures.now),
            randomBytes: { Data(repeating: byte, count: 32) }
        )
    }
}
