# MuesliMetal

Pure-Swift Metal inference engines shared with the macOS app. The sources are copied
from `Muesli-HQ/muesli` at `f6700c551b5ea4d8f2c942a881e708f62218bdf7`
(`native/MuesliNative/Sources/<module>`).

| Module | Model | Used on iOS for |
|---|---|---|
| `Qwen35Metal` | Qwen3.5 0.8B / 2B, MLX 8-bit safetensors | Transcript cleanup (Muesli Cleanup Lite v15), instead of MLX |
| `PromptLookupDecoding` | any | Speeds up cleanup by copying runs of the dictated text |
| `CohereMetal` | Cohere Transcribe 2.0 Nano, `q8q4` weights | Nano while the app is active (iOS 26) |

## Changes from macOS

- `Qwen35Metal/Qwen35MetalEngine.swift`: the fast-math check names iOS 18 as well as
  macOS 15, because `MTLCompileOptions.mathMode` needs iOS 18.
- The kernel sources end in `.metal.txt` (`Kernels.metal.txt`, `Alignment.metal.txt`), and
  `GPU.swift`, `AlignmentHeads.swift` and `Qwen35MetalEngine.swift` load them under those
  names. The engines compile them at runtime; with a `.metal` extension, Xcode 26 also
  compiles them at build time for iOS 17, which has no Metal 4 tensor ops, and the build fails.

Everything else is unchanged. When copying a newer version from macOS, keep these changes and
update the commit above.

## iOS constraints

- iOS refuses GPU work in the background. Both engines throw when a command buffer fails, so
  the app checks it's active first and falls back to MLX on the CPU (Cohere) or skips cleanup.
- `CohereMetal` uses Metal 4 tensor ops, so it needs iOS 26. `Qwen35Metal` is plain Metal.
- Kernels compile from source when an engine loads.
