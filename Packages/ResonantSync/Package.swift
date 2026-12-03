// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "ResonantSync",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
    ],
    products: [
        .library(
            name: "ResonantSync",
            targets: ["ResonantSync"]
        ),
    ],
    targets: [
        .target(
            name: "ResonantSync",
            path: "Sources/ResonantSync"
        ),
        .testTarget(
            name: "ResonantSyncTests",
            dependencies: ["ResonantSync"],
            path: "Tests/ResonantSyncTests"
        ),
    ],
    swiftLanguageModes: [.v5]
)
