import Foundation
import AppKit

struct InstalledApp: Identifiable, Hashable, Sendable {
    var id: String { url.path }
    let url: URL
    let name: String
    let bundleID: String?
    let version: String?
    var size: Int64 = 0
    var lastUsed: Date?
}

/// Uninstalls an app plus all its leftovers in ~/Library (a generalized rm-zalo-macos.sh).
enum AppUninstaller {
    static func listApps() async -> [InstalledApp] {
        let dirs = [URL(fileURLWithPath: "/Applications"), URL(fileURLWithPath: "/Applications/Utilities"), URL.homePath("Applications")]
        var apps: [InstalledApp] = []
        for dir in dirs {
            for url in dir.children(includeHidden: false) where url.pathExtension == "app" {
                let bundle = Bundle(url: url)
                let info = bundle?.infoDictionary ?? [:]
                let name = (info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String)
                    ?? url.deletingPathExtension().lastPathComponent
                // Skip Apple's system apps (Safari…) — they should not be uninstalled
                if let id = bundle?.bundleIdentifier, id.hasPrefix("com.apple."), !id.hasPrefix("com.apple.dt.") { continue }
                let lastUsed = (try? url.resourceValues(forKeys: [.contentAccessDateKey]))?.contentAccessDate
                apps.append(InstalledApp(url: url, name: name, bundleID: bundle?.bundleIdentifier,
                                         version: info["CFBundleShortVersionString"] as? String, lastUsed: lastUsed))
            }
        }
        let sized: [InstalledApp] = await concurrentMap(apps, limit: 8) { app in
            var a = app
            a.size = DiskUsage.size(of: app.url)
            return a
        }
        return sized.sorted { $0.size > $1.size }
    }

    /// Places where apps usually leave data behind.
    static let userLocations = [
        "Library/Application Support", "Library/Application Support/Caches", "Library/Application Support/CrashReporter",
        "Library/Application Support/com.apple.sharedfilelist/com.apple.LSSharedFileList.ApplicationRecentDocuments",
        "Library/Caches", "Library/HTTPStorages", "Library/Preferences", "Library/Preferences/ByHost",
        "Library/Saved Application State", "Library/Containers", "Library/Group Containers", "Library/Logs",
        "Library/Logs/DiagnosticReports", "Library/WebKit", "Library/Cookies", "Library/LaunchAgents",
        "Library/Application Scripts", "Library/Autosave Information",
    ]
    static let systemLocations = [
        "/Library/Application Support", "/Library/Caches", "/Library/LaunchAgents", "/Library/LaunchDaemons",
        "/Library/PrivilegedHelperTools", "/Library/Preferences", "/Library/Logs",
    ]

    /// `others` are the other installed apps: entries they may also use are never preselected.
    static func leftovers(for app: InstalledApp, others: [InstalledApp] = []) async -> [CleanItem] {
        let matcher = LeftoverMatcher(app: app, others: others)

        struct Hit: Sendable { let url: URL; let match: LeftoverMatcher.Match; let system: Bool }
        var hits: [Hit] = []
        let locations = userLocations.map { (URL.homePath($0), false) } + systemLocations.map { (URL(fileURLWithPath: $0), true) }

        for (dir, system) in locations {
            for child in dir.children() {
                switch matcher.classify(child.lastPathComponent, isDirectory: child.isDirectory) {
                case .none:
                    continue
                case .vendorFolder:
                    // Vendor folder (Google/, JetBrains/…): keep searching inside by app name
                    for inner in child.children() {
                        guard let m = matcher.match(inner.lastPathComponent) else { continue }
                        hits.append(Hit(url: inner, match: m, system: system))
                    }
                case .hit(let m):
                    // Skip the location folders themselves (e.g. "Caches" inside Application Support)
                    if locations.contains(where: { $0.0 == child }) { continue }
                    hits.append(Hit(url: child, match: m, system: system))
                }
            }
        }

        var items: [CleanItem] = [CleanItem(
            id: "app:\(app.url.path)", title: "\(app.name).app", detail: app.url.path, group: L("Ứng dụng"),
            size: app.size, safety: .caution, note: L("Chuyển vào Thùng rác"), action: .recycle(app.url),
            selectedByDefault: true, lastModified: app.lastUsed)]

        items += await concurrentMap(hits) { hit in
            let size = DiskUsage.size(of: hit.url)
            let action: CleanAction = hit.system
                ? .command(ShellCommand(executable: "/bin/rm", arguments: ["-rf", hit.url.path], admin: true))
                : .delete(hit.url)
            return CleanItem(
                id: "leftover:\(hit.url.path)", title: hit.url.lastPathComponent,
                detail: hit.url.path.abbreviatingHome,
                group: hit.system ? L("Hệ thống (cần admin)") : hit.url.deletingLastPathComponent().path.abbreviatingHome,
                size: size, safety: hit.match.safety, note: hit.match.note, action: action,
                selectedByDefault: hit.match.preselect, lastModified: hit.url.modificationDate)
        }
        return items
    }

    /// Running instances of exactly this copy of the app. Another copy with the same bundle ID
    /// (Xcode.app next to Xcode-beta.app) is left alone.
    @MainActor
    static func runningInstances(of app: InstalledApp) -> [NSRunningApplication] {
        let target = app.url.resolvingSymlinksInPath().standardizedFileURL.path
        return NSWorkspace.shared.runningApplications.filter {
            $0.bundleURL?.resolvingSymlinksInPath().standardizedFileURL.path == target
        }
    }

    /// Asks this copy of the app to quit. Never force-quits: an app waiting on "Save changes?" keeps running
    /// and the caller aborts the uninstall. Returns false if it is still running after `timeout`.
    @MainActor
    static func quit(_ app: InstalledApp, timeout: Duration = .seconds(20)) async -> Bool {
        let running = runningInstances(of: app)
        guard !running.isEmpty else { return true }
        running.forEach { $0.terminate() }
        let clock = ContinuousClock()
        let start = clock.now
        var activated = false
        while running.contains(where: { !$0.isTerminated }), clock.now - start < timeout, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(250))
            // Still running after a moment: bring it to the front so a save prompt is not hidden behind OmitX
            if !activated, clock.now - start > .seconds(1) {
                running.filter { !$0.isTerminated }.forEach { _ = $0.activate() }
                activated = true
            }
        }
        return running.allSatisfy(\.isTerminated)
    }

    static func normalize(_ s: String) -> String {
        s.lowercased().filter { $0.isLetter || $0.isNumber }
    }
}

/// Decides whether a ~/Library entry belongs to the app being removed. Entries another installed app
/// may also use (same bundle ID, same name, an extended bundle ID such as com.google.Chrome.canary)
/// are dropped or rated Caution and never preselected.
struct LeftoverMatcher: Sendable {
    enum Kind: Int, Sendable {
        /// The app's bundle ID (com.foo.bar, com.foo.bar.plist, TEAMID.com.foo.bar, ByHost prefs).
        case bundle
        /// The app's name ("Figma").
        case exactName
        /// The bundle ID plus a suffix (com.foo.bar.helper) — a helper, or a sibling app that is no longer installed.
        case bundleExtension
        /// A name that starts with the app's name ("Code - Insiders" for "Code").
        case prefixName
    }

    struct Match: Equatable, Sendable {
        let kind: Kind
        /// Another installed app that may also use this entry.
        var sharedWith: String? = nil

        /// Only exact matches nobody else uses are preselected.
        var preselect: Bool { sharedWith == nil && (kind == .bundle || kind == .exactName) }
        var safety: Safety { preselect ? .safe : .caution }
        var note: String {
            if let sharedWith { return L("dùng chung với \(sharedWith) vẫn còn cài — kiểm tra lại") }
            return switch kind {
            case .bundle: L("khớp bundle ID")
            case .exactName: L("khớp tên app")
            case .bundleExtension: L("bundle ID mở rộng — có thể thuộc app khác, kiểm tra lại")
            case .prefixName: L("tên bắt đầu bằng tên app — kiểm tra lại")
            }
        }
    }

    enum TopLevel: Equatable, Sendable {
        case none
        /// A vendor folder (Google/, JetBrains/…) to search inside.
        case vendorFolder
        case hit(Match)
    }

    /// File extensions macOS appends to a bundle ID (com.foo.bar.plist, com.foo.bar.savedState).
    static let bundleSuffixes: Set<String> = ["plist", "savedstate", "binarycookies"]

    let bundleID: String?
    let names: [String]
    let vendor: String?
    /// (lowercased bundle ID, display name) of the other installed apps.
    let otherBundles: [(id: String, name: String)]
    /// (normalized name, display name) of the other installed apps, by display and file name.
    let otherNames: [(norm: String, name: String)]
    /// Another installed copy with the same bundle ID (Xcode.app next to Xcode-beta.app).
    let sameBundleCopy: String?
    /// Another installed app from the same vendor (shares the vendor folder).
    let sameVendorApp: String?

    init(app: InstalledApp, others: [InstalledApp]) {
        let others = others.filter { $0.url.standardizedFileURL != app.url.standardizedFileURL }
        bundleID = app.bundleID?.lowercased()
        names = [AppUninstaller.normalize(app.name), AppUninstaller.normalize(app.url.deletingPathExtension().lastPathComponent)]
        // Vendor taken from the bundle ID: com.google.android.studio → "google"
        vendor = Self.vendor(of: app.bundleID)
        otherBundles = others.compactMap { o in o.bundleID.map { ($0.lowercased(), Self.label(o)) } }
        otherNames = others.flatMap { o in
            [AppUninstaller.normalize(o.name), AppUninstaller.normalize(o.url.deletingPathExtension().lastPathComponent)]
                .map { ($0, Self.label(o)) }
        }
        let id = bundleID
        sameBundleCopy = id == nil ? nil : others.first { $0.bundleID?.lowercased() == id }.map(Self.label)
        let v = vendor
        sameVendorApp = v == nil ? nil : others.first { Self.vendor(of: $0.bundleID) == v }.map(Self.label)
    }

    static func vendor(of bundleID: String?) -> String? {
        let parts = (bundleID ?? "").lowercased().split(separator: ".")
        return parts.count >= 3 && parts[1].count >= 3 && parts[1] != "apple" ? String(parts[1]) : nil
    }

    private static func label(_ app: InstalledApp) -> String { app.url.lastPathComponent }

    /// An entry directly inside one of the scanned locations.
    func classify(_ entry: String, isDirectory: Bool) -> TopLevel {
        if let vendor, isDirectory, AppUninstaller.normalize(entry) == vendor {
            // The app's own folder named after the vendor (com.figma.Desktop → Figma/) is a hit,
            // shared if another app of that vendor is installed; otherwise search inside it.
            guard var m = match(entry) else { return .vendorFolder }
            if m.sharedWith == nil { m.sharedWith = sameVendorApp }
            return .hit(m)
        }
        return match(entry).map { .hit($0) } ?? .none
    }

    func match(_ entry: String) -> Match? {
        let lower = entry.lowercased()
        let ext = (lower as NSString).pathExtension
        let stem = Self.bundleSuffixes.contains(ext) ? (lower as NSString).deletingPathExtension : lower
        if let bundleID {
            if stem == bundleID || stem.hasSuffix("." + bundleID) {
                return Match(kind: .bundle, sharedWith: sameBundleCopy)
            }
            if stem.hasPrefix(bundleID + ".") || stem.hasPrefix(bundleID + "_") || stem.contains("." + bundleID + ".") {
                // Belongs to another installed app with a longer bundle ID (com.google.Chrome.canary, com.jetbrains.intellij.ce)
                if ownedByOther(stem) { return nil }
                // ByHost preferences: "<bundle ID>.<hardware UUID>.plist"
                if stem.hasPrefix(bundleID + "."), Self.isHardwareID(String(stem.dropFirst(bundleID.count + 1))) {
                    return Match(kind: .bundle, sharedWith: sameBundleCopy)
                }
                return Match(kind: .bundleExtension, sharedWith: sameBundleCopy)
            }
        }
        let n = AppUninstaller.normalize((entry as NSString).deletingPathExtension)
        for candidate in names where candidate.count >= 3 {
            if n == candidate {
                return Match(kind: .exactName, sharedWith: otherNames.first { $0.norm == n }?.name ?? sameBundleCopy)
            }
            if candidate.count >= 4, n.hasPrefix(candidate) {
                // "Code - Insiders" while uninstalling "Code": the data of another installed app
                if otherNames.contains(where: { $0.norm.count > candidate.count && n.hasPrefix($0.norm) }) { return nil }
                return Match(kind: .prefixName)
            }
        }
        return nil
    }

    private func ownedByOther(_ stem: String) -> Bool {
        guard let bundleID else { return false }
        return otherBundles.contains { o in
            o.id.count > bundleID.count && (stem == o.id || stem.hasPrefix(o.id + ".") || stem.hasPrefix(o.id + "_")
                || stem.hasSuffix("." + o.id) || stem.contains("." + o.id + "."))
        }
    }

    /// "8D7F1A2B-…" (hardware UUID) or a 12-digit hex MAC address.
    static func isHardwareID(_ s: String) -> Bool {
        if UUID(uuidString: s) != nil { return true }
        return s.count == 12 && s.allSatisfy(\.isHexDigit)
    }
}
