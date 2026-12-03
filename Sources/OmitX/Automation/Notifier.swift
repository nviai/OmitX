import Foundation
import UserNotifications

/// Thông báo hệ thống cho cảnh báo ngưỡng và quy tắc tự động.
///
/// Khi chạy bằng `swift run` (không có bundle .app) thì UNUserNotificationCenter không dùng được,
/// lúc đó in ra terminal để vẫn thử được trong lúc phát triển.
@MainActor
final class Notifier: NSObject {
    static let shared = Notifier()

    enum Category {
        static let approve = "omitx.rule.approve"
        static let info = "omitx.info"
    }
    enum Action {
        static let clean = "omitx.action.clean"
        static let skip = "omitx.action.skip"
    }
    enum UserInfo {
        static let ruleID = "ruleID"
    }

    /// Chạy quy tắc khi người dùng bấm "Dọn ngay" trên thông báo.
    var onApprove: (@MainActor (UUID) async -> Void)?

    private var center: UNUserNotificationCenter? {
        OmitXPaths.isBundledApp ? .current() : nil
    }

    /// Đăng ký các nút bấm trên thông báo. Gọi một lần lúc tiến trình khởi động.
    func configure() {
        guard let center else { return }
        center.delegate = self
        let clean = UNNotificationAction(identifier: Action.clean, title: L("Dọn ngay"), options: [])
        let skip = UNNotificationAction(identifier: Action.skip, title: L("Bỏ qua"),
                                        options: [.destructive])
        let approve = UNNotificationCategory(identifier: Category.approve, actions: [clean, skip],
                                             intentIdentifiers: [], options: [])
        let info = UNNotificationCategory(identifier: Category.info, actions: [],
                                          intentIdentifiers: [], options: [])
        center.setNotificationCategories([approve, info])
    }

    /// Xin quyền — chỉ gọi khi người dùng bật tính năng tự động, không gọi lúc khởi động app.
    @discardableResult
    func requestPermission() async -> Bool {
        guard let center else { return false }
        return (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
    }

    func post(title: String, body: String, category: String = Category.info,
              userInfo: [String: Any] = [:]) {
        guard let center else {
            print("🔔 \(title) — \(body)")
            return
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.categoryIdentifier = category
        content.userInfo = userInfo
        center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    // MARK: Các thông báo cụ thể

    func warnLowSpace(free: Int64, reclaimable: Int64) {
        post(title: L("Ổ cứng sắp đầy — còn \(ByteFormat.string(free))"),
             body: reclaimable > 0
                ? L("OmitX thấy khoảng \(ByteFormat.string(reclaimable)) có thể dọn an toàn.")
                : L("Không tìm thấy mục nào dọn được tự động."))
    }

    func askApproval(rule: CleanRule, items: Int, bytes: Int64) {
        post(title: rule.name,
             body: L("\(items) mục · \(ByteFormat.string(bytes)) có thể dọn. Dọn ngay?"),
             category: Category.approve,
             userInfo: [UserInfo.ruleID: rule.id.uuidString])
    }

    func reportRun(_ run: RuleRun) {
        let body = run.errors.isEmpty
            ? L("Đã giải phóng \(ByteFormat.string(run.freed)) từ \(run.matched) mục.")
            : L("Đã giải phóng \(ByteFormat.string(run.freed)); \(run.errors.count) mục lỗi.")
        post(title: run.ruleName, body: body)
    }

    func reportFinding(rule: CleanRule, items: Int, bytes: Int64) {
        post(title: rule.name, body: L("Có \(items) mục · \(ByteFormat.string(bytes)) đang chiếm chỗ."))
    }
}

extension Notifier: UNUserNotificationCenterDelegate {
    /// Vẫn hiện thông báo khi tiến trình đang ở tiền cảnh.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        guard response.actionIdentifier == Action.clean,
              let raw = response.notification.request.content.userInfo[UserInfo.ruleID] as? String,
              let id = UUID(uuidString: raw) else { return }
        await MainActor.run {
            guard let handler = Notifier.shared.onApprove else { return }
            Task { await handler(id) }
        }
    }
}
