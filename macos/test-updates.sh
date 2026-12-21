#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
temp="$(mktemp -d "/private/tmp/daypick-update-tests.XXXXXXXX")"
printf 'int main(void) { return 0; }\n' | xcrun clang -x c - -o "$temp/client"
for version in 0.2.1 0.10.0 0.10.0-beta-2 0.10.0-beta-10; do
  app="$temp/$version/Daypick.app"
  mkdir -p "$app/Contents/MacOS"
  cp macos/Info.plist "$app/Contents/Info.plist"
  python3 macos/package_version.py "$app/Contents/Info.plist" "$version"
  cp "$temp/client" "$app/Contents/MacOS/Daypick"
  # A waiting child lets the restart tests exercise a cancelled termination without replacing the host.
  mkdir -p "$app/Contents/Helpers"
  printf '#include <unistd.h>\nint main(void) { sleep(15); return 0; }\n' | xcrun clang -x c - -o "$app/Contents/Helpers/DaypickInstaller"
  codesign --force --sign - "$app/Contents/Helpers/DaypickInstaller"
  codesign --force --sign - "$app"
done
ditto -c -k --keepParent "$temp/0.10.0/Daypick.app" "$temp/update.zip"
ditto -c -k --keepParent "$temp/0.10.0-beta-10/Daypick.app" "$temp/beta.zip"
git init -q "$temp/source"
git -C "$temp/source" -c user.name=Test -c user.email=test@example.invalid commit -q --allow-empty -m fixture
git -C "$temp/source" tag v0.10.0
git -C "$temp/source" tag v1.0.0-beta
git -C "$temp/source" tag v1.0.0-beta-10
xcrun swiftc -swift-version 5 -D DAYPICK_TEST macos/Core/Localization.swift macos/Git.swift macos/Updates/*.swift tests/UpdateTests.swift -o "$temp/updates"
"$temp/updates" "$temp"
