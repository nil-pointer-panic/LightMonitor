#!/bin/zsh
set -eu
cd -- "${0:A:h}/.."
scratch=$(mktemp -d "${TMPDIR:-/tmp}/lightmonitor-sign.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
xcrun swiftc -O UpdateSignature.swift scripts/UpdateSigning.swift -o "$scratch/signer"
"$scratch/signer" "$@"
