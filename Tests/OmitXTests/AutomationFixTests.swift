import XCTest
@testable import OmitX

/// Rào an toàn của tự động hoá: giới hạn dung lượng, rule không hợp lệ, ổ khởi động, ghi gộp.
final class AutomationFixTests: XCTestCase {

    private func item(_ id: String, _ size: Int64, at path: String) -> CleanItem {
        CleanItem(id: id, title: id, group: "g", size: size, safety: .safe,
                  action: .delete(URL(fileURLWithPath: path)), selectedByDefault: true)
    }

    // MARK: Giới hạn mỗi lần chạy

    func testCapSkipsItemsThatDoNotFitInsteadOfStopping() {
        var rule = CleanRule(name: "cap")
        rule.maxBytesPerRun = 20
        // Đã xếp lớn trước như CleanEngine.resolve: mục đầu to hơn giới hạn.
        let items = [item("big", 35, at: "/tmp/a"), item("m1", 12, at: "/tmp/b"),
                     item("m2", 9, at: "/tmp/c"), item("m3", 6, at: "/tmp/d")]
        XCTAssertEqual(rule.capped(items).map(\.id), ["m1", "m3"], "bỏ mục không vừa, đi tiếp")
        rule.maxBytesPerRun = nil
        XCTAssertEqual(rule.capped(items).count, 4)
    }

    // MARK: Rule không qua validated()

    func testInvalidRuleIsRefusedNotRunRaw() async {
        // Như automation.json sửa tay: xoá ngay mục Cân nhắc, bỏ cả rào admin / tiến trình chiếm.
        let unsafe = CleanRule(name: "hand-edited", trigger: .freeSpaceBelow(1),
                               query: CleanQuery(maxSafety: .caution, excludeAdmin: false, skipBlocked: false),
                               action: .deleteNow)
        XCTAssertThrowsError(try unsafe.validated())
        let plan = await RuleEngine.plan(unsafe, settings: EngineSettings())
        XCTAssertTrue(plan.isEmpty, "không được lùi về rule gốc")

        let blank = CleanRule(name: "   ", query: .unattended, action: .deleteNow)
        let blankPlan = await RuleEngine.plan(blank, settings: EngineSettings())
        XCTAssertTrue(blankPlan.isEmpty)
    }

    func testRunRefusesAPlanBuiltFromAnUnvalidatedRule() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("omitx-rule-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("keep.txt")
        try Data("x".utf8).write(to: target)

        let unsafe = CleanRule(name: "x", query: CleanQuery(maxSafety: .danger), action: .deleteNow)
        let plan = RulePlan(rule: unsafe, items: [item("keep", 1, at: target.path)])
        let run = await RuleEngine.run(plan, settings: EngineSettings(), execute: true)
        XCTAssertFalse(run.executed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
    }

    // MARK: Ổ khởi động

    func testStartupDiskFilterDropsItemsOnOtherVolumes() {
        let items = [item("home", 1, at: NSHomeDirectory() + "/Library/Caches/x"),
                     item("ssd", 1, at: "/Volumes/SSD/Code/app/node_modules"),
                     CleanItem(id: "brew", title: "brew", group: "g", size: 1, safety: .safe,
                               action: .command(ShellCommand(executable: "brew", arguments: ["cleanup"])),
                               selectedByDefault: true)]
        XCTAssertEqual(RuleEngine.onStartupDisk(items).map(\.id), ["home", "brew"])
    }

    // MARK: Cửa sổ Cài đặt ghi gộp

    func testSettingsWindowCannotRollBackAgentBookkeeping() {
        let morning = Date(timeIntervalSince1970: 1_000)
        let agentRan = Date(timeIntervalSince1970: 9_000)
        var kept = CleanRule(name: "daily", trigger: .schedule(Schedule(hour: 9)), action: .deleteNow)
        kept.lastRun = morning
        let added = CleanRule(name: "new")

        // Bản cửa sổ mở từ sáng: lastRun cũ, rồi người dùng kéo thanh trượt và thêm quy tắc.
        var window = AutomationSettings(enabled: true, rules: [kept])
        window.warnBelowBytes = 30_000_000_000
        window.rules.append(added)

        // Trong lúc đó tiến trình nền đã chạy quy tắc và cảnh báo.
        var disk = window
        disk.warnBelowBytes = 40_000_000_000
        disk.rules = [kept]
        disk.rules[0].lastRun = agentRan
        disk.lastWarnedAt = agentRan

        let merged = window.merged(onto: disk)
        XCTAssertEqual(merged.warnBelowBytes, 30_000_000_000, "thứ người dùng sửa thì lấy của cửa sổ")
        XCTAssertEqual(merged.rules.map(\.id), [kept.id, added.id])
        XCTAssertEqual(merged.rules[0].lastRun, agentRan, "lastRun của tiến trình nền giữ nguyên")
        XCTAssertNil(merged.rules[1].lastRun)
        XCTAssertEqual(merged.lastWarnedAt, agentRan)
        XCTAssertFalse(RuleEngine.isDue(merged.rules[0], now: agentRan.addingTimeInterval(60), freeBytes: 0))
    }
}
