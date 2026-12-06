// swift-tools-version:5.10
import PackageDescription
import Foundation

// Everything compiles into one module, so nothing needs to be marked `public`.
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()

// Each target must exclude the other target's folders, or SwiftPM reports "unhandled file".
// Archived/, build/, Pro/ and omitx-backend/ are git-ignored, so a fresh clone lacks them — exclude
// only what exists, otherwise every contributor sees "Invalid Exclude" warnings.
let common = ["Localization", "Archived", "scripts", "docs", "build", "omitx-backend", "Pro", "README.md", "LICENSE", "Package.swift"]
    .filter { FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) }

let package = Package(
    name: "OmitX",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "OmitX",
            path: ".",
            exclude: common + ["Tests"],
            sources: ["Sources/OmitX"]
        ),
        .testTarget(
            name: "OmitXTests",
            dependencies: ["OmitX"],
            path: ".",
            exclude: common + ["Sources"],
            sources: ["Tests/OmitXTests"]
        ),
    ]
)
