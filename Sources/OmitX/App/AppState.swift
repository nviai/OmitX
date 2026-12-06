import Foundation
import SwiftUI
import AppKit
import Observation

enum ScanStatus: Equatable {
    case idle, scanning, done
}

struct ModuleState {
    var status: ScanStatus = .idle
    var result = ScanResult()
    var scannedAt: Date?
}

struct CleanLogEntry: Identifiable {
    let id = UUID()
    let date: Date
    let outcomes: [CleanOutcome]
    var freed: Int64 { outcomes.reduce(0) { $0 + $1.freed } }
    /// Bytes moved to the Trash in Trash mode — still on disk until the Trash is emptied.
    var movedToTrash: Int64 { outcomes.reduce(0) { $0 + $1.movedToTrash } }
    var failures: [CleanOutcome] { outcomes.filter { $0.error != nil } }
}

@MainActor
@Observable
final class AppState {
    // MARK: Settings (persisted in UserDefaults via EngineSettings)
    var deleteMode: DeleteMode { didSet { settings.save() } }
    var projectRoots: [URL] { didSet { settings.save(); projectSettingsChanged() } }
    var projectMaxDepth: Int { didSet { settings.save(); projectSettingsChanged() } }
    var staleDays: Int { didSet { settings.save(); projectSettingsChanged() } }

    /// Snapshot of the settings to hand to the UI-free core (CleanEngine, the background agent).
    var settings: EngineSettings {
        EngineSettings(deleteMode: deleteMode, projectRoots: projectRoots,
                       projectMaxDepth: projectMaxDepth, staleDays: staleDays)
    }

    // MARK: Scan state
    var states: [String: ModuleState] = [:]
    var selection: Set<String> = []
    var volume = DiskUsage.volumeInfo()
    /// Filled in the background: listing volumes can block on a sleeping disk (see refreshVolumes).
    var externalVolumes: [MountedVolume] = []

    /// Bumped whenever what a module would find changes under a running scan (a clean, a drive
    /// mounted or ejected, new project settings). A scan that finishes with an outdated generation
    /// measured a disk that no longer exists, so its result is thrown away and the module scanned again.
    private var scanGeneration: [String: Int] = [:]
    private var volumesRefreshing = false
    private var volumesRefreshPending = false
    /// Test seam: modules looked up by ID before the engine's own list.
    var moduleOverrides: [String: any CleanModule] = [:]

    // MARK: Clean state
    var isCleaning = false
    var cleanProgress: (done: Int, total: Int, current: String) = (0, 0, "")
    var log: [CleanLogEntry] = []
    var lastLog: CleanLogEntry?

    init() {
        let s = EngineSettings.load()
        deleteMode = s.deleteMode
        projectRoots = s.projectRoots
        projectMaxDepth = s.projectMaxDepth
        staleDays = s.staleDays
        refreshExternalVolumes()
        observeMounts()
    }

    /// Keeps the drive list current when a drive is plugged in, ejected or renamed, and drops or rescans
    /// items that live on it. The state lives for the whole app, so the observers are never removed.
    private func observeMounts() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let urls = [NSWorkspace.volumeURLUserInfoKey, NSWorkspace.oldVolumeURLUserInfoKey]
                    .compactMap { note.userInfo?[$0] as? URL }
                Task { @MainActor in await self?.volumesChanged(urls) }
            }
        }
    }

    /// `changed`: the volumes named by the notification. A path that just mounted (or was renamed) may
    /// belong to a different drive than the one scanned there before — a clone with the same name mounts
    /// at the same /Volumes path — so items under it are dropped even though it is mounted.
    func volumesChanged(_ changed: [URL]) async {
        refreshExternalVolumes()
        let changedPoints = Set(changed.compactMap { Volumes.mountPoint(of: $0.standardizedFileURL.path) })
        var onVolumes: Set<String> = []
        var candidates: Set<String> = []
        for (id, ms) in states {
            let points = ms.result.items.flatMap(Self.mountPoints)
            if !points.isEmpty { onVolumes.insert(id) }
            candidates.formUnion(points)
        }
        // Asking which volumes are mounted is I/O, so keep it off the main thread.
        let mounted = await Task.detached(priority: .userInitiated) { Self.mountedPoints(among: candidates) }.value
        let gone = candidates.subtracting(mounted).union(changedPoints)
        dropItems { !Set(Self.mountPoints(of: $0)).isDisjoint(with: gone) }

        // Rescan every module that had items on a drive, the drive module, and projects with a root on a drive.
        var rescan = onVolumes
        let external = ExternalDriveModule().id
        if state(external).status != .idle { rescan.insert(external) }
        if state(ProjectModule.idValue).status != .idle,
           projectRoots.contains(where: { Volumes.mountPoint(of: $0.standardizedFileURL.path) != nil }) {
            rescan.insert(ProjectModule.idValue)
        }
        for id in rescan { invalidate(id) }
        await withTaskGroup(of: Void.self) { group in
            for id in rescan { group.addTask { await self.scan(id) } }
        }
    }

    /// Every `/Volumes/<name>` an item's paths live on.
    nonisolated static func mountPoints(of item: CleanItem) -> [String] {
        item.paths.compactMap { Volumes.mountPoint(of: $0.standardizedFileURL.path) }
    }

    /// The `/Volumes/<name>` paths among `candidates` that are still mounted. Does I/O; call off the main thread.
    nonisolated static func mountedPoints(among candidates: Set<String>) -> Set<String> {
        guard !candidates.isEmpty else { return [] }
        // No resource keys: only the mount list, nothing that would wake each disk.
        let mounted = Set((FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [], options: []) ?? [])
            .map(\.standardizedFileURL.path))
        // `/Volumes/Macintosh HD` is a symlink to `/`, not a mount point of its own.
        return candidates.filter { mounted.contains($0) || mounted.contains(URL(fileURLWithPath: $0).resolvingSymlinksInPath().path) }
    }

    /// Removes matching items from every module's result and from the selection.
    private func dropItems(where shouldDrop: (CleanItem) -> Bool) {
        for (id, ms) in states {
            let dropped = ms.result.items.filter(shouldDrop)
            guard !dropped.isEmpty else { continue }
            selection.subtract(dropped.map(\.id))
            states[id]?.result.items.removeAll(where: shouldDrop)
        }
    }

    /// Project roots, depth or staleness changed: what is listed (and preselected) no longer matches
    /// the settings. Drop items outside the remaining roots and the module's selection right away, so
    /// a clean before the rescan finishes cannot delete artifacts of a folder the user just excluded.
    private func projectSettingsChanged() {
        let id = ProjectModule.idValue
        guard state(id).status != .idle else { return }
        let roots = projectRoots
        selection.subtract(items(id).map(\.id))
        states[id]?.result.items.removeAll { !Self.isUnder($0, roots: roots) }
        invalidate(id)
        Task { await scan(id) }
    }

    nonisolated static func isUnder(_ item: CleanItem, roots: [URL]) -> Bool {
        let rootPaths = roots.map { $0.standardizedFileURL.path }
        return !item.paths.isEmpty && item.paths.allSatisfy { url in
            let path = url.standardizedFileURL.path
            return rootPaths.contains { path == $0 || path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }
        }
    }

    func refreshVolumes() {
        volume = DiskUsage.volumeInfo()
        refreshExternalVolumes()
    }

    /// Volumes.external() reads capacities and probes every drive, which blocks until a spun-down disk
    /// wakes up, so it runs in the background. One refresh at a time; requests made meanwhile are
    /// folded into a single follow-up, so a Scan All does not pile up 15 blocked threads.
    private func refreshExternalVolumes() {
        guard !volumesRefreshing else { volumesRefreshPending = true; return }
        volumesRefreshing = true
        Task {
            let list = await Task.detached(priority: .utility) { Volumes.external() }.value
            externalVolumes = list
            volumesRefreshing = false
            if volumesRefreshPending {
                volumesRefreshPending = false
                refreshExternalVolumes()
            }
        }
    }

    nonisolated static func defaultProjectRoots() -> [URL] { EngineSettings.defaultProjectRoots() }

    // MARK: Modules
    var cleanModules: [any CleanModule] { CleanEngine.cleanModules() }

    var projectModule: ProjectModule { CleanEngine.projectModule(settings) }

    var allModules: [any CleanModule] { CleanEngine.allModules(settings) }

    func module(_ id: String) -> (any CleanModule)? { moduleOverrides[id] ?? CleanEngine.module(id, settings: settings) }

    func state(_ id: String) -> ModuleState { states[id] ?? ModuleState() }

    func items(_ moduleID: String) -> [CleanItem] { state(moduleID).result.items }

    // MARK: Scan
    /// Marks results of a scan of `moduleID` that is running now as outdated: that scan is redone when it ends.
    func invalidate(_ moduleID: String) {
        scanGeneration[moduleID, default: 0] += 1
    }

    /// Returns at once when the module is already being scanned; that scan picks up any invalidate() made meanwhile.
    func scan(_ moduleID: String) async {
        guard var module = module(moduleID), state(moduleID).status != .scanning else { return }
        states[moduleID, default: ModuleState()].status = .scanning
        var result: ScanResult
        while true {
            let generation = scanGeneration[moduleID, default: 0]
            let current = module
            result = await Task.detached(priority: .userInitiated) { await current.scan() }.value
            if scanGeneration[moduleID, default: 0] == generation { break }
            // Outdated while it ran: scan again, with the module rebuilt from the current settings.
            module = self.module(moduleID) ?? module
        }
        // Drop the module's old selection and apply the new default selection
        let oldIDs = Set(items(moduleID).map(\.id))
        selection.subtract(oldIDs)
        var sorted = result
        // Largest group first; within a group, sort by size
        var groupTotals: [String: Int64] = [:]
        for item in result.items { groupTotals[item.group, default: 0] += item.size }
        sorted.items.sort {
            let (ga, gb) = (groupTotals[$0.group] ?? 0, groupTotals[$1.group] ?? 0)
            if $0.group != $1.group { return ga != gb ? ga > gb : $0.group < $1.group }
            return $0.size > $1.size
        }
        states[moduleID] = ModuleState(status: .done, result: sorted, scannedAt: Date())
        for item in sorted.items where item.selectedByDefault { selection.insert(item.id) }
        refreshVolumes()
    }

    func scanAll(includeProjects: Bool = true) async {
        let ids = (includeProjects ? allModules : cleanModules).map(\.id)
        await withTaskGroup(of: Void.self) { group in
            for id in ids { group.addTask { await self.scan(id) } }
        }
    }

    var isScanningAny: Bool { states.values.contains { $0.status == .scanning } }

    // MARK: Selection
    func isSelected(_ item: CleanItem) -> Bool { selection.contains(item.id) }

    func toggle(_ item: CleanItem) {
        if selection.contains(item.id) { selection.remove(item.id) } else { selection.insert(item.id) }
    }

    func setSelected(_ items: [CleanItem], _ on: Bool) {
        if on { selection.formUnion(items.map(\.id)) } else { selection.subtract(items.map(\.id)) }
    }

    /// Selected items across all modules, deduplicated by ID, dropping items nested inside another selected item.
    func selectedItems(in moduleIDs: [String]? = nil) -> [CleanItem] {
        let ids = moduleIDs ?? allModules.map(\.id)
        var seen = Set<String>()
        let all = ids.flatMap { items($0) }.filter { selection.contains($0.id) && seen.insert($0.id).inserted }
        return Self.removeNested(all)
    }

    nonisolated static func removeNested(_ items: [CleanItem]) -> [CleanItem] {
        CleanItem.removeNested(items)
    }

    func selectedSize(in moduleIDs: [String]? = nil) -> Int64 {
        selectedItems(in: moduleIDs).reduce(0) { $0 + $1.size }
    }

    /// Reclaimable total for one module (deduplicated).
    func totalSize(_ moduleID: String) -> Int64 {
        Self.removeNested(items(moduleID)).reduce(0) { $0 + $1.size }
    }

    /// Grand total of everything scanned, counting each ID once.
    var grandTotal: Int64 {
        var seen = Set<String>()
        let all = allModules.flatMap { items($0.id) }.filter { seen.insert($0.id).inserted }
        return Self.removeNested(all).reduce(0) { $0 + $1.size }
    }

    /// Reclaimable bytes on one volume: `nil` = the startup disk, otherwise a `/Volumes/<name>` path.
    /// Command items (docker, brew…) have no path and count toward the startup disk.
    func reclaimable(onVolume mount: String?) -> Int64 {
        var seen = Set<String>()
        let all = allModules.flatMap { items($0.id) }.filter {
            seen.insert($0.id).inserted && Volumes.mountPoint(of: $0.path?.standardizedFileURL.path ?? "/") == mount
        }
        return Self.removeNested(all).reduce(0) { $0 + $1.size }
    }

    // MARK: Clean
    func clean(_ items: [CleanItem]) async {
        guard !isCleaning, !items.isEmpty else { return }
        isCleaning = true
        cleanProgress = (0, items.count, "")
        // Commands (docker, brew…) run sequentially; file deletions too, so progress is easy to follow.
        let outcomes = await CleanEngine.execute(items, mode: deleteMode) { done, total, item in
            Task { @MainActor in self.cleanProgress = (done, total, item.title) }
        }
        let removed = Set(outcomes.filter { $0.error == nil }.map(\.item.id))
        selection.subtract(removed)
        cleanProgress.done = items.count
        let entry = CleanLogEntry(date: Date(), outcomes: outcomes)
        log.insert(entry, at: 0)
        lastLog = entry

        // Rescan the affected modules. A scan already running measured the disk before the deletion;
        // invalidating makes it start over instead of bringing the deleted items back, preselected.
        // Until the rescan ends, hide what was removed so it cannot be cleaned (and counted) twice.
        let cleanedIDs = Set(items.map(\.id))
        let affected = Set(states.keys.filter { id in self.items(id).contains { cleanedIDs.contains($0.id) } })
        for id in affected {
            states[id]?.result.items.removeAll { removed.contains($0.id) }
            invalidate(id)
        }
        isCleaning = false
        for id in affected { await scan(id) }
        refreshVolumes()
    }
}
