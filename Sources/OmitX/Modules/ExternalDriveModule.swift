import Foundation
import Darwin

/// Per-volume Trash and temp leftovers on external drives (everything mounted under /Volumes).
///
/// Files moved to the Trash from an external drive stay on that drive in `.Trashes/<uid>` and keep using
/// its space until the Trash is emptied while the drive is plugged in.
struct ExternalDriveModule: CleanModule {
    let id = "external"
    let title = L("Ổ ngoài")
    let icon = "externaldrive.fill"
    let summary = L("Thùng rác và file tạm trên ổ cứng ngoài, USB, thẻ nhớ đang gắn vào máy")

    /// Volume roots to scan; nil = every mounted external volume. Tests pass temporary folders.
    var volumeRoots: [URL]? = nil

    func scan() async -> ScanResult {
        let volumes: [(url: URL, name: String)] = volumeRoots.map { $0.map { ($0, $0.lastPathComponent) } }
            ?? Volumes.external().map { ($0.url, $0.name) }
        guard !volumes.isEmpty else {
            return ScanResult(notes: [L("Không có ổ ngoài nào đang gắn vào máy (ổ chỉ đọc, ổ mạng và ổ Time Machine được bỏ qua).")])
        }

        let uid = getuid()
        let tempCutoff = Date().addingTimeInterval(-3600)
        var specs: [PathSpec] = []
        var unreadable: [String] = []
        for (root, name) in volumes {
            let trash = root.appendingPathComponent(".Trashes/\(uid)")
            if trash.exists, (try? FileManager.default.contentsOfDirectory(atPath: trash.path)) == nil {
                unreadable.append(name)
            }
            specs.append(PathSpec(trash, L("Thùng rác"), group: name, safety: .caution,
                                  note: L("File đã chuyển vào Thùng rác từ ổ này — vẫn chiếm chỗ trên ổ cho tới khi dọn. Không khôi phục được."),
                                  contentsOnly: true, selected: false))

            let temp = root.appendingPathComponent(".TemporaryItems/folders.\(uid)")
            let idle = (temp.modificationDate ?? .distantPast) < tempCutoff
            specs.append(PathSpec(temp, L("File tạm (.TemporaryItems)"), group: name, safety: idle ? .safe : .caution,
                                  note: idle ? nil : L("Vừa có app ghi vào trong 1 giờ qua — có thể đang lưu file"),
                                  contentsOnly: true, selected: idle))
        }

        let items = await ScanKit.measure(specs)
        var notes = [L("Muốn dọn node_modules, build/… của project trên ổ ngoài: thêm thư mục đó trong Cài đặt → Project.")]
        if !unreadable.isEmpty {
            notes.insert(L("Không đọc được Thùng rác trên \(unreadable.joined(separator: ", ")) — cấp quyền Full Disk Access (hoặc \"Ổ đĩa di động\") cho OmitX."), at: 0)
        }
        return ScanResult(items: items, notes: notes)
    }
}
