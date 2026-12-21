#!/bin/bash
# Exercise collection and signing without building an app or accessing the release key.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d "${TMPDIR:-/tmp}/daypick-assets.XXXXXXXX")"
trap 'rm -rf -- "$work"' EXIT
mkdir -p "$work/home" "$work/macos" "$work/out/Daypick.app/Contents" "$work/release files"
cp macos/{Info.plist,SignUpdate.swift,collect-package.sh,package_version.py} "$work/macos/"
cd "$work"
export HOME="$work/home" CFFIXED_USER_HOME="$work/home"
unset DAYPICK_REVEAL_PACKAGE
swift_home="$(xcrun swift -e 'import Foundation; print(FileManager.default.homeDirectoryForCurrentUser.path)')"
[[ "$swift_home" -ef "$HOME" ]] || { echo "未隔离测试主目录" >&2; exit 1; }
key="$(xcrun swift macos/SignUpdate.swift init)"
plutil -replace DaypickUpdatePublicKey -string "$key" macos/Info.plist
plist=out/Daypick.app/Contents/Info.plist
cp macos/Info.plist "$plist"
python3 macos/package_version.py "$plist" 1.2.3 7
printf 'installer' > Daypick-1.2.3-universal.pkg
printf 'archive' > out/Daypick-macOS.zip
root="$PWD/release files"
collect() { /bin/zsh -f macos/collect-package.sh "$1" "$root" out; }
check_assets() {
  (
    cd "$1"
    name=Daypick-1.2.3-build7-universal
    test "$(find . -type f | wc -l)" -eq "$2"
    test -s "$name.pkg"
    test -s "$name.zip"
    test "$(wc -l < "$name.sha256")" -eq "$(($2 - 1))"
    shasum -a 256 -c "$name.sha256"
  )
}
collect local
check_assets "$root/local/v1.2.3/build7" 3
collect release
folder="$root/releases/v1.2.3"
check_assets "$folder/build7" 5
cmp out/Daypick-macOS.zip "$folder/build7/Daypick-macOS.zip"
cmp "$folder/build7/Daypick-1.2.3-build7-universal.zip" "$folder/build7/Daypick-macOS.zip"
test "$(wc -c < "$folder/build7/Daypick-macOS.zip.sig")" -eq 64
printf 'rebuilt' > out/Daypick-macOS.zip
collect release
check_assets "$folder/build7" 5
check_assets "$folder/build7-2" 5
cmp out/Daypick-macOS.zip "$folder/build7-2/Daypick-macOS.zip"
version() { python3 macos/package_version.py "$plist" "$@"; }
test "$(version v1.1.0-beta-1)" = 1.1.0-beta-1
test "$(plutil -extract CFBundleShortVersionString raw "$plist")" = 1.1.0
test "$(plutil -extract CFBundleVersion raw "$plist")" = 1
test "$(version 1.1.0-beta 10)" = 1.1.0-beta-10
test "$(version)" = 1.1.0-beta-10
test "$(plutil -extract CFBundleVersion raw "$plist")" = 10
cp "$plist" before.plist
for invalid in 1.1.0-beta-01 1.1.0-beta-0 1.1.0-beta- 1.1.0-beta.2 1.1.0-rc 1.1.0-beta-3/..; do
  if version "$invalid"; then echo "错误地接受了 $invalid" >&2; exit 1; fi
done
if version 1.1.0-beta-3 4; then echo "错误地接受了冲突的构建号" >&2; exit 1; fi
cmp before.plist "$plist"
printf 'beta installer' > Daypick-1.1.0-beta-10-universal.pkg
collect release
beta="$root/releases/v1.1.0-beta-10/build10"
test -s "$beta/Daypick-1.1.0-beta-10-build10-universal.pkg"
test "$(wc -c < "$beta/Daypick-macOS.zip.sig")" -eq 64
test "$(version 1.1.0)" = 1.1.0
test "$(plutil -extract CFBundleVersion raw "$plist")" = 10
test "$(version 1.2.3 7)" = 1.2.3
plutil -replace DaypickUpdatePublicKey -string mismatch macos/Info.plist
if collect release; then echo "错误地接受了不匹配的密钥" >&2; exit 1; fi
test ! -e "$folder/build7-3"
echo "打包目录、校验清单、重复构建和签名失败保护通过"
