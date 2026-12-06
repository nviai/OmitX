import XCTest
@testable import OmitX

/// Test cho engine quy tắc.
final class RuleEngineTests: XCTestCase {

    private func rule(_ action: CleanRule.Action, safety: Safety = .safe) -> CleanRule {
        CleanRule(name: "test", trigger: .freeSpaceBelow(20_000_000_000),
                  query: CleanQuery(maxSafety: safety, excludeAdmin: false, skipBlocked: false),
                  action: action)
    }

    func testFreeSpaceTriggerRespectsCooldown() {
        var r = rule(.deleteNow)
        r.trigger = .freeSpaceBelow(20_000_000_000)
        let now = Date()

        XCTAssertTrue(RuleEngine.isDue(r, now: now, freeBytes: 15_000_000_000))
        XCTAssertFalse(RuleEngine.isDue(r, now: now, freeBytes: 25_000_000_000), "trên ngưỡng thì không chạy")

        r.lastRun = now.addingTimeInterval(-600)
        XCTAssertFalse(RuleEngine.isDue(r, now: now, freeBytes: 15_000_000_000), "mới chạy 10 phút trước")
        r.lastRun = now.addingTimeInterval(-2 * 3600)
        XCTAssertTrue(RuleEngine.isDue(r, now: now, freeBytes: 15_000_000_000))

        r.enabled = false
        XCTAssertFalse(RuleEngine.isDue(r, now: now, freeBytes: 15_000_000_000))
    }

    func testScheduleTriggerFiresOncePerOccurrence() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        func date(_ d: Int, _ h: Int, _ m: Int) throws -> Date {
            try XCTUnwrap(cal.date(from: DateComponents(year: 2026, month: 1, day: d, hour: h, minute: m)))
        }

        var r = rule(.deleteNow)
        r.trigger = .schedule(Schedule(hour: 9, minute: 0))
        let now = try date(15, 10, 0)   // 10:00, mốc 09:00 hôm nay đã qua

        XCTAssertTrue(RuleEngine.isDue(r, now: now, freeBytes: 0, calendar: cal), "chưa chạy lần nào")

        r.lastRun = try date(15, 9, 30)  // đã chạy sau mốc hôm nay
        XCTAssertFalse(RuleEngine.isDue(r, now: now, freeBytes: 0, calendar: cal))

        r.lastRun = try date(14, 9, 30)  // lần chạy gần nhất là hôm qua
        XCTAssertTrue(RuleEngine.isDue(r, now: now, freeBytes: 0, calendar: cal))

        // Trước mốc trong ngày thì mốc gần nhất là hôm qua, đã chạy rồi nên chưa tới hạn.
        let early = try date(15, 8, 0)
        r.lastRun = try date(14, 9, 30)
        XCTAssertFalse(RuleEngine.isDue(r, now: early, freeBytes: 0, calendar: cal))
    }

    func testDueRulesNeedsAutomationEnabled() {
        var automation = AutomationSettings(enabled: false)
        automation.rules = [rule(.deleteNow)]
        XCTAssertTrue(RuleEngine.dueRules(automation, freeBytes: 1).isEmpty)
        automation.enabled = true
        XCTAssertEqual(RuleEngine.dueRules(automation, freeBytes: 1).count, 1)
    }
}
