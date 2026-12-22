// swift-tools-version:5.9
import Foundation
import PackageDescription

// Static libraries built by scripts/build-svt-av1.sh and scripts/build-webp.sh.
let vendor = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Vendor").path

let package = Package(
    name: "SSnap",
    platforms: [.macOS(.v14)],
    targets: [
        .systemLibrary(name: "CSvtAv1", path: "Sources/CSvtAv1"),
        .systemLibrary(name: "CWebP", path: "Sources/CWebP"),
        .executableTarget(
            name: "SSnap",
            dependencies: ["CSvtAv1", "CWebP"],
            path: "Sources/SSnap",
            linkerSettings: [.unsafeFlags(["-L", "\(vendor)/svt-av1/lib", "-L", "\(vendor)/webp/lib"])]
        ),
        .testTarget(name: "SSnapTests", dependencies: ["SSnap"], path: "Tests/SSnapTests"),
    ]
)
