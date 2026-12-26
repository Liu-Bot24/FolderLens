#!/bin/bash
set -euo pipefail
WORK="$1"
APP="$WORK/FolderLens.app"
codesign --verify --deep --strict --verbose=2 "$APP"
spctl -a -vv "$APP" || echo "spctl 退出码 $?（ad-hoc 签名预期被拒，未公证）"
stage="$(mktemp -d "$WORK/tmp/package-XXXXXXXX")"
contents="$stage/content"
point="$stage/mount"
mkdir "$contents" "$point"
ditto "$APP" "$contents/FolderLens.app"
ln -s /Applications "$contents/Applications"
dmg="$stage/FolderLens.dmg"
hdiutil create -volname FolderLens -fs HFS+ -format UDZO -srcfolder "$contents" "$dmg"
hdiutil attach -readonly -nobrowse -mountpoint "$point" "$dmg"
trap 'hdiutil detach "$point"' EXIT
test -x "$point/FolderLens.app/Contents/MacOS/FolderLens"
test -s "$point/FolderLens.app/Contents/Resources/FolderLens.icns"
test "$(readlink "$point/Applications")" = /Applications
codesign --verify --deep --strict --verbose=2 "$point/FolderLens.app"
diff -qr "$APP" "$point/FolderLens.app"
ls -l "$point"
hdiutil detach "$point"
trap - EXIT
mv -f "$dmg" "$WORK/FolderLens.dmg"
echo "dmg=$WORK/FolderLens.dmg"
