#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
mode="${1:-run}"
case "$mode" in
    run|--build|--test-core|--test-mail|--debug|--logs|--telemetry|--verify) ;;
    *) echo "Usage: $0 [--build|--test-core|--test-mail|--debug|--logs|--telemetry|--verify]" >&2; exit 2 ;;
esac

# Rust bindings, the xcframework and Xcode's DerivedData must advance together.
mkdir -p build
exec 9>>build/.sentlu-build.lock
/usr/bin/lockf 9
./script/prepare_core.sh --locked 9>&-
case "$mode" in
    --test-core) ./script/build_core.sh test-core 9>&- ;;
    --test-mail) ./script/build_core.sh test-mail 9>&- ;;
    *) ./script/build_core.sh debug 9>&- ;;
esac

[[ "$mode" != --test-core ]] || exit 0

app="$PWD/DerivedData/Build/Products/Debug/Sentlu.app"
xcodebuild -project Mailflare.xcodeproj -scheme Mailflare -configuration Debug \
    -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath DerivedData build 9>&-
[[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIconName' "$app/Contents/Info.plist")" == AppIcon-Dev ]] || {
    echo "Debug build is missing the DEV icon." >&2; exit 1
}
if [[ "$mode" == --test-mail ]]; then
    workspace="${SENTLU_WORKSPACE_DIR:-$PWD/../sentlu-workspace}"
    [[ -f "$workspace/tests/mail-roundtrip.test.mjs" ]] || { echo "Set SENTLU_WORKSPACE_DIR to your Sentlu Workspace checkout." >&2; exit 1; }
    probe_dir="$(mktemp -d)"
    trap 'rm -rf "$probe_dir"' EXIT
    SENTLU_COMPOSER_BINARY="$(python3 tests/build_probe.py tests/Composer.swift "$probe_dir")"
    export SENTLU_COMPOSER_BINARY
    export SENTLU_NATIVE_ACTIONS_BINARY="$PWD/vendor/mailflare-core/target/debug/examples/actions"
    exec 9>&-
    (cd "$workspace" && node --test tests/mail-roundtrip.test.mjs)
    exit 0
fi
exec 9>&-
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
