import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Hiện thực trợ lý bằng Apple Foundation Models.
@MainActor
final class FoundationModelsChat: ChatEngine {
    private var bridge: ChatBridge?
    /// Giữ `LanguageModelSession` mà không phải gắn @available lên cả lớp.
    private var sessionBox: AnyObject?
    private(set) var availability: ChatAvailability = .unsupportedOS

    /// Vượt ngưỡng này thì cắt bớt transcript — cửa sổ ngữ cảnh chỉ có 4096 token.
    static let transcriptLimit = 24

    init() {
        availability = Self.currentAvailability()
    }

    /// Mỗi bảng trợ lý (mỗi cửa sổ) một phiên riêng: hội thoại, chế độ và bảng xác nhận riêng.
    /// Dùng chung một cầu nối thì cửa sổ A bật Tự chạy là cửa sổ B — vẫn hiện Đề xuất — xoá luôn
    /// không hỏi, còn bảng xác nhận của B lại mở ở A.
    func makeSession() -> any ChatEngine { FoundationModelsChat() }

    func bind(state: AppState, onPropose: @escaping ([CleanItem]) -> Void) {
        if let bridge, bridge.state === state {
            bridge.onPropose = onPropose
            return
        }
        let created = ChatBridge(state: state)
        created.onPropose = onPropose
        created.mode = bridge?.mode ?? .propose
        bridge = created
        // Tool của phiên cũ trỏ vào cầu nối cũ — bỏ phiên để lượt sau dựng lại với cầu nối mới.
        sessionBox = nil
    }

    func setMode(_ mode: ChatMode) { bridge?.mode = mode }

    func refreshAvailability() { availability = Self.currentAvailability() }

    func reset() { sessionBox = nil }

    /// Số lượt hỏi–đáp gần nhất đưa lại vào ngữ cảnh khi mở lại hội thoại cũ — bằng đúng
    /// số lượt `pruneIfNeeded` giữ lại, để hội thoại mở lại và hội thoại đang chạy nhớ như nhau.
    nonisolated static let restoredTurns = 3

    /// Dựng lại ngữ cảnh từ hội thoại đã lưu: phiên mới với đúng chỉ dẫn và tool như mọi phiên,
    /// nối thêm các lượt hỏi–đáp gần nhất.
    func restore(_ messages: [ChatMessage]) -> Bool {
        sessionBox = nil
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *), availability.isReady, let bridge else { return false }
        let turns = Self.restorableTurns(messages)
        guard !turns.isEmpty else { return false }
        // Lấy entry chỉ dẫn từ một phiên tạo theo cách thường lệ thay vì tự dựng — nó đã kèm
        // định nghĩa tool, tự dựng tay dễ lệch với thứ engine thật sự gửi cho mô hình.
        let fresh = session(bridge)
        var entries = Array(fresh.transcript)
        for turn in turns {
            entries.append(.prompt(Transcript.Prompt(segments: [.text(.init(content: turn.prompt))])))
            entries.append(.response(Transcript.Response(assetIDs: [], segments: [.text(.init(content: turn.response))])))
        }
        sessionBox = LanguageModelSession(tools: CleanToolKit.tools(bridge), transcript: Transcript(entries: entries))
        return true
        #else
        return false
        #endif
    }

    /// Các cặp hỏi–đáp trọn vẹn, lấy từ cuối hội thoại.
    ///
    /// Bỏ ghi chú của tool và thông báo lỗi — chúng không phải lời mô hình nói. Câu hỏi không
    /// có câu trả lời (lỗi giữa chừng) cũng bỏ, để transcript không có hai lượt hỏi liền nhau.
    nonisolated static func restorableTurns(_ messages: [ChatMessage]) -> [(prompt: String, response: String)] {
        var turns: [(prompt: String, response: String)] = []
        var pending: String?
        for message in messages {
            switch message.role {
            case .user: pending = message.text
            case .assistant:
                if let prompt = pending { turns.append((prompt, message.text)) }
                pending = nil
            case .tool, .error: continue
            }
        }
        return Array(turns.suffix(restoredTurns))
    }

    // MARK: Khả dụng

    static func currentAvailability() -> ChatAvailability {
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *) else { return .unsupportedOS }
        let model = SystemLanguageModel.default
        switch model.availability {
        case .available:
            // Foundation Models đòi ngôn ngữ hệ thống nằm trong danh sách Apple Intelligence.
            let current = Locale.current.language
            let supported = model.supportedLanguages.contains { $0.languageCode == current.languageCode }
            return supported ? .ready : .unsupportedLanguage
        case .unavailable(let reason):
            switch reason {
            case .deviceNotEligible: return .deviceNotEligible
            case .appleIntelligenceNotEnabled: return .notEnabled
            case .modelNotReady: return .modelNotReady
            @unknown default: return .modelNotReady
            }
        }
        #else
        return .unsupportedOS
        #endif
    }

    // MARK: Trả lời

    func respond(to text: String, note: @MainActor (String) -> Void) async throws -> String {
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *), availability.isReady, let bridge else {
            throw ChatEngineError.unavailable(availability)
        }
        do {
            pruneIfNeeded(bridge)
            return try await session(bridge).respond(to: text).content
        } catch let error as LanguageModelSession.GenerationError {
            guard case .exceededContextWindowSize = error else { throw error }
            // Ngữ cảnh đầy: bỏ phiên cũ, thử lại đúng một lần.
            sessionBox = nil
            note(L("Cuộc trò chuyện đã dài, tôi bắt đầu lại ngữ cảnh."))
            return try await session(bridge).respond(to: text).content
        }
        #else
        throw ChatEngineError.unavailable(.unsupportedOS)
        #endif
    }

    #if canImport(FoundationModels)
    @available(macOS 26.0, *)
    private func session(_ bridge: ChatBridge) -> LanguageModelSession {
        if let existing = sessionBox as? LanguageModelSession { return existing }
        let created = LanguageModelSession(tools: CleanToolKit.tools(bridge),
                                           instructions: CleanToolKit.instructions(moduleIDs: bridge.moduleIDs))
        sessionBox = created
        return created
    }

    /// Cắt transcript khi dài quá: giữ chỉ dẫn và vài lượt hỏi–đáp gần nhất.
    ///
    /// Cố tình bỏ hẳn `toolCalls`/`toolOutput` thay vì cắt ngang — cắt ngang sẽ để lại
    /// lời gọi tool không có kết quả đi kèm.
    @available(macOS 26.0, *)
    private func pruneIfNeeded(_ bridge: ChatBridge) {
        guard let current = sessionBox as? LanguageModelSession,
              current.transcript.count > Self.transcriptLimit else { return }
        let entries = Array(current.transcript)
        var kept: [Transcript.Entry] = []
        if let instructions = entries.first(where: { if case .instructions = $0 { return true }; return false }) {
            kept.append(instructions)
        }
        let conversation = entries.filter {
            switch $0 {
            case .prompt, .response: true
            default: false
            }
        }
        kept.append(contentsOf: conversation.suffix(Self.restoredTurns * 2))
        sessionBox = LanguageModelSession(tools: CleanToolKit.tools(bridge),
                                          transcript: Transcript(entries: kept))
    }
    #endif
}

enum ChatEngineError: LocalizedError {
    case unavailable(ChatAvailability)
    var errorDescription: String? {
        if case .unavailable(let a) = self { return a.message }
        return nil
    }
}
