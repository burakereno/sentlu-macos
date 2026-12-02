#!/usr/bin/env bash
# Build a Finder installer for the signed app. Release signing and notarization run afterwards.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
app="${1:-$root/.build/Sentlu.app}"
output="${2:-$root/.build/Sentlu.dmg}"
name="Sentlu.app"
volume="Sentlu"
width=760 height=610 icon=128
app_x=245 apps_x=515 icon_y=300

[[ -d "$app" && "$(basename "$app")" == "$name" ]] || { echo "Expected a built Sentlu.app at $app" >&2; exit 1; }
[[ "$output" == *.dmg ]] || { echo "The output path must end in .dmg" >&2; exit 1; }
mkdir -p "$(dirname "$output")"
work="$(mktemp -d /tmp/sentlu-dmg.XXXXXXXX)"
mount="$work/$volume"
mounted=false
cleanup() {
    if [[ "$mounted" == true ]]; then
        hdiutil detach "$mount" -quiet || hdiutil detach "$mount" -quiet -force || return
    fi
    rm -rf "$work"
}
trap cleanup EXIT
mkdir -p "$mount" "$work/stage/.background"
/usr/bin/ditto "$app" "$work/stage/$name"
ln -s /Applications "$work/stage/Applications"

cat > "$work/background.swift" <<'SWIFT'
import AppKit
import Foundation

let width = Int(CommandLine.arguments[2])!
let height = Int(CommandLine.arguments[3])!
let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                              bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                              bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)!
let bounds = NSRect(x: 0, y: 0, width: width, height: height)
NSColor(srgbRed: 0.965, green: 0.976, blue: 1, alpha: 1).setFill()
bounds.fill()
let paragraph = NSMutableParagraphStyle()
paragraph.alignment = .center
func center(_ text: String, y: CGFloat, size: CGFloat, weight: NSFont.Weight, color: NSColor) {
    let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color, .paragraphStyle: paragraph
    ]
    NSString(string: text).draw(in: NSRect(x: 0, y: y, width: bounds.width, height: size * 1.6), withAttributes: attrs)
}
let blue = NSColor(srgbRed: 0.14, green: 0.35, blue: 0.82, alpha: 1)
center("Install Sentlu", y: 450, size: 36, weight: .semibold,
       color: NSColor(srgbRed: 0.1, green: 0.15, blue: 0.23, alpha: 1))
center("Drag Sentlu to Applications.", y: 154, size: 19, weight: .medium,
       color: NSColor(srgbRed: 0.22, green: 0.29, blue: 0.42, alpha: 1))

let arrow = NSBezierPath()
let middle = bounds.midX
let y = bounds.height - CGFloat(Int(CommandLine.arguments[4])!)
arrow.lineWidth = 2.5
arrow.lineCapStyle = .round
arrow.lineJoinStyle = .round
arrow.move(to: NSPoint(x: middle - 17, y: y))
arrow.line(to: NSPoint(x: middle + 17, y: y))
arrow.move(to: NSPoint(x: middle + 8, y: y + 9))
arrow.line(to: NSPoint(x: middle + 17, y: y))
arrow.line(to: NSPoint(x: middle + 8, y: y - 9))
blue.setStroke()
arrow.stroke()
NSGraphicsContext.restoreGraphicsState()
try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
SWIFT
xcrun --sdk macosx swift "$work/background.swift" "$work/stage/.background/background.png" "$width" "$height" "$icon_y"

hdiutil create -volname "$volume" -fs HFS+ -format UDRW -srcfolder "$work/stage" "$work/install.dmg" -quiet
hdiutil attach "$work/install.dmg" -readwrite -noverify -noautoopen -nobrowse -mountpoint "$mount" -quiet
mounted=true

layout_with_finder() {
    osascript - "$mount" "$name" "$width" "$height" "$icon" "$app_x" "$apps_x" "$icon_y" <<'APPLESCRIPT' || return 1
on run argv
    set folderAlias to POSIX file (item 1 of argv) as alias
    set appName to item 2 of argv
    set x2 to 100 + (item 3 of argv as integer)
    set y2 to 100 + (item 4 of argv as integer)
    set iconSize to item 5 of argv as integer
    set appX to item 6 of argv as integer
    set appsX to item 7 of argv as integer
    set iconY to item 8 of argv as integer
    with timeout of 12 seconds
        tell application "Finder"
            open folderAlias
            delay 1
            set win to container window of folderAlias
            set current view of win to icon view
            set toolbar visible of win to false
            set statusbar visible of win to false
            set bounds of win to {100, 100, x2, y2}
            set opts to icon view options of win
            set arrangement of opts to not arranged
            set icon size of opts to iconSize
            set label position of opts to bottom
            set background picture of opts to file ".background:background.png" of folderAlias
            set position of item appName of folderAlias to {appX, iconY}
            set position of item "Applications" of folderAlias to {appsX, iconY}
            update folderAlias without registering applications
            delay 1
            if (position of item appName of folderAlias) is not {appX, iconY} then error "Unexpected app icon position."
            if (position of item "Applications" of folderAlias) is not {appsX, iconY} then error "Unexpected Applications icon position."
            close win
        end tell
    end timeout
end run
APPLESCRIPT
    for _ in {1..8}; do
        if LC_ALL=C grep -aq backgroundImageAlias "$mount/.DS_Store" 2>/dev/null; then return 0; fi
        sleep 1
    done
    return 1
}

# CI has no interactive Finder session. Record the same layout and a volume-relative
# background alias using two small pure-Python packages, isolated from the runner.
layout_without_finder() {
    python3 -m venv "$work/venv"
    "$work/venv/bin/python" -m pip --disable-pip-version-check install --quiet --require-hashes --only-binary=:all: -r /dev/stdin <<'REQUIREMENTS'
ds-store==1.3.4 --hash=sha256:6d8ae662921846c96b03c244a92aab19a5b4fb3d9cada118fc83cace9250f049
mac-alias==2.2.4 --hash=sha256:c20f95f75d7f966dd8ea2f84c317d4ff4abee0db9cc8a13b454891c15aa04226
REQUIREMENTS
    xcrun --sdk macosx swift - "$mount/.background/background.png" "$work/background.bookmark" <<'SWIFT'
import Foundation
let image = URL(fileURLWithPath: CommandLine.arguments[1])
let data = try image.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
try data.write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
SWIFT
    "$work/venv/bin/python" - "$mount" "$name" "$width" "$height" "$icon" "$app_x" "$apps_x" "$icon_y" "$work/background.bookmark" <<'PYTHON'
from pathlib import Path
import sys
from ds_store import DSStore, DSStoreEntry
from ds_store.store import codecs
from mac_alias import Alias

# mac_alias derives the HFS path from the mount point reported by statfs.
# Resolve /tmp to /private/tmp so the alias stays inside the disk image.
volume = Path(sys.argv[1]).resolve(strict=True)
name = sys.argv[2]
width, height, icon, app_x, apps_x, y = map(int, sys.argv[3:9])
alias = Alias.for_file(str(volume / ".background/background.png"))
if alias.target.posix_path != b"/.background/background.png":
    raise ValueError("Finder background alias points outside the installer")
picture = alias.to_bytes()
bookmark = Path(sys.argv[9]).read_bytes()
# A split first chunk cannot be decoded as a complete bookmark by ds_store.
codecs.pop(b"pBBk", None)
with DSStore.open(str(volume / ".DS_Store"), "w+") as ds:
    ds["."]["vSrn"] = ("long", 1)
    ds["."]["bwsp"] = {"WindowBounds": f"{{{{100, 100}}, {{{width}, {height}}}}}",
                         "ShowStatusBar": False, "ShowToolbar": False, "ShowSidebar": False,
                         "ContainerShowSidebar": False, "ShowPathbar": False, "ShowTabView": False}
    ds["."]["icvp"] = {"viewOptionsVersion": 1, "backgroundType": 2, "backgroundImageAlias": picture,
                         "backgroundColorRed": 1.0, "backgroundColorGreen": 1.0, "backgroundColorBlue": 1.0,
                         "arrangeBy": "none", "iconSize": float(icon), "textSize": 13.0,
                         "labelOnBottom": True, "showIconPreview": True, "showItemInfo": False,
                         "gridOffsetX": 0.0, "gridOffsetY": 0.0, "gridSpacing": 100.0,
                         "scrollPositionX": 0.0, "scrollPositionY": 0.0}
    # Finder splits the binary bookmark into a pBBk record plus 1500-byte continuation records.
    for i in range(0, len(bookmark), 1500):
        code = b"pBBk" if i == 0 else f"pBB{i // 1500 - 1}".encode("ascii")
        ds.insert(DSStoreEntry(".", code, b"blob", bookmark[i:i + 1500]))
    ds[name]["Iloc"] = (app_x, y)
    ds["Applications"]["Iloc"] = (apps_x, y)
PYTHON
}
if [[ "${CI:-}" == true ]] || ! layout_with_finder; then
    layout_without_finder
fi
[[ -s "$mount/.DS_Store" && "$(readlink "$mount/Applications")" == /Applications ]]
codesign --verify --strict --deep "$mount/$name"
sync
hdiutil detach "$mount" -quiet
mounted=false
hdiutil convert "$work/install.dmg" -format UDZO -imagekey zlib-level=9 -o "$work/final.dmg" -quiet
hdiutil verify "$work/final.dmg" -quiet
hdiutil attach "$work/final.dmg" -readonly -noautoopen -nobrowse -mountpoint "$mount" -quiet
mounted=true
if ! LC_ALL=C grep -aq backgroundImageAlias "$mount/.DS_Store"; then
    echo "Finder layout did not persist in the compressed disk image." >&2
    exit 1
fi
hdiutil detach "$mount" -quiet
mounted=false
mv -f "$work/final.dmg" "$output"
echo "Created $output"
