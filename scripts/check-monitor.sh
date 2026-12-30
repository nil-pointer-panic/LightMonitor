#!/bin/zsh
set -eu
cd -- "$(dirname "$0")/.."
target="arm64-apple-macos$(plutil -extract LSMinimumSystemVersion raw -o - Info.plist)"
mkdir -p work/checks
xcrun clang -target "$target" -c Metrics.c -o work/checks/Metrics.o
xcrun swiftc -target "$target" -module-cache-path work/checks/cache -import-objc-header Metrics.h -lsqlite3 -framework IOKit \
    DeviceReadings.swift LinkDetails.swift DeviceModel.swift Sampling.swift AppTraffic.swift Records.swift History.swift HistoryStore.swift PanelLayout.swift MenuSpeed.swift Disk.swift AppInventory.swift Uninstall.swift \
    scripts/CheckMonitor.swift scripts/CheckPersistentHistory.swift scripts/CheckDevice.swift scripts/CheckUninstall.swift work/checks/Metrics.o -o work/checks/monitor
work/checks/monitor

xcrun swiftc -target "$target" -module-cache-path work/checks/cache \
    UpdateSignature.swift UpdateInstaller.swift Updates.swift scripts/CheckReleaseLookup.swift -o work/checks/lookup
work/checks/lookup
