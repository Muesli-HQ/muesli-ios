// swift-tools-version: 5.9
import PackageDescription

// Pure-Swift Metal inference engines shared with the macOS app
// (Muesli-HQ/muesli, native/MuesliNative/Sources). See README.md for the
// source commit and the iOS-only changes.
let package = Package(
    name: "MuesliMetal",
    platforms: [
        .iOS("17.0"),
        .macOS("14.2"),
    ],
    products: [
        .library(name: "CohereMetal", targets: ["CohereMetal"]),
        .library(name: "Qwen35Metal", targets: ["Qwen35Metal"]),
        .library(name: "PromptLookupDecoding", targets: ["PromptLookupDecoding"]),
    ],
    targets: [
        // Cohere Transcribe 2.0 / Nano. Metal 4 (iOS 26 / macOS 26) tensor ops.
        .target(
            name: "CohereMetal",
            path: "Sources/CohereMetal",
            resources: [.copy("Kernels.metal.txt"), .copy("Alignment.metal.txt"), .copy("LICENSE")]
        ),
        // Speculative n-gram verification shared by the text engines.
        .target(
            name: "PromptLookupDecoding",
            path: "Sources/PromptLookupDecoding"
        ),
        // Qwen3.5 0.8B / 2B cleanup. Plain Metal; reads the MLX 8-bit safetensors.
        .target(
            name: "Qwen35Metal",
            dependencies: ["PromptLookupDecoding"],
            path: "Sources/Qwen35Metal",
            resources: [.copy("Kernels.metal.txt")]
        ),
    ]
)
