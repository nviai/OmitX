import Foundation

enum RuleEngine {
    /// Ngưỡng dung lượng vẫn thấp thì cũng chỉ chạy lại sau 1 tiếng, tránh lặp mỗi chu kỳ.
    static let freeSpaceCooldown: TimeInterval = 3600

    // MARK: Đến hạn chưa

    static func isDue(_ rule: CleanRule, now: Date, freeBytes: Int64, calendar: Calendar = .current) -> Bool {
        guard rule.enabled else { return false }
        switch rule.trigger {
        case .freeSpaceBelow(let threshold):
            guard freeBytes < threshold else { return false }
            guard let last = rule.lastRun else { return true }
            return now.timeIntervalSince(last) > freeSpaceCooldown
        case .schedule(let schedule):
            guard let occurrence = schedule.lastOccurrence(before: now, calendar: calendar) else { return false }
            guard let last = rule.lastRun else { return true }
            return last < occurrence
        }
    }

    static func dueRules(_ automation: AutomationSettings, now: Date = Date(), freeBytes: Int64,
                         calendar: Calendar = .current) -> [CleanRule] {
        guard automation.enabled else { return [] }
        return automation.rules.filter { isDue($0, now: now, freeBytes: freeBytes, calendar: calendar) }
    }

    // MARK: Chạy thử / chạy thật

    /// Quét và phân giải, chưa xoá gì. Dùng cho nút "xem trước" lúc tạo quy tắc.
    ///
    /// Quy tắc không qua được validated() thì bị từ chối — kế hoạch rỗng, không quét gì.
    static func plan(_ rule: CleanRule, settings: EngineSettings) async -> RulePlan {
        // Luôn đi qua validated() để rào an toàn được áp kể cả với rule cũ đọc từ file
        // (sửa tay, đồng bộ từ máy khác, bản build cũ). Tuyệt đối không lùi về rule gốc.
        guard let safe = try? rule.validated() else { return RulePlan(rule: rule, items: []) }
        let (found, _) = await CleanEngine.find(safe.query, settings: settings)
        // Dọn ổ ngoài không làm ổ khởi động trống thêm byte nào, nên quy tắc theo dung lượng
        // trống chỉ được đụng mục trên ổ khởi động — kẻo vừa xoá nhầm chỗ vừa ăn hết giới hạn.
        let items: [CleanItem]
        if case .freeSpaceBelow = safe.trigger { items = onStartupDisk(found) } else { items = found }
        return RulePlan(rule: safe, items: safe.capped(items))
    }

    /// Mục nằm trên ổ khởi động. Mục chỉ là lệnh (docker, brew…) không có đường dẫn, tính cho ổ khởi động.
    static func onStartupDisk(_ items: [CleanItem]) -> [CleanItem] {
        items.filter { item in
            item.paths.allSatisfy { Volumes.mountPoint(of: $0.standardizedFileURL.path) == nil }
        }
    }

    /// Thực thi một kế hoạch đã dựng. Chỉ xoá khi `execute` = true.
    static func run(_ plan: RulePlan, settings: EngineSettings, execute: Bool) async -> RuleRun {
        let rule = plan.rule
        // Chốt cuối: kế hoạch dựng tay từ rule chưa qua rào an toàn thì không được xoá.
        guard execute, rule.action.deletes, !plan.isEmpty, (try? rule.validated()) != nil else {
            return RuleRun(ruleID: rule.id, ruleName: rule.name, date: Date(), matched: plan.items.count,
                           bytes: plan.bytes, action: rule.action, executed: false, freed: 0, errors: [])
        }
        let outcomes = await CleanEngine.execute(plan.items, mode: settings.deleteMode)
        return RuleRun(ruleID: rule.id, ruleName: rule.name, date: Date(), matched: plan.items.count,
                       bytes: plan.bytes, action: rule.action, executed: true,
                       freed: outcomes.reduce(0) { $0 + $1.freed },
                       errors: outcomes.compactMap(\.error))
    }
}
