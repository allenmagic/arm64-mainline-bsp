#!/usr/bin/env bash
# 编译 .dtso 并用 fdtoverlay 静态合成为单一 .dtb。
#
# 用法:
#   apply-dtso.sh --base <base.dtb> --output <out.dtb> [--overlay <file.dtso> ...]
#
# 行为:
#   - 没有 overlay 时直接复制 base；
#   - 每个 overlay 用 dtc -@ 编译成 .dtbo；
#   - 最后调用 fdtoverlay 一次性合成。
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
info()  { echo -e "${GREEN}[INFO]${NC} $*" >&2; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*" >&2; }
fatal() { echo -e "${RED}[FATAL]${NC} $*" >&2; exit 1; }

usage() {
    sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'
    exit "${1:-0}"
}

BASE=""
OUT=""
OVERLAYS=()

while [ $# -gt 0 ]; do
    case "$1" in
        --base)    BASE="$2"; shift 2 ;;
        --output)  OUT="$2"; shift 2 ;;
        --overlay) OVERLAYS+=("$2"); shift 2 ;;
        -h|--help) usage 0 ;;
        *)         fatal "未知参数: $1" ;;
    esac
done

[ -n "$BASE" ] || fatal "缺少 --base"
[ -n "$OUT" ] || fatal "缺少 --output"
[ -f "$BASE" ] || fatal "base DTB 不存在: $BASE"
command -v dtc >/dev/null || fatal "未找到 dtc（device-tree-compiler）"
command -v fdtoverlay >/dev/null || fatal "未找到 fdtoverlay（device-tree-compiler）"

mkdir -p "$(dirname "$OUT")"

if [ ${#OVERLAYS[@]} -eq 0 ]; then
    info "没有 overlay，直接复制 base"
    cp "$BASE" "$OUT"
    exit 0
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

DTBOS=()
for i in "${!OVERLAYS[@]}"; do
    overlay="${OVERLAYS[$i]}"
    [ -f "$overlay" ] || fatal "overlay 不存在: $overlay"
    dtbo="$WORK/$(printf '%03d' "$i").dtbo"
    info "编译 overlay: $overlay"
    dtc -@ -I dts -O dtb -o "$dtbo" "$overlay"
    DTBOS+=("$dtbo")
done

info "fdtoverlay 合成 ${#DTBOS[@]} 个 overlay"
fdtoverlay -i "$BASE" -o "$OUT" "${DTBOS[@]}"
info "输出: $OUT"
