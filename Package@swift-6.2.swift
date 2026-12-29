// swift-tools-version:6.2
import PackageDescription

// Read by Swift 6.2 and later toolchains instead of Package.swift. Identical except that FluidAudio is built
// with no traits: speech recognition only, without its TTS and diarizer subsystems and its bundled text
// normalization engine (a prebuilt binary). Keep the two manifests in sync.

let package = Package(
    name: "Glide",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Glide", targets: ["Glide"]),
        .executable(name: "hyperglide-mcp", targets: ["HyperglideMCP"]),
    ],
    dependencies: [
        // On-device speech recognition (Cohere Transcribe 2.0 Nano on the Neural Engine). Apache-2.0.
        // Pinned to the commit that adds the 2.0 v5 decoder with precomputed cross-attention K/V (#1237),
        // on top of the v3 encoder / v4 decoder `x * x` re-exports (#1242) of v0.18.7.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", revision: "e2097ea7cca9e1457c927d16e3aea97053f0e3b0",
                 traits: []),
    ],
    targets: [
        // Pure logic: action language, Claude stream protocol, prompt, agent loop. No AppKit.
        .target(
            name: "GlideCore",
            path: "Sources/GlideCore",
            resources: [.process("Resources")]
        ),
        // The macOS app: perception (AX + ScreenCaptureKit), actuation (CGEvent), overlay, panel, voice.
        .executableTarget(
            name: "Glide",
            dependencies: [
                "GlideCore",
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            path: "Sources/Glide",
            resources: [.process("Resources")],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Speech"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreImage"),
                .linkedFramework("CoreML"),
            ]
        ),
        // The MCP helper a client such as Claude Code starts: stdio on one side, the app's private socket on the other.
        // Bundled in Contents/Helpers.
        .executableTarget(
            name: "HyperglideMCP",
            dependencies: ["GlideCore"],
            path: "Sources/HyperglideMCP"
        ),
        // Shared by both test targets, no part of the app: preferences kept in memory.
        .target(
            name: "GlideTestSupport",
            path: "Tests/GlideTestSupport"
        ),
        .testTarget(
            name: "GlideCoreTests",
            // The helper is started as a process, not imported.
            dependencies: ["GlideCore", "GlideTestSupport", "HyperglideMCP"],
            path: "Tests/GlideCoreTests",
            exclude: ["Fixtures"]
        ),
        // Pure command-bar logic in the app target (anchors, surfaces, timing).
        .testTarget(
            name: "GlideUITests",
            dependencies: ["Glide", "GlideTestSupport"],
            path: "Tests/GlideUITests"
        ),
    ],
    // Same language mode as Package.swift (tools 5.9).
    swiftLanguageModes: [.v5]
)
