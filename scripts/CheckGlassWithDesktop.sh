#!/bin/bash
set -euo pipefail
domain=com.apple.universalaccess
key=reduceTransparency
prior=$(defaults read "$domain" "$key" 2>/dev/null || true)
prior_host=$(defaults -currentHost read "$domain" "$key" 2>/dev/null || true)
cleanup() {
  case "$prior" in
    0) defaults write "$domain" "$key" -bool false;;
    1) defaults write "$domain" "$key" -bool true;;
    *) defaults delete "$domain" "$key" 2>/dev/null || true;;
  esac
  case "$prior_host" in
    0) defaults -currentHost write "$domain" "$key" -bool false;;
    1) defaults -currentHost write "$domain" "$key" -bool true;;
    *) defaults -currentHost delete "$domain" "$key" 2>/dev/null || true;;
  esac
}
trap cleanup EXIT
xcrun swift -e 'import AppKit; print("Runner preference before: \(NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency)")'
defaults write "$domain" "$key" -bool false
defaults -currentHost write "$domain" "$key" -bool false
xcrun swift -e 'import AppKit; print("Runner preference after: \(NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency)")'
xcrun swift scripts/CheckGlassPreview.swift "$1"
