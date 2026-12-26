#!/bin/bash
# Build, test and verify FolderLens directly on the Mac, from a checkout of this repository.
# (scripts/mac.ps1 does the same from Windows over SSH.)
#
#   scripts/local.sh build [debug|release]      Build FolderLens.app into the work directory
#   scripts/local.sh test                       Run the package tests
#   scripts/local.sh fixtures <mode>            Generate fixtures/<mode> (colors, 2000, tiny-100000, ...)
#   scripts/local.sh verify <scenario> [args]   Run one verification scenario in the real app
#   scripts/local.sh verify-all                 Run every scenario, creating missing fixtures
#   scripts/local.sh soak [minutes]            Release 稳定性验证，默认 30 分钟
#   scripts/local.sh package                   构建并核验 DMG
#   scripts/local.sh install [directory]       安装 Release，默认 /Applications
#   scripts/local.sh benchmark [scan|viewer]    Million-row catalog or viewer decode/draw measurement (release)
#   scripts/local.sh benchmark thumbs <edge> <files...>  Grid thumbnail vs full decode, per file (release)
#   scripts/local.sh run [app args...]          Launch the built app
#   scripts/local.sh stop                       Quit the app started from the work directory
#
# Everything generated lives in the work directory ($FOLDERLENS_WORK, default
# ~/build/FolderLens-mac): build cache, FolderLens.app, fixtures, evidence, temporary data.
# It is disposable. Only instances started from that directory are ever stopped.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${FOLDERLENS_WORK:-$HOME/build/FolderLens-mac}"
APP="$WORK/FolderLens.app"
PATTERN="^$WORK/FolderLens[.]app/Contents/MacOS/FolderLens( |\$)"
mkdir -p "$WORK/tmp" "$WORK/evidence" "$WORK/fixtures"

export TMPDIR="$WORK/tmp/"
export FOLDERLENS_TEST_TMP="$WORK/tmp"

stop_app() { pkill -f "$PATTERN" && sleep 1 || true; }

default_root() {
    case "$1" in
        reading|markdown) echo reading ;;
        advanced) echo media ;;
        grouping) echo anchor ;;
        media-scroll) echo media-scroll ;;
        media|playback|finder|inspector|fullscreen-folders) echo media ;;
        # 旧 viewer-large 是纯色图，不能验证原图块位置。单独生成新版，保留旧目录供离线场景使用。
        viewer-large) echo viewer-large-blocks ;;
        image-switch) echo switch-jpg ;;
        grid-bench) echo switch-camera ;;
        parity|filmstrip|viewer|viewer-memory|fsevents) echo viewer ;;
        raw-grid|raw-baseline|raw-view|raw-probe) echo raw-samples ;;
        restart|collections|stars) echo colors ;;
        browse-preview) echo colors ;;
        browse-many) echo 2000 ;;
        scan-large|switch-root) echo tiny-100000 ;;
        scan-anchor) echo anchor ;;
        scan-photos) echo photos ;;
        permission) echo permission ;;
        navigation) echo navigation ;;
        query-mixed) echo mixed ;;
        details-scan) echo tiny-100000 ;;
        *) echo "" ;;
    esac
}

media_fixtures() (
    set -e
    local dir="$WORK/fixtures/media" many="$WORK/fixtures/media-scroll"
    mkdir -p "$dir" "$many"
    cd "$dir"
    encode() { /opt/homebrew/bin/ffmpeg -nostdin -hide_banner -loglevel error -y "$@"; }
    local blocks="color=red:s=320x180:r=24,drawbox=160:0:160:90:lime:t=fill,drawbox=0:90:160:90:blue:t=fill,drawbox=160:90:160:90:yellow:t=fill"
    local sound="$WORK/cache/fixture-music.f32"
    mkdir -p "$WORK/cache"
    swift "$REPO/scripts/fixture-music.swift" "$sound"
    local music=(-f f32le -ar 48000 -ac 1 -i "$sound")
    encode -f lavfi -i "$blocks" "${music[@]}" -t 8 -c:v libx264 -preset ultrafast -c:a aac 01-video.mp4
    encode -f lavfi -i "$blocks" -frames:v 1 02-image.png
    encode -f lavfi -i "$blocks" -t 4 -c:v libx265 -x265-params log-level=error -tag:v hvc1 .hevc.mov
    encode -display_rotation 90 -i .hevc.mov -c copy 03-rotate.mov
    encode -f lavfi -i "$blocks,setsar=3/2" -t 4 -c:v libx264 04-wide.mp4
    encode -f lavfi -i "$blocks,hflip" -frames:v 1 .cover.jpg
    encode -i 01-video.mp4 -i .cover.jpg -map 0 -map 1 -c copy -disposition:v:1 attached_pic 05-art.mp4
    encode -i 01-video.mp4 -vn -c:a copy 06-audio.m4a
    encode "${music[@]}" -i .cover.jpg -map 0:a -map 1:v -c:a libmp3lame -c:v copy -id3v2_version 3 -disposition:v attached_pic 07-art.mp3
    encode -i 06-audio.m4a -c copy 08-audio.aac
    encode "${music[@]}" 09-audio.flac
    encode "${music[@]}" 10-audio.wav
    encode -i 01-video.mp4 -c copy 11-unsupported.mkv
    printf 'invalid movie container' > 12-broken.mp4
    encode -f lavfi -i "$blocks" -t 0.5 -c:v libx264 13-short.mp4
    encode -f lavfi -i "$blocks" -r 8 -t 600 -c:v libx264 -g 64 -keyint_min 64 -sc_threshold 0 -crf 30 14-long.mp4
    encode -i 06-audio.m4a -c copy 15-audio.mp4
    encode -f lavfi -i "$blocks,hflip" -t 4 -c:v libx264 .alternate.mp4
    for i in $(seq 1 500); do
        if (( i % 2 )); then cp -cf .alternate.mp4 "$many/$i.mp4"
        else cp -cf 01-video.mp4 "$many/$i.mp4"; fi
    done
    touch "$many/.alternating-gop-v2" "$dir/.music-v1"
)

# 切图基准用真实相机照片（raw-samples 里的 JPG/ARW 对）以 APFS 克隆铺成 12 张 JPG 的文件夹
# 和 12 对 ARW+JPG 的相机文件夹，按文件名排序时与相机存储卡里的顺序一致。
switch_fixtures() (
    set -e
    local src="$WORK/fixtures/raw-samples" jpg="$WORK/fixtures/switch-jpg" camera="$WORK/fixtures/switch-camera"
    [ -d "$src" ] || { echo "缺少 raw-samples"; exit 1; }
    mkdir -p "$jpg" "$camera"
    local n=0 f name
    for _ in 1 2 3; do
        for f in "$src"/*.JPG; do
            n=$((n+1)); name="$(printf 'DSC%05d' "$n")"
            cp -cf "$f" "$jpg/$name.JPG"
            cp -cf "$f" "$camera/$name.JPG"
            cp -cf "${f%.JPG}.ARW" "$camera/$name.ARW"
        done
    done
)

fixtures() {
    local mode="$1"
    if [[ "$mode" = media || "$mode" = media-scroll ]]; then
        media_fixtures
        return
    fi
    [[ "$mode" =~ ^(reading|viewer-large|viewer-large-blocks|viewer|colors|mixed|navigation|permission|anchor|photos|tiny-(10000|100000)|[1-9][0-9]*)$ ]] || { echo "unknown fixture mode $mode"; exit 2; }
    (cd "$REPO" && swift run --disable-automatic-resolution --scratch-path "$WORK/.build" FolderLensFixtures "$WORK/fixtures/$mode" "${mode%-blocks}" 2>&1 | grep -v '^\[')
}

verify() {
    local scenario="$1"; shift
    [[ "$scenario" =~ ^[a-z-]+$ ]] || { echo "invalid scenario"; exit 2; }
    local args=("$@")
    if [[ " ${args[*]-} " != *" --root "* ]]; then
        local mode; mode="$(default_root "$scenario")"
        if [[ "$mode" = viewer-large-blocks && ! -d "$WORK/fixtures/$mode" ]]; then fixtures "$mode" || return 1; fi
        [ -n "$mode" ] && args+=(--root "fixtures/$mode")
    fi
    # fixtures/<mode> means the fixture folder in the work directory.
    local i
    for i in ${args[@]+"${!args[@]}"}; do
        [[ "${args[$i]}" == fixtures/* ]] && args[$i]="$WORK/${args[$i]}"
    done
    if [[ "$scenario" = inspector || "$scenario" = fullscreen-folders || "$scenario" = media || "$scenario" = media-scroll || "$scenario" = finder || "$scenario" = playback || "$scenario" = soak || "$scenario" = slow-fs || "$scenario" = offline-stress ]]; then
        if [[ ! -f "$WORK/fixtures/media-scroll/.alternating-gop-v2" || ! -f "$WORK/fixtures/media/.music-v1" ]]; then media_fixtures || return 1; fi
    fi
    if [[ ( "$scenario" = image-switch || "$scenario" = grid-bench ) && ! -d "$WORK/fixtures/switch-camera" ]]; then switch_fixtures || return 1; fi
    if [[ "$scenario" = offline-stress || "$scenario" = slow-fs || "$scenario" = soak ]]; then
        for fixture in viewer viewer-large reading media 2000; do
            if [ ! -d "$WORK/fixtures/$fixture" ]; then fixtures "$fixture" || return 1; fi
        done
    fi
    local config=debug limit=180
    if [[ "$scenario" = soak ]]; then
        [[ -d "$WORK/fixtures/raw-samples" ]] || { echo "缺少 raw-samples"; return 1; }
        limit=$((60 * ${minutes:-30} + 180))
        config=release
    fi
    if [[ "$scenario" = image-switch ]]; then limit=600; fi
    if [[ "$scenario" = image-switch || "$scenario" = grid-bench || "$scenario" = raw-grid || "$scenario" = raw-baseline || "$scenario" = group-million || "$scenario" = reading || "$scenario" = scale-million || "$scenario" = media-scroll || "$scenario" = text-cards ]]; then config=release; fi
    bash "$REPO/scripts/build-app.sh" "$REPO" "$WORK" "$config" || return 1
    stop_app
    local out="$WORK/evidence/$(date +%Y%m%d-%H%M%S)-$scenario"
    mkdir -p "$out"
    local data phase
    data="$(mktemp -d "$WORK/tmp/verify-XXXXXXXX")" || return 1
    if [ "$scenario" = corrupt ]; then printf 'FolderLens damaged fixture' > "$data/user.sqlite"; fi
    local phases="main"
    if [ "$scenario" = restart ]; then phases="seed deep folder missing denied stale main"; fi
    if [[ "$scenario" = exfat || "$scenario" = exfat-weak ]]; then phases="seed main"; fi
    local final="$out"
    for phase in $phases; do
        out="$final"
        if [ "$phase" != main ]; then out="$final/$phase"; mkdir -p "$out"; fi
        local launch=(-n)
        if [ "$scenario" = soak ]; then launch+=(-g); fi
        open "${launch[@]}" "$APP" --args --verify "$scenario" --out "$out" --data-dir "$data" --phase "$phase" ${args[@]+"${args[@]}"}
        sleep 2
        for _ in $(seq 1 "$limit"); do pgrep -f "$PATTERN" >/dev/null || break; sleep 1; done
        local completion="clean exit"
        if pgrep -f "$PATTERN" >/dev/null; then
            completion="timed out, app killed"; pkill -f "$PATTERN" || true
        elif [ -n "$(find "$data" -name 'FolderLensRuntime-*' -print -quit 2>/dev/null)" ]; then
            completion="runtime directory left after exit"
        fi
        ls -l "$out"
        [ -f "$out/result.json" ] && cat "$out/result.json" || echo "no result.json"
        echo "evidence=$out"
        echo "$completion"
        if [ "$completion" != "clean exit" ] || ! grep -q '^  "status" : "PASS"' "$out/result.json" 2>/dev/null; then
            echo "验证失败，诊断目录 $data"
            return 1
        fi
    done
    if [[ "$data" == "$WORK/tmp/verify-"* ]] && ! mount | grep -Fq " on $data/"; then
        rm -rf "$data"
    fi
}

command="${1:-}"; shift || true
case "$command" in
    package)
        if [[ $# == 0 ]]; then
            bash "$REPO/scripts/build-app.sh" "$REPO" "$WORK" release
        elif [[ $# == 1 && "$1" == --reuse-release ]]; then
            # 保留验收时的签名和二进制，不重新编译或重签。
            (cd "$APP/Contents" && shasum -a 256 -c "$WORK/cache/release.sha256")
        else
            echo "用法：package [--reuse-release]"
            exit 2
        fi
        bash "$REPO/scripts/package.sh" "$WORK" ;;
    install)
        [[ $# -le 1 && "${1-/Applications}" == /* ]] || { echo "用法：install [目标目录绝对路径]"; exit 2; }
        bash "$REPO/scripts/build-app.sh" "$REPO" "$WORK" release
        swift "$REPO/scripts/install.swift" "$APP" "${1-/Applications}"
        if [[ "${1-/Applications}" == /Applications ]]; then
            open -n -W /Applications/FolderLens.app --args --setup-access
        fi ;;
    build) bash "$REPO/scripts/build-app.sh" "$REPO" "$WORK" "${1:-debug}" ;;
    test) cd "$REPO" && swift test --disable-automatic-resolution --scratch-path "$WORK/.build" 2>&1 | grep -v '^\[' ;;
    fixtures) fixtures "${1:?fixture mode}" ;;
    soak)
        minutes="${1-30}"
        [[ $# -le 1 && "$minutes" =~ ^[1-9][0-9]{0,3}$ ]] || { echo "用法：soak [分钟，1–9999]"; exit 2; }
        verify soak --minutes "$minutes" ;;
    verify) verify "${1:?scenario}" "${@:2}" ;;
    verify-all)
        failed=0; summary=""
        for scenario in launch directory-mode fullscreen-folders inspector parity browse-preview browse-many scan-large scan-anchor switch-root permission scan-photos navigation query-mixed details-scan scale-million filmstrip viewer viewer-large viewer-memory fsevents raw-probe raw-baseline raw-grid raw-view motion file-edits restart identity offline exfat exfat-weak corrupt collections stars saved-view media playback media-scroll finder reading markdown text-cards advanced grouping group-million offline-stress slow-fs; do
            mode="$(default_root "$scenario")"
            if [ -n "$mode" ] && [ ! -d "$WORK/fixtures/$mode" ]; then
                if [ "$mode" = raw-samples ]; then echo "缺少真实 ARW 样本 $WORK/fixtures/$mode"; failed=1; continue; fi
                fixtures "$mode"
            fi
            if verify "$scenario"; then summary+="$scenario PASS"$'\n'; else summary+="$scenario FAIL"$'\n'; failed=1; fi
        done
        printf '\n%s' "$summary"
        exit $failed ;;
    benchmark)
        if [ "${1:-}" = viewer ]; then
            # 查看器切图各环节耗时（不开窗口）：真实相机照片和查看器夹具。
            cd "$REPO" && swift run --disable-automatic-resolution -c release --scratch-path "$WORK/.build" FolderLensBench viewer \
                "$WORK"/fixtures/raw-samples/* "$WORK"/fixtures/viewer/*
            exit
        fi
        if [ "${1:-}" = thumbs ]; then
            # 网格缩略图和整张解码逐个文件对照（不开窗口）：local.sh benchmark thumbs <边长> <文件...>
            shift
            cd "$REPO" && swift run --disable-automatic-resolution -c release --scratch-path "$WORK/.build" FolderLensBench thumbs "$@"
            exit
        fi
        option=""; [ "${1:-}" = scan ] && option="--scan-only"
        cd "$REPO" && swift run --disable-automatic-resolution -c release --scratch-path "$WORK/.build" FolderLensBench "$WORK/tmp" "$WORK/fixtures/tiny-100000" $option ;;
    run) stop_app; open -n "$APP" --args "$@" ;;
    stop) stop_app ;;
    *) sed -n '2,15p' "$0"; exit 2 ;;
esac
