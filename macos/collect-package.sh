#!/bin/zsh -f
# Run inside package.sh's private build directory on the destination volume.
set -euo pipefail
mode="$1"
root="$2"
out="$3"
plist="$out/Daypick.app/Contents/Info.plist"
version="$(python3 macos/package_version.py "$plist")"
build="$(plutil -extract CFBundleVersion raw "$plist")"
name="Daypick-$version-build$build-universal"
archive=Daypick-macOS.zip
mkdir assets
cp "Daypick-$version-universal.pkg" "assets/$name.pkg"
cp "$out/$archive" "assets/$name.zip"
files=("$name.pkg" "$name.zip")
case "$mode" in
  release)
    folder=releases
    cp "assets/$name.zip" "assets/$archive"
    key="$(plutil -extract DaypickUpdatePublicKey raw macos/Info.plist)"
    xcrun swift macos/SignUpdate.swift "assets/$archive" "$key"
    cmp "assets/$name.zip" "assets/$archive"
    files+=("$archive" "$archive.sig")
    ;;
  local) folder=local ;;
  *) exit 1 ;;
esac
(
  cd assets
  shasum -a 256 "${files[@]}" > "$name.sha256"
  shasum -a 256 -c "$name.sha256"
)

# Publish the whole verified set at once. Preserve even repeated builds of the same version.
zmodload zsh/system
: >> "$root/.collect.lock"
zsystem flock "$root/.collect.lock"
parent="$root/$folder/v$version"
mkdir -p "$parent"
dest="$parent/build$build"
index=1
while [[ -e "$dest" || -L "$dest" ]]; do
  (( ++index ))
  dest="$parent/build$build-$index"
done
mv assets "$dest"
if [[ "$mode" == release ]]; then
  if [[ "$version" == *-beta-* ]]; then print "请将 GitHub Release 标记为 Pre-release。"; fi
  print "发布包已验证。请将以下目录中的 5 个文件一起上传到 GitHub Release v$version。"
else
  print "本地打包完成，共 3 个文件。"
fi
print -r -- "$dest"
if [[ "${DAYPICK_REVEAL_PACKAGE:-0}" == 1 ]]; then
  open "$dest" || print -u2 "请在访达中打开上面的目录。"
fi
