#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
scratch="$(mktemp -d "${TMPDIR:-/tmp}/daypick-dotnet.XXXXXXXX")"
trap 'rm -rf -- "$scratch"' EXIT
base64 -D -i tests/Fixtures/legacy-backup.base64 -o "$scratch/input.enc"
export DAYPICK_TEST_PASSPHRASE="$(uuidgen)"
(
  export HOME="$scratch" CFFIXED_USER_HOME="$scratch"
  swift_home="$(xcrun swift -e 'import Foundation; print(FileManager.default.homeDirectoryForCurrentUser.path)')"
  [[ "$swift_home" -ef "$scratch" ]] || exit 1
  xcrun swift macos/SignUpdate.swift init > "$scratch/public.txt"
  xcrun swift macos/SignUpdate.swift "$scratch/input.enc" "$(cat "$scratch/public.txt")"
)
export DAYPICK_TEST_PUBLIC="$(cat "$scratch/public.txt")"
dotnet run --project windows/Native/Tests -- "$scratch/input.enc" "$scratch/output.enc"
dotnet build windows/Native/Sign
HOME="$scratch" CFFIXED_USER_HOME="$scratch" dotnet windows/Native/Sign/bin/Debug/net10.0/Sign.dll "$scratch/output.enc" "$DAYPICK_TEST_PUBLIC"
xcrun swiftc -swift-version 5 -D DAYPICK_TEST macos/Core/*.swift macos/Native/Vault.swift macos/Git.swift \
  windows/Native/Tests/ReadNative.swift -o "$scratch/check"
"$scratch/check" "$scratch/output.enc"
