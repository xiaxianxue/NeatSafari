// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "NeatSafariCore",
    platforms: [.macOS(.v14)],
    products: [.library(name: "NeatSafariCore", targets: ["NeatSafariCore"])],
    targets: [
        .target(name: "NeatSafariCore"),
        .testTarget(name: "NeatSafariCoreTests", dependencies: ["NeatSafariCore"]),
    ]
)
