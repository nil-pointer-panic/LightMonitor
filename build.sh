#!/bin/zsh
set -eu
cd -- "${0:A:h}"
buildLabel=""
case "${1:-}" in
    --development) buildLabel="开发版"; shift ;;
    --test)        buildLabel="测试版"; shift ;;
esac
destination=${1:-"$PWD/build/LightMonitor.app"}
if (( $# > 1 )) || [[ "$destination" != *.app ]]; then
    echo "Usage: $0 [--development|--test] [destination.app]" >&2
    exit 2
fi

# Apple M 系列。固定目标架构，避免受启动终端的架构影响。
target="arm64-apple-macos$(plutil -extract LSMinimumSystemVersion raw -o - Info.plist)"

scratch=$(mktemp -d "${TMPDIR:-/tmp}/lightmonitor.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
mkdir -p "$destination/Contents/MacOS"

xcrun clang -target "$target" -O2 -c Metrics.c -o "$scratch/Metrics.o"
xcrun swiftc -O -target "$target" -module-cache-path "$scratch/cache" \
    -import-objc-header Metrics.h -lsqlite3 -framework IOKit -framework CoreFoundation \
    DeviceReadings.swift LinkDetails.swift DeviceModel.swift Sampling.swift AppTraffic.swift Records.swift History.swift HistoryStore.swift PanelLayout.swift MenuSpeed.swift Disk.swift AppInventory.swift Uninstall.swift UpdateSignature.swift \
    UpdateInstaller.swift Updates.swift PanelAppearance.swift PanelExtras.swift ResiduePanel.swift RecordsView.swift HistoryView.swift DeviceView.swift Panel.swift \
    StatusPanel.swift main.swift "$scratch/Metrics.o" -o "$scratch/LightMonitor"

if [[ "$(xcrun lipo -archs "$scratch/LightMonitor")" != arm64 ]]; then
    echo "LightMonitor requires an arm64-only executable." >&2
    exit 1
fi
mv "$scratch/LightMonitor" "$destination/Contents/MacOS/LightMonitor"

cp Info.plist "$destination/Contents/Info.plist"
if [[ -n "$buildLabel" ]]; then
    # Keep the numeric version used for updates separate from the panel label.
    plutil -insert LightMonitorBuildLabel -string "$buildLabel" "$destination/Contents/Info.plist"
fi
mkdir -p "$destination/Contents/Resources"
cp Resources/AppIcon.icns "$destination/Contents/Resources/AppIcon.icns"
if [[ -f UpdatePublicKey.txt ]]; then
    cp UpdatePublicKey.txt "$destination/Contents/Resources/UpdatePublicKey.txt"
else
    rm -f "$destination/Contents/Resources/UpdatePublicKey.txt"
fi
/usr/bin/codesign --force --sign - "$destination"
/usr/bin/codesign --verify --strict "$destination"
