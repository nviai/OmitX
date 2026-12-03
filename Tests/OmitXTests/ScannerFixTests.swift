import XCTest
import Darwin
@testable import OmitX

/// Temp / project / external-drive scanner guards: mount points, ctime, git worktrees, active projects.
final class ScannerFixTests: XCTestCase {
    var tmp: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("omitx-scanner-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let real = realpath(tmp.path, nil)!
        tmp = URL(fileURLWithPath: String(cString: real))
        free(real)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmp)
    }

    @discardableResult
    private func write(_ rel: String, bytes: Int = 200_000) throws -> URL {
        let url = tmp.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 1, count: bytes).write(to: url)
        return url
    }

    /// Sets the mtime of `rel` and of every folder between it and tmp.
    private func setMtime(_ rel: String, _ date: Date) throws {
        var url = tmp.appendingPathComponent(rel)
        while url.path.count > tmp.path.count {
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
            url = url.deletingLastPathComponent()
        }
    }

    // MARK: TreeInfo (#11, #26)

    func testTreeInfoFlagsOtherDevice() throws {
        try write("tree/sub/a.bin")
        let dir = tmp.appendingPathComponent("tree")
        var st = stat()
        XCTAssertEqual(lstat(dir.path, &st), 0)
        XCTAssertEqual(TreeInfo.walk(dir)?.crossesDevice, false)
        XCTAssertEqual(TreeInfo.walk(dir, device: st.st_dev)?.crossesDevice, false)
        XCTAssertEqual(TreeInfo.walk(dir, device: st.st_dev &+ 1)?.crossesDevice, true)
    }

    func testTreeInfoCountsChangeTime() throws {
        try write("extracted/go/bin/go")
        // What tar/unzip/cp -p do: restore an old mtime on everything.
        try setMtime("extracted/go/bin/go", Date().addingTimeInterval(-30 * 86_400))
        let info = try XCTUnwrap(TreeInfo.walk(tmp.appendingPathComponent("extracted")))
        XCTAssertGreaterThan(info.newest, Date().addingTimeInterval(-600), "ctime records when the data landed")
    }

    func testTempSkipsFreshlyExtractedTreeWithOldMtimes() async throws {
        try write("go/bin/go", bytes: 2_000_000)
        try setMtime("go/bin/go", Date().addingTimeInterval(-30 * 86_400))
        let root = TempModule.Root(url: tmp, label: "/tmp", containers: [])
        let items = await TempModule.scan(root, uid: getuid(), open: [])
        XCTAssertFalse(items.contains { $0.title == "go" }, "extracted minutes ago, whatever its mtimes say")
    }

    // MARK: Projects (#13, #23)

    private func projects(_ staleDays: Int = 7) async -> [CleanItem] {
        await ProjectModule(roots: [tmp.appendingPathComponent("ws")], maxDepth: 4, staleDays: staleDays).scan().items
    }

    func testActiveProjectArtifactsAreNotSafe() async throws {
        try write("ws/live/package.json", bytes: 10)
        try write("ws/live/node_modules/react/index.js")
        try write("ws/old/package.json", bytes: 10)
        try write("ws/old/node_modules/react/index.js")
        try setMtime("ws/old/package.json", Date().addingTimeInterval(-30 * 86_400))

        let items = await projects()
        let live = try XCTUnwrap(items.first { $0.detail?.contains("/live/") == true })
        XCTAssertEqual(live.safety, .caution)
        XCTAssertFalse(live.selectedByDefault)
        XCTAssertNotNil(live.note)
        let old = try XCTUnwrap(items.first { $0.detail?.contains("/old/") == true })
        XCTAssertEqual(old.safety, .safe)
        XCTAssertTrue(old.selectedByDefault)
    }

    func testWorktreeActivityComesFromItsGitDir() async throws {
        // Main checkout with the worktree's real git dir, and a worktree whose .git is a file.
        try write("main/.git/worktrees/feature/HEAD", bytes: 10)
        try write("main/.git/worktrees/feature/index", bytes: 10)
        try write("ws/feature/.git", bytes: 0)
        try "gitdir: ../../main/.git/worktrees/feature\n".write(to: tmp.appendingPathComponent("ws/feature/.git"),
                                                                atomically: true, encoding: .utf8)
        try write("ws/feature/package.json", bytes: 10)
        try write("ws/feature/node_modules/react/index.js")
        let old = Date().addingTimeInterval(-60 * 86_400)
        try setMtime("ws/feature/package.json", old)

        let project = tmp.appendingPathComponent("ws/feature")
        let gitDir = tmp.appendingPathComponent("main/.git/worktrees/feature")
        // standardizedFileURL drops /private; compare resolved paths.
        XCTAssertEqual(ProjectModule.gitDir(project)?.resolvingSymlinksInPath().path, gitDir.resolvingSymlinksInPath().path)
        XCTAssertGreaterThan(try XCTUnwrap(ProjectModule.lastActivity(project)), Date().addingTimeInterval(-600))

        let found = await projects()
        let item = try XCTUnwrap(found.first { $0.detail?.contains("/feature/node_modules") == true })
        XCTAssertEqual(item.group, project.path.abbreviatingHome, ".git file marks the project root")
        XCTAssertEqual(item.safety, .caution)
        XCTAssertFalse(item.selectedByDefault)

        // Absolute gitdir (submodules of older git, or `git worktree add` with absolute paths).
        try "gitdir: \(gitDir.path)".write(to: tmp.appendingPathComponent("ws/feature/.git"), atomically: true, encoding: .utf8)
        XCTAssertEqual(ProjectModule.gitDir(project)?.resolvingSymlinksInPath().path, gitDir.resolvingSymlinksInPath().path)
    }

    // MARK: External drives (#37)

    func testExternalTempIdleUsesWholeSubtree() async throws {
        let uid = getuid()
        let rel = "T7/.TemporaryItems/folders.\(uid)/TemporaryItems/NSIRD_TextEdit_x/doc.rtf"
        try write(rel)
        // Only the deep safe-save file is fresh; every folder above it looks weeks old.
        try setMtime(rel, Date().addingTimeInterval(-30 * 86_400))
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: tmp.appendingPathComponent(rel).path)
        let volume = tmp.appendingPathComponent("T7")

        let busyItems = await ExternalDriveModule(volumeRoots: [volume]).scan().items
        let busy = try XCTUnwrap(busyItems.first)
        XCTAssertEqual(busy.safety, .caution)
        XCTAssertFalse(busy.selectedByDefault)

        let later = ExternalDriveModule(volumeRoots: [volume], now: Date().addingTimeInterval(2 * 3600))
        let idleItems = await later.scan().items
        let idle = try XCTUnwrap(idleItems.first)
        XCTAssertEqual(idle.safety, .safe)
        XCTAssertTrue(idle.selectedByDefault)
    }

    func testExternalSkipsSymlinkedContainers() async throws {
        let uid = getuid()
        try write("elsewhere/trash/keep.mov")
        try write("elsewhere/temp/keep.tmp")
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent("T7"), withIntermediateDirectories: true)
        // .Trashes itself is a link; folders.<uid> is a link inside a real .TemporaryItems.
        try FileManager.default.createSymbolicLink(at: tmp.appendingPathComponent("T7/.Trashes"),
                                                   withDestinationURL: tmp.appendingPathComponent("elsewhere"))
        try FileManager.default.moveItem(at: tmp.appendingPathComponent("elsewhere/trash"),
                                         to: tmp.appendingPathComponent("elsewhere/\(uid)"))
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent("T7/.TemporaryItems"),
                                                withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: tmp.appendingPathComponent("T7/.TemporaryItems/folders.\(uid)"),
                                                   withDestinationURL: tmp.appendingPathComponent("elsewhere/temp"))

        let module = ExternalDriveModule(volumeRoots: [tmp.appendingPathComponent("T7")],
                                         now: Date().addingTimeInterval(2 * 3600))
        let items = await module.scan().items
        XCTAssertTrue(items.isEmpty, items.map(\.title).joined(separator: ", "))
    }
}
