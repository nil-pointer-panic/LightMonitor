#!/bin/zsh
set -eu
cd -- "${0:A:h}/.."
scratch=$(mktemp -d "${TMPDIR:-/tmp}/lightmonitor-sign.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
target="arm64-apple-macos$(plutil -extract LSMinimumSystemVersion raw -o - Info.plist)"
xcrun swiftc -target "$target" -O UpdateSignature.swift scripts/UpdateSigning.swift -o "$scratch/signer"
"$scratch/signer" "$@"
