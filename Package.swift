// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Resonant",
    platforms: [.macOS(.v14)],
    dependencies: [
        // Opt out of FluidAudio's bundled NeMo text-processing engine: Resonant links
        // its own pinned build (Vendor/NemoTextProcessing.xcframework), and both
        // define the CNemoTextProcessing module. Keep TTS and Diarizer enabled.
        .package(
            url: "https://github.com/FluidInference/FluidAudio.git",
            .upToNextMinor(from: "0.18.7"),
            traits: ["TTS", "Diarizer"]
        ),
        .package(url: "https://github.com/PostHog/posthog-ios.git", from: "4.1.1"),
        .package(url: "https://github.com/sindresorhus/Defaults", from: "9.0.9"),
        // Vendored 3.1.0, patched so its localized strings never touch SwiftPM's
        // `Bundle.module`, which traps in the packaged app (enforced by scripts/check_repo_invariants.py).
        .package(path: "Vendor/KeyboardShortcuts"),
        .package(path: "Packages/ResonantSync"),
        .package(url: "https://github.com/sindresorhus/LaunchAtLogin", from: "5.0.0"),
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.10.1"),
        .package(url: "https://github.com/getsentry/sentry-cocoa", from: "9.36.0"),
    ],
    targets: [
        .target(
            name: "ObjCExceptionCatcher",
            path: "Sources/ObjCExceptionCatcher",
            publicHeadersPath: "include"
        ),
        .binaryTarget(
            name: "CNemoTextProcessing",
            path: "Vendor/NemoTextProcessing.xcframework"
        ),
        .binaryTarget(
            name: "CTranscribe",
            url: "https://github.com/handy-computer/transcribe.cpp/releases/download/v0.6.0/TranscribeCpp.xcframework.zip",
            checksum: "f28118bb9223a5165319fff039af5ba0c8d645b55840ea9644c7d9ca88363ccd"
        ),
        .executableTarget(
            name: "Resonant",
            dependencies: [
                "ObjCExceptionCatcher",
                "CNemoTextProcessing",
                "CTranscribe",
                .product(name: "FluidAudio", package: "FluidAudio"),
                .product(name: "PostHog", package: "posthog-ios"),
                .product(name: "Defaults", package: "Defaults"),
                .product(name: "KeyboardShortcuts", package: "KeyboardShortcuts"),
                .product(name: "ResonantSync", package: "ResonantSync"),
                .product(name: "LaunchAtLogin", package: "LaunchAtLogin"),
                .product(name: "Sparkle", package: "Sparkle"),
                .product(name: "Sentry", package: "sentry-cocoa"),
            ],
            path: "Sources/Resonant",
            exclude: ["Info.plist", "Models/Qwen3/README.md"],
            resources: [
                .process("Resources"),
                // Curated tactile WAV audio cues; copied as-is so Sounds/ keeps its folder.
                .copy("Sounds"),
                // Built from WebUI/ (`npm run build`); copied as-is so index.html keeps its folder.
                .copy("WebUIBundle")
            ]
        ),
        .testTarget(
            name: "ResonantTests",
            dependencies: ["Resonant", .product(name: "ResonantSync", package: "ResonantSync")],
            path: "Tests/ResonantTests"
        )
    ],
    swiftLanguageModes: [.v5]
)
