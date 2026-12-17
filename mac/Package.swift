// swift-tools-version:5.9
import Foundation
import PackageDescription

// Static SVT-AV1 built by scripts/build-svt-av1.sh.
let svtLib = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Vendor/svt-av1/lib").path

let package = Package(
    name: "SSnap",
    platforms: [.macOS(.v14)],
    targets: [
        .systemLibrary(name: "CSvtAv1", path: "Sources/CSvtAv1"),
        .executableTarget(
            name: "SSnap",
            dependencies: ["CSvtAv1"],
            path: "Sources/SSnap",
            linkerSettings: [.unsafeFlags(["-L", svtLib])]
        ),
    ]
)
