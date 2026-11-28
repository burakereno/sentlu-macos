#!/usr/bin/env bash
# Build the Developer ID app consumed by the DMG installer and ZIP updater.
set -euo pipefail
cd "$(dirname "$0")/.."
source .github/release-contract.env
: "${APP_VERSION:?Set the release version, for example 0.1.1}"
: "${APP_BUILD_NUMBER:?Set the numeric release build number}"
: "${CODESIGN_IDENTITY:?Set the Developer ID Application certificate identity}"
[[ "$APP_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$APP_BUILD_NUMBER" =~ ^[1-9][0-9]*$ ]] || {
    echo "Expected a three-part release version and a positive build number." >&2; exit 2;
}

mkdir -p .build build
exec 9>>build/.sentlu-build.lock
/usr/bin/lockf 9
./script/prepare_core.sh --locked 9>&-
./script/build_core.sh release 9>&-
derived="$PWD/.build/ReleaseDerivedData"
xcodebuild -project Mailflare.xcodeproj -scheme Mailflare -configuration Release \
    -destination "generic/platform=macOS" -derivedDataPath "$derived" \
    "ARCHS=arm64 x86_64" ONLY_ACTIVE_ARCH=NO \
    "MARKETING_VERSION=$APP_VERSION" "CURRENT_PROJECT_VERSION=$APP_BUILD_NUMBER" \
    "PRODUCT_BUNDLE_IDENTIFIER=$BUNDLE_IDENTIFIER" "DEVELOPMENT_TEAM=$TEAM_IDENTIFIER" \
    CODE_SIGN_STYLE=Manual "CODE_SIGN_IDENTITY=$CODESIGN_IDENTITY" CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO \
    ENABLE_HARDENED_RUNTIME=YES "OTHER_CODE_SIGN_FLAGS=--timestamp" build 9>&-

app="$derived/Build/Products/Release/$APP_BUNDLE_NAME"
plist="$app/Contents/Info.plist"
check_plist() {
    local actual
    actual="$(/usr/libexec/PlistBuddy -c "Print :$1" "$plist")"
    [[ "$actual" == "$2" ]] || { echo "Unexpected $1 in release app: $actual" >&2; return 1; }
}
check_plist CFBundleIdentifier "$BUNDLE_IDENTIFIER"
check_plist CFBundleExecutable "$EXECUTABLE_NAME"
check_plist CFBundleIconName AppIcon
check_plist CFBundleShortVersionString "$APP_VERSION"
check_plist CFBundleVersion "$APP_BUILD_NUMBER"
codesign --verify --deep --strict --all-architectures --verbose=2 "$app"
# The same Developer ID publisher and hardened runtime are required for both slices.
for arch in arm64 x86_64; do
    xcrun lipo "$app/Contents/MacOS/$EXECUTABLE_NAME" -verify_arch "$arch"
    signing="$(codesign -d --arch "$arch" --verbose=4 "$app" 2>&1)"
    grep -Fxq "TeamIdentifier=$TEAM_IDENTIFIER" <<<"$signing"
    grep -q '^Authority=Developer ID Application:' <<<"$signing"
    grep -Eq '^CodeDirectory .*flags=.*\([^)]*runtime[^)]*\)' <<<"$signing"
    entitlements="$(codesign -d --arch "$arch" --entitlements - --xml "$app" 2>/dev/null)"
    if [[ "$entitlements" == *'<key>com.apple.security.get-task-allow</key>'* ]]; then
        echo "Release app allows debugger attachment on $arch." >&2
        exit 1
    fi
done

stage="$(mktemp -d "$PWD/.build/release-app.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
ditto "$app" "$stage/$APP_BUNDLE_NAME"
if [[ -d ".build/$APP_BUNDLE_NAME" ]]; then mv ".build/$APP_BUNDLE_NAME" "$stage/previous.app"; fi
mv "$stage/$APP_BUNDLE_NAME" ".build/$APP_BUNDLE_NAME"
echo "Signed $APP_BUNDLE_NAME $APP_VERSION ($APP_BUILD_NUMBER) for arm64 and x86_64, team $TEAM_IDENTIFIER."
