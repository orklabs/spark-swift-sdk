#!/usr/bin/env bash
#
# Builds spark_frostFFI.xcframework from the Spark Rust repo.
#
# Usage:
#   ./scripts/build-xcframework.sh [IPHONEOS_DEPLOYMENT_TARGET] [SPARK_COMMIT_SHA]
#
# Example:
#   ./scripts/build-xcframework.sh 18.0
#   ./scripts/build-xcframework.sh 18.0 467d3893d06d6d4c3c2d0c4ea83409ae9c6e9647
#
# Prerequisites:
#   - Rust toolchain (rustup)
#   - protoc: brew install protobuf
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SDK_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
XCFW_DIR="$SDK_ROOT/Frameworks/spark_frostFFI.xcframework"

MIN_IOS="${1:-18.0}"
SPARK_COMMIT="${2:-467d3893d06d6d4c3c2d0c4ea83409ae9c6e9647}"
MIN_MACOS="15.0"
SPARK_REPO="https://github.com/buildonspark/spark.git"
SPARK_DIR="${SPARK_SOURCE_DIR:-/tmp/spark-frost-build}"
PATCH_FILE="$SCRIPT_DIR/patches/spark-frost-adaptor-v2.patch"
SWIFT_BINDINGS_OUT="$SDK_ROOT/Sources/SparkFrostBindings/spark_frost.swift"
CARGO="$HOME/.cargo/bin/cargo"
RUSTUP="$HOME/.cargo/bin/rustup"

echo "==> Target: iOS >= $MIN_IOS, macOS >= $MIN_MACOS"

# ── 1. Clone or check out Spark repo ────────────────────────────────
if [ -d "$SPARK_DIR/.git" ]; then
    echo "==> Using existing Spark repo at $SPARK_DIR..."
else
    rm -rf "$SPARK_DIR"
    echo "==> Fetching Spark repo ($SPARK_COMMIT)..."
    git init "$SPARK_DIR"
    git -C "$SPARK_DIR" remote add origin "$SPARK_REPO"
    git -C "$SPARK_DIR" config core.sparseCheckout true
    git -C "$SPARK_DIR" sparse-checkout set signer protos
    if [ -n "$SPARK_COMMIT" ]; then
        git -C "$SPARK_DIR" fetch --depth 1 --filter=blob:none origin "$SPARK_COMMIT"
        git -C "$SPARK_DIR" checkout FETCH_HEAD
    else
        git -C "$SPARK_DIR" fetch --depth 1 --filter=blob:none origin main
        git -C "$SPARK_DIR" checkout FETCH_HEAD
    fi
fi
if [ -n "$SPARK_COMMIT" ] && [ "$(git -C "$SPARK_DIR" rev-parse HEAD)" != "$SPARK_COMMIT" ]; then
    echo "==> Checking out pinned commit $SPARK_COMMIT..."
    git -C "$SPARK_DIR" fetch --depth 1 --filter=blob:none origin "$SPARK_COMMIT"
    git -C "$SPARK_DIR" checkout FETCH_HEAD
fi
echo "==> Spark commit: $(git -C "$SPARK_DIR" rev-parse HEAD)"

# ── 1b. Apply adaptor v2 patch (lightsparkdev/frost@0248c4b) ────────
if [ -f "$PATCH_FILE" ]; then
    if git -C "$SPARK_DIR" apply --check "$PATCH_FILE" 2>/dev/null; then
        echo "==> Applying $(basename "$PATCH_FILE")..."
        git -C "$SPARK_DIR" apply "$PATCH_FILE"
    elif git -C "$SPARK_DIR" apply --reverse --check "$PATCH_FILE" 2>/dev/null; then
        echo "==> Patch $(basename "$PATCH_FILE") already applied."
    else
        echo "ERROR: Patch $PATCH_FILE does not apply cleanly to $SPARK_DIR"
        exit 1
    fi
fi

# ── 2. Ensure spark-frost-uniffi is in workspace ────────────────────
WORKSPACE_TOML="$SPARK_DIR/signer/Cargo.toml"
if ! grep -q '"spark-frost-uniffi"' "$WORKSPACE_TOML"; then
    echo "==> Adding spark-frost-uniffi to workspace..."
    sed -i '' 's/# *"spark-frost-uniffi"/"spark-frost-uniffi"/' "$WORKSPACE_TOML"
fi

# ── 3. Install Rust targets on the workspace's active toolchain ─────
BUILD_DIR="$SPARK_DIR/signer"
CRATE="spark-frost-uniffi"
echo "==> Installing Rust targets..."
(cd "$BUILD_DIR" && "$RUSTUP" target add \
    aarch64-apple-ios \
    aarch64-apple-ios-sim \
    x86_64-apple-ios \
    aarch64-apple-darwin \
    x86_64-apple-darwin)

# ── 3b. Generate Swift UniFFI bindings and FFI header ───────────────
STAGING="/tmp/spark_frostFFI_staging"
rm -rf "$STAGING"
mkdir -p "$STAGING/uniffi-swift"

echo "==> Generating Swift UniFFI bindings..."
(cd "$BUILD_DIR" && "$CARGO" run --release -p "$CRATE" --bin uniffi-bindgen -- generate \
    "$BUILD_DIR/$CRATE/src/spark_frost.udl" \
    --language swift \
    --out-dir "$STAGING/uniffi-swift")

python3 - "$STAGING/uniffi-swift/spark_frost.swift" "$SWIFT_BINDINGS_OUT" <<'PYEOF'
import pathlib, sys
src = pathlib.Path(sys.argv[1]).read_text()
if "// swiftlint:disable all" not in src:
    src = src.replace("import Foundation\n", "// swiftlint:disable all\nimport Foundation\n", 1)
src = src.replace(
    "\nprivate var initializationResult: InitializationResult = {",
    "\nnonisolated(unsafe) private var initializationResult: InitializationResult = {",
    1,
)
pathlib.Path(sys.argv[2]).write_text(src)
PYEOF

# ── 4. Build for all platforms ──────────────────────────────────────
# Remap local home, cargo/rustup, and source directories so shipped static
# libraries do not embed the builder's username or local checkout path and
# produce reproducible paths across machines.
CARGO_HOME_RESOLVED="${CARGO_HOME:-$HOME/.cargo}"
RUSTUP_HOME_RESOLVED="${RUSTUP_HOME:-$HOME/.rustup}"
SPARK_DIR_REAL="$(cd "$SPARK_DIR" && pwd -P)"
# rustc and clang/gcc match remap prefixes in reverse order (last match wins): broadest ($HOME) first, most specific last.
REMAP_RUSTFLAGS="--remap-path-prefix=${HOME}=/home/builder --remap-path-prefix=${CARGO_HOME_RESOLVED}=/cargo --remap-path-prefix=${RUSTUP_HOME_RESOLVED}=/rustup --remap-path-prefix=${SPARK_DIR}=/build/spark --remap-path-prefix=${SPARK_DIR_REAL}=/build/spark"
REMAP_CFLAGS="-ffile-prefix-map=${HOME}=/home/builder -ffile-prefix-map=${CARGO_HOME_RESOLVED}=/cargo -ffile-prefix-map=${SPARK_DIR}=/build/spark -ffile-prefix-map=${SPARK_DIR_REAL}=/build/spark"

build_target() {
    local target="$1"
    local env_key="$2"
    local env_val="$3"
    echo "==> Building $target ($env_key=$env_val)..."
    env "$env_key=$env_val" \
        CARGO_INCREMENTAL=0 \
        RUSTFLAGS="${RUSTFLAGS:+${RUSTFLAGS} }${REMAP_RUSTFLAGS}" \
        CFLAGS="${CFLAGS:+${CFLAGS} }${REMAP_CFLAGS}" \
        "$CARGO" build \
        --manifest-path "$BUILD_DIR/Cargo.toml" \
        --release -p "$CRATE" --target "$target"
}

# iOS device
build_target aarch64-apple-ios          IPHONEOS_DEPLOYMENT_TARGET "$MIN_IOS"

# iOS simulator (arm64 + x86_64)
build_target aarch64-apple-ios-sim      IPHONEOS_DEPLOYMENT_TARGET "$MIN_IOS"
build_target x86_64-apple-ios           IPHONEOS_DEPLOYMENT_TARGET "$MIN_IOS"

# macOS (arm64 + x86_64)
build_target aarch64-apple-darwin       MACOSX_DEPLOYMENT_TARGET "$MIN_MACOS"
build_target x86_64-apple-darwin        MACOSX_DEPLOYMENT_TARGET "$MIN_MACOS"

# ── 5. Locate built static libraries ───────────────────────────────
TARGET_DIR="$SPARK_DIR/signer/target"
LIB_IOS="$TARGET_DIR/aarch64-apple-ios/release/libspark_frost.a"
LIB_SIM_ARM="$TARGET_DIR/aarch64-apple-ios-sim/release/libspark_frost.a"
LIB_SIM_X86="$TARGET_DIR/x86_64-apple-ios/release/libspark_frost.a"
LIB_MAC_ARM="$TARGET_DIR/aarch64-apple-darwin/release/libspark_frost.a"
LIB_MAC_X86="$TARGET_DIR/x86_64-apple-darwin/release/libspark_frost.a"

for lib in "$LIB_IOS" "$LIB_SIM_ARM" "$LIB_SIM_X86" "$LIB_MAC_ARM" "$LIB_MAC_X86"; do
    if [ ! -f "$lib" ]; then
        echo "ERROR: Expected library not found: $lib"
        exit 1
    fi
done

# ── 6. Create fat libraries ────────────────────────────────────────
echo "==> Creating fat simulator library..."
lipo -create "$LIB_SIM_ARM" "$LIB_SIM_X86" -output "$STAGING/libspark_frost_sim.a"

echo "==> Creating fat macOS library..."
lipo -create "$LIB_MAC_ARM" "$LIB_MAC_X86" -output "$STAGING/libspark_frost_macos.a"

# ── 7. Prepare static-library slices ───────────────────────────────
# spark_frost is a Rust *static* library (libspark_frost.a), so we ship a
# static-library xcframework — NOT a .framework wrapper. A static archive
# wrapped as a .framework gets embedded into the app's Frameworks/ folder
# and is then validated as if it were a dynamic framework: its frozen
# MinimumOSVersion can't be re-targeted by Xcode, so raising the app's
# deployment target above it fails App Store validation (ITMS-90208).
# A static-library xcframework is linked into the app binary and never
# embedded, so that check never applies and any app deployment target works.

# Shared headers dir + a (non-framework) module map so `import spark_frostFFI`
# resolves. Uses the freshly generated spark_frostFFI.h from uniffi-bindgen.
HEADERS="$STAGING/Headers"
mkdir -p "$HEADERS"
cp "$STAGING/uniffi-swift/spark_frostFFI.h" "$HEADERS/spark_frostFFI.h"
cat > "$HEADERS/spark_frostFFI-umbrella.h" << 'UMBRELLA'
// This is the "umbrella header" for our combined Rust code library.
// It needs to import all of the individual headers.

#import "spark_frostFFI.h"
UMBRELLA
cat > "$HEADERS/module.modulemap" << 'MODMAP'
module spark_frostFFI {
  umbrella header "spark_frostFFI-umbrella.h"

  export *
  module * { export * }
}
MODMAP

# Each slice needs the archive under a uniform name in its own directory.
mkdir -p "$STAGING/ios-arm64" "$STAGING/ios-sim" "$STAGING/macos"
cp "$LIB_IOS"                        "$STAGING/ios-arm64/libspark_frostFFI.a"
cp "$STAGING/libspark_frost_sim.a"   "$STAGING/ios-sim/libspark_frostFFI.a"
cp "$STAGING/libspark_frost_macos.a" "$STAGING/macos/libspark_frostFFI.a"

# ── 8. Create xcframework ──────────────────────────────────────────
echo "==> Creating static-library xcframework..."
rm -rf "$STAGING/spark_frostFFI.xcframework"
xcodebuild -create-xcframework \
    -library "$STAGING/ios-arm64/libspark_frostFFI.a" -headers "$HEADERS" \
    -library "$STAGING/ios-sim/libspark_frostFFI.a"   -headers "$HEADERS" \
    -library "$STAGING/macos/libspark_frostFFI.a"     -headers "$HEADERS" \
    -output "$STAGING/spark_frostFFI.xcframework"

# ── 9. Replace existing xcframework ────────────────────────────────
echo "==> Replacing $XCFW_DIR..."
rm -rf "$XCFW_DIR"
mv "$STAGING/spark_frostFFI.xcframework" "$XCFW_DIR"

# ── 10. Verify ──────────────────────────────────────────────────────
echo ""
echo "==> Verifying static-library xcframework..."
LIB="$XCFW_DIR/ios-arm64/libspark_frostFFI.a"
file "$LIB"
echo "    minos (must be <= the consuming app's deployment target):"
otool -l "$LIB" 2>/dev/null | awk '/LC_BUILD_VERSION/{c=4} c&&c--{print} /minos/{exit}' || true
for slice in ios-arm64 ios-arm64_x86_64-simulator macos-arm64_x86_64; do
    if strings "$XCFW_DIR/$slice/libspark_frostFFI.a" | grep -E "($HOME|/Users/|antigravity|scratch/)" | head -n 1 | grep -q .; then
        echo "ERROR: Found builder or checkout path embedded in $slice/libspark_frostFFI.a" >&2
        strings "$XCFW_DIR/$slice/libspark_frostFFI.a" | grep -E "($HOME|/Users/|antigravity|scratch/)" | head -n 5 >&2
        exit 1
    fi
done
echo "    host path check: clean (no host/checkout paths embedded)"

echo ""
echo "==> Done! xcframework rebuilt at:"
echo "    $XCFW_DIR"
