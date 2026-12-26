#!/bin/zsh
set -eu
cd -- "${0:A:h}"
destination=${1:-"$PWD/build/LightMonitor.app"}
mode=${2:-native}
case "$mode" in
    native) archs=("$(uname -m)") ;;
    universal) archs=(arm64 x86_64) ;;
    *) echo "Usage: $0 [destination.app] [native|universal]" >&2; exit 2 ;;
esac

scratch=$(mktemp -d "${TMPDIR:-/tmp}/lightmonitor.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
mkdir -p "$destination/Contents/MacOS"

sdk_version=$(xcrun --sdk macosx --show-sdk-version)
swift_flags=()
if [[ ${sdk_version%%.*} -ge 26 ]]; then
    swift_flags+=(-D LIGHTMONITOR_LIQUID_GLASS)
fi

for arch in "${archs[@]}"; do
    work="$scratch/$arch"
    mkdir -p "$work"
    target="$arch-apple-macos14.0"
    xcrun clang -target "$target" -O2 -c Metrics.c -o "$work/Metrics.o"
    xcrun swiftc -O "${swift_flags[@]}" -target "$target" -module-cache-path "$work/cache" -import-objc-header Metrics.h -framework IOKit -framework CoreFoundation Sampling.swift AppTraffic.swift PanelLayout.swift MenuSpeed.swift Disk.swift Uninstall.swift UpdateSignature.swift UpdateInstaller.swift Updates.swift PanelAppearance.swift PanelExtras.swift Panel.swift StatusPanel.swift main.swift "$work/Metrics.o" -o "$work/LightMonitor"
done

executable="$destination/Contents/MacOS/LightMonitor"
if [[ "$mode" == universal ]]; then
    xcrun lipo -create "$scratch/arm64/LightMonitor" "$scratch/x86_64/LightMonitor" -output "$executable"
    xcrun lipo "$executable" -verify_arch arm64 x86_64
else
    cp "$scratch/${archs[1]}/LightMonitor" "$executable"
fi

cp Info.plist "$destination/Contents/Info.plist"
mkdir -p "$destination/Contents/Resources"
cp Resources/AppIcon.icns "$destination/Contents/Resources/AppIcon.icns"
if [[ -f UpdatePublicKey.txt ]]; then
    cp UpdatePublicKey.txt "$destination/Contents/Resources/UpdatePublicKey.txt"
else
    rm -f "$destination/Contents/Resources/UpdatePublicKey.txt"
fi
/usr/bin/codesign --force --sign - "$destination"
/usr/bin/codesign --verify --strict "$destination"
