#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export MACOSX_DEPLOYMENT_TARGET=14.0
out=dist/macos
architectures=("$(uname -m)")
if [[ "${1:-}" == "--app-only" ]]; then
  out="${2:?Missing app output directory}"
elif [[ "${DAYPICK_UNIVERSAL:-0}" == 1 ]]; then
  out="$out/installer"
  architectures=(arm64 x86_64)
fi
app="$out/Daypick.app"
mkdir -p "$out"
work="$(mktemp -d "${TMPDIR:-/tmp}/daypick-build.XXXXXXXX")"
bundle="$work/Daypick.app/Contents"
resources="$bundle/Resources"
mkdir -p "$bundle/MacOS" "$resources" "$bundle/Helpers"
cp -R macos/Resources/*.lproj "$resources/"
cp macos/Info.plist "$bundle/"
if [[ -n "${DAYPICK_GITHUB_CLIENT_ID:-}" ]]; then
  [[ "$DAYPICK_GITHUB_CLIENT_ID" =~ ^[A-Za-z0-9]{12,32}$ ]] || { echo "Invalid GitHub OAuth Client ID" >&2; exit 1; }
  plutil -replace DaypickGitHubClientID -string "$DAYPICK_GITHUB_CLIENT_ID" "$bundle/Info.plist"
fi
if [[ -n "${DAYPICK_VERSION:-}${DAYPICK_BUILD:-}" ]]; then
  python3 macos/package_version.py "$bundle/Info.plist" "${DAYPICK_VERSION:-}" "${DAYPICK_BUILD:-}" >/dev/null
fi
build_executable() {
  local output="$1" arch
  shift
  local slices=()
  for arch in "${architectures[@]}"; do
    local slice="$work/$(basename "$output")-$arch"
    xcrun swiftc -swift-version 5 -O -target "$arch-apple-macos14.0" "$@" -o "$slice"
    slices+=("$slice")
  done
  if [[ "${#slices[@]}" == 1 ]]; then
    mv "${slices[0]}" "$output"
  else
    xcrun lipo -create "${slices[@]}" -output "$output"
  fi
}
build_executable "$bundle/Helpers/DaypickInstaller" -D DAYPICK_INSTALLER macos/Core/Localization.swift macos/Updates/Version.swift macos/Updates/Install.swift macos/Installer/main.swift
codesign --force --sign - "$bundle/Helpers/DaypickInstaller"
icons="$work/Daypick.iconset"
mkdir -p "$icons"
xcrun swift macos/Icon.swift "$icons"
iconutil -c icns "$icons" -o "$resources/Daypick.icns"
build_executable "$bundle/MacOS/Daypick" -parse-as-library macos/main.swift macos/LanguageMenu.swift macos/Updates/*.swift macos/Core/*.swift macos/WorkspaceStorage.swift macos/Git.swift macos/Native/*.swift
codesign --force --sign - "$work/Daypick.app"
bash macos/verify-native.sh "$work/Daypick.app"
if [[ "${1:-}" == "--app-only" ]]; then
  [[ ! -e "$app" && ! -L "$app" ]] || { echo "构建目录已有 Daypick.app" >&2; exit 1; }
  mv "$work/Daypick.app" "$app"
  exit 0
fi
if [[ -e "$app" ]]; then mv "$app" "$work/previous.app"; fi
mv "$work/Daypick.app" "$app"
ditto -c -k --keepParent "$app" "$work/Daypick-macOS.zip"
if [[ -e "$out/Daypick-macOS.zip.sig" ]]; then mv "$out/Daypick-macOS.zip.sig" "$work/previous.sig"; fi
mv "$work/Daypick-macOS.zip" "$out/"
echo "Built $app"
