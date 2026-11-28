#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
mode="${1:-run}"
case "$mode" in
    run|--build|--debug|--logs|--telemetry|--verify) ;;
    *) echo "Usage: $0 [--build|--debug|--logs|--telemetry|--verify]" >&2; exit 2 ;;
esac

core="vendor/mailflare-core"
if [[ ! -f "$core/Cargo.toml" ]]; then
    git submodule update --init -- "$core"
fi
if ! command -v cargo >/dev/null && command -v rustup >/dev/null; then
    export PATH="$(dirname "$(rustup which cargo)"):$PATH"
fi

# Build the native slice for this Mac. The upstream helper also builds iOS.
(
    cd "$core"
    export MACOSX_DEPLOYMENT_TARGET=14.0
    export CARGO_PROFILE_DEV_DEBUG=0 CARGO_PROFILE_DEV_STRIP=none CARGO_PROFILE_DEV_INCREMENTAL=false
    export CARGO_TARGET_DIR="$PWD/target"
    cargo build --locked --lib --bin uniffi-bindgen
    library=target/debug/libmailflare_core.a
    framework=build/MailflareCoreFFI.xcframework
    if [[ ! -f "$framework/Info.plist" || "$library" -nt "$framework/Info.plist" ]]; then
        mkdir -p build
        scratch="$(mktemp -d "$PWD/build/macos.XXXXXX")"
        trap 'rm -rf "$scratch"' EXIT
        target/debug/uniffi-bindgen generate --library target/debug/libmailflare_core.dylib \
            --language swift --out-dir "$scratch/bindings" --no-format
        mkdir "$scratch/headers"
        cp "$scratch/bindings/mailflare_coreFFI.h" "$scratch/headers/"
        cp "$scratch/bindings/mailflare_coreFFI.modulemap" "$scratch/headers/module.modulemap"
        xcodebuild -create-xcframework -library "$PWD/$library" -headers "$scratch/headers" \
            -output "$scratch/MailflareCoreFFI.xcframework"
        rm -rf "$framework"
        mv "$scratch/MailflareCoreFFI.xcframework" "$framework"
    fi
)

app="$PWD/DerivedData/Build/Products/Debug/Sentlu.app"
xcodebuild -project Mailflare.xcodeproj -scheme Mailflare -configuration Debug \
    -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath DerivedData build
[[ "$mode" != --build ]] || exit 0

# Stop only this project's build before reopening it.
ps -axo pid=,comm= | while read -r pid executable; do
    if [[ "$executable" == "$app/Contents/MacOS/Sentlu" ]]; then
        kill "$pid"
    fi
done
case "$mode" in
    --debug) exec lldb -- "$app/Contents/MacOS/Sentlu" ;;
esac
/usr/bin/open -n "$app"
case "$mode" in
    --logs) exec /usr/bin/log stream --info --style compact --predicate 'process == "Sentlu"' ;;
    --telemetry) exec /usr/bin/log stream --info --style compact --predicate 'subsystem == "com.sentlu.macos"' ;;
    --verify) sleep 1; pgrep -x Sentlu >/dev/null ;;
esac
