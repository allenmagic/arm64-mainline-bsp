#!/usr/bin/env bash
# 对最终内核 .config 做红线/闭包断言。
#
# 用法:
#   check-config.sh --config <config-file> [--mode minimal|minimal-systemd|minimal-nixos|docker|nas|media|full-desktop]
#
# TODO: 把 nanopi-r3s-kernel 的红线/闭包完整迁移到这里。
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; NC='\033[0m'
info()  { echo -e "${GREEN}[INFO]${NC} $*" >&2; }
fail()  { echo -e "${RED}[FAIL]${NC} $*" >&2; }

CONFIG=""
MODE="minimal"

while [ $# -gt 0 ]; do
    case "$1" in
        --config) CONFIG="$2"; shift 2 ;;
        --mode)   MODE="$2"; shift 2 ;;
        -h|--help)
            sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) echo "未知参数: $1" >&2; exit 2 ;;
    esac
done

[ -n "$CONFIG" ] || { echo "缺少 --config" >&2; exit 2; }
[ -f "$CONFIG" ] || { echo "config 不存在: $CONFIG" >&2; exit 2; }

FAILURES=0

has_symbol() {
    local symbol="$1"
    grep -qE "^${symbol}=(y|m)$" "$CONFIG"
}

require_value() {
    local symbol="$1"
    local value="$2"
    if ! grep -qE "^${symbol}=${value}$" "$CONFIG"; then
        fail "值不符合预期: ${symbol}=${value}"
        FAILURES=$((FAILURES + 1))
    fi
}

require_symbols() {
    local symbol
    for symbol in "$@"; do
        if ! has_symbol "$symbol"; then
            fail "缺少/未启用: $symbol"
            FAILURES=$((FAILURES + 1))
        fi
    done
}

forbid_symbols() {
    local symbol
    for symbol in "$@"; do
        if grep -qE "^${symbol}=(y|m)$" "$CONFIG"; then
            fail "不应启用: $symbol"
            FAILURES=$((FAILURES + 1))
        fi
    done
}

# minimal / minimal-systemd 共用的裁剪与关键项断言。
minimal_common_asserts() {
    # 本次裁剪项：必须保持关闭，防止 Kconfig 默认值或依赖把它们带回来。
    forbid_symbols \
        CONFIG_HWMON \
        CONFIG_GPIO_GENERIC_PLATFORM \
        CONFIG_HOTPLUG_CPU \
        CONFIG_ARM64_ERRATUM_843419 \
        CONFIG_ARM64_ERRATUM_2051678 \
        CONFIG_ARM64_ERRATUM_2077057 \
        CONFIG_ARM64_ERRATUM_2441009 \
        CONFIG_ARM64_ERRATUM_2658417 \
        CONFIG_CLK_RV1126B \
        CONFIG_SERIAL_8250_MOXA_PCIE \
        CONFIG_NET_VENDOR_ALIBABA \
        CONFIG_NET_VENDOR_MUCSE \
        CONFIG_NET_VENDOR_ZTE

    # 数值项
    require_value CONFIG_NR_CPUS 4
    require_value CONFIG_LOG_BUF_SHIFT 15
    require_value CONFIG_SERIAL_8250_NR_UARTS 4
    require_value CONFIG_SERIAL_8250_RUNTIME_UARTS 4

    # 必须保留的 RK3566/R3S 关键项。
    require_symbols \
        CONFIG_ARM64_ERRATUM_1530923 \
        CONFIG_ROCKCHIP_ERRATUM_3568002 \
        CONFIG_ARM_SCMI_PROTOCOL \
        CONFIG_ARM_SCMI_TRANSPORT_SMC \
        CONFIG_COMMON_CLK_SCMI \
        CONFIG_PHY_ROCKCHIP_NANENG_COMBO_PHY \
        CONFIG_REGULATOR_FIXED_VOLTAGE \
        CONFIG_GPIO_ROCKCHIP \
        CONFIG_PINCTRL_ROCKCHIP \
        CONFIG_STMMAC_ETH \
        CONFIG_MODULES
    require_value CONFIG_R8169 m
}

# SquashFS + OverlayFS 根（squashfs-root 镜像）所需的最小符号集。
# 由 features/common/50-root-overlay.cfg 提供（extra_features，合并于
# 30-auto-deny 之后）；minimal-nixos 保持无 initrd，不适用。
require_overlay_root() {
    require_symbols \
        CONFIG_BLK_DEV_INITRD \
        CONFIG_BLK_DEV_LOOP \
        CONFIG_SQUASHFS \
        CONFIG_SQUASHFS_ZSTD \
        CONFIG_OVERLAY_FS
}

# 路由器红线（骨架，后续扩充）
require_symbols \
    CONFIG_TUN \
    CONFIG_WIREGUARD \
    CONFIG_NF_TABLES \
    CONFIG_NF_TABLES_INET \
    CONFIG_NF_TABLES_NETDEV \
    CONFIG_NFT_NAT \
    CONFIG_NFT_LIMIT \
    CONFIG_NFT_LOG \
    CONFIG_NF_LOG_SYSLOG \
    CONFIG_MULTIUSER \
    CONFIG_USB_SUPPORT \
    CONFIG_USB_DWC3 \
    CONFIG_USB_DWC3_HOST \
    CONFIG_PHY_ROCKCHIP_INNO_USB2 \
    CONFIG_NET_SCHED \
    CONFIG_IP_MULTIPLE_TABLES \
    CONFIG_IPV6_MULTIPLE_TABLES \
    CONFIG_DW_WATCHDOG \
    CONFIG_ROCKCHIP_THERMAL

case "$MODE" in
    minimal)
        # 非 systemd 变体：systemd 兼容项由 minimal-systemd 的 40-systemd feature 提供。
        forbid_symbols \
            CONFIG_FHANDLE \
            CONFIG_NAMESPACES \
            CONFIG_NET_NS \
            CONFIG_UTS_NS
        require_overlay_root
        minimal_common_asserts
        ;;
    minimal-systemd)
        require_symbols \
            CONFIG_FHANDLE \
            CONFIG_NAMESPACES \
            CONFIG_NET_NS \
            CONFIG_UTS_NS
        require_overlay_root
        minimal_common_asserts
        ;;
    minimal-nixos)
        require_symbols \
            CONFIG_FHANDLE \
            CONFIG_NAMESPACES \
            CONFIG_NET_NS \
            CONFIG_UTS_NS \
            CONFIG_CRYPTO_USER_API_HASH \
            CONFIG_CRYPTO_HMAC \
            CONFIG_CRYPTO_SHA256 \
            CONFIG_AUTOFS_FS \
            CONFIG_TMPFS_XATTR \
            CONFIG_TMPFS_POSIX_ACL \
            CONFIG_SYSVIPC \
            CONFIG_IPC_NS \
            CONFIG_PID_NS \
            CONFIG_USER_NS
        # 无 initrd：显式禁止，防止误开导致启动链不一致。
        forbid_symbols \
            CONFIG_BLK_DEV_INITRD \
            CONFIG_RD_ZSTD
        minimal_common_asserts
        ;;
    docker|nas)
        # squashfs-root 镜像只跑在 minimal/docker 上；nas 不合并该 feature。
        [ "$MODE" = "docker" ] && require_overlay_root
        require_symbols \
            CONFIG_NAMESPACES \
            CONFIG_USER_NS \
            CONFIG_OVERLAY_FS \
            CONFIG_VETH \
            CONFIG_BRIDGE
        # 当前项目的容器网络走纯 nftables；如改用 iptables 后端需调整。
        forbid_symbols \
            CONFIG_NETFILTER_XTABLES \
            CONFIG_IP_NF_IPTABLES \
            CONFIG_IP6_NF_IPTABLES \
            CONFIG_CLK_RV1126B \
            CONFIG_SERIAL_8250_MOXA_PCIE \
            CONFIG_NET_VENDOR_ALIBABA \
            CONFIG_NET_VENDOR_MUCSE \
            CONFIG_NET_VENDOR_ZTE
        ;;
    media|full-desktop)
        require_symbols CONFIG_NAMESPACES CONFIG_OVERLAY_FS
        ;;
    *)
        echo "未知 mode: $MODE" >&2
        exit 2
        ;;
esac

if [ "$FAILURES" -ne 0 ]; then
    echo "配置断言失败: $FAILURES 项" >&2
    exit 1
fi

info "配置断言通过: $CONFIG (mode=$MODE)"
