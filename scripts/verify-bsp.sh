#!/usr/bin/env bash
# 校验 BSP 包内容一致性。
#
# 用法:
#   verify-bsp.sh --bsp <board_id>-<kver>[-gcc|-llvm].tar.zst
#   verify-bsp.sh --dir <extracted-artifact-dir>
#
# TODO: 补充模块依赖、固件清单、多板 DTB 清理等检查。
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; NC='\033[0m'
info()  { echo -e "${GREEN}[INFO]${NC} $*" >&2; }
fail()  { echo -e "${RED}[FAIL]${NC} $*" >&2; }

BSP=""
DIR=""

while [ $# -gt 0 ]; do
    case "$1" in
        --bsp) BSP="$2"; shift 2 ;;
        --dir) DIR="$2"; shift 2 ;;
        -h|--help)
            sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) echo "未知参数: $1" >&2; exit 2 ;;
    esac
done

if [ -z "$DIR" ]; then
    [ -n "$BSP" ] || { echo "需要 --bsp 或 --dir" >&2; exit 2; }
    [ -f "$BSP" ] || { echo "BSP 不存在: $BSP" >&2; exit 2; }
    WORK="$(mktemp -d)"
    trap 'rm -rf "$WORK"' EXIT
    case "$BSP" in
        *.tar.zst) tar --zstd -xf "$BSP" -C "$WORK" ;;
        *.tar.xz)  tar -xJf "$BSP" -C "$WORK" ;;
        *.tar.gz)  tar -xzf "$BSP" -C "$WORK" ;;
        *)         echo "不支持的归档格式: $BSP" >&2; exit 2 ;;
    esac
    # 归档既可能直接以 BSP 内容为根，也可能包一层顶层目录。
    if [ -f "$WORK/BOARD_META.env" ]; then
        DIR="$WORK"
    else
        DIR="$(find "$WORK" -maxdepth 1 -mindepth 1 -type d | head -1)"
        DIR="${DIR:-$WORK}"
    fi
fi

[ -d "$DIR" ] || { echo "目录不存在: $DIR" >&2; exit 2; }

FAILURES=0
require_file() {
    if [ ! -e "$1" ]; then
        fail "缺少文件: ${1#"$DIR"/}"
        FAILURES=$((FAILURES + 1))
    fi
}

META="$DIR/BOARD_META.env"
require_file "$META"

if [ -f "$META" ]; then
    # shellcheck disable=SC1090
    . "$META"
    for key in \
        BOARD_ID SOC_VENDOR SOC BOARD_VENDOR KERNEL_SERIES KERNEL_MODE \
        KERNEL_VERSION KERNEL_RELEASE KERNEL_BUILD_ID UBOOT_VERSION DTB_PATH CONSOLE_DEV CONSOLE_BAUD \
        IMAGE_PARTITION_TABLE BOOTLOADER_FILE BOOTLOADER_SEEK_SECTORS \
        FIRST_PART_START_MIB; do
        if [ -z "${!key:-}" ]; then
            fail "BOARD_META.env 缺少: $key"
            FAILURES=$((FAILURES + 1))
        fi
    done

    KREL="${KERNEL_RELEASE:-${KERNEL_VERSION:-unknown}}"
    if [ -n "${KERNEL_BUILD_ID:-}" ]; then
        if [[ ! "${KREL}" =~ -${KERNEL_BUILD_ID}$ ]]; then
            fail "KERNEL_RELEASE 未以 '-${KERNEL_BUILD_ID}' 结尾: ${KREL}"
            FAILURES=$((FAILURES + 1))
        fi
        if [[ ! "${KERNEL_BUILD_ID}" =~ ^[0-9]{8}-[0-9A-Za-z]+$ ]]; then
            fail "KERNEL_BUILD_ID 格式无效: ${KERNEL_BUILD_ID}（期望 YYYYMMDD-<sha8|nogit>）"
            FAILURES=$((FAILURES + 1))
        fi
    fi
    require_file "$DIR/boot/vmlinuz-${KREL}"
    require_file "$DIR/boot/Image"
    require_file "$DIR/boot/config-${KREL}"
    require_file "$DIR/boot/System.map-${KREL}"
    require_file "$DIR/boot/dtbs/${DTB_PATH:-missing.dtb}"
    require_file "$DIR/lib/modules/${KREL}/modules.dep"
    require_file "$DIR/${BOOTLOADER_FILE:-missing}"

    dtb="$DIR/boot/dtbs/${DTB_PATH:-missing.dtb}"
    if [ -f "$dtb" ]; then
        magic="$(od -An -tx1 -N4 "$dtb" | tr -d ' \n')"
        if [ "$magic" != "d00dfeed" ]; then
            fail "DTB magic 不是 FDT: $magic"
            FAILURES=$((FAILURES + 1))
        fi
    fi
fi

if [ "$FAILURES" -ne 0 ]; then
    echo "BSP 校验失败: $FAILURES 项" >&2
    exit 1
fi

info "BSP 校验通过: $DIR"
