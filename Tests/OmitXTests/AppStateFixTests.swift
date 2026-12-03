import XCTest
@testable import OmitX

/// Hands out scripted scan results; the first scan can be held until `release()` so a test can
/// change things while it is "running".
private actor ScanScript {
    private var results: [ScanResult]
    private var held: Bool
    private(set) var calls = 0

    init(_ results: [ScanResult], holdFirst: Bool = false) {
        self.results = results
        held = holdFirst
    }

    func release() { held = false }

    func next() async -> ScanResult {
        calls += 1
        if calls == 1 { while held { try? await Task.sleep(for: .milliseconds(5)) } }
        return results.isEmpty ? ScanResult() : results.removeFirst()
    }
}

private struct FakeModule: CleanModule {
    let id = "fake"
    let title = "Fake"
    let icon = "questionmark"
    let summary = ""
    let script: ScanScript
    func scan() async -> ScanResult { await script.next() }
}

private func item(_ id: String, at path: String) -> CleanItem {
    CleanItem(id: id, title: id, group: "g", size: 1, safety: .safe,
              action: .delete(URL(fileURLWithPath: path)), selectedByDefault: true)
}

@MainActor
final class AppStateFixTests: XCTestCase {
    func testScanAppliesResultAndDefaultSelection() async {
        let script = ScanScript([ScanResult(items: [item("a", at: "/tmp/omitx-test/a")])])
        let state = AppState()
        state.moduleOverrides["fake"] = FakeModule(script: script)
        await state.scan("fake")
        let calls = await script.calls
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(state.items("fake").map(\.id), ["a"])
        XCTAssertTrue(state.selection.contains("a"))
    }

    /// A scan that was running when the disk changed (e.g. a clean) must not bring back what it measured before.
    func testInvalidatedScanIsDiscardedAndRedone() async {
        let stale = ScanResult(items: [item("deleted", at: "/tmp/omitx-test/deleted")])
        let script = ScanScript([stale, ScanResult()], holdFirst: true)
        let state = AppState()
        state.moduleOverrides["fake"] = FakeModule(script: script)
        let scanning = Task { await state.scan("fake") }
        while await script.calls == 0 { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(state.state("fake").status, .scanning)

        state.invalidate("fake")
        await state.scan("fake")   // already running: returns at once, the running scan redoes itself
        await script.release()
        await scanning.value

        let calls = await script.calls
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(state.state("fake").status, .done)
        XCTAssertTrue(state.items("fake").isEmpty)
        XCTAssertFalse(state.selection.contains("deleted"))
    }

    /// Items on a drive that is no longer mounted are dropped (with their selection) and the module rescanned.
    func testItemsOnUnmountedVolumeAreDropped() async {
        let gone = "/Volumes/omitx-gone-\(UUID().uuidString)"
        let script = ScanScript([ScanResult()])
        let state = AppState()
        state.moduleOverrides["fake"] = FakeModule(script: script)
        state.states["fake"] = ModuleState(status: .done,
                                           result: ScanResult(items: [item("onDrive", at: "\(gone)/Code/node_modules")]))
        state.states["local"] = ModuleState(status: .done, result: ScanResult(items: [item("local", at: "/tmp/omitx-test/x")]))
        state.selection = ["onDrive", "local"]

        await state.volumesChanged([])

        XCTAssertFalse(state.selection.contains("onDrive"))
        XCTAssertTrue(state.selection.contains("local"))
        XCTAssertTrue(state.items("fake").isEmpty)
        XCTAssertEqual(state.items("local").map(\.id), ["local"])
        let calls = await script.calls
        XCTAssertEqual(calls, 1, "the module that had items on the drive is rescanned")
    }

    func testMountedPoints() {
        let missing = "/Volumes/omitx-none-\(UUID().uuidString)"
        XCTAssertEqual(AppState.mountedPoints(among: [missing]), [])
        XCTAssertEqual(AppState.mountedPoints(among: []), [])
        let real = (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [], options: []) ?? [])
            .map(\.standardizedFileURL.path).first { Volumes.isMountPointPath($0) }
        if let real { XCTAssertEqual(AppState.mountedPoints(among: [real, missing]), [real]) }
    }

    func testIsUnderProjectRoots() {
        let roots = [URL(fileURLWithPath: "/Users/a/Code")]
        XCTAssertTrue(AppState.isUnder(item("in", at: "/Users/a/Code/app/node_modules"), roots: roots))
        XCTAssertFalse(AppState.isUnder(item("sibling", at: "/Users/a/CodeOld/app/node_modules"), roots: roots))
        XCTAssertFalse(AppState.isUnder(item("out", at: "/Users/a/ClientWork/app/node_modules"), roots: roots))
        XCTAssertFalse(AppState.isUnder(item("any", at: "/Users/a/Code/x"), roots: []))
    }

    func testMountPointsOfItem() {
        let multi = CleanItem(id: "m", title: "m", group: "g", size: 1, safety: .safe,
                              action: .deletePaths([URL(fileURLWithPath: "/Volumes/SSD/a"), URL(fileURLWithPath: "/tmp/b")]),
                              selectedByDefault: false)
        XCTAssertEqual(AppState.mountPoints(of: multi), ["/Volumes/SSD"])
        XCTAssertEqual(AppState.mountPoints(of: item("l", at: "/Users/a/x")), [])
    }
}
