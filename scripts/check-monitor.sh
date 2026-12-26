#!/bin/zsh
set -eu
cd -- "$(dirname "$0")/.."
target="arm64-apple-macos14.0"
mkdir -p work/checks
xcrun clang -target "$target" -c Metrics.c -o work/checks/Metrics.o
xcrun swiftc -target "$target" -module-cache-path work/checks/cache -import-objc-header Metrics.h -framework IOKit \
    Sampling.swift AppTraffic.swift PanelLayout.swift MenuSpeed.swift Disk.swift Uninstall.swift scripts/CheckMonitor.swift work/checks/Metrics.o -o work/checks/monitor
work/checks/monitor
