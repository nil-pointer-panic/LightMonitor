#!/bin/bash
set -euo pipefail
source_app="$1"
mode="$2"
preview="preview-staging/LightMonitor Compact Preview.app"
mkdir -p preview-staging preview-dist preview-unpacked preview-captures
ditto "$source_app" "$preview"
plist="$preview/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier local.lightmonitor.menu.compact-preview" "$plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleName LightMonitor Compact Preview" "$plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName LightMonitor Compact Preview" "$plist"
rm -f "$preview/Contents/Resources/UpdatePublicKey.txt"
/usr/bin/codesign --force --sign - "$preview"
/usr/bin/codesign --verify --strict "$preview"
archive="preview-dist/LightMonitor-Compact-Preview-Mac.zip"
ditto -c -k --keepParent "$preview" "$archive"
ditto -x -k "$archive" preview-unpacked
unpacked="preview-unpacked/LightMonitor Compact Preview.app"
/usr/bin/codesign --verify --strict "$unpacked"
test "$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$unpacked/Contents/Info.plist")" = local.lightmonitor.menu.compact-preview
test "$(/usr/libexec/PlistBuddy -c "Print :CFBundleDisplayName" "$unpacked/Contents/Info.plist")" = 'LightMonitor Compact Preview'
test ! -e "$unpacked/Contents/Resources/UpdatePublicKey.txt"
if [[ "$mode" == universal ]]; then
  xcrun lipo "$unpacked/Contents/MacOS/LightMonitor" -verify_arch arm64 x86_64
fi
shasum -a 256 "$archive"
