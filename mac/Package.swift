// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "SSnap",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "SSnap", path: "Sources/SSnap")
    ]
)
