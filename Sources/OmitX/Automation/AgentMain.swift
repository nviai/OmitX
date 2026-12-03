import Foundation
import AppKit

/// Chế độ nền: `OmitX --agent`.
///
/// Thường trú không icon Dock, theo dõi dung lượng trống và chạy các quy tắc đến hạn.
/// Cảnh báo ngưỡng chỉ có ý nghĩa khi cửa sổ chính đã đóng, nên phần này phải là tiến trình riêng.
@MainActor
enum AgentMain {
    static func run() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AgentDelegate()
        app.delegate = delegate
        app.run()
    }
}

@MainActor
final class AgentDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var timer: Timer?
    private var ticking = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        Notifier.shared.configure()
        Notifier.shared.onApprove = { [weak self] id in await self?.approve(ruleID: id) }
        installStatusItem()
        schedule()
        Task { await tick() }
    }

    // MARK: Thanh menu

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "internaldrive", accessibilityDescription: "OmitX")
        item.menu = menu()
        statusItem = item
        refreshTitle()
    }

    private func menu() -> NSMenu {
        let m = NSMenu()
        m.addItem(withTitle: L("Mở OmitX"), action: #selector(openApp), keyEquivalent: "").target = self
        m.addItem(withTitle: L("Kiểm tra ngay"), action: #selector(checkNow), keyEquivalent: "").target = self
        m.addItem(.separator())
        m.addItem(withTitle: L("Thoát tiến trình nền"), action: #selector(quit), keyEquivalent: "q").target = self
        return m
    }

    private func refreshTitle() {
        guard let volume = DiskUsage.volumeInfo() else { return }
        statusItem?.button?.title = " " + ByteFormat.string(volume.available)
    }

    @objc private func openApp() {
        NSWorkspace.shared.open(Bundle.main.bundleURL)
    }

    @objc private func checkNow() {
        Task { await tick(force: true) }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    // MARK: Vòng lặp theo dõi

    /// Chu kỳ timer đang chạy, để biết khi nào người dùng đổi "Kiểm tra mỗi … phút".
    private var pollMinutes = 0

    private func schedule() {
        schedule(every: AutomationSettings.load().pollMinutes)
    }

    private func schedule(every minutes: Int) {
        timer?.invalidate()
        pollMinutes = max(1, minutes)
        timer = Timer.scheduledTimer(withTimeInterval: Double(pollMinutes) * 60, repeats: true) { _ in
            Task { @MainActor in await self.tick() }
        }
    }

    /// Một nhịp kiểm tra: cảnh báo ngưỡng rồi chạy các quy tắc đến hạn.
    ///
    /// Không giữ bản AutomationSettings nào qua một lần quét: quét có thể mất vài phút, và trong
    /// lúc đó người dùng có thể tắt, xoá hay sửa quy tắc. Mỗi lần ghi hay quyết định đều đọc lại file.
    private func tick(force: Bool = false) async {
        guard !ticking else { return }
        ticking = true
        defer { ticking = false }

        // Tiến trình sống hàng tuần: múi giờ hệ thống được cache theo tiến trình, đi máy bay sang
        // múi khác thì lịch "09:00" phải theo giờ nơi đang ở, không theo giờ lúc khởi động.
        NSTimeZone.resetSystemTimeZone()
        refreshTitle()
        let initial = AutomationSettings.load()
        if max(1, initial.pollMinutes) != pollMinutes { schedule(every: initial.pollMinutes) }

        guard initial.enabled || force else { return }
        guard let volume = DiskUsage.volumeInfo() else { return }
        let settings = EngineSettings.load()

        if initial.shouldWarn(freeBytes: volume.available) {
            let (items, _) = await CleanEngine.find(.unattended, settings: settings)
            // Đọc lại sau khi quét: người dùng có thể vừa tắt tự động hoặc sửa quy tắc.
            var fresh = AutomationSettings.load()
            if fresh.shouldWarn(freeBytes: volume.available) {
                // Ổ ngoài không giúp gì cho ổ khởi động, nên không tính vào con số "dọn được".
                Notifier.shared.warnLowSpace(free: volume.available,
                                             reclaimable: RuleEngine.onStartupDisk(items).reclaimable)
                fresh.lastWarnedAt = Date()
                try? fresh.save()
            }
        }

        let due = RuleEngine.dueRules(AutomationSettings.load(), freeBytes: freeBytes(volume.available))
        for rule in due {
            await fire(rule.id, settings: settings)
        }
        refreshTitle()
    }

    private func freeBytes(_ fallback: Int64) -> Int64 {
        DiskUsage.volumeInfo()?.available ?? fallback
    }

    /// Quy tắc đúng như đang lưu trên đĩa — nil nếu tự động hoá đã tắt, quy tắc đã tắt hay đã bị xoá.
    private func currentRule(_ id: UUID) -> CleanRule? {
        let automation = AutomationSettings.load()
        guard automation.enabled,
              let rule = automation.rules.first(where: { $0.id == id }), rule.enabled else { return nil }
        return rule
    }

    /// Chạy một quy tắc theo đúng hành động người dùng đã chọn.
    private func fire(_ id: UUID, settings: EngineSettings) async {
        // Kiểm lại ngay trước khi chạy: quy tắc trước trong cùng nhịp có thể đã quét vài phút,
        // và có khi đã dọn đủ để ổ không còn dưới ngưỡng nữa.
        guard let rule = currentRule(id),
              RuleEngine.isDue(rule, now: Date(), freeBytes: freeBytes(.max)) else { return }

        // Rule đọc từ file (sửa tay, đồng bộ, bản cũ) không qua được rào an toàn thì từ chối hẳn,
        // ghi lý do vào lịch sử để người dùng thấy vì sao nó không chạy.
        do {
            _ = try rule.validated()
        } catch {
            markRun(rule.id)
            record(RuleRun(ruleID: rule.id, ruleName: rule.name, date: Date(), matched: 0, bytes: 0,
                           action: rule.action, executed: false, freed: 0,
                           errors: [error.localizedDescription]))
            return
        }

        let plan = await RuleEngine.plan(rule, settings: settings)
        // Quét xong mới kiểm lần nữa: trong lúc quét người dùng có thể tắt hay sửa quy tắc.
        // Đã sửa thì để nhịp sau chạy theo bản mới, không hành động theo kế hoạch cũ.
        guard let latest = currentRule(id), latest == rule else { return }
        markRun(rule.id)
        guard !plan.isEmpty else { return }

        // Mọi lần chạy đều vào lịch sử, kể cả khi chỉ báo — để người dùng thấy quy tắc có hoạt động.
        switch rule.action {
        case .notifyOnly:
            Notifier.shared.reportFinding(rule: rule, items: plan.items.count, bytes: plan.bytes)
            record(await RuleEngine.run(plan, settings: settings, execute: false))
        case .askApproval:
            Notifier.shared.askApproval(rule: rule, items: plan.items.count, bytes: plan.bytes)
            record(await RuleEngine.run(plan, settings: settings, execute: false))
        case .deleteNow:
            let run = await RuleEngine.run(plan, settings: settings, execute: true)
            record(run)
            Notifier.shared.reportRun(run)
        }
    }

    /// Người dùng bấm "Dọn ngay" trên thông báo.
    ///
    /// Quét lại từ đầu thay vì dùng danh sách cũ — giữa lúc báo và lúc duyệt, file có thể đã đổi.
    /// Quy tắc cũng vậy: đã tắt, đã xoá hay tự động hoá đã tắt thì thông báo cũ không còn hiệu lực.
    private func approve(ruleID: UUID) async {
        guard let rule = currentRule(ruleID) else { return }
        let settings = EngineSettings.load()
        let plan = await RuleEngine.plan(rule, settings: settings)
        guard !plan.isEmpty, let latest = currentRule(ruleID), latest == rule else { return }
        let run = await RuleEngine.run(plan, settings: settings, execute: true)
        record(run)
        Notifier.shared.reportRun(run)
        refreshTitle()
    }

    // MARK: Ghi lại

    private func markRun(_ id: UUID) {
        var automation = AutomationSettings.load()
        guard let i = automation.rules.firstIndex(where: { $0.id == id }) else { return }
        automation.rules[i].lastRun = Date()
        try? automation.save()
    }

    private func record(_ run: RuleRun) {
        var history = RunHistory.load()
        history.append(run)
        try? history.save()
    }
}
