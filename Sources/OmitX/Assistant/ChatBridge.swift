import Foundation

/// Cầu nối duy nhất giữa model ngôn ngữ và app.
///
/// Model không bao giờ nhận danh sách mục (cửa sổ ngữ cảnh chỉ 4096 token) và không bao giờ
/// có tool xoá trực tiếp — nó chỉ mô tả điều kiện, app tự phân giải rồi hoặc mở bảng xác nhận,
/// hoặc dọn theo đúng chế độ người dùng đã chọn.
@MainActor
final class ChatBridge {
    let state: AppState
    var mode: ChatMode = .propose
    /// Mở ConfirmCleanSheet với danh sách đã chọn.
    var onPropose: (([CleanItem]) -> Void)?

    init(state: AppState) {
        self.state = state
    }

    /// Các ID hạng mục hợp lệ, để nhắc model và lọc đầu vào rác.
    var moduleIDs: [String] { state.allModules.map(\.id) }

    /// Lọc tên hạng mục model đưa vào — model bịa "documents", "desktop" thì phải rơi hết.
    /// Bỏ cả tên lặp ("xcode", "Xcode"), giữ thứ tự: phía sau dựng Dictionary theo ID.
    func validModules(_ raw: [String]) -> [String] {
        let known = Set(moduleIDs)
        var seen = Set<String>()
        return raw.map { $0.lowercased() }.filter { known.contains($0) && seen.insert($0).inserted }
    }

    /// Truy vấn luôn dựng từ `.unattended`, nên model không cách nào vượt lên mức Cân nhắc/Nguy hiểm.
    func query(modules: [String], staleDays: Int) -> CleanQuery {
        var q = CleanQuery.unattended
        q.modules = validModules(modules)
        q.staleDays = staleDays > 0 ? staleDays : nil
        return q
    }

    /// Quét rồi trả về bản tóm tắt ngắn — không bao giờ trả danh sách mục.
    func scan(modules raw: [String]) async -> String {
        let ids = validModules(raw).isEmpty ? moduleIDs : validModules(raw)
        for id in ids { await state.scan(id) }
        let lines = ids.compactMap { id -> String? in
            let items = state.items(id)
            guard !items.isEmpty else { return nil }
            return "\(id): \(ByteFormat.string(items.reclaimable)) (\(items.count))"
        }
        return lines.isEmpty ? L("Không tìm thấy gì để dọn.") : lines.joined(separator: ", ")
    }

    /// Đếm thử, chưa đụng gì.
    func preview(modules raw: [String], staleDays: Int) async -> String {
        let items = await resolve(modules: raw, staleDays: staleDays)
        guard !items.isEmpty else { return L("Không có mục nào khớp.") }
        let groups = Array(Set(items.map(\.group))).sorted().prefix(5)
        return L("\(items.count) mục · \(ByteFormat.string(items.reclaimable)) · \(groups.joined(separator: ", "))")
    }

    /// Chọn sẵn rồi hành động theo chế độ. Đây là tool duy nhất dẫn tới việc xoá.
    func apply(modules raw: [String], staleDays: Int) async -> String {
        // AppState.clean bỏ qua khi đang dọn dở; khi đó lastLog là của lượt trước,
        // báo "đã giải phóng" theo nó là báo sai.
        let busy = L("Đang dọn dở một lượt khác, đợi xong rồi thử lại.")
        if mode == .auto, state.isCleaning { return busy }
        let items = await resolve(modules: raw, staleDays: staleDays, fresh: mode == .auto)
        guard !items.isEmpty else { return L("Không có mục nào khớp.") }
        // Quét lại có thể lâu — trong lúc đó người dùng có thể đã bấm dọn ở chỗ khác.
        if mode == .auto, state.isCleaning { return busy }

        state.selection = Set(items.map(\.id))
        switch mode {
        case .propose:
            onPropose?(items)
            return L("Đã mở bảng xác nhận cho \(items.count) mục · \(ByteFormat.string(items.reclaimable)).")
        case .auto:
            let before = state.lastLog?.id
            await state.clean(items)
            guard let log = state.lastLog, log.id != before else { return busy }
            return L("Đã dọn xong, giải phóng \(ByteFormat.string(log.freed)).")
        }
    }

    func diskStatus() -> String {
        guard let volume = state.volume else { return L("Không đọc được dung lượng ổ đĩa.") }
        return L("Còn trống \(ByteFormat.string(volume.available)) / \(ByteFormat.string(volume.total)).")
    }

    /// Kết quả quét cũ hơn chừng này thì chế độ Tự chạy quét lại trước khi xoá.
    static let freshScanAge: TimeInterval = 120

    /// Quét những hạng mục chưa quét rồi lọc theo điều kiện.
    ///
    /// `fresh` (chế độ Tự chạy — xoá không hỏi): nhiều mức An toàn chỉ đúng tại lúc quét
    /// ("không tiến trình nào mở", "một giờ không ai ghi", staleDays…), nên phải quét lại kết quả
    /// cũ, và bỏ hẳn hạng mục chưa có kết quả mới (vd đang có lượt quét khác chạy dở).
    private func resolve(modules raw: [String], staleDays: Int, fresh: Bool = false) async -> [CleanItem] {
        let q = query(modules: raw, staleDays: staleDays)
        let ids = q.modules.isEmpty ? moduleIDs : q.modules
        // Tính tuổi từ lúc bắt đầu, để hạng mục quét đầu không "cũ đi" trong lúc quét các hạng mục sau.
        let started = Date()
        func isFresh(_ id: String) -> Bool {
            let s = state.state(id)
            guard s.status == .done else { return false }
            guard fresh else { return true }
            guard let at = s.scannedAt else { return false }
            return started.timeIntervalSince(at) < Self.freshScanAge
        }
        for id in ids where !isFresh(id) { await state.scan(id) }
        let usable = fresh ? ids.filter(isFresh) : ids
        let results = Dictionary(usable.map { ($0, state.state($0).result) }, uniquingKeysWith: { a, _ in a })
        let running = await CleanEngine.runningBlockers(in: results)
        return CleanEngine.resolve(q, in: results, running: running)
    }
}
