#!/usr/bin/env bash
set -euo pipefail

# Builds Packages/TinyASR/TinyASR.xcframework from a pinned dkaraush/tinyasr commit.
# Requires: rustup targets aarch64-apple-ios, aarch64-apple-ios-sim, x86_64-apple-ios, and Xcode.

TINYASR_REPO="${TINYASR_REPO:-https://github.com/dkaraush/tinyasr.git}"
TINYASR_COMMIT="${TINYASR_COMMIT:-ded454fb883c967cbb970a866170ada4b7f85fc9}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
OUTPUT_DIR="$REPO_ROOT/Packages/TinyASR/TinyASR.xcframework"
LICENSE_DST="$REPO_ROOT/Packages/TinyASR/LICENSE"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/tinyasr-build.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

echo "Cloning $TINYASR_REPO @ $TINYASR_COMMIT (sparse, excluding models/)..."
git clone --filter=blob:none --no-checkout --sparse "$TINYASR_REPO" "$WORK_DIR/src"
git -C "$WORK_DIR/src" sparse-checkout set --no-cone Cargo.toml LICENSE README.md include src
git -C "$WORK_DIR/src" fetch --depth 1 origin "$TINYASR_COMMIT"
git -C "$WORK_DIR/src" checkout --detach "$TINYASR_COMMIT"

cd "$WORK_DIR/src"

export IPHONEOS_DEPLOYMENT_TARGET=17.0

echo "Building aarch64-apple-ios..."
cargo build --release --features c-api --target aarch64-apple-ios

echo "Building aarch64-apple-ios-sim..."
cargo build --release --features c-api --target aarch64-apple-ios-sim

echo "Building x86_64-apple-ios..."
cargo build --release --features c-api --target x86_64-apple-ios

mkdir -p "$WORK_DIR/sim" "$WORK_DIR/headers"
lipo -create \
  target/aarch64-apple-ios-sim/release/libtinyasr.a \
  target/x86_64-apple-ios/release/libtinyasr.a \
  -output "$WORK_DIR/sim/libtinyasr.a"

# Strip local debug symbols to keep the static archive compact while preserving exported C symbols.
strip -S -x target/aarch64-apple-ios/release/libtinyasr.a
strip -S -x "$WORK_DIR/sim/libtinyasr.a"

cp include/tinyasr.h include/tinylid.h "$WORK_DIR/headers/"
cat > "$WORK_DIR/headers/module.modulemap" <<'EOF'
module CTinyASR {
    header "tinyasr.h"
    header "tinylid.h"
    export *
}
EOF

rm -rf "$OUTPUT_DIR"
xcodebuild -create-xcframework \
  -library target/aarch64-apple-ios/release/libtinyasr.a -headers "$WORK_DIR/headers" \
  -library "$WORK_DIR/sim/libtinyasr.a" -headers "$WORK_DIR/headers" \
  -output "$OUTPUT_DIR"

cp LICENSE "$LICENSE_DST"

echo "Built $OUTPUT_DIR:"
du -sh "$OUTPUT_DIR" "$OUTPUT_DIR"/*/libtinyasr.a
