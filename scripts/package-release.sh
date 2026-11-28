#!/usr/bin/env bash
# Package the signed .build/Sentlu.app for GitHub. The notary profile must already exist.
set -euo pipefail
cd "$(dirname "$0")/.."
source .github/release-contract.env

: "${APP_VERSION:?Set APP_VERSION to the version of the signed app}"
: "${CODESIGN_IDENTITY:?Set CODESIGN_IDENTITY to the Developer ID Application certificate}"
: "${NOTARY_PROFILE:?Set NOTARY_PROFILE to a notarytool Keychain profile}"

app=".build/$APP_BUNDLE_NAME"
output=".build/release"
mkdir -p "$output"
scratch="$(mktemp -d .build/notarize.XXXXXXXX)"
mount="$PWD/$scratch/mounted"
mounted=false
cleanup() {
    if [[ "$mounted" == true ]]; then hdiutil detach -quiet "$mount" || return; fi
    rm -r "$scratch"
}
trap cleanup EXIT

check_app() {
    local candidate="$1"
    codesign --verify --deep --strict --all-architectures -R="anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$TEAM_IDENTIFIER\" and identifier \"$BUNDLE_IDENTIFIER\"" "$candidate"
    local info="$candidate/Contents/Info.plist"
    [[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$info")" == "$BUNDLE_IDENTIFIER" ]]
    [[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$info")" == "$APP_VERSION" ]]
    [[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleExecutable' "$info")" == "$EXECUTABLE_NAME" ]]
    local arch
    for arch in arm64 x86_64; do
        xcrun lipo "$candidate/Contents/MacOS/$EXECUTABLE_NAME" -verify_arch "$arch"
    done
    local details
    details="$(codesign -dv --verbose=4 "$candidate" 2>&1)"
    [[ "$details" == *"(runtime)"* ]] || { echo "Missing hardened runtime (--options runtime)" >&2; return 1; }
}
notarize() {
    local asset="$1" result="$scratch/notary-result.json"
    local auth=(--keychain-profile "$NOTARY_PROFILE")
    if [[ -n "${NOTARY_KEYCHAIN:-}" ]]; then auth+=(--keychain "$NOTARY_KEYCHAIN"); fi
    if ! xcrun notarytool submit "$asset" "${auth[@]}" --wait --output-format json > "$result" || ! jq -e '.status == "Accepted"' "$result" >/dev/null; then
        local submission
        submission="$(jq -r '.id // empty' "$result" 2>/dev/null || true)"
        if [[ -n "$submission" ]]; then xcrun notarytool log "$submission" "${auth[@]}" || true; fi
        echo "Notarization was not accepted for $asset." >&2
        return 1
    fi
    jq -r '"Accepted by Apple: " + .id' "$result"
}
check_app "$app"
ditto -c -k --keepParent "$app" "$scratch/submission.zip"
notarize "$scratch/submission.zip"
xcrun stapler staple "$app"
xcrun stapler validate "$app"
spctl --assess --type execute --verbose=4 "$app"

# Old and current updaters both consume this ZIP, which must include the stapled ticket.
ditto -c -k --keepParent "$app" "$scratch/$ZIP_ASSET_NAME"
ditto -x -k "$scratch/$ZIP_ASSET_NAME" "$scratch/unpacked"
check_app "$scratch/unpacked/$APP_BUNDLE_NAME"
xcrun stapler validate "$scratch/unpacked/$APP_BUNDLE_NAME"

dmg="$scratch/$DMG_ASSET_NAME"
./scripts/create-dmg.sh "$app" "$dmg"
codesign --force --sign "$CODESIGN_IDENTITY" --timestamp "$dmg"
notarize "$dmg"
xcrun stapler staple "$dmg"
xcrun stapler validate "$dmg"
codesign --verify --strict "$dmg"
[[ "$(codesign -dv --verbose=4 "$dmg" 2>&1 | sed -n 's/^TeamIdentifier=//p')" == "$TEAM_IDENTIFIER" ]]
spctl --assess --type open --context context:primary-signature --verbose=4 "$dmg"
hdiutil verify "$dmg"
mkdir "$mount"
hdiutil attach "$dmg" -nobrowse -readonly -mountpoint "$mount" -quiet
mounted=true
[[ -L "$mount/Applications" && "$(readlink "$mount/Applications")" == "/Applications" ]]
check_app "$mount/$APP_BUNDLE_NAME"
xcrun stapler validate "$mount/$APP_BUNDLE_NAME"
diff -rq "$scratch/unpacked/$APP_BUNDLE_NAME" "$mount/$APP_BUNDLE_NAME"
hdiutil detach -quiet "$mount"
mounted=false

digest="$(shasum -a 256 "$dmg" | awk '{print $1}')"
jq -n --arg version "$APP_VERSION" --arg asset "$DMG_ASSET_NAME" --arg sha256 "$digest" \
    --arg bundleIdentifier "$BUNDLE_IDENTIFIER" --arg teamIdentifier "$TEAM_IDENTIFIER" \
    '{$version, $asset, $sha256, $bundleIdentifier, $teamIdentifier}' > "$scratch/$MANIFEST_ASSET_NAME"
mv "$scratch/$ZIP_ASSET_NAME" "$dmg" "$scratch/$MANIFEST_ASSET_NAME" "$output/"
