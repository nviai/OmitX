import XCTest
@testable import OmitX

/// Test cho cầu nối giữa model ngôn ngữ và app.
final class ChatBridgeTests: XCTestCase {

    @MainActor
    func testChatBridgeDropsUnknownModuleNames() {
        let bridge = ChatBridge(state: AppState())
        // Model bịa tên thì phải rơi hết, không được map nhầm sang hạng mục nào.
        XCTAssertEqual(bridge.validModules(["documents", "desktop", "~/", "everything"]), [])
        XCTAssertEqual(bridge.validModules(["xcode", "DOCKER", "bịa"]), ["xcode", "docker"])
        // Model lặp tên (hoặc người dùng viết "Xcode và xcode") thì không được làm app sập.
        XCTAssertEqual(bridge.validModules(["xcode", "Xcode", "docker", "XCODE"]), ["xcode", "docker"])
        XCTAssertEqual(bridge.query(modules: ["xcode", "Xcode"], staleDays: 0).modules, ["xcode"])
        XCTAssertEqual(Set(bridge.moduleIDs).isSuperset(of: ["xcode", "docker", "projects"]), true)
    }

    @MainActor
    func testChatBridgeQueryCannotEscapeSafeMode() {
        let bridge = ChatBridge(state: AppState())
        let q = bridge.query(modules: ["xcode", "bịa"], staleDays: 90)

        // Dù model nói gì, truy vấn luôn dựng từ .unattended.
        XCTAssertEqual(q.maxSafety, .safe)
        XCTAssertTrue(q.excludeAdmin)
        XCTAssertTrue(q.skipBlocked)
        XCTAssertEqual(q.modules, ["xcode"])
        XCTAssertEqual(q.staleDays, 90)

        // 0 nghĩa là không lọc theo thời gian, không phải "cũ hơn 0 ngày".
        XCTAssertNil(bridge.query(modules: [], staleDays: 0).staleDays)
        XCTAssertTrue(bridge.query(modules: [], staleDays: 0).modules.isEmpty)
    }

    /// Mỗi bảng trợ lý một phiên: bật Tự chạy ở cửa sổ này không được lan sang cửa sổ khác.
    @MainActor
    func testEachPanelGetsItsOwnChatSession() {
        let shared = FoundationModelsChat()
        let a = shared.makeSession(), b = shared.makeSession()
        XCTAssertFalse(a === b)
        XCTAssertFalse(a === shared)
    }
}
