#!/usr/bin/env bash
# 6 级内核配置合并骨架。
#
# 用法:
#   merge-kconfig.sh --kernel-src DIR --out FILE [--base defconfig] \
#                    --fragment FILE [--fragment FILE ...]
#
# 说明:
#   - --base 可以是内核源码中的 defconfig 目标（默认 defconfig），也可以是 .config 文件；
#   - 片段按传入顺序合并；
#   - TODO: 当前仅调用内核自带 merge_config.sh，尚未实现跨板卡 =y 升格保护，
#     也未实现“SoC/board/series 层先减后加”的完整语义。
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
info()  { echo -e "${GREEN}[INFO]${NC} $*" >&2; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*" >&2; }
fatal() { echo -e "${RED}[FATAL]${NC} $*" >&2; exit 1; }

usage() {
    sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'
    exit "${1:-0}"
}

KERNEL_SRC=""
OUT=""
BASE="defconfig"
FRAGMENTS=()

while [ $# -gt 0 ]; do
    case "$1" in
        --kernel-src) KERNEL_SRC="$2"; shift 2 ;;
        --out)        OUT="$2"; shift 2 ;;
        --base)       BASE="$2"; shift 2 ;;
        --fragment)   FRAGMENTS+=("$2"); shift 2 ;;
        -h|--help)    usage 0 ;;
        *)            fatal "未知参数: $1" ;;
    esac
done

[ -n "$KERNEL_SRC" ] || fatal "缺少 --kernel-src"
[ -n "$OUT" ] || fatal "缺少 --out"
[ -d "$KERNEL_SRC" ] || fatal "内核源码目录不存在: $KERNEL_SRC"

ARCH="${ARCH:-arm64}"
CROSS_COMPILE="${CROSS_COMPILE:-aarch64-linux-gnu-}"
export ARCH CROSS_COMPILE

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

if [ -f "$BASE" ]; then
    cp "$BASE" "$WORK/.config"
else
    info "生成基线配置: make $BASE"
    make -C "$KERNEL_SRC" "$BASE" >/dev/null
    cp "$KERNEL_SRC/.config" "$WORK/.config"
fi

if [ ${#FRAGMENTS[@]} -gt 0 ]; then
    for fragment in "${FRAGMENTS[@]}"; do
        [ -f "$fragment" ] || fatal "片段不存在: $fragment"
    done
    info "合并 ${#FRAGMENTS[@]} 个片段"
    # merge_config.sh 默认在当前目录读写 .config；-m 只合并、不调用 make。
    ( cd "$WORK" && "$KERNEL_SRC/scripts/kconfig/merge_config.sh" -m .config "${FRAGMENTS[@]}" )
fi

info "执行 olddefconfig"
KCONFIG_CONFIG="$WORK/.config" make -C "$KERNEL_SRC" olddefconfig >/dev/null
mkdir -p "$(dirname "$OUT")"
cp "$WORK/.config" "$OUT"

warn "TODO: =y 升格保护与跨板卡 union 尚未实现（见 docs/architecture.md §3.3）"
info "输出: $OUT"
