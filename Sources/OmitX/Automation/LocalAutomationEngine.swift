import Foundation

/// Hiện thực tự động hoá: tiến trình nền, thông báo và chạy thử quy tắc.
@MainActor
final class LocalAutomationEngine: AutomationEngine {
    var agentState: AgentState { AgentService.state }

    func setAgent(_ on: Bool) throws {
        if on { try AgentService.register() } else { try AgentService.unregister() }
    }

    func openLoginItemsSettings() { AgentService.openLoginItemsSettings() }

    func requestNotificationPermission() async {
        await Notifier.shared.requestPermission()
    }

    func plan(_ rule: CleanRule, settings: EngineSettings) async -> RulePlan {
        await RuleEngine.plan(rule, settings: settings)
    }
}
