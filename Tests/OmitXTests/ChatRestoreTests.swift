import XCTest
@testable import OmitX

/// Dựng lại ngữ cảnh khi mở lại hội thoại cũ.
final class ChatRestoreEngineTests: XCTestCase {
    private func m(_ role: ChatMessage.Role, _ text: String) -> ChatMessage { ChatMessage(role: role, text: text) }

    func testKeepsOnlyCompleteTurnsWithoutNotes() {
        let turns = FoundationModelsChat.restorableTurns([
            m(.user, "hỏi 1"), m(.tool, "Đã quét Xcode"), m(.assistant, "đáp 1"),
            m(.user, "hỏi hỏng"), m(.error, "lỗi mạng"),          // không có câu trả lời → bỏ
            m(.user, "hỏi 2"), m(.assistant, "đáp 2"),
        ])
        XCTAssertEqual(turns.map(\.prompt), ["hỏi 1", "hỏi 2"])
        XCTAssertEqual(turns.map(\.response), ["đáp 1", "đáp 2"])
    }

    func testKeepsTheSameNumberOfTurnsAsLiveChat() {
        var messages: [ChatMessage] = []
        for i in 1...8 { messages += [m(.user, "hỏi \(i)"), m(.assistant, "đáp \(i)")] }
        let turns = FoundationModelsChat.restorableTurns(messages)
        XCTAssertEqual(turns.count, FoundationModelsChat.restoredTurns)
        XCTAssertEqual(turns.last?.prompt, "hỏi 8", "giữ lượt mới nhất")
    }

    func testNothingToRestoreFromNotesOnly() {
        XCTAssertTrue(FoundationModelsChat.restorableTurns([m(.tool, "x"), m(.error, "y")]).isEmpty)
    }

    /// Gọi mô hình thật: hội thoại dựng lại phải nhớ một mã chỉ có trong hội thoại cũ, còn
    /// phiên mới (đối chứng) thì không. Tự bỏ qua khi máy không có Apple Intelligence.
    /// Chạy ở chế độ Đề xuất — kể cả lỡ gọi tool thì cũng chỉ chọn sẵn, không xoá gì.
    @MainActor
    func testRestoredConversationIsActuallyRemembered() async throws {
        let engine = FoundationModelsChat()
        try XCTSkipUnless(engine.availability.isReady, "Apple Intelligence chưa sẵn sàng trên máy này")
        engine.bind(state: AppState(), onPropose: { _ in })
        engine.setMode(.propose)

        let token = "ZEBRA-4127"
        let question = "What code word did I ask you to remember? Reply with the code word only."
        XCTAssertTrue(engine.restore([
            m(.user, "Please remember this code word: \(token). Just reply OK."),
            m(.assistant, "OK. I will remember the code word \(token)."),
        ]))
        let remembered = try await engine.respond(to: question) { _ in }
        XCTAssertTrue(remembered.uppercased().contains(token), "trả lời: \(remembered)")

        engine.reset()
        let blind = try await engine.respond(to: question) { _ in }
        XCTAssertFalse(blind.uppercased().contains(token), "phiên mới không thể biết mã — trả lời: \(blind)")
    }
}
