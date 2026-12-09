#!/usr/bin/env bash
#
# Build the MonoplanCoreFFI XCFramework + Swift bindings from the
# `monoplan-ffi` Rust crate. This is the single source of the two build
# outputs the SwiftPM package (`apple/MonoplanCore`) consumes:
#
#   apple/MonoplanCore/MonoplanCoreFFI.xcframework          (static libs + headers)
#   apple/MonoplanCore/Sources/MonoplanCore/Generated/*.swift  (uniffi bindings)
#
# Both are gitignored; this script is how you (re)produce them. Run from
# anywhere: `bun run build:apple` or `apple/build-xcframework.sh`.
#
# Usage: apple/build-xcframework.sh [sim]
#
# The slices are macOS and iOS device. `sim` adds the iOS simulator
# slice, which only a simulator run or a SwiftUI preview of the iOS app
# links; it is a third again of the build, so it is opt-in. A later run
# without `sim` drops the slice again.
#
# See spec/swift-ffi-plan.md (Milestone 2) and apple/README.md.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

CRATE=monoplan-ffi
STATICLIB=libmonoplan_ffi.a
DYLIB=libmonoplan_ffi.dylib

PKG_DIR="$ROOT/apple/MonoplanCore"
XCFRAMEWORK="$PKG_DIR/MonoplanCoreFFI.xcframework"
GEN_SWIFT_DIR="$PKG_DIR/Sources/MonoplanCore/Generated"

# macOS host first: its release cdylib is what uniffi library-mode bindgen
# reads metadata from.
HOST_TARGET=aarch64-apple-darwin
TARGETS=("$HOST_TARGET" aarch64-apple-ios)
for arg in "$@"; do
  case "$arg" in
    sim) TARGETS+=(aarch64-apple-ios-sim) ;;
    *) echo "usage: $0 [sim]" >&2; exit 2 ;;
  esac
done

# `xcodebuild -create-xcframework` needs full Xcode, not just the Command
# Line Tools. Respect an already-selected Xcode; otherwise fall back to
# /Applications/Xcode.app without requiring `sudo xcode-select`.
if ! xcodebuild -version >/dev/null 2>&1; then
  if [ -d /Applications/Xcode.app ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
  else
    echo "error: -create-xcframework needs full Xcode (found only Command Line Tools)." >&2
    echo "       Install Xcode, or run: sudo xcode-select -s /Applications/Xcode.app" >&2
    exit 1
  fi
fi

echo ">> rustup targets"
for t in "${TARGETS[@]}"; do
  rustup target add "$t" >/dev/null
done

# Minimum OS versions, matching `apple/MonoplanCore/Package.swift`. rustc
# and the C toolchain (aws-lc-sys, reqwest's TLS backend since 0.13)
# both read these; without them rustc links the iOS slices against iOS
# 10 and the link fails on `___chkstk_darwin`, which aws-lc's objects
# need and older runtimes lack.
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"
export IPHONEOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-17.0}"

# Don't strip the release build. Cargo's release default (`strip =
# "debuginfo"`) also strips the proc-macro dylibs it builds for the host,
# and on macOS 27.2 with rustc 1.96 dyld refuses to load the result
# ("mis-aligned LINKEDIT string pool"), which rustc then reports as
# `error[E0463]: can't find crate for uniffi_internal_macros` while
# compiling `uniffi_pipeline` (seen 2026-11-03). Nothing we ship is
# affected: the static libs carry no strip step of their own and the
# app's own build decides what to strip. Honour an explicit override.
export CARGO_PROFILE_RELEASE_STRIP="${CARGO_PROFILE_RELEASE_STRIP:-none}"

echo ">> building staticlib (release) for ${#TARGETS[@]} targets"
for t in "${TARGETS[@]}"; do
  echo "   - $t"
  cargo build -p "$CRATE" --release --target "$t"
done

# Generate the Swift bindings once, in library mode, from the host cdylib.
GEN_TMP="$(mktemp -d)"
HEADERS_TMP="$(mktemp -d)"
trap 'rm -rf "$GEN_TMP" "$HEADERS_TMP"' EXIT

echo ">> generating Swift bindings"
cargo run -q -p "$CRATE" --bin uniffi-bindgen -- \
  generate \
  --library "target/$HOST_TARGET/release/$DYLIB" \
  --language swift \
  --out-dir "$GEN_TMP"

# Library mode emits one `<namespace>.swift`, `<namespace>FFI.h` and
# `<namespace>FFI.modulemap` per crate that carries uniffi metadata:
# `monoplan_ffi` (the exports) and `monoplan_cli` (the row types its
# `api` module defines, spec/swift-bindings-plan.md). XCFramework header
# dirs want one modulemap named `module.modulemap`, so the per-crate
# ones are concatenated; the module *names* inside are unchanged, so
# each generated `.swift`'s `import <namespace>FFI` still resolves. All
# slices share the generated headers.
echo ">> assembling headers"
cp "$GEN_TMP"/*FFI.h "$HEADERS_TMP/"
cat "$GEN_TMP"/*FFI.modulemap > "$HEADERS_TMP/module.modulemap"

echo ">> creating xcframework"
rm -rf "$XCFRAMEWORK"
xcargs=()
for t in "${TARGETS[@]}"; do
  xcargs+=(-library "target/$t/release/$STATICLIB" -headers "$HEADERS_TMP")
done
xcodebuild -create-xcframework "${xcargs[@]}" -output "$XCFRAMEWORK"

echo ">> installing generated bindings"
rm -rf "$GEN_SWIFT_DIR"
mkdir -p "$GEN_SWIFT_DIR"
cp "$GEN_TMP"/*.swift "$GEN_SWIFT_DIR/"

echo "done:"
echo "  $XCFRAMEWORK"
for f in "$GEN_SWIFT_DIR"/*.swift; do
  echo "  $f"
done
