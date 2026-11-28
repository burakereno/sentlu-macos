#!/usr/bin/env bash
# Called by the app build scripts while they hold the shared build lock.
set -euo pipefail
cd "$(dirname "$0")/../build/sentlu-core"
mode="${1:-debug}"
case "$mode" in
    debug|test-mail|test-core|release) ;;
    *) echo "Unknown core build mode: $mode" >&2; exit 2 ;;
esac

if ! command -v cargo >/dev/null && command -v rustup >/dev/null; then
    cargo_bin="$(rustup which cargo)"
    PATH="$(dirname "$cargo_bin"):$PATH"
fi
export MACOSX_DEPLOYMENT_TARGET=14.0
export CARGO_TARGET_DIR="$PWD/../../vendor/mailflare-core/target"
export CARGO_PROFILE_DEV_DEBUG=0 CARGO_PROFILE_DEV_STRIP=none CARGO_PROFILE_DEV_INCREMENTAL=false

if [[ "$mode" == test-core ]]; then
    export CARGO_PROFILE_TEST_DEBUG=0 CARGO_PROFILE_TEST_STRIP=none CARGO_PROFILE_TEST_INCREMENTAL=false
    cargo test --locked --all-targets
    exit 0
fi

if [[ "$mode" == release ]]; then
    mkdir -p "$CARGO_TARGET_DIR"
    CARGO_TARGET_DIR="$(cd "$CARGO_TARGET_DIR" && pwd -P)"
    # Strip the final Xcode product. Stripping Rust proc macros can make their
    # Mach-O LINKEDIT unreadable to dyld while Cargo is still compiling.
    export CARGO_PROFILE_RELEASE_DEBUG=0 CARGO_PROFILE_RELEASE_STRIP=none
    case "$(rustc -vV | awk '/^host:/ {print $2}')" in
        aarch64-apple-darwin) other=x86_64-apple-darwin ;;
        x86_64-apple-darwin) other=aarch64-apple-darwin ;;
        *) echo "Build the macOS release with a native macOS Rust toolchain." >&2; exit 1 ;;
    esac
    if ! rustup target list --installed | grep -Fxq "$other"; then
        rustup target add "$other"
    fi
    cargo build --locked --release --lib --bin uniffi-bindgen
    cargo build --locked --release --lib --target "$other"
    products="$CARGO_TARGET_DIR/release"
    other_library="$CARGO_TARGET_DIR/$other/release/libmailflare_core.a"
    profile=release-universal
else
    cargo build --locked --lib --bin uniffi-bindgen
    if [[ "$mode" == test-mail ]]; then cargo build --locked --example actions; fi
    products="$CARGO_TARGET_DIR/debug"
    profile="debug-$(uname -m)"
fi

library="$products/libmailflare_core.a"
framework=build/MailflareCoreFFI.xcframework
bindings=swift/Sources/MailflareCore/mailflare_core.swift
stamp=build/.sentlu-ffi-profile
if [[ -f "$bindings" && -f "$framework/Info.plist" && -f "$stamp" && "$(cat "$stamp")" == "$profile" &&
      ! "$library" -nt "$stamp" && ! .sentlu-source -nt "$stamp" ]]; then
    if [[ "$mode" != release || ! "$other_library" -nt "$stamp" ]]; then exit 0; fi
fi

mkdir -p build
scratch="$(mktemp -d "$PWD/build/macos.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
"$products/uniffi-bindgen" generate --library "$products/libmailflare_core.dylib" \
    --language swift --out-dir "$scratch/bindings" --no-format
mkdir "$scratch/headers"
cp "$scratch/bindings/mailflare_coreFFI.h" "$scratch/headers/"
cp "$scratch/bindings/mailflare_coreFFI.modulemap" "$scratch/headers/module.modulemap"
if [[ "$mode" == release ]]; then
    xcrun lipo -create "$library" "$other_library" -output "$scratch/libmailflare_core.a"
    library="$scratch/libmailflare_core.a"
    for arch in arm64 x86_64; do xcrun lipo "$library" -verify_arch "$arch"; done
fi
xcodebuild -create-xcframework -library "$library" -headers "$scratch/headers" \
    -output "$scratch/MailflareCoreFFI.xcframework"
if [[ -d "$framework" ]]; then mv "$framework" "$scratch/previous.xcframework"; fi
mv "$scratch/MailflareCoreFFI.xcframework" "$framework"
cp "$scratch/bindings/mailflare_core.swift" "$bindings"
printf '%s\n' "$profile" > "$stamp"
