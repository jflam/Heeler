// swift-tools-version: 6.2
import PackageDescription

/// Thin local SwiftPM wrapper around FluidAudio that opts out of unused subsystems
/// (TTS, Diarizer, and the 8 MB NemoTextProcessing binary) via Swift 6.2 traits.
let package = Package(
    name: "ParakeetASR",
    platforms: [
        .iOS(.v18),
        .macOS(.v14),
    ],
    products: [
        .library(name: "ParakeetASR", targets: ["ParakeetASR"]),
    ],
    dependencies: [
        .package(
            url: "https://github.com/FluidInference/FluidAudio.git",
            revision: "db4a69cf3021ef8bea45c105dcf782d135595685",
            traits: []
        ),
    ],
    targets: [
        .target(
            name: "ParakeetASR",
            dependencies: [
                .product(name: "FluidAudio", package: "FluidAudio"),
            ]
        ),
        .testTarget(
            name: "ParakeetASRTests",
            dependencies: ["ParakeetASR"]
        ),
    ]
)
