import XCTest
@testable import OmitX

/// Core fixes: merged / nested items never lose a stricter rating, symlink and unmounted-volume refusal,
/// runRaw timeouts, freed-bytes accounting, project-root dedup.
final class CoreFixTests: XCTestCase {
    var tmp: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("omitx-core-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        _ = try? Shell.runRaw("/bin/chmod", ["-R", "u+w", tmp.path], env: [:], timeout: 10)
        try? FileManager.default.removeItem(at: tmp)
    }

    @discardableResult
    private func write(_ rel: String, bytes: Int = 10_000) throws -> URL {
        let url = tmp.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 1, count: bytes).write(to: url)
        return url
    }

    private func item(_ path: String, safety: Safety = .safe, selected: Bool? = nil, blocking: [String] = [],
                      group: String = "g", size: Int64 = 1_000_000, contents: Bool = false) -> CleanItem {
        let url = URL(fileURLWithPath: path)
        return CleanItem(id: "path:" + path + (contents ? "/*" : ""), title: url.lastPathComponent, group: group,
                         size: size, safety: safety, action: contents ? .deleteContents(url) : .delete(url),
                         selectedByDefault: selected ?? (safety == .safe), lastModified: Date(timeIntervalSince1970: 0),
                         blockingProcesses: blocking)
    }

    // MARK: Same path from several modules (#10, #29)

    func testResolveMergesSamePathCopiesWhateverTheModuleOrder() {
        let p = "/Users/u/Library/Caches/ms-playwright"
        for (first, second) in [("aaa", "zzz"), ("zzz", "aaa")] {
            let results = [first: ScanResult(items: [item(p)]),
                           second: ScanResult(items: [item(p, safety: .caution, blocking: ["Playwright"])])]
            XCTAssertTrue(CleanEngine.resolve(.unattended, in: results).isEmpty, "a Caution copy must win")

            var q = CleanQuery.unattended
            q.maxSafety = .caution
            XCTAssertTrue(CleanEngine.resolve(q, in: results, running: ["Playwright"]).isEmpty, "blocker of any copy applies")
            let got = CleanEngine.resolve(q, in: results)
            XCTAssertEqual(got.count, 1)
            XCTAssertEqual(got.first?.safety, .caution)
            XCTAssertEqual(got.first?.blockingProcesses, ["Playwright"])
            XCTAssertEqual(got.first?.selectedByDefault, false)
        }
    }

    func testResolveGroupFilterMatchesAnyCopy() {
        let p = "/Users/u/Library/Caches/pip"
        let results = ["system": ScanResult(items: [item(p, group: "~/Library/Caches")]),
                       "python": ScanResult(items: [item(p, group: "Python cache")])]
        var q = CleanQuery.unattended
        q.groups = ["python cache"]
        XCTAssertEqual(CleanEngine.resolve(q, in: results).map(\.id), ["path:" + p])
    }

    // MARK: Safe parent over a stricter child (#8, #10, #29)

    func testResolveSafeParentTakesOnChildBlocker() {
        let parent = item("/Users/u/Library/Caches/Google")
        let child = item("/Users/u/Library/Caches/Google/AndroidStudio2024.1", blocking: ["Android Studio"])
        let results = ["system": ScanResult(items: [parent]), "android": ScanResult(items: [child])]
        XCTAssertTrue(CleanEngine.resolve(.unattended, in: results, running: ["Android Studio"]).isEmpty,
                      "the parent would delete the running IDE's caches")
        let idle = CleanEngine.resolve(.unattended, in: results)
        XCTAssertEqual(idle.map(\.id), [parent.id])
        XCTAssertEqual(idle.first?.blockingProcesses, ["Android Studio"])
    }

    func testResolveSafeParentOfCautionChildIsNotTakenUnattended() {
        let root = "/Users/u/Library/Caches/pypoetry"
        let results = [
            "system": ScanResult(items: [item(root)]),
            "python": ScanResult(items: [item(root + "/cache"), item(root + "/virtualenvs", safety: .caution)]),
        ]
        // Only the safe sibling remains; the parent (which would wipe the venvs) is Caution now.
        XCTAssertEqual(CleanEngine.resolve(.unattended, in: results).map(\.id), ["path:\(root)/cache"])
        // Allowing Caution: the parent covers everything, once.
        var q = CleanQuery.unattended
        q.maxSafety = .caution
        let all = CleanEngine.resolve(q, in: results)
        XCTAssertEqual(all.map(\.id), ["path:" + root])
        XCTAssertEqual(all.first?.safety, .caution)
    }

    func testResolveUsesContextFromModulesOutsideTheQuery() {
        let parent = item("/x/Caches/Google")
        let child = item("/x/Caches/Google/AndroidStudio", safety: .danger)
        let results = ["system": ScanResult(items: [parent]), "android": ScanResult(items: [child])]
        var q = CleanQuery.unattended
        q.modules = ["system"]
        XCTAssertTrue(CleanEngine.resolve(q, in: results).isEmpty)
    }

    func testRemoveNestedHardensTheKeptParent() {
        let parent = item("/x/Caches/pypoetry")
        let child = item("/x/Caches/pypoetry/virtualenvs", safety: .caution, blocking: ["poetry"])
        let kept = CleanItem.removeNested([child, parent])
        XCTAssertEqual(kept.map(\.id), [parent.id])
        XCTAssertEqual(kept.first?.safety, .caution)
        XCTAssertEqual(kept.first?.blockingProcesses, ["poetry"])
        XCTAssertEqual(kept.first?.selectedByDefault, false)
    }

    func testRemoveNestedMergesDuplicatesAndContentsOfWholeDelete() {
        let a = item("/x/a")
        let a2 = item("/x/a", safety: .caution, blocking: ["A"])
        let contents = item("/x/a", safety: .danger, contents: true)
        let other = item("/x/b")
        let kept = CleanItem.removeNested([a, a2, contents, other])
        XCTAssertEqual(kept.map(\.id), [a.id, other.id])
        XCTAssertEqual(kept.first?.safety, .danger)
        XCTAssertEqual(kept.first?.blockingProcesses, ["A"])
        XCTAssertEqual([a, a2, other].reclaimable, 2_000_000, "same path counted once")
    }

    func testRemoveNestedStillDropsLessStrictChildren() {
        let parent = item("/x/p", safety: .caution)
        let child = item("/x/p/c")
        let kept = CleanItem.removeNested([parent, child])
        XCTAssertEqual(kept.map(\.id), [parent.id])
        XCTAssertEqual(kept.first?.safety, .caution)
    }

    func testSystemModuleSkipsCachesOtherModulesCover() {
        for name in ["pip", "ms-playwright", "cypress", "jetbrains", "com.apple.dt.xcode", "yarn"] {
            XCTAssertTrue(SystemModule.coveredCaches.contains(name), name)
        }
        XCTAssertEqual(SystemModule.partlyCoveredCaches["google"]?("androidstudio2024.1"), true)
        XCTAssertEqual(SystemModule.partlyCoveredCaches["google"]?("chrome"), false)
        XCTAssertEqual(SystemModule.partlyCoveredCaches["pypoetry"]?("virtualenvs"), true)
    }

    // MARK: Symlinks and unmounted volumes (#12, #22)

    func testDeleteContentsRefusesSymlinkedContainer() async throws {
        let keep = try write("Documents/important.txt")
        let link = tmp.appendingPathComponent("folders.501")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: keep.deletingLastPathComponent())
        let it = CleanItem(id: "t", title: "t", group: "g", size: 10_000, safety: .safe,
                           action: .deleteContents(link), selectedByDefault: true)
        let outcome = await Cleaner.clean(it, mode: .permanent)
        XCTAssertNotNil(outcome.error)
        XCTAssertEqual(outcome.freed, 0)
        XCTAssertTrue(keep.exists, "must not empty the folder the link points to")
    }

    func testMeasureSkipsSymlinkedContainer() async throws {
        try write("real/a.bin", bytes: 200_000)
        let link = tmp.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: tmp.appendingPathComponent("real"))
        let items = await ScanKit.measure([PathSpec(link, "t", group: "g", contentsOnly: true),
                                           PathSpec(tmp.appendingPathComponent("real"), "r", group: "g", contentsOnly: true)])
        XCTAssertEqual(items.map(\.title), ["r"])
    }

    func testNoSymlinksBelowRoot() throws {
        try write("drive/.TemporaryItems/folders.501/x.tmp")
        try write("outside/victim/keep.txt")
        let drive = tmp.appendingPathComponent("drive").path
        XCTAssertNoThrow(try Cleaner.validateNoSymlinks(drive + "/.TemporaryItems/folders.501/x.tmp", below: drive))
        XCTAssertNoThrow(try Cleaner.validateNoSymlinks(drive + "/.TemporaryItems/not-yet/created", below: drive))

        // Intermediate component is a link out of the drive
        try FileManager.default.createSymbolicLink(atPath: drive + "/.Trashes", withDestinationPath: tmp.appendingPathComponent("outside").path)
        XCTAssertThrowsError(try Cleaner.validateNoSymlinks(drive + "/.Trashes/victim/keep.txt", below: drive)) {
            guard case CleanError.symlink = $0 else { return XCTFail("\($0)") }
        }
        // The path itself is a link
        try FileManager.default.createSymbolicLink(atPath: drive + "/.TemporaryItems/folders.502", withDestinationPath: "/")
        XCTAssertThrowsError(try Cleaner.validateNoSymlinks(drive + "/.TemporaryItems/folders.502", below: drive))
        // Not below the root at all
        XCTAssertThrowsError(try Cleaner.validateNoSymlinks(tmp.path + "/outside", below: drive))
    }

    func testRefusesPathsOnAVolumeThatIsNotMounted() async throws {
        let mount = "/Volumes/OmitX-Missing-\(UUID().uuidString.prefix(8))"
        XCTAssertFalse(Volumes.isMounted(mount))
        XCTAssertFalse(Volumes.isMounted("/Volumes"))
        for v in Volumes.external() { XCTAssertTrue(Volumes.isMounted(v.url.standardizedFileURL.path), v.url.path) }

        do {
            try await Cleaner.remove(URL(fileURLWithPath: mount + "/work/node_modules"), mode: .permanent)
            XCTFail("must refuse")
        } catch CleanError.notMounted {
        } catch { XCTFail("\(error)") }

        let it = CleanItem(id: "t", title: "t", group: "g", size: 1, safety: .caution,
                           action: .deleteContents(URL(fileURLWithPath: mount + "/.Trashes/501")), selectedByDefault: false)
        let outcome = await Cleaner.clean(it, mode: .permanent)
        XCTAssertNotNil(outcome.error)
        XCTAssertEqual(outcome.freed, 0)
    }

    // MARK: Path guard (#53)

    func testUsrLocalIsAllowedBelowItsTopFolders() {
        for p in ["/usr/local/n/versions/node/18.20.0", "/usr/local/Cellar/foo/1.0"] {
            XCTAssertNoThrow(try Cleaner.validate(URL(fileURLWithPath: p)), p)
        }
        for p in ["/usr/local", "/usr/local/bin", "/usr/local/lib", "/usr/bin/true", "/usr/lib/x/y"] {
            XCTAssertThrowsError(try Cleaner.validate(URL(fileURLWithPath: p)), p)
        }
    }

    // MARK: Freed accounting (#52, #55)

    func testPartialDeletePathsKeepsGoingAndCountsFreedBytes() async throws {
        let locked = try write("locked/file.bin", bytes: 100_000)
        let free = try write("free/file.bin", bytes: 300_000)
        _ = try Shell.runRaw("/bin/chmod", ["a-w", locked.deletingLastPathComponent().path], env: [:], timeout: 10)
        let size = DiskUsage.size(ofPaths: [locked.path, free.path])
        let it = CleanItem(id: "t", title: "t", group: "g", size: size, safety: .safe,
                           action: .deletePaths([locked, free]), selectedByDefault: true)
        let outcome = await Cleaner.clean(it, mode: .permanent)
        XCTAssertNotNil(outcome.error)
        XCTAssertTrue(locked.exists)
        XCTAssertFalse(free.exists, "later paths are still deleted after a failure")
        XCTAssertGreaterThanOrEqual(outcome.freed, 300_000)
        XCTAssertEqual(outcome.movedToTrash, 0)
    }

    func testPermissionErrorDetection() {
        XCTAssertTrue(Cleaner.isPermissionError(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)))
        XCTAssertTrue(Cleaner.isPermissionError(NSError(domain: NSCocoaErrorDomain, code: 1,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))])))
        XCTAssertFalse(Cleaner.isPermissionError(NSError(domain: NSCocoaErrorDomain, code: NSFileNoSuchFileError)))
        XCTAssertFalse(Cleaner.isPermissionError(NSError(domain: NSPOSIXErrorDomain, code: Int(EXDEV))))
    }

    // MARK: Activity (#51)

    func testLastModifiedIsNewestWriteInTheTree() async throws {
        let file = try write("cache/deep/nested/blob.bin", bytes: 200_000)
        let old = Date().addingTimeInterval(-90 * 86_400)
        for rel in ["cache", "cache/deep", "cache/deep/nested"] {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: tmp.appendingPathComponent(rel).path)
        }
        let items = await ScanKit.measure([PathSpec(tmp.appendingPathComponent("cache"), "c", group: "g")])
        let touched = try XCTUnwrap(items.first?.lastModified)
        XCTAssertGreaterThan(touched, Date().addingTimeInterval(-3600))
        XCTAssertEqual(DiskUsage.measure(ofPaths: [file.path]).newest.map { Int($0.timeIntervalSince1970) },
                       file.modificationDate.map { Int($0.timeIntervalSince1970) })
        var q = CleanQuery.unattended
        q.staleDays = 30
        XCTAssertFalse(q.matches(items[0]))
    }

    // MARK: Project roots (#34)

    func testUniqueRootsDropsOtherSpellingsOfTheSameFolder() throws {
        let projects = tmp.appendingPathComponent("Projects")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        let link = tmp.appendingPathComponent("code")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: projects)
        let lower = tmp.appendingPathComponent("projects")
        let missing = tmp.appendingPathComponent("missing")
        let roots = EngineSettings.uniqueRoots([projects, lower, link, missing, missing])
        XCTAssertEqual(roots.first, projects)
        XCTAssertFalse(roots.contains(link))
        XCTAssertEqual(roots.filter { $0 == missing }.count, 1)
        // On a case-insensitive disk "projects" is the same folder
        if lower.isDirectory { XCTAssertFalse(roots.contains(lower)) }
    }

    // MARK: runRaw (#35, #56)

    private let path = ["PATH": "/usr/bin:/bin"]

    func testRunRawCapturesOutputAndStatus() throws {
        let r = try Shell.runRaw("/bin/sh", ["-c", "head -c 300000 /dev/zero | tr '\\0' a; echo err >&2; exit 3"],
                                 env: path, timeout: 30)
        XCTAssertEqual(r.status, 3)
        XCTAssertEqual(r.stdout.count, 300_000)
        XCTAssertEqual(r.stderr, "err\n")
        XCTAssertFalse(r.timedOut)
        XCTAssertTrue(try Shell.runRaw("/usr/bin/true", [], env: [:], timeout: 5).ok)
    }

    func testRunRawKillsAChildThatIgnoresSIGTERM() throws {
        let start = Date()
        let r = try Shell.runRaw("/bin/sh", ["-c", "trap '' TERM; sleep 30; echo late"], env: path, timeout: 1)
        XCTAssertTrue(r.timedOut)
        XCTAssertFalse(r.ok)
        XCTAssertFalse(r.stdout.contains("late"))
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
    }

    func testRunRawDoesNotWaitForABackgroundGrandchildHoldingThePipe() throws {
        let start = Date()
        let r = try Shell.runRaw("/bin/sh", ["-c", "sleep 10 & echo hi"], env: path, timeout: 60)
        XCTAssertTrue(r.ok)
        XCTAssertEqual(r.stdout, "hi\n")
        XCTAssertLessThan(Date().timeIntervalSince(start), 8)
    }

    func testRunRawThrowsWhenTheExecutableCannotStart() {
        XCTAssertThrowsError(try Shell.runRaw("/nonexistent/omitx-\(UUID().uuidString)", [], env: [:], timeout: 5))
    }
}
