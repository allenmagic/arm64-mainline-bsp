#!/usr/bin/env bash
# 对最终内核 .config 做红线/闭包断言。
#
# 用法:
#   check-config.sh --config <config-file> [--mode minimal|minimal-systemd|docker|nas|media|full-desktop]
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
        ;;
    minimal-systemd)
        require_symbols \
            CONFIG_FHANDLE \
            CONFIG_NAMESPACES \
            CONFIG_NET_NS \
            CONFIG_UTS_NS
        ;;
    docker|nas)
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
            CONFIG_IP6_NF_IPTABLES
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
