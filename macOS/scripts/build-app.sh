#!/bin/bash
# Builds FolderLens.app from the Swift package. Runs on the Mac.
# Usage: build-app.sh <source-dir> <work-dir> [debug|release]
set -euo pipefail

SRC="$1"
WORK="$2"
CONFIG="${3:-debug}"
LOG="$WORK/build.log"

cd "$SRC"
EXTRA=()
if [[ "${FOLDERLENS_PUBLIC_BUILD:-0}" == 1 ]]; then
    EXTRA=(-debug-info-format none -Xswiftc -file-prefix-map -Xswiftc "$SRC=/src/macOS"
           -Xswiftc -file-prefix-map -Xswiftc "$WORK=/build"
           -Xswiftc -file-prefix-map -Xswiftc "$HOME=/builder" -Xcc "-ffile-prefix-map=$HOME=/builder")
fi
if ! swift build --disable-automatic-resolution -c "$CONFIG" --scratch-path "$WORK/.build" --product FolderLens "${EXTRA[@]}" >"$LOG" 2>&1; then
    # Print only the diagnostics, not the compiler command lines.
    grep -E '(error|warning):' -A6 "$LOG" | grep -v -E '^(Failed frontend command|/Applications/Xcode)' | head -120
    echo "build failed (full log: $LOG)"
    exit 1
fi
grep -E 'warning:' "$LOG" | sort -u | head -40 || true
BIN_DIR="$(swift build --disable-automatic-resolution -c "$CONFIG" --scratch-path "$WORK/.build" --show-bin-path)"
test -x "$BIN_DIR/FolderLens"

APP="$WORK/FolderLens.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/FolderLens" "$APP/Contents/MacOS/FolderLens"
cp "$SRC/App/Info.plist" "$APP/Contents/Info.plist"
icon="$WORK/cache/FolderLens.icns"
mkdir -p "$WORK/cache"
if [[ ! -s "$icon" || "$SRC/scripts/icon.swift" -nt "$icon" ]]; then
    iconset="$WORK/tmp/FolderLens.iconset"
    swift "$SRC/scripts/icon.swift" "$iconset"
    iconutil -c icns "$iconset" -o "$icon"
fi
cp "$icon" "$APP/Contents/Resources/"
cp "$SRC/App/GRDB-LICENSE.txt" "$APP/Contents/Resources/"
if [[ "${FOLDERLENS_PUBLIC_BUILD:-0}" == 1 ]]; then
    xcrun strip -S -x "$APP/Contents/MacOS/FolderLens"
fi
identity="${FOLDERLENS_SIGN_IDENTITY:-}"
if [[ -z "$identity" ]]; then
    # 钥匙串里有开发证书就用它，签名固定后更新不会丢失系统授权
    identity=$(security find-identity -v -p codesigning 2>/dev/null \
        | awk '/"(Apple Development|Developer ID Application|Mac Developer):/ {print $2; exit}')
    identity="${identity:--}"
fi
if [[ "$identity" == "-" ]]; then echo "ad-hoc，每次构建 TCC 授权会失效"; fi
codesign --force --sign "$identity" --timestamp=none "$APP"
codesign --verify --deep --strict "$APP"
if [[ "$CONFIG" == release ]]; then
    (cd "$APP/Contents" && shasum -a 256 MacOS/FolderLens Info.plist Resources/FolderLens.icns Resources/GRDB-LICENSE.txt) > "$WORK/cache/release.sha256"
fi
echo "app=$APP config=$CONFIG"
