import Foundation
import Darwin

/// A mounted volume other than the startup disk (external SSD/HDD, USB stick, SD card, second partition).
struct MountedVolume: Identifiable, Hashable, Sendable {
    var id: String { url.path }
    let url: URL
    let name: String
    let total: Int64
    let available: Int64
    let isRemovable: Bool
    let format: String?
}

enum Volumes {
    private static let keys: [URLResourceKey] = [
        .volumeIsRootFileSystemKey, .volumeIsLocalKey, .volumeIsReadOnlyKey, .volumeIsBrowsableKey,
        .volumeIsRemovableKey, .volumeIsEjectableKey, .volumeLocalizedNameKey, .volumeLocalizedFormatDescriptionKey,
        .volumeTotalCapacityKey, .volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey,
    ]

    /// Writable, local volumes mounted under /Volumes — the startup disk, network shares, disk images
    /// (read-only) and Time Machine backup disks are left out.
    static func external() -> [MountedVolume] {
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys,
                                                         options: [.skipHiddenVolumes]) ?? []
        return urls.compactMap { url -> MountedVolume? in
            guard isMountPointPath(url.standardizedFileURL.path),
                  let v = try? url.resourceValues(forKeys: Set(keys)),
                  v.volumeIsRootFileSystem != true, v.volumeIsLocal == true,
                  v.volumeIsReadOnly != true, v.volumeIsBrowsable != false,
                  !isTimeMachine(url) else { return nil }
            let total = Int64(v.volumeTotalCapacity ?? 0)
            // "Important usage" is only reported by APFS; exFAT/FAT/HFS+ fall back to the raw free space.
            let important = v.volumeAvailableCapacityForImportantUsage.flatMap { $0 > 0 ? $0 : nil }
            return MountedVolume(url: url, name: v.volumeLocalizedName ?? url.lastPathComponent, total: total,
                                 available: important ?? Int64(v.volumeAvailableCapacity ?? 0),
                                 isRemovable: v.volumeIsRemovable == true || v.volumeIsEjectable == true,
                                 format: v.volumeLocalizedFormatDescription)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// `/Volumes/<name>` itself (not something inside it).
    static func isMountPointPath(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        return path.hasPrefix("/Volumes/") && parts.count == 2
    }

    /// The `/Volumes/<name>` a path lives on, or nil when it is on the startup disk.
    static func mountPoint(of path: String) -> String? {
        guard path.hasPrefix("/Volumes/") else { return nil }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        return parts.count >= 2 ? "/\(parts[0])/\(parts[1])" : nil
    }

    /// Whether a volume is mounted at `/Volumes/<name>` right now — not a leftover folder on the startup disk
    /// (as after an eject) and not a symlink (`/Volumes/Macintosh HD` → `/`).
    static func isMounted(_ mount: String) -> Bool {
        guard isMountPointPath(mount) else { return false }
        var st = stat()
        guard lstat(mount, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else { return false }
        var fs = statfs()
        guard statfs(mount, &fs) == 0 else { return false }
        let mountedOn = withUnsafeBytes(of: &fs.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return mountedOn.compare(mount, options: .caseInsensitive) == .orderedSame
    }

    static func isTimeMachine(_ url: URL) -> Bool {
        ["Backups.backupdb", ".com.apple.timemachine.donotpresent", ".com.apple.TimeMachine.SnapshotHistory.plist"]
            .contains { FileManager.default.fileExists(atPath: url.appendingPathComponent($0).path) }
    }
}
