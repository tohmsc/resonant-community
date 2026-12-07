// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "CTranscribeKit",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "CTranscribeKit",
            targets: ["CTranscribeKit"]
        ),
    ],
    targets: [
        .binaryTarget(
            name: "CTranscribe",
            url: "https://github.com/handy-computer/transcribe.cpp/releases/download/v0.6.0/TranscribeCpp.xcframework.zip",
            checksum: "f28118bb9223a5165319fff039af5ba0c8d645b55840ea9644c7d9ca88363ccd"
        ),
        .target(
            name: "CTranscribeKit",
            dependencies: ["CTranscribe"],
            path: "Sources/CTranscribeKit"
        ),
    ],
    swiftLanguageModes: [.v5]
)
