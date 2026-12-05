#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
UPSTREAM_REPO="https://github.com/FluidInference/text-processing-rs"
UPSTREAM_REV="2e0856474b82fd0a8b6f8d1820639b999331c7fe"
WORK_DIR="$(mktemp -d)"
REPO_DIR="$WORK_DIR/text-processing-rs"
BUILD_DIR="$WORK_DIR/build"
OUTPUT_PATH="$ROOT_DIR/Vendor/NemoTextProcessing.xcframework"

trap 'rm -rf "$WORK_DIR"' EXIT

git clone "$UPSTREAM_REPO" "$REPO_DIR"
git -C "$REPO_DIR" checkout "$UPSTREAM_REV"

rustup target add aarch64-apple-darwin x86_64-apple-darwin

cargo build --release --features ffi --target aarch64-apple-darwin --manifest-path "$REPO_DIR/Cargo.toml"
cargo build --release --features ffi --target x86_64-apple-darwin --manifest-path "$REPO_DIR/Cargo.toml"

mkdir -p "$BUILD_DIR"
lipo -create \
    "$REPO_DIR/target/aarch64-apple-darwin/release/libtext_processing_rs.a" \
    "$REPO_DIR/target/x86_64-apple-darwin/release/libtext_processing_rs.a" \
    -output "$BUILD_DIR/libtext_processing_rs.a"

rm -rf "$OUTPUT_PATH"
xcodebuild -create-xcframework \
    -library "$BUILD_DIR/libtext_processing_rs.a" \
    -headers "$REPO_DIR/swift/include" \
    -output "$OUTPUT_PATH"

echo "$OUTPUT_PATH"
