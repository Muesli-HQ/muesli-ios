# TinyASR

Swift wrapper and prebuilt static XCFramework for [dkaraush/tinyasr](https://github.com/dkaraush/tinyasr)
(Apache License 2.0; Silero VAD is MIT).

- **Source commit:** `ded454fb` (library API v10)
- **Slices:** `ios-arm64` (physical iPhone/iPad), `ios-arm64_x86_64-simulator`, `watchos-arm64_arm64_32` (physical Apple Watch `arm64` + `arm64_32`), and `watchos-arm64_x86_64-simulator`
- **Runtime:** Pure CPU SIMD (`i8mm` / `dotprod` / NEON) with Apple GCD (`dispatch_apply_f`) threading.
  No GPU usage and no Core ML compilation step, so it runs identically in the app, background,
  `MuesliKeyboard`, and `MuesliWatch`.

## Rebuilding

```bash
rustup target add aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios
rustup toolchain install 1.97.1
rustup component add rust-src --toolchain 1.97.1
./scripts/build-tinyasr-xcframework.sh
```
