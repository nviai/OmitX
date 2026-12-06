import Foundation
import ServiceManagement

/// Đăng ký tiến trình nền chạy cùng máy qua SMAppService.
///
/// Plist nằm trong bundle tại `Contents/Library/LaunchAgents/`, do `scripts/build-app.sh` sinh ra.
/// Người dùng thấy và tắt được ở System Settings › General › Login Items.
enum AgentService {
    /// Phải khớp đúng tên file `scripts/build-app.sh` sinh ra: `<bundle ID>.agent.plist`.
    /// Suy ra từ bundle ID thay vì chép cứng, để đổi bundle ID chỉ phải sửa một chỗ.
    static var plistName: String { "\(Bundle.main.bundleIdentifier ?? "com.nviai.omitx").agent.plist" }

    private static var service: SMAppService { .agent(plistName: plistName) }

    static var state: AgentState {
        guard OmitXPaths.isBundledApp else { return .unavailable }
        switch service.status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        default: return .disabled
        }
    }

    static func register() throws {
        guard OmitXPaths.isBundledApp else { return }
        try service.register()
    }

    static func unregister() throws {
        guard OmitXPaths.isBundledApp else { return }
        try service.unregister()
    }

    static func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
