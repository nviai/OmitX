import XCTest
@testable import OmitX

final class ModuleFixTests: XCTestCase {
    var tmp: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("omitx-modulefix-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmp)
    }

    @discardableResult
    private func write(_ rel: String, bytes: Int = 100_000) throws -> URL {
        let url = tmp.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 1, count: bytes).write(to: url)
        return url
    }

    private func mkdir(_ rel: String) throws -> URL {
        let url = tmp.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func app(_ file: String, name: String, bundle: String?) -> InstalledApp {
        InstalledApp(url: URL(fileURLWithPath: "/Applications/\(file).app"), name: name, bundleID: bundle, version: nil)
    }

    // MARK: Uninstaller leftovers

    func testSameBundleCopyIsNeverPreselected() {
        let beta = app("Xcode-beta", name: "Xcode", bundle: "com.apple.dt.Xcode")
        let stable = app("Xcode", name: "Xcode", bundle: "com.apple.dt.Xcode")
        let shared = LeftoverMatcher(app: beta, others: [stable, beta])
        for entry in ["com.apple.dt.Xcode.plist", "com.apple.dt.Xcode", "com.apple.dt.Xcode.savedState", "Xcode"] {
            let m = shared.match(entry)
            XCTAssertNotNil(m?.sharedWith, entry)
            XCTAssertEqual(m?.preselect, false, entry)
            XCTAssertEqual(m?.safety, .caution, entry)
        }
        // Alone, the exact bundle match is Safe and preselected
        let alone = LeftoverMatcher(app: beta, others: [])
        XCTAssertEqual(alone.match("com.apple.dt.Xcode.plist"), .init(kind: .bundle))
        XCTAssertEqual(alone.match("com.apple.dt.Xcode.plist")?.preselect, true)
    }

    func testNamePrefixOfAnotherInstalledAppIsDropped() {
        let code = app("Visual Studio Code", name: "Code", bundle: "com.microsoft.VSCode")
        let insiders = app("Visual Studio Code - Insiders", name: "Code - Insiders", bundle: "com.microsoft.VSCodeInsiders")
        let m = LeftoverMatcher(app: code, others: [insiders])
        XCTAssertNil(m.match("Code - Insiders"))
        XCTAssertEqual(m.match("Code")?.kind, .exactName)
        XCTAssertEqual(m.match("Code")?.preselect, true)
        // A prefix hit no installed app claims is offered, but Caution and unselected
        let runner = m.match("CodeRunner")
        XCTAssertEqual(runner?.kind, .prefixName)
        XCTAssertEqual(runner?.preselect, false)
        XCTAssertEqual(runner?.safety, .caution)
        XCTAssertFalse(runner?.note.isEmpty ?? true)
    }

    func testExtendedBundleIDOfSiblingApp() {
        let edge = app("Microsoft Edge", name: "Microsoft Edge", bundle: "com.microsoft.edgemac")
        let beta = app("Microsoft Edge Beta", name: "Microsoft Edge Beta", bundle: "com.microsoft.edgemac.Beta")
        let m = LeftoverMatcher(app: edge, others: [beta])
        // Installed sibling: not ours at all
        XCTAssertNil(m.match("com.microsoft.edgemac.Beta.plist"))
        XCTAssertNil(m.match("com.microsoft.edgemac.Beta"))
        XCTAssertNil(m.match("com.microsoft.edgemac.Beta.savedState"))
        XCTAssertNil(m.match("Microsoft Edge Beta"))
        // Not installed sibling / helper: offered as Caution, unselected
        let canary = m.match("com.microsoft.edgemac.Canary")
        XCTAssertEqual(canary?.kind, .bundleExtension)
        XCTAssertEqual(canary?.preselect, false)
        // The app's own entries stay Safe
        XCTAssertEqual(m.match("com.microsoft.edgemac.plist")?.preselect, true)
        XCTAssertEqual(m.match("UBF8T346G9.com.microsoft.edgemac")?.kind, .bundle)
        XCTAssertEqual(m.match("com.microsoft.edgemac.8D7F1A2B-1234-5678-9ABC-DEF012345678.plist")?.kind, .bundle)
        XCTAssertEqual(m.match("Microsoft Edge")?.preselect, true)
    }

    func testVendorFolderNamedAfterTheApp() {
        let figma = app("Figma", name: "Figma", bundle: "com.figma.Desktop")
        let m = LeftoverMatcher(app: figma, others: [])
        XCTAssertEqual(m.classify("Figma", isDirectory: true), .hit(.init(kind: .exactName)))
        // Another app of the same vendor may share the folder
        let agent = app("FigmaAgent", name: "Figma Agent", bundle: "com.figma.agent")
        guard case .hit(let shared) = LeftoverMatcher(app: figma, others: [agent]).classify("Figma", isDirectory: true)
        else { return XCTFail("expected a hit") }
        XCTAssertEqual(shared.preselect, false)
        // A plain vendor folder is still searched inside
        let studio = app("Android Studio", name: "Android Studio", bundle: "com.google.android.studio")
        XCTAssertEqual(LeftoverMatcher(app: studio, others: []).classify("Google", isDirectory: true), .vendorFolder)
        XCTAssertEqual(LeftoverMatcher(app: studio, others: []).classify("Unrelated", isDirectory: true), .none)
    }

    // MARK: Android Studio / JetBrains configs

    func testAndroidStudioConfigsKeepNewestPerChannel() throws {
        let google = try mkdir("Google")
        for n in ["AndroidStudio2024.3", "AndroidStudio2025.1", "AndroidStudioPreview2023.1", "AndroidStudioPreview2024.2", "Chrome"] {
            _ = try mkdir("Google/\(n)")
        }
        XCTAssertEqual(AndroidModule.oldStudioConfigs(in: google).map(\.lastPathComponent),
                       ["AndroidStudio2024.3", "AndroidStudioPreview2023.1"])
        // Only a stable dir + a Preview dir: both are the newest of their channel
        let solo = try mkdir("Solo")
        _ = try mkdir("Solo/AndroidStudio2025.1")
        _ = try mkdir("Solo/AndroidStudioPreview2023.1")
        XCTAssertEqual(AndroidModule.oldStudioConfigs(in: solo), [])
    }

    func testOldJetBrainsConfigsAreNotPreselected() throws {
        let jb = try mkdir("JetBrains")
        for n in ["PyCharm2024.3", "PyCharm2025.1", "PyCharmCE2024.1", "IntelliJIdea2025.2"] { _ = try mkdir("JetBrains/\(n)") }
        let specs = IDEModule.oldVersions(in: jb, group: "JetBrains")
        XCTAssertEqual(specs.map(\.url.lastPathComponent), ["PyCharm2024.3"])
        XCTAssertTrue(specs.allSatisfy { !$0.selected && $0.safety == .caution })
    }

    // MARK: Xcode DeviceSupport

    func testDeviceSupportKeepsEveryFolderAtNewestVersion() {
        let dirs = ["iPhone14,5 18.6.2 (22G100)", "iPad13,1 18.6.2 (22G100)", "iPhone14,5 18.5 (22F76)", "17.4 (21E213)"]
            .map { tmp.appendingPathComponent($0) }
        XCTAssertEqual(XcodeModule.newestDeviceSupport(dirs), Set(dirs.prefix(2)))
        XCTAssertEqual(XcodeModule.newestDeviceSupport([]), [])
    }

    // MARK: Homebrew / Docker

    func testBrewFreeSizeUsesBinaryUnits() {
        XCTAssertEqual(HomebrewModule.parseFreeSize("==> This operation would free approximately 10GB of disk space."),
                       10 * 1_073_741_824)
        XCTAssertEqual(HomebrewModule.parseFreeSize("would free approximately 1.5MB of disk space."), 1_572_864)
        XCTAssertEqual(HomebrewModule.parseFreeSize("would free approximately 512B of disk space."), 512)
        XCTAssertEqual(HomebrewModule.parseFreeSize("nothing to do"), 0)
    }

    func testVolumePruneArgs() {
        let all = ["volume", "prune", "-a", "-f"], plain = ["volume", "prune", "-f"]
        XCTAssertEqual(DockerModule.volumePruneArgs(tool: "podman", versionOutput: nil), plain)
        XCTAssertEqual(DockerModule.volumePruneArgs(tool: "docker", versionOutput: "Docker version 27.3.1, build ce12230"), all)
        XCTAssertEqual(DockerModule.volumePruneArgs(tool: "docker", versionOutput: "Docker version 20.10.21, build baeda1f"), plain)
        XCTAssertEqual(DockerModule.volumePruneArgs(tool: "docker", versionOutput: "podman version 5.2.0"), plain)
        XCTAssertEqual(DockerModule.volumePruneArgs(tool: "docker", versionOutput: nil), all)
    }

    // MARK: Conda

    func testCondaReclaimableSkipsPackagesLinkedIntoEnvs() throws {
        let pkgs = try mkdir("miniconda/pkgs")
        let tarball = try write("miniconda/pkgs/numpy-1.0-py_0.conda", bytes: 300_000)
        let used = try write("miniconda/pkgs/numpy-1.0-py_0/lib/numpy.so", bytes: 2_000_000)
        try write("miniconda/pkgs/numpy-1.0-py_0/info/index.json", bytes: 1_000)
        try write("miniconda/pkgs/old-0.1-py_0/lib/old.so", bytes: 400_000)
        try write("miniconda/pkgs/old-0.1-py_0/info/index.json", bytes: 1_000)
        try write("miniconda/pkgs/cache/repodata.json", bytes: 50_000)
        try write("miniconda/pkgs/urls.txt", bytes: 1_000)
        // numpy is hard-linked into an env, so conda keeps it
        let env = try mkdir("miniconda/envs/app/lib")
        try FileManager.default.linkItem(at: used, to: env.appendingPathComponent("numpy.so"))

        let expected = DiskUsage.size(ofPaths: [tarball.path, pkgs.appendingPathComponent("old-0.1-py_0").path,
                                                pkgs.appendingPathComponent("cache").path])
        XCTAssertEqual(PythonModule.condaReclaimable(pkgs: pkgs), expected)
        XCTAssertLessThan(PythonModule.condaReclaimable(pkgs: pkgs), DiskUsage.size(of: pkgs))
    }
}
