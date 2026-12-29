#!/usr/bin/env bash
# 组装标准 BSP 目录并生成 BOARD_META.env。
#
# 用法:
#   package-bsp.sh \
#     --board-dir platforms/rockchip/rk3566/boards/friendlyelec/nanopi-r3s \
#     --kernel-build cache/build/linux-r3s-minimal \
#     --uboot-bin cache/build/uboot-r3s/u-boot-rockchip.bin \
#     --dtb output/r3s-minimal/rk3566-nanopi-r3s.dtb \
#     --mode minimal \
#     [--toolchain gcc|llvm] \
#     [--modules-dir output/r3s-minimal/rootfs] \
#     [--firmware /path/rtl8168h-2.fw:rtl_nic/rtl8168h-2.fw] \
#     [--output output/<board_id>-<mode>-<kver>] \
#     [--tar]
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
info()  { echo -e "${GREEN}[INFO]${NC} $*" >&2; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*" >&2; }
fatal() { echo -e "${RED}[FATAL]${NC} $*" >&2; exit 1; }

usage() {
    sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'
    exit "${1:-0}"
}

BOARD_DIR=""
KERNEL_BUILD=""
UBOOT_BIN=""
DTB=""
MODE=""
TOOLCHAIN=""
MODULES_DIR=""
OUT=""
MAKE_TAR=0
FIRMWARE=()

while [ $# -gt 0 ]; do
    case "$1" in
        --board-dir)   BOARD_DIR="$2"; shift 2 ;;
        --kernel-build) KERNEL_BUILD="$2"; shift 2 ;;
        --uboot-bin)   UBOOT_BIN="$2"; shift 2 ;;
        --dtb)         DTB="$2"; shift 2 ;;
        --mode)        MODE="$2"; shift 2 ;;
        --toolchain)   TOOLCHAIN="$2"; shift 2 ;;
        --modules-dir) MODULES_DIR="$2"; shift 2 ;;
        --firmware)    FIRMWARE+=("$2"); shift 2 ;;
        --output)      OUT="$2"; shift 2 ;;
        --tar)         MAKE_TAR=1; shift ;;
        -h|--help)     usage 0 ;;
        *)             fatal "未知参数: $1" ;;
    esac
done

[ -n "$BOARD_DIR" ] || fatal "缺少 --board-dir"
[ -n "$KERNEL_BUILD" ] || fatal "缺少 --kernel-build"
[ -n "$UBOOT_BIN" ] || fatal "缺少 --uboot-bin"
[ -n "$DTB" ] || fatal "缺少 --dtb"
[ -n "$MODE" ] || fatal "缺少 --mode"
case "$TOOLCHAIN" in
    ""|gcc|llvm) ;;
    *) fatal "--toolchain 只能是 gcc / llvm（当前 '$TOOLCHAIN'）" ;;
esac
[ -f "$BOARD_DIR/board.toml" ] || fatal "board.toml 不存在: $BOARD_DIR"
[ -f "$UBOOT_BIN" ] || fatal "U-Boot 产物不存在: $UBOOT_BIN"
[ -f "$DTB" ] || fatal "DTB 不存在: $DTB"
[ -f "$KERNEL_BUILD/arch/arm64/boot/Image" ] || fatal "Image 不存在: $KERNEL_BUILD"

KERNEL_RELEASE="$(cat "$KERNEL_BUILD/include/config/kernel.release")"
[ -n "$KERNEL_RELEASE" ] || fatal "无法读取 kernel release"

eval "$(python3 - "$BOARD_DIR/board.toml" <<'PY'
import shlex, sys, tomllib
with open(sys.argv[1], "rb") as fh:
    d = tomllib.load(fh)
def q(key, default=""):
    return shlex.quote(str(d.get(key, default)))
board_id = f"{d['board_vendor']}-{d['board']}"
kernel_group = d.get('kernel', {}).get('kernel_group', board_id)
print(f"BOARD={q('board')}")
print(f"BOARD_VENDOR={q('board_vendor')}")
print(f"KERNEL_GROUP={shlex.quote(str(kernel_group))}")
print(f"BOARD_MODEL={q('board_model')}")
print(f"BOARD_STATUS={q('status')}")
print(f"SOC_VENDOR={q('soc_vendor')}")
print(f"SOC={q('soc')}")
print(f"UBOOT_VERSION={shlex.quote(str(d['uboot']['tag']))}")
print(f"DTB_TARGET={shlex.quote(str(d['kernel']['dtb_target']))}")
print(f"DTB_OUTPUT_NAME={shlex.quote(str(d['kernel']['dtb_output_name']))}")
print(f"CONSOLE_DEV={shlex.quote(str(d['console']['device']))}")
print(f"CONSOLE_BAUD={shlex.quote(str(d['console']['baudrate']))}")
print(f"PARTITION_TABLE={shlex.quote(str(d['image'].get('partition_table', 'gpt')))}")
print(f"BOOTLOADER_FILE={shlex.quote(str(d['image']['bootloader_file']))}")
print(f"BOOTLOADER_SEEK_SECTORS={shlex.quote(str(d['image']['bootloader_seek_sectors']))}")
print(f"FIRST_PART_START_MIB={shlex.quote(str(d['image']['first_part_start_mib']))}")
PY
)"

BOARD_ID="${BOARD_VENDOR}-${BOARD}"
TOOLCHAIN_SUFFIX=""
[ -n "$TOOLCHAIN" ] && TOOLCHAIN_SUFFIX="-${TOOLCHAIN}"
# 形状: <version>-<group>[-<mode>]-<build_id>
#   build_id = YYYYMMDD-<sha8|nogit>（kver 唯一化，见 kernel/profiles/README.md）
# 工具链不进入 kernel release（仅用于产物名 / BOARD_META）。
if [[ "$KERNEL_RELEASE" =~ ^(.+)-${KERNEL_GROUP}(-${MODE})?-([0-9]{8}-[0-9A-Za-z]+)$ ]]; then
    KERNEL_VERSION="${BASH_REMATCH[1]}"
    KERNEL_BUILD_ID="${BASH_REMATCH[3]}"
else
    fatal "kernel release '$KERNEL_RELEASE' 不以 '-${KERNEL_GROUP}[-${MODE}]-<YYYYMMDD>-<sha8>' 结尾；请检查 CONFIG_LOCALVERSION/KERNEL_BUILD_ID"
fi
# 构建系列：优先使用调用方 env（build-kernel.yml 按 series 展开），否则由内核版本推导
# （board.toml 的 kernel_series 可能是数组，只用于 CI 展开，不直接写入 BOARD_META.env）
KERNEL_SERIES="${KERNEL_SERIES:-}"
if [ -z "$KERNEL_SERIES" ]; then
    KERNEL_SERIES="$(printf '%s' "$KERNEL_RELEASE" | cut -d- -f1 | cut -d. -f1-2)"
fi
case "$KERNEL_SERIES" in
    ''|*[!A-Za-z0-9._-]*) fatal "KERNEL_SERIES 含非法字符: '${KERNEL_SERIES}'" ;;
esac
if [ -z "$OUT" ]; then
    OUT="output/${BOARD_ID}-${KERNEL_VERSION}${TOOLCHAIN_SUFFIX}"
fi
OUT="$(realpath -m "$OUT")"
case "$OUT" in
    "/"|"$PWD") fatal "拒绝使用危险输出目录: $OUT" ;;
esac
rm -rf "$OUT"
mkdir -p "$OUT/boot/dtbs/$(dirname "$DTB_TARGET")" \
         "$OUT/lib/modules" \
         "$OUT/lib/firmware" \
         "$OUT/$(dirname "$BOOTLOADER_FILE")"

info "组装 BSP: $BOARD_ID / $MODE / $KERNEL_RELEASE"
cp "$KERNEL_BUILD/arch/arm64/boot/Image" "$OUT/boot/vmlinuz-$KERNEL_RELEASE"
ln -sf "vmlinuz-$KERNEL_RELEASE" "$OUT/boot/Image"
[ -f "$KERNEL_BUILD/.config" ] && cp "$KERNEL_BUILD/.config" "$OUT/boot/config-$KERNEL_RELEASE"
[ -f "$KERNEL_BUILD/System.map" ] && cp "$KERNEL_BUILD/System.map" "$OUT/boot/System.map-$KERNEL_RELEASE"
cp "$DTB" "$OUT/boot/dtbs/$DTB_TARGET"
cp "$UBOOT_BIN" "$OUT/$BOOTLOADER_FILE"

if [ -n "$MODULES_DIR" ]; then
    [ -d "$MODULES_DIR/lib/modules/$KERNEL_RELEASE" ] || fatal "模块目录不存在: $MODULES_DIR/lib/modules/$KERNEL_RELEASE"
    cp -a "$MODULES_DIR/lib/modules/$KERNEL_RELEASE" "$OUT/lib/modules/"
else
    warn "未提供 --modules-dir，BSP 不包含内核模块"
fi

for entry in "${FIRMWARE[@]}"; do
    src="${entry%%:*}"
    dst="${entry#*:}"
    [ "$src" != "$entry" ] || fatal "firmware 需要 SRC:DEST 格式: $entry"
    [ -f "$src" ] || fatal "firmware 不存在: $src"
    mkdir -p "$OUT/lib/firmware/$(dirname "$dst")"
    cp "$src" "$OUT/lib/firmware/$dst"
done

cat > "$OUT/BOARD_META.env" <<EOF
SOC_VENDOR="$SOC_VENDOR"
SOC="$SOC"
BOARD_VENDOR="$BOARD_VENDOR"
BOARD="$BOARD"
BOARD_ID="$BOARD_ID"
BOARD_MODEL="$BOARD_MODEL"
BOARD_STATUS="$BOARD_STATUS"
KERNEL_SERIES="$KERNEL_SERIES"
KERNEL_MODE="$MODE"
KERNEL_TOOLCHAIN="$TOOLCHAIN"
KERNEL_VERSION="$KERNEL_VERSION"
KERNEL_RELEASE="$KERNEL_RELEASE"
KERNEL_GROUP="$KERNEL_GROUP"
KERNEL_BUILD_ID="$KERNEL_BUILD_ID"
UBOOT_VERSION="$UBOOT_VERSION"
DTB_PATH="$DTB_TARGET"
CONSOLE_DEV="$CONSOLE_DEV"
CONSOLE_BAUD="$CONSOLE_BAUD"
IMAGE_PARTITION_TABLE="$PARTITION_TABLE"
BOOTLOADER_FILE="$BOOTLOADER_FILE"
BOOTLOADER_SEEK_SECTORS="$BOOTLOADER_SEEK_SECTORS"
FIRST_PART_START_MIB="$FIRST_PART_START_MIB"
EOF

if [ "$MAKE_TAR" -eq 1 ]; then
    TAG="$(basename "$OUT")"
    tar --zstd -cf "$(dirname "$OUT")/${TAG}.tar.zst" -C "$OUT" .
    info "归档: $(dirname "$OUT")/${TAG}.tar.zst"
fi

info "输出目录: $OUT"
