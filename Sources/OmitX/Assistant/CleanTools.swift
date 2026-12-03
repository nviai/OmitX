#if canImport(FoundationModels)
import Foundation
import FoundationModels

/// Bốn tool cho model. Cố tình ít: mỗi định nghĩa tool đều ăn vào cửa sổ 4096 token,
/// và model 3B làm việc chính xác hơn khi có ít lựa chọn.
///
/// Không có tool nào tên `delete`. Đường duy nhất dẫn tới việc xoá là `apply_cleanup`,
/// và nó đi qua `ChatBridge` để tôn trọng chế độ người dùng đã chọn.

@available(macOS 26.0, *)
struct ScanModulesTool: Tool {
    let name = "scan_modules"
    let description = "Quét hạng mục, trả về dung lượng có thể dọn của từng hạng mục"
    let bridge: ChatBridge

    @Generable
    struct Arguments {
        @Guide(description: "ID hạng mục cần quét, để trống nghĩa là quét tất cả")
        var modules: [String]
    }

    func call(arguments: Arguments) async throws -> String {
        await bridge.scan(modules: arguments.modules)
    }
}

@available(macOS 26.0, *)
struct PreviewCleanupTool: Tool {
    let name = "preview_cleanup"
    let description = "Đếm thử sẽ dọn được bao nhiêu, chưa xoá gì"
    let bridge: ChatBridge

    @Generable
    struct Arguments {
        @Guide(description: "ID hạng mục, để trống nghĩa là tất cả")
        var modules: [String]
        @Guide(description: "Chỉ lấy thứ không đụng tới quá N ngày, 0 nghĩa là không lọc")
        var staleDays: Int
    }

    func call(arguments: Arguments) async throws -> String {
        await bridge.preview(modules: arguments.modules, staleDays: arguments.staleDays)
    }
}

@available(macOS 26.0, *)
struct ApplyCleanupTool: Tool {
    let name = "apply_cleanup"
    let description = "Chọn các mục khớp điều kiện rồi dọn. Gọi preview_cleanup trước."
    let bridge: ChatBridge

    @Generable
    struct Arguments {
        @Guide(description: "ID hạng mục, để trống nghĩa là tất cả")
        var modules: [String]
        @Guide(description: "Chỉ lấy thứ không đụng tới quá N ngày, 0 nghĩa là không lọc")
        var staleDays: Int
    }

    func call(arguments: Arguments) async throws -> String {
        await bridge.apply(modules: arguments.modules, staleDays: arguments.staleDays)
    }
}

@available(macOS 26.0, *)
struct DiskStatusTool: Tool {
    let name = "disk_status"
    let description = "Dung lượng trống còn lại của ổ đĩa"
    let bridge: ChatBridge

    @Generable
    struct Arguments {}

    func call(arguments: Arguments) async throws -> String {
        await bridge.diskStatus()
    }
}

@available(macOS 26.0, *)
enum CleanToolKit {
    static func tools(_ bridge: ChatBridge) -> [any Tool] {
        [ScanModulesTool(bridge: bridge), PreviewCleanupTool(bridge: bridge),
         ApplyCleanupTool(bridge: bridge), DiskStatusTool(bridge: bridge)]
    }

    /// Chỉ dẫn phải thật ngắn — nó nằm thường trực trong ngân sách 4096 token.
    static func instructions(moduleIDs: [String]) -> String {
        """
        Bạn là trợ lý dọn ổ cứng trong app OmitX trên máy Mac.
        Dùng tool để quét và dọn; gọi preview_cleanup trước khi gọi apply_cleanup.
        Chỉ nêu con số do tool trả về, tuyệt đối không tự bịa dung lượng.
        Trả lời ngắn gọn, tối đa hai câu, cùng ngôn ngữ với người dùng.
        Nếu người dùng yêu cầu xoá thứ gì ngoài các hạng mục dưới đây, hãy từ chối.
        Hạng mục: \(moduleIDs.joined(separator: ", ")).
        """
    }
}
#endif
