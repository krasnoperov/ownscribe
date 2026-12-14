// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Ownscribe",
    platforms: [.macOS(.v15)],
    dependencies: [
        // Parakeet (Core ML, Neural Engine). ASR only: TTS, diarization and NeMo text normalization off.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.7", traits: []),
    ],
    targets: [
        .executableTarget(
            name: "Ownscribe",
            dependencies: [.product(name: "FluidAudio", package: "FluidAudio")],
            path: "Sources/Ownscribe",
            swiftSettings: [
                .swiftLanguageMode(.v5),
                // Accelerate's current BLAS headers (the old ones are deprecated); 32-bit sizes still fit.
                .unsafeFlags(["-Xcc", "-DACCELERATE_NEW_LAPACK"]),
            ],
            linkerSettings: [.linkedFramework("Accelerate"), .linkedFramework("CoreML")]
        ),
        .testTarget(
            name: "OwnscribeTests",
            dependencies: ["Ownscribe"],
            path: "Tests/OwnscribeTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
