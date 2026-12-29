#!/usr/bin/env bash
# 归一化比较两份内核 .config。
#
# 用法:
#   diff-config.sh --actual <actual.config> --golden <golden.config> [--y-m-only]
#
# 默认比较所有 CONFIG_ 赋值；--y-m-only 只比较 =y/=m。
set -euo pipefail

ACTUAL=""
GOLDEN=""
YM_ONLY=0

while [ $# -gt 0 ]; do
    case "$1" in
        --actual)   ACTUAL="$2"; shift 2 ;;
        --golden)   GOLDEN="$2"; shift 2 ;;
        --y-m-only) YM_ONLY=1; shift ;;
        -h|--help)
            sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) echo "未知参数: $1" >&2; exit 2 ;;
    esac
done

[ -f "$ACTUAL" ] || { echo "config 不存在: $ACTUAL" >&2; exit 2; }
[ -f "$GOLDEN" ] || { echo "golden 不存在: $GOLDEN" >&2; exit 2; }

# kver 唯一化：CONFIG_LOCALVERSION 末尾的 -<YYYYMMDD>-<sha8> 构建标识不参与比较，
# 但保留基础 LOCALVERSION（group/mode）的差异检测。
strip_build_id() {
    sed -E 's/^(CONFIG_LOCALVERSION=".*)-[0-9]{8}-[0-9A-Za-z]+"$/\1"/'
}

normalize() {
    if [ "$YM_ONLY" -eq 1 ]; then
        grep -E '^CONFIG_[A-Za-z0-9_]+=(y|m)$' "$1" | sort
    else
        grep -E '^CONFIG_[A-Za-z0-9_]+=' "$1" | sort | strip_build_id
    fi
}

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

normalize "$ACTUAL" > "$TMP/actual"
normalize "$GOLDEN" > "$TMP/golden"

if diff -u "$TMP/golden" "$TMP/actual"; then
    echo "config 一致: $ACTUAL"
else
    echo "config 不一致: $ACTUAL vs $GOLDEN" >&2
    exit 1
fi
