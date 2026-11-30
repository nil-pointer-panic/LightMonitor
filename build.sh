#!/bin/zsh
set -eu
cd -- "${0:A:h}"
destination=${1:-"$PWD/build/轻监控.app"}
scratch=$(mktemp -d "${TMPDIR:-/tmp}/lightmonitor.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
mkdir -p "$destination/Contents/MacOS"
target="$(uname -m)-apple-macos14.0"
xcrun clang -target "$target" -O2 -c Metrics.c -o "$scratch/Metrics.o"
xcrun swiftc -O -target "$target" -module-cache-path "$scratch/cache" -import-objc-header Metrics.h -framework IOKit Sampling.swift MenuSpeed.swift Disk.swift Uninstall.swift Updates.swift Panel.swift StatusPanel.swift main.swift "$scratch/Metrics.o" -o "$destination/Contents/MacOS/LightMonitor"
cp Info.plist "$destination/Contents/Info.plist"
/usr/bin/codesign --force --sign - "$destination"
