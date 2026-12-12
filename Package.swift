// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "VoiceDraft",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "VoiceDraft", targets: ["VoiceDraft"]),
               .executable(name: "VoiceDraftProbe", targets: ["VoiceDraftProbe"])],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.12.4"),
        .package(url: "https://github.com/Clipy/Sauce.git", exact: "2.5.2"),
        .package(url: "https://github.com/Neywa-Labs/mlx-audio-swift.git", revision: "ea001a1087a813abd1d73d7267fb9f807bddb319")
    ],
    targets: [
        .target(name: "VoiceDraftCore"),
        .target(
            name: "VoiceDraftAudioRing",
            path: "Sources/VoiceDraftAudioRing",
            publicHeadersPath: "include"
        ),
        .target(
            name: "VoiceDraftAudioBridge",
            path: "Sources/VoiceDraftAudioBridge",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedFramework("AVFAudio"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox")
            ]
        ),
        .executableTarget(
            name: "VoiceDraft",
            dependencies: [
                "VoiceDraftCore",
                "VoiceDraftAudioRing",
                "VoiceDraftAudioBridge",
                .product(name: "FluidAudio", package: "FluidAudio"),
                .product(name: "Sauce", package: "Sauce"),
                .product(name: "MLXAudioSTT", package: "mlx-audio-swift"),
                .product(name: "MLXAudioCore", package: "mlx-audio-swift")
            ]
        ),
        .executableTarget(name: "VoiceDraftProbe", dependencies: ["VoiceDraftCore"]),
        .testTarget(name: "VoiceDraftCoreTests", dependencies: ["VoiceDraftCore"]),
        .testTarget(name: "VoiceDraftAppTests", dependencies: ["VoiceDraft"])
    ]
)
