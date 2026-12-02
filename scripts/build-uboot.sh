#!/usr/bin/env bash
# CI U-Boot 构建：defconfig + common.cfg + board uboot.cfg + rkbin TPL/BL31。
#
# 必需 env:
#   UBOOT_REPO, UBOOT_TAG, UBOOT_DEFCONFIG, RKBIN_REPO, RKBIN_COMMIT
#   RKBIN_TPL_GLOB, RKBIN_BL31_GLOB, MIN_SIZE_BYTES
#   UBOOT_SRC, RKBIN_SRC, STAGE, WORK
# 可选 env:
#   UBOOT_CFG, JOBS
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
: "${UBOOT_REPO:?}" "${UBOOT_TAG:?}" "${UBOOT_DEFCONFIG:?}"
: "${RKBIN_REPO:?}" "${RKBIN_COMMIT:?}"
: "${RKBIN_TPL_GLOB:?}" "${RKBIN_BL31_GLOB:?}" "${MIN_SIZE_BYTES:?}"
: "${UBOOT_SRC:?}" "${RKBIN_SRC:?}" "${STAGE:?}" "${WORK:?}"
JOBS="${JOBS:-$(nproc)}"
ARCH="${ARCH:-arm64}"
CROSS_COMPILE="${CROSS_COMPILE:-aarch64-linux-gnu-}"
export ARCH CROSS_COMPILE

O="$WORK/uboot-build"
mkdir -p "$O" "$STAGE"

if [ ! -d "$UBOOT_SRC/.git" ] || [ "$(cat "$UBOOT_SRC/.bsp-source-tag" 2>/dev/null || true)" != "$UBOOT_TAG" ]; then
    echo "[uboot] clone $UBOOT_REPO @ $UBOOT_TAG"
    rm -rf "$UBOOT_SRC"
    GIT_TERMINAL_PROMPT=0 git clone --depth 1 --branch "$UBOOT_TAG" "$UBOOT_REPO" "$UBOOT_SRC"
    echo "$UBOOT_TAG" > "$UBOOT_SRC/.bsp-source-tag"
fi

if [ ! -d "$RKBIN_SRC/.git" ]; then
    echo "[uboot] clone rkbin"
    GIT_TERMINAL_PROMPT=0 git clone --filter=blob:none "$RKBIN_REPO" "$RKBIN_SRC"
fi
git -C "$RKBIN_SRC" fetch --depth 1 origin "$RKBIN_COMMIT"
git -C "$RKBIN_SRC" checkout --detach "$RKBIN_COMMIT"

echo "[uboot] defconfig: $UBOOT_DEFCONFIG"
make -C "$UBOOT_SRC" O="$O" "$UBOOT_DEFCONFIG"
append_fragment() {
    local fragment="$1"
    [ -n "$fragment" ] || return 0
    [ -f "$fragment" ] || { echo "missing fragment: $fragment" >&2; exit 1; }
    echo "# ---- $fragment" >> "$O/.config"
    cat "$fragment" >> "$O/.config"
}
append_fragment "$REPO_ROOT/uboot/fragments/common.cfg"
append_fragment "${UBOOT_CFG:-}"
make -C "$UBOOT_SRC" O="$O" olddefconfig

TPL_GLOB="${RKBIN_TPL_GLOB#rkbin/}"
BL31_GLOB="${RKBIN_BL31_GLOB#rkbin/}"
TPL="$(ls "$RKBIN_SRC"/$TPL_GLOB 2>/dev/null | grep -vE '_(2L|4BIT)_PCB_' | sort -V | tail -1 || true)"
BL31="$(ls "$RKBIN_SRC"/$BL31_GLOB 2>/dev/null | sort -V | tail -1 || true)"
[ -n "$TPL" ] || { echo "no TPL matched: $RKBIN_TPL_GLOB" >&2; exit 1; }
[ -n "$BL31" ] || { echo "no BL31 matched: $RKBIN_BL31_GLOB" >&2; exit 1; }
echo "[uboot] TPL=$(basename "$TPL") BL31=$(basename "$BL31")"

make -C "$UBOOT_SRC" O="$O" -j"$JOBS" BL31="$BL31" ROCKCHIP_TPL="$TPL"

BIN="$O/u-boot-rockchip.bin"
[ -f "$BIN" ] || { echo "missing $BIN" >&2; exit 1; }
SIZE="$(stat -c %s "$BIN")"
if [ "$SIZE" -lt "$MIN_SIZE_BYTES" ]; then
    echo "u-boot-rockchip.bin too small: $SIZE < $MIN_SIZE_BYTES" >&2
    exit 1
fi
cp "$BIN" "$STAGE/u-boot-rockchip.bin"
echo "[uboot] size: $SIZE bytes"
echo "[uboot] stage: $STAGE"
