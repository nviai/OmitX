import Foundation

/// How safe it is to delete an item.
enum Safety: Int, Comparable, Hashable, CaseIterable, Codable, Sendable {
    /// Caches / temporary files — regenerated automatically, safe to delete.
    case safe
    /// Can be re-downloaded or rebuilt but takes time, or may be in use.
    case caution
    /// May lose real data (Docker volumes, signed Archives, venvs…).
    case danger

    static func < (a: Safety, b: Safety) -> Bool { a.rawValue < b.rawValue }

    var label: String {
        switch self {
        case .safe: L("An toàn")
        case .caution: L("Cân nhắc")
        case .danger: L("Nguy hiểm")
        }
    }
}

/// A CLI command used for cleaning (docker prune, brew cleanup, simctl…).
struct ShellCommand: Hashable, Codable, Sendable {
    var executable: String      // command name, looked up in the user's PATH (e.g. "docker")
    var arguments: [String]
    var admin: Bool = false     // run with admin rights (prompts for a password)

    var display: String { ([executable] + arguments).map(Shell.quote).joined(separator: " ") }
}

enum CleanAction: Hashable, Sendable {
    /// Delete the whole path.
    case delete(URL)
    /// Delete everything inside, keeping the folder itself.
    case deleteContents(URL)
    /// Run a command.
    case command(ShellCommand)
    /// Run a command first (e.g. stop the Gradle daemon), then delete.
    case commandThenDelete(ShellCommand, URL)
    /// Delete several paths together (e.g. an AVD = the .avd folder + the .ini file).
    case deletePaths([URL])
    /// Always move to the Trash (used for .app bundles), falling back to admin when permission is missing.
    case recycle(URL)
}

struct CleanItem: Identifiable, Hashable, Codable, Sendable {
    let id: String
    var title: String
    var detail: String?          // path or short description
    var group: String            // subgroup within the module
    var size: Int64              // estimated bytes reclaimed
    var safety: Safety
    var note: String?            // explanation / warning
    var action: CleanAction
    var selectedByDefault: Bool
    var lastModified: Date?
    /// Process that should be quit before cleaning (shows a warning).
    var blockingProcesses: [String] = []

    var path: URL? {
        switch action {
        case .delete(let u), .deleteContents(let u), .commandThenDelete(_, let u), .recycle(let u): u
        case .deletePaths(let us): us.first
        case .command: nil
        }
    }

    var paths: [URL] {
        if case .deletePaths(let us) = action { return us }
        return path.map { [$0] } ?? []
    }

    /// Needs the admin password — cannot run in the background agent.
    var needsAdmin: Bool {
        switch action {
        case .command(let c), .commandThenDelete(let c, _): c.admin
        default: false
        }
    }

    var actionDescription: String {
        switch action {
        case .delete(let u): L("Xoá \(u.path.abbreviatingHome)")
        case .deleteContents(let u): L("Xoá nội dung \(u.path.abbreviatingHome)/*")
        case .command(let c): "$ \(c.display)"
        case .commandThenDelete(let c, let u): L("$ \(c.display) → xoá \(u.path.abbreviatingHome)")
        case .recycle(let u): L("Chuyển \(u.path.abbreviatingHome) vào Thùng rác")
        case .deletePaths(let us): L("Xoá \(us.map { $0.path.abbreviatingHome }.joined(separator: ", "))")
        }
    }
}

extension CleanItem {
    /// Folds the restrictions of another copy of the same data (or of data inside this item) into this item,
    /// so the result is never less protective than either: the stricter safety (with its note), every
    /// blocking process, preselected only if both are, and no timestamp unless both have one (the newest).
    mutating func absorbRestrictions(of other: CleanItem) {
        if other.safety > safety {
            safety = other.safety
            if let n = other.note { note = n }
        }
        for name in other.blockingProcesses where !blockingProcesses.contains(name) { blockingProcesses.append(name) }
        selectedByDefault = selectedByDefault && other.selectedByDefault
        if let mine = lastModified, let theirs = other.lastModified { lastModified = max(mine, theirs) } else { lastModified = nil }
    }

    /// Standardized paths whose data this item destroys (the container itself for "delete contents").
    var scopePaths: [String] { paths.map(\.standardizedFileURL.path) }

    /// Whether the action removes its path(s) entirely (as opposed to emptying a container or running a command).
    private var deletesWholePath: Bool {
        switch action {
        case .delete, .commandThenDelete, .recycle, .deletePaths: true
        case .deleteContents, .command: false
        }
    }

    /// Deduplicates `items` by ID (first copy kept) and hardens each one with the restrictions of every item in
    /// `context` that has the same ID or lives at / inside one of its paths: deleting a parent destroys its children,
    /// so a Safe parent of a Caution or blocked child must be treated as Caution / blocked too.
    static func hardened(_ items: [CleanItem], context: [CleanItem]) -> [CleanItem] {
        var out: [CleanItem] = []
        var indexByID: [String: Int] = [:]
        for item in items {
            if let i = indexByID[item.id] { out[i].absorbRestrictions(of: item) } else {
                indexByID[item.id] = out.count
                out.append(item)
            }
        }
        var indexByPath: [String: [Int]] = [:]
        for (i, item) in out.enumerated() {
            for p in item.scopePaths { indexByPath[p, default: []].append(i) }
        }
        for other in context {
            var targets = Set<Int>()
            if let i = indexByID[other.id] { targets.insert(i) }
            for p in other.scopePaths { targets.formUnion(ancestorsOrSelf(of: p).flatMap { indexByPath[$0] ?? [] }) }
            for i in targets { out[i].absorbRestrictions(of: other) }
        }
        return out
    }

    /// `/a/b/c` → [`/a/b/c`, `/a/b`, `/a`].
    private static func ancestorsOrSelf(of path: String) -> [String] {
        var out = [path]
        var p = path
        while let slash = p.lastIndex(of: "/"), slash != p.startIndex {
            p = String(p[..<slash])
            out.append(p)
        }
        return out
    }

    /// Drops items nested inside another item in the list (and duplicate copies of the same item), so sizes are
    /// not counted twice. The item that is kept absorbs the restrictions of everything it swallows
    /// (`absorbRestrictions`), so a Safe parent never hides a Caution rating or a blocking process of a child.
    static func removeNested(_ items: [CleanItem]) -> [CleanItem] {
        let all = Set(items.flatMap(\.scopePaths))
        let wholeDeleted = Set(items.filter(\.deletesWholePath).flatMap(\.scopePaths))
        var kept: [CleanItem] = []
        var keptByID: [String: Int] = [:]
        var keptByKey: [String: Int] = [:]
        var swallowed: [CleanItem] = []
        for item in items {
            if let i = keptByID[item.id] { kept[i].absorbRestrictions(of: item); continue }
            if let p = item.path?.standardizedFileURL.path {
                // A parent folder is also in the list, or the same folder is deleted as a whole
                let nested = ancestorsOrSelf(of: p).dropFirst().contains { all.contains($0) }
                    || (!item.deletesWholePath && wholeDeleted.contains(p))
                if nested { swallowed.append(item); continue }
                let key = item.deletesWholePath ? p : p + "/*"
                if let i = keptByKey[key] { kept[i].absorbRestrictions(of: item); continue }
                keptByKey[key] = kept.count
            }
            keptByID[item.id] = kept.count
            kept.append(item)
        }
        guard !swallowed.isEmpty else { return kept }
        var keptByPath: [String: [Int]] = [:]
        for (i, item) in kept.enumerated() {
            for p in item.scopePaths { keptByPath[p, default: []].append(i) }
        }
        for item in swallowed {
            let owners = Set(item.scopePaths.flatMap { ancestorsOrSelf(of: $0).flatMap { keptByPath[$0] ?? [] } })
            // Its parent was itself swallowed through a path the kept item does not cover: keep it, so its
            // restrictions are not lost (rare; may count some bytes twice).
            if owners.isEmpty { kept.append(item); continue }
            for i in owners { kept[i].absorbRestrictions(of: item) }
        }
        return kept
    }
}

extension CleanAction: Codable {
    private enum Kind: String, Codable {
        case delete, deleteContents, command, commandThenDelete, deletePaths, recycle
    }
    private enum CodingKeys: String, CodingKey { case kind, url, urls, command }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .delete(let u):
            try c.encode(Kind.delete, forKey: .kind); try c.encode(u, forKey: .url)
        case .deleteContents(let u):
            try c.encode(Kind.deleteContents, forKey: .kind); try c.encode(u, forKey: .url)
        case .command(let cmd):
            try c.encode(Kind.command, forKey: .kind); try c.encode(cmd, forKey: .command)
        case .commandThenDelete(let cmd, let u):
            try c.encode(Kind.commandThenDelete, forKey: .kind)
            try c.encode(cmd, forKey: .command); try c.encode(u, forKey: .url)
        case .deletePaths(let us):
            try c.encode(Kind.deletePaths, forKey: .kind); try c.encode(us, forKey: .urls)
        case .recycle(let u):
            try c.encode(Kind.recycle, forKey: .kind); try c.encode(u, forKey: .url)
        }
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Kind.self, forKey: .kind) {
        case .delete: self = .delete(try c.decode(URL.self, forKey: .url))
        case .deleteContents: self = .deleteContents(try c.decode(URL.self, forKey: .url))
        case .command: self = .command(try c.decode(ShellCommand.self, forKey: .command))
        case .commandThenDelete:
            self = .commandThenDelete(try c.decode(ShellCommand.self, forKey: .command),
                                      try c.decode(URL.self, forKey: .url))
        case .deletePaths: self = .deletePaths(try c.decode([URL].self, forKey: .urls))
        case .recycle: self = .recycle(try c.decode(URL.self, forKey: .url))
        }
    }
}

extension String {
    var abbreviatingHome: String {
        let home = NSHomeDirectory()
        return hasPrefix(home) ? "~" + dropFirst(home.count) : self
    }
}

extension URL {
    static let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    static func homePath(_ rel: String) -> URL { home.appendingPathComponent(rel) }

    var exists: Bool { FileManager.default.fileExists(atPath: path) }
    var isDirectory: Bool {
        var d: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &d) && d.boolValue
    }
    var modificationDate: Date? {
        (try? resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }
    /// Direct children (ignoring .DS_Store).
    func children(includeHidden: Bool = true) -> [URL] {
        let opts: FileManager.DirectoryEnumerationOptions = includeHidden ? [] : [.skipsHiddenFiles]
        let list = (try? FileManager.default.contentsOfDirectory(
            at: self, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: opts)) ?? []
        return list.filter { $0.lastPathComponent != ".DS_Store" }
    }
}

enum ByteFormat {
    /// "0 bytes" instead of "Zero KB".
    nonisolated(unsafe) private static let formatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowsNonnumericFormatting = false
        return f
    }()

    static func string(_ bytes: Int64) -> String {
        formatter.string(fromByteCount: bytes)
    }

    /// Parses "2.619GB", "746.3MB (26%)", "0B" (docker's format).
    static func parse(_ text: String) -> Int64 {
        let s = text.split(separator: " ").first.map(String.init) ?? text
        let scanner = Scanner(string: s)
        guard let value = scanner.scanDouble() else { return 0 }
        let unit = s[scanner.currentIndex...].uppercased()
        let mult: Double = switch unit {
        case "KB", "K", "KIB": 1_000
        case "MB", "M", "MIB": 1_000_000
        case "GB", "G", "GIB": 1_000_000_000
        case "TB", "T", "TIB": 1_000_000_000_000
        default: 1
        }
        return Int64(value * mult)
    }
}
