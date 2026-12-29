#!/usr/bin/env bash
# CI 内核构建：allnoconfig/defconfig + profile/features + SoC/Board/Series。
#
# 必需 env:
#   KERNEL_REPO, KERNEL_TAG, KERNEL_SRC, BASE, MODE, STAGE, WORK
# 可选 env:
#   PROFILE_FRAGMENTS / FEATURES / EXTRA_FEATURES / BOARD_CFGS / DTB_TARGETS（换行分隔）
#   SOC_CFG, SERIES_EXTRA, KERNEL_LOCALVERSION, KERNEL_BUILD_ID, JOBS
#   LLVM=1（启用 Clang/LLD 构建，默认走 GCC）
#   KERNEL_LTO_THIN=1（仅 LLVM=1 时生效，默认开启 ThinLTO）
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
: "${KERNEL_REPO:?}" "${KERNEL_TAG:?}" "${KERNEL_SRC:?}"
: "${BASE:=defconfig}" "${MODE:?}" "${STAGE:?}" "${WORK:?}"
JOBS="${JOBS:-$(nproc)}"
ARCH="${ARCH:-arm64}"
export ARCH

# 统一构造 make 工具链参数，确保 config / build / dtbs / modules_install 全程一致
MAKE_ARGS=(ARCH="$ARCH" O="$WORK/kernel-build")
if [ "${LLVM:-0}" = "1" ]; then
    MAKE_ARGS+=(LLVM=1 LLVM_IAS=1)
    [ -n "${CC:-}" ] && MAKE_ARGS+=(CC="$CC")
    unset CROSS_COMPILE
    echo "[kernel] toolchain: LLVM/Clang (CC=${CC:-clang})"
else
    CROSS_COMPILE="${CROSS_COMPILE:-aarch64-linux-gnu-}"
    export CROSS_COMPILE
    MAKE_ARGS+=(CROSS_COMPILE="$CROSS_COMPILE")
    [ -n "${CC:-}" ] && MAKE_ARGS+=(CC="$CC")
    echo "[kernel] toolchain: GCC (CROSS_COMPILE=$CROSS_COMPILE, CC=${CC:-${CROSS_COMPILE}gcc})"
fi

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
            # 幂等检查：缓存命中或多 MODE 循环时跳过已应用的补丁
            if git -C "$KERNEL_SRC" apply --reverse --check "$patch" >/dev/null 2>&1; then
                echo "[kernel] patch already applied, skip: $patch"
            else
                echo "[kernel] apply patch $patch"
                git -C "$KERNEL_SRC" apply "$patch"
            fi
        done < <(find "$patch_dir" -maxdepth 1 -name '*.patch' -type f | sort)
    fi
fi

echo "[kernel] base: $BASE"
make -C "$KERNEL_SRC" "${MAKE_ARGS[@]}" "$BASE"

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
elif [ -n "${KERNEL_BUILD_ID:-}" ]; then
    # 未显式给出完整 KERNEL_LOCALVERSION 时，在 profile 的基础 LOCALVERSION 上
    # 追加构建标识（YYYYMMDD-<sha8>）保证 kver 唯一。
    case "${KERNEL_BUILD_ID}" in
        [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-*) ;;
        *) echo "KERNEL_BUILD_ID 格式无效: ${KERNEL_BUILD_ID}（期望 YYYYMMDD-<sha8|nogit>）" >&2; exit 1 ;;
    esac
    _cur_lv="$(sed -n 's/^CONFIG_LOCALVERSION="\(.*\)"$/\1/p' "$O/.config" | tail -n 1)"
    sed -i '/^CONFIG_LOCALVERSION=/d' "$O/.config"
    echo "CONFIG_LOCALVERSION=\"${_cur_lv}-${KERNEL_BUILD_ID}\"" >> "$O/.config"
fi

# LLVM 模式下默认启用 ThinLTO（可通过 KERNEL_LTO_THIN=0 关闭）
if [ "${LLVM:-0}" = "1" ] && [ "${KERNEL_LTO_THIN:-1}" = "1" ]; then
    echo "[kernel] enable CONFIG_LTO_CLANG_THIN"
    "$KERNEL_SRC/scripts/config" --file "$O/.config" \
        -d LTO_NONE \
        -e LTO_CLANG_THIN
fi

make -C "$KERNEL_SRC" "${MAKE_ARGS[@]}" olddefconfig
"$REPO_ROOT/scripts/check-config.sh" --config "$O/.config" --mode "$MODE"

echo "[kernel] build Image + modules"
make -C "$KERNEL_SRC" "${MAKE_ARGS[@]}" -j"$JOBS" Image modules

echo "[kernel] build DTBs"
while IFS= read -r target; do
    [ -n "$target" ] || continue
    make -C "$KERNEL_SRC" "${MAKE_ARGS[@]}" DTC_FLAGS=-@ "$target"
    src="$O/arch/arm64/boot/dts/$target"
    [ -f "$src" ] || { echo "missing DTB: $src" >&2; exit 1; }
    mkdir -p "$STAGE/dtbs/$(dirname "$target")"
    cp "$src" "$STAGE/dtbs/$target"
done <<< "${DTB_TARGETS:-}"

echo "[kernel] install modules"
make -C "$KERNEL_SRC" "${MAKE_ARGS[@]}" \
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
