#!/usr/bin/env bash
# CI 内核构建：allnoconfig/defconfig + profile/features + SoC/Board/Series。
#
# 必需 env:
#   KERNEL_REPO, KERNEL_TAG, KERNEL_SRC, BASE, MODE, STAGE, WORK
# 可选 env:
#   PROFILE_FRAGMENTS / FEATURES / EXTRA_FEATURES / BOARD_CFGS / DTB_TARGETS（换行分隔）
#   SOC_CFG, SERIES_EXTRA, KERNEL_LOCALVERSION, JOBS
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
: "${KERNEL_REPO:?}" "${KERNEL_TAG:?}" "${KERNEL_SRC:?}"
: "${BASE:=defconfig}" "${MODE:?}" "${STAGE:?}" "${WORK:?}"
JOBS="${JOBS:-$(nproc)}"
ARCH="${ARCH:-arm64}"
CROSS_COMPILE="${CROSS_COMPILE:-aarch64-linux-gnu-}"
export ARCH CROSS_COMPILE

O="$WORK/kernel-build"
mkdir -p "$O" "$STAGE/dtbs" "$STAGE/rootfs"

if [ ! -d "$KERNEL_SRC/.git" ] || [ "$(cat "$KERNEL_SRC/.bsp-source-tag" 2>/dev/null || true)" != "$KERNEL_TAG" ]; then
    echo "[kernel] clone $KERNEL_REPO @ $KERNEL_TAG"
    rm -rf "$KERNEL_SRC"
    GIT_TERMINAL_PROMPT=0 git clone --depth 1 --branch "$KERNEL_TAG" "$KERNEL_REPO" "$KERNEL_SRC"
    echo "$KERNEL_TAG" > "$KERNEL_SRC/.bsp-source-tag"
fi

if [ -n "${KERNEL_SERIES:-}" ] && [ -n "${SOC_VENDOR:-}" ]; then
    patch_dir="$REPO_ROOT/kernel/series/$KERNEL_SERIES/patches/$SOC_VENDOR"
    if [ -d "$patch_dir" ]; then
        while IFS= read -r patch; do
            [ -n "$patch" ] || continue
            echo "[kernel] apply patch $patch"
            git -C "$KERNEL_SRC" apply "$patch"
        done < <(find "$patch_dir" -maxdepth 1 -name '*.patch' -type f | sort)
    fi
fi

echo "[kernel] base: $BASE"
make -C "$KERNEL_SRC" O="$O" "$BASE"

append_fragment() {
    local fragment="$1"
    [ -n "$fragment" ] || return 0
    [ -f "$fragment" ] || { echo "missing fragment: $fragment" >&2; exit 1; }
    echo "# ---- $fragment" >> "$O/.config"
    cat "$fragment" >> "$O/.config"
}

if [ -n "${PROFILE_FRAGMENTS:-}" ]; then
    while IFS= read -r fragment; do append_fragment "$fragment"; done <<< "$PROFILE_FRAGMENTS"
else
    while IFS= read -r fragment; do append_fragment "$fragment"; done <<< "${FEATURES:-}"
fi
# profile 变体的叠加片段（例如 minimal-systemd 的 40-systemd）在 profile 之后合并，
# 因此可以覆盖 30-auto-deny 中的 deny。
if [ -n "${EXTRA_FEATURES:-}" ]; then
    while IFS= read -r fragment; do append_fragment "$fragment"; done <<< "$EXTRA_FEATURES"
fi
append_fragment "${SOC_CFG:-}"
while IFS= read -r fragment; do append_fragment "$fragment"; done <<< "${BOARD_CFGS:-}"
append_fragment "${SERIES_EXTRA:-}"
if [ -n "${KERNEL_LOCALVERSION:-}" ]; then
    # profile 的 20-values.cfg 也可能已经写入 LOCALVERSION；
    # Kconfig 对重复字符串会拼接，必须先删掉再写唯一一条。
    sed -i '/^CONFIG_LOCALVERSION=/d' "$O/.config"
    echo "CONFIG_LOCALVERSION=\"$KERNEL_LOCALVERSION\"" >> "$O/.config"
fi

make -C "$KERNEL_SRC" O="$O" olddefconfig
"$REPO_ROOT/scripts/check-config.sh" --config "$O/.config" --mode "$MODE"

echo "[kernel] build Image + modules"
make -C "$KERNEL_SRC" O="$O" -j"$JOBS" Image modules

echo "[kernel] build DTBs"
while IFS= read -r target; do
    [ -n "$target" ] || continue
    make -C "$KERNEL_SRC" O="$O" DTC_FLAGS=-@ "$target"
    src="$O/arch/arm64/boot/dts/$target"
    [ -f "$src" ] || { echo "missing DTB: $src" >&2; exit 1; }
    mkdir -p "$STAGE/dtbs/$(dirname "$target")"
    cp "$src" "$STAGE/dtbs/$target"
done <<< "${DTB_TARGETS:-}"

echo "[kernel] install modules"
make -C "$KERNEL_SRC" O="$O" \
    INSTALL_MOD_PATH="$STAGE/rootfs" INSTALL_MOD_STRIP=1 modules_install

KREL="$(cat "$O/include/config/kernel.release")"
find "$STAGE/rootfs/lib/modules/$KREL" -maxdepth 1 -type l \
    \( -name build -o -name source \) -delete 2>/dev/null || true

KB="$STAGE/kernel-build"
mkdir -p "$KB/arch/arm64/boot" "$KB/include/config"
cp "$O/arch/arm64/boot/Image" "$KB/arch/arm64/boot/Image"
cp "$O/.config" "$KB/.config"
cp "$O/System.map" "$KB/System.map"
cp "$O/include/config/kernel.release" "$KB/include/config/kernel.release"

echo "[kernel] release: $KREL"
echo "[kernel] stage: $STAGE"
