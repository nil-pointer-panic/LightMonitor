#!/bin/zsh
set -eu
cd -- "${0:A:h}"
destination=${1:-"$PWD/build/LightMonitor.app"}
if (( $# > 1 )) || [[ "$destination" != *.app ]]; then
    echo "Usage: $0 [destination.app]" >&2
    exit 2
fi

# Apple M 系列。固定目标架构，避免受启动终端的架构影响。
target="arm64-apple-macos14.0"

scratch=$(mktemp -d "${TMPDIR:-/tmp}/lightmonitor.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
mkdir -p "$destination/Contents/MacOS"

sdk_version=$(xcrun --sdk macosx --show-sdk-version)
swift_flags=()
if [[ ${sdk_version%%.*} -ge 26 ]]; then
    swift_flags+=(-D LIGHTMONITOR_LIQUID_GLASS)
fi

xcrun clang -target "$target" -O2 -c Metrics.c -o "$scratch/Metrics.o"
xcrun swiftc -O "${swift_flags[@]}" -target "$target" -module-cache-path "$scratch/cache" \
    -import-objc-header Metrics.h -framework IOKit -framework CoreFoundation \
    Sampling.swift AppTraffic.swift PanelLayout.swift MenuSpeed.swift Disk.swift Uninstall.swift UpdateSignature.swift \
    UpdateInstaller.swift Updates.swift PanelAppearance.swift PanelExtras.swift Panel.swift \
    StatusPanel.swift main.swift "$scratch/Metrics.o" -o "$scratch/LightMonitor"

if [[ "$(xcrun lipo -archs "$scratch/LightMonitor")" != arm64 ]]; then
    echo "LightMonitor requires an arm64-only executable." >&2
    exit 1
fi
mv "$scratch/LightMonitor" "$destination/Contents/MacOS/LightMonitor"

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
