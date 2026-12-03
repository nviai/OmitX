import Foundation
import AppKit
import Darwin

enum DeleteMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case permanent, trash
    var id: String { rawValue }
    var label: String {
        switch self {
        case .permanent: L("Xoá vĩnh viễn (giải phóng ngay)")
        case .trash: L("Chuyển vào Thùng rác")
        }
    }
}

enum CleanError: LocalizedError {
    case protectedPath(String)
    /// The path (or a folder on the way to it) is a symlink, or it resolves outside its volume.
    case symlink(String)
    /// The path is under `/Volumes/<name>`, but no volume is mounted there right now.
    case notMounted(String)
    var errorDescription: String? {
        switch self {
        case .protectedPath(let p): L("Đường dẫn được bảo vệ, không xoá: \(p)")
        case .symlink(let p): L("Đường dẫn đi qua symlink, không xoá: \(p)")
        case .notMounted(let p): L("Ổ đĩa không còn được gắn vào máy, không xoá: \(p)")
        }
    }
}

/// A multi-path clean where some paths could not be deleted.
private struct PartialCleanError: LocalizedError {
    let errors: [String]
    var errorDescription: String? {
        errors.count == 1 ? errors[0] : L("\(errors.count) mục không xoá được (đang bị dùng hoặc thiếu quyền)")
    }
}

struct CleanOutcome: Identifiable {
    let id = UUID()
    let item: CleanItem
    /// Bytes actually released (measured again after cleaning, also after a partial failure).
    let freed: Int64
    let error: String?
    let output: String?
    /// Bytes moved to a Trash instead of being freed (trash mode, `.recycle`): they use the disk until it is emptied.
    var movedToTrash: Int64 = 0
}

/// Performs the cleanup. Independent of the UI.
enum Cleaner {
    /// Absolute paths that must never be deleted (the path itself).
    static let protectedPaths: Set<String> = {
        let h = NSHomeDirectory()
        var s: Set<String> = ["/", "/System", "/Library", "/Applications", "/Users", "/usr", "/usr/local", "/bin", "/sbin",
                              "/private", "/private/var", "/opt", "/opt/homebrew", "/Volumes", "/cores", "/etc", "/var", "/tmp"]
        for rel in ["", "Library", "Library/Application Support", "Library/Caches", "Library/Containers",
                    "Library/Group Containers", "Library/Preferences", "Library/Developer", "Library/Mobile Documents",
                    "Library/CloudStorage", "Documents", "Desktop", "Downloads", "Pictures", "Movies", "Music",
                    "Applications", "Workspaces", "Projects", "Developer", "go", ".ssh", ".gnupg", ".config"] {
            s.insert(rel.isEmpty ? h : "\(h)/\(rel)")
        }
        return s
    }()

    /// Folders directly under `/Volumes/<name>` that must never be deleted themselves.
    static let volumeProtectedNames: Set<String> = [
        ".Trashes", ".TemporaryItems", ".Spotlight-V100", ".fseventsd", ".DocumentRevisions-V100", "Backups.backupdb",
        "System", "Library", "Users", "Applications", "private", "usr", "bin", "sbin",
    ]
    /// Folders under `/Volumes/<name>` whose contents are managed by macOS — nothing inside is deleted.
    static let volumeLockedFolders = [".Spotlight-V100", ".fseventsd", ".DocumentRevisions-V100", "Backups.backupdb",
                                      "System", "usr", "bin", "sbin"]

    /// A Trash folder (`~/.Trash`, `/Volumes/X/.Trashes/<uid>`): emptying it must delete for real —
    /// "move to Trash" would just put the files back where they are.
    static func isTrashFolder(_ url: URL) -> Bool {
        let u = url.standardizedFileURL
        return u.lastPathComponent == ".Trash" || u.deletingLastPathComponent().lastPathComponent == ".Trashes"
    }

    static func validate(_ url: URL) throws {
        let p = url.standardizedFileURL.path
        guard p.hasPrefix("/"), p.count > 1, !protectedPaths.contains(p), !Volumes.isMountPointPath(p) else {
            throw CleanError.protectedPath(p)
        }
        // Block everything inside the immutable system area. /usr/local is user-managed (Homebrew on Intel,
        // the `n` Node manager…): allowed from two levels down, its top-level folders stay protected.
        for bad in ["/System/", "/usr/", "/bin/", "/sbin/"] where p.hasPrefix(bad) {
            if bad == "/usr/", p.hasPrefix("/usr/local/"), p.split(separator: "/").count >= 4 { continue }
            throw CleanError.protectedPath(p)
        }
        // On other volumes: their top-level folders, the macOS-managed metadata and any macOS install on them.
        if let mount = Volumes.mountPoint(of: p) {
            let rel = p.dropFirst(mount.count + 1)
            if volumeProtectedNames.contains(String(rel)) { throw CleanError.protectedPath(p) }
            for bad in volumeLockedFolders where rel.hasPrefix(bad + "/") { throw CleanError.protectedPath(p) }
        }
        // Block sensitive personal data
        for bad in [".ssh", ".gnupg", "Library/Keychains", "Library/Mail", "Library/Messages", "Library/Photos"] {
            if p.hasPrefix("\(NSHomeDirectory())/\(bad)") { throw CleanError.protectedPath(p) }
        }
    }

    /// Folders that must never have "all contents" deleted.
    static func validateContainer(_ url: URL) throws {
        let p = url.standardizedFileURL.path
        let h = NSHomeDirectory()
        let blocked: Set<String> = ["/", "/Users", "/System", "/Library", "/Applications", "/private", "/opt", h,
                                    "\(h)/Library", "\(h)/Library/Application Support", "\(h)/Library/Containers",
                                    "\(h)/Library/Group Containers", "\(h)/Library/Preferences",
                                    "\(h)/Documents", "\(h)/Desktop", "\(h)/Downloads"]
        guard p.hasPrefix("/"), !blocked.contains(p), !p.hasPrefix("/System/"), p != "/Volumes",
              !Volumes.isMountPointPath(p) else {
            throw CleanError.protectedPath(p)
        }
    }

    /// Checks on the file system right before deleting — `validate` only looks at the path string.
    ///
    /// - Under `/Volumes/<name>`: a volume must be mounted there right now (after an eject the path would be a
    ///   leftover folder on the startup disk), and neither the path nor any folder between it and the mount point
    ///   may be a symlink. A drive's contents may have been prepared by someone else, and the kernel follows
    ///   symlinks in intermediate components, so a planted link would redirect the deletion off the drive.
    /// - A container whose contents get deleted must never be a symlink: listing it would follow the link.
    static func validateOnDisk(_ url: URL, container: Bool = false) throws {
        let p = url.standardizedFileURL.path
        if let mount = Volumes.mountPoint(of: p) {
            guard Volumes.isMounted(mount) else { throw CleanError.notMounted(p) }
            try validateNoSymlinks(p, below: mount)
        } else if container, DiskUsage.isSymlink(p) {
            throw CleanError.symlink(p)
        }
    }

    /// Neither `path` nor any folder between `root` (exclusive) and it is a symlink (lstat), and the deepest
    /// existing part of `path` resolves inside the resolved `root`.
    static func validateNoSymlinks(_ path: String, below root: String) throws {
        let rootPath = URL(fileURLWithPath: root).standardizedFileURL.path
        let p = URL(fileURLWithPath: path).standardizedFileURL.path
        guard p.hasPrefix(rootPath + "/") else { throw CleanError.protectedPath(p) }
        var current = rootPath
        var deepest = rootPath
        for component in p.dropFirst(rootPath.count + 1).split(separator: "/") {
            current += "/" + component
            var st = stat()
            guard lstat(current, &st) == 0 else { break } // the rest does not exist (yet)
            if st.st_mode & S_IFMT == S_IFLNK { throw CleanError.symlink(current) }
            deepest = current
        }
        guard let resolved = realPath(deepest), let resolvedRoot = realPath(rootPath) else { throw CleanError.symlink(p) }
        let (r, base) = (resolved.lowercased(), resolvedRoot.lowercased()) // /Volumes and most drives ignore case
        guard r == base || r.hasPrefix(base + "/") else { throw CleanError.symlink(p) }
    }

    private static func realPath(_ path: String) -> String? {
        guard let c = realpath(path, nil) else { return nil }
        defer { free(c) }
        return String(cString: c)
    }

    static func clean(_ item: CleanItem, mode: DeleteMode) async -> CleanOutcome {
        var output: String?
        var failure: (any Error)?
        var movesToTrash = false
        do {
            switch item.action {
            case .delete(let url):
                movesToTrash = mode == .trash
                try await remove(url, mode: mode)
            case .deleteContents(let url):
                try validateContainer(url)
                try validateOnDisk(url, container: true)
                let childMode: DeleteMode = isTrashFolder(url) ? .permanent : mode
                movesToTrash = childMode == .trash
                var errors: [String] = []
                for child in url.children() {
                    do { try await remove(child, mode: childMode) } catch { errors.append(error.localizedDescription) }
                }
                output = errors.isEmpty ? nil : L("\(errors.count) mục không xoá được (đang bị dùng hoặc thiếu quyền)")
            case .command(let cmd):
                output = try await run(cmd)
            case .recycle(let url):
                movesToTrash = true
                try await recycle(url)
            case .deletePaths(let urls):
                // Keep going past a failing path, so the others are still deleted and counted
                movesToTrash = mode == .trash
                var errors: [String] = []
                for url in urls {
                    do { try await remove(url, mode: mode) } catch { errors.append(error.localizedDescription) }
                }
                if !errors.isEmpty { throw PartialCleanError(errors: errors) }
            case .commandThenDelete(let cmd, let url):
                _ = try? await run(cmd) // stopping a daemon fails when none is running — ignore
                movesToTrash = mode == .trash
                try await remove(url, mode: mode)
            }
        } catch {
            failure = error
        }

        // Measure again to compute the space actually freed — also after a partial failure.
        // A refused path (CleanError) was not touched at all.
        var gone: Int64 = failure == nil ? item.size : 0
        if !item.paths.isEmpty, !(failure is CleanError) {
            let paths: [String]
            if case .deleteContents(let url) = item.action {
                paths = url.children().map(\.path) // the size was measured over the contents, not the folder itself
            } else {
                paths = item.paths.map(\.path)
            }
            let remaining = await Task.detached { DiskUsage.size(ofPaths: paths) }.value
            gone = max(0, item.size - remaining)
        }
        return CleanOutcome(item: item, freed: movesToTrash ? 0 : gone, error: failure?.localizedDescription,
                            output: failure == nil ? output : nil, movedToTrash: movesToTrash ? gone : 0)
    }

    /// Always moves to the Trash. Only when that fails for lack of permission (an app owned by root — App Store,
    /// pkg) does it ask for the admin password, and then it still moves the item to the Trash instead of deleting it.
    static func recycle(_ url: URL) async throws {
        try validate(url)
        try validateOnDisk(url)
        do {
            try await NSWorkspace.shared.recycle([url])
        } catch where isPermissionError(error) {
            let trash = URL.homePath(".Trash")
            var dest = trash.appendingPathComponent(url.lastPathComponent)
            if dest.exists || DiskUsage.isSymlink(dest.path) {
                let stem = url.deletingPathExtension().lastPathComponent, ext = url.pathExtension
                let name = "\(stem) \(Int(Date().timeIntervalSince1970))" + (ext.isEmpty ? "" : ".\(ext)")
                dest = trash.appendingPathComponent(name)
            }
            let (src, dst) = (Shell.quote(url.path), Shell.quote(dest.path))
            // Hand the moved copy to the user, so emptying the Trash later needs no password.
            _ = try await Shell.runAdmin("/bin/mv -n \(src) \(dst) && [ ! -e \(src) ] && /usr/sbin/chown -R \(getuid()):\(getgid()) \(dst)")
        }
    }

    /// "Permission denied"-type errors from the Trash / file APIs.
    static func isPermissionError(_ error: any Error) -> Bool {
        let e = error as NSError
        switch e.domain {
        case NSCocoaErrorDomain where [NSFileWriteNoPermissionError, NSFileReadNoPermissionError].contains(e.code): return true
        case NSPOSIXErrorDomain where [Int(EACCES), Int(EPERM)].contains(e.code): return true
        case NSOSStatusErrorDomain where [-5000, -54, -61].contains(e.code): return true // afpAccessDenied, permErr, wrPermErr
        default: break
        }
        if let underlying = e.userInfo[NSUnderlyingErrorKey] as? NSError { return isPermissionError(underlying) }
        return false
    }

    static func run(_ cmd: ShellCommand) async throws -> String {
        if cmd.admin {
            guard let exe = Shell.which(cmd.executable) else { throw ShellError.notFound(cmd.executable) }
            return try await Shell.runAdmin(([exe] + cmd.arguments).map(Shell.quote).joined(separator: " "))
        }
        let r = try await Shell.runAsync(cmd.executable, cmd.arguments)
        guard r.ok else { throw ShellError.failed(cmd.display, r) }
        return r.combined
    }

    static func remove(_ url: URL, mode: DeleteMode) async throws {
        try validate(url)
        try validateOnDisk(url)
        guard url.exists || DiskUsage.isSymlink(url.path) else { return }
        switch mode {
        case .trash:
            try await NSWorkspace.shared.recycle([url])
        case .permanent:
            try await Task.detached(priority: .userInitiated) {
                do {
                    try FileManager.default.removeItem(at: url)
                } catch {
                    // The Go module cache and some tools leave files read-only → make them writable and retry.
                    _ = try? Shell.runRaw("/bin/chmod", ["-R", "u+w", url.path], env: Shell.environment, timeout: 600)
                    let r = try Shell.runRaw("/bin/rm", ["-rf", url.path], env: Shell.environment, timeout: 1800)
                    if !r.ok, url.exists { throw ShellError.failed("rm -rf \(url.path)", r) }
                }
            }.value
        }
    }
}
