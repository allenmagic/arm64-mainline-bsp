# NanoPi R3S 纯 L3 路由架构方案：静态路由 + Hairpin SNAT + sing-box 瘦身

## 1. 架构概览与流量路径

本方案将 **控制面** 与 **数据面** 彻底分离：

* **控制面（`sing-box` 单进程）**：彻底移除 `tun-in`（`singtun0`）、`nas-proxy` 和 `bypass-cidrs.json`，仅负责监听 `53` 端口做域名分流（将特定域名转发至 NAS 获取 Fake-IP）以及维护 Tailscale/Headscale 系统级接口（`ts0`）。
* **数据面（Linux 内核 + 手写 `nftables`）**：普通公网流量直走内核转发与 `flowtable` 加速；命中代理域名的 Fake-IP（`198.18.0.0/15`）通过内核静态路由与 Hairpin SNAT 直接转交 NAS 容器的 `tun0`，实现零用户态封装、原生全协议（TCP/UDP/QUIC/ICMP）直通。

### 基础拓扑约定

| 角色 / 参数 | 示例值 / 占位符 | 说明 |
| :--- | :--- | :--- |
| WAN 接口 | `eth0` | 板载 GMAC（`CONFIG_DWMAC_ROCKCHIP=y` 锁定） |
| LAN 接口 | `eth1` / `__LAN_IFACE__` | PCIe RTL8111H（`CONFIG_R8169=m` 延迟加载锁定） |
| Tailscale 接口 | `ts0` | `sing-box` 内置 `tailscale` endpoint（`system_interface: true`） |
| R3S LAN IP / 网段 | `192.168.10.1` / `__LAN_NET__` | 局域网默认网关与 DNS 服务器 |
| NAS 容器 IP | `192.168.10.10` | 运行 NixOS VPN 容器（提供 53 端口 Fake-IP DNS 与 `tun0`） |
| Fake-IP 网段 | `198.18.0.0/15` | 代理域名解析返回地址池 |
| Tailscale 网段 | `100.64.0.0/10` | Headscale 组网地址池 |

### 流量转发路径

| 流量类型 | 实际路径 | 是否经过 `sing-box` 用户态 |
| :--- | :--- | :--- |
| **LAN → 普通公网** | `eth1` → 内核路由 + `flowtable` → `eth0`（MASQUERADE） | 否（纯内核） |
| **LAN → 代理域名（DNS）** | `eth1` → `R3S:53`（含 `nftables` 53 透明劫持）→ `192.168.10.10:53` | 是（仅几十字节 DNS 包） |
| **LAN → 代理域名（数据）** | `eth1` → 静态路由 `via 192.168.10.10` → `eth1`（Hairpin SNAT）→ NAS `tun0` | 否（纯内核） |
| **LAN ↔ Tailscale** | `eth1` ↔ 内核路由转发 ↔ `ts0` | 仅隧道加解密（无二次 TUN） |

---

## 2. R3S 端：`sing-box` 极简配置

配置文件路径：`/etc/sing-box/config.json`

核心瘦身点：
* 删除 `tun-in`（消除 `auto_redirect` 与手写 `nftables` 冲突）、`nas-proxy` outbound、`bypass-cidrs.json`、`sniff` 和 `process_path`（关闭 Linux 进程扫描器）。
* 对 `yunshu-domains` 的 DNS 规则显式设置 `"disable_cache": true`，防止 NAS 容器重启重置 Fake-IP 映射表后 R3S 分发过期地址。

```json
{
  "log": {
    "level": "error",
    "timestamp": true,
    "output": "/run/sing-box.log"
  },

  "dns": {
    "servers": [
      {
        "type": "udp",
        "tag": "local",
        "server": "223.5.5.5",
        "server_port": 53
      },
      {
        "type": "udp",
        "tag": "nas-proxy-dns",
        "server": "192.168.10.10",
        "server_port": 53
      }
    ],
    "rules": [
      {
        "rule_set": ["yunshu-domains"],
        "server": "nas-proxy-dns",
        "disable_cache": true
      }
    ],
    "final": "local",
    "cache_capacity": 8192,
    "strategy": "ipv4_only"
  },

  "inbounds": [
    {
      "type": "direct",
      "tag": "dns-in",
      "listen": "0.0.0.0",
      "listen_port": 53
    }
  ],

  "endpoints": [
    {
      "type": "tailscale",
      "tag": "hs-aliyun",
      "system_interface": true,
      "system_interface_name": "ts0",
      "state_directory": "/etc/sing-box/headscale",
      "auth_key": "__ROUTER_HEADSCALE_AUTH_KEY__",
      "control_url": "__ROUTER_HEADSCALE_CTL_URL__",
      "hostname": "__ROUTER_HOSTNAME__",
      "advertise_routes": ["__LAN_NET__"]
    }
  ],

  "outbounds": [
    {
      "type": "direct",
      "tag": "direct-out"
    }
  ],

  "route": {
    "rules": [
      {
        "inbound": ["dns-in"],
        "action": "hijack-dns"
      }
    ],
    "rule_set": [
      {
        "tag": "yunshu-domains",
        "type": "local",
        "format": "binary",
        "path": "/etc/sing-box/rules/yunshu-domains.srs"
      }
    ],
    "auto_detect_interface": true,
    "default_domain_resolver": {
      "server": "local"
    },
    "final": "direct-out"
  },

  "services": [
    {
      "type": "api",
      "listen": "__LAN_IP__",
      "listen_port": 9090,
      "secret": "__SINGBOX_API_SECRET__",
      "access_control_allow_origin": ["http://__LAN_IP__:9090"],
      "dashboard": {
        "enabled": true,
        "path": "/etc/sing-box/dashboard"
      }
    }
  ]
}
```

> **部署注意**：
> 1. 若同时使用 `dnsmasq` 提供局域网 DHCP，请在 `/etc/dnsmasq.conf` 中设置 `port=0` 释放 53 端口。
> 2. 切换为 SquashFS + tmpfs OverlayFS 只读根分区时，首次注册完成后须将 `/etc/sing-box/headscale` 持久化，防止重启丢失节点密钥。

---

## 3. R3S 端：手写 `nftables` 配置

配置文件路径：`/etc/nftables.conf`

关键设计说明：
* **Hairpin SNAT**：LAN 客户端与 NAS 同处一个二层网段，若不做 SNAT，NAS 回包会绕过 R3S 直接发给客户端，导致非对称路由和 conntrack 丢包；开启后同时保证 NAS 看到的 DNS 请求与 Fake-IP 数据包来源 IP 一致（均为 R3S LAN IP）。
* **53 端口透明劫持**：将局域网写死外部 DNS（如 `8.8.8.8:53`）的请求重定向至 R3S 本机 `sing-box:53`，并显式排除 `$NAS_IP` 防止查 DNS 环路。
* **`flowtable` 边界**：仅对 `WAN <-> LAN` 普通流量启用加速，避开同口 Hairpin 与 `ts0`。

```nft
#!/usr/sbin/nft -f

flush ruleset

define WAN_IF      = "eth0"
define LAN_IF      = "eth1"
define TS_IF       = "ts0"
define LAN_IP      = 192.168.10.1
define NAS_IP      = 192.168.10.10
define FAKE_IP_NET = 198.18.0.0/15

table inet router {
    # 软件转发加速（加载规则时 WAN_IF 和 LAN_IF 必须已存在）
    flowtable f {
        hook ingress priority 0;
        devices = { $WAN_IF, $LAN_IF };
    }

    chain input {
        type filter hook input priority filter; policy drop;

        iifname "lo" accept
        ct state established,related accept
        ct state invalid drop

        # 基础 ICMP 放行（限速防泛洪）
        ip protocol icmp icmp type { echo-request, destination-unreachable, time-exceeded } limit rate 10/second accept

        # 允许局域网与 Tailscale 访问路由器本机（SSH / DNS 53 / DHCP / API 9090）
        iifname { $LAN_IF, $TS_IF } accept
    }

    chain forward {
        type filter hook forward priority filter; policy drop;

        # 仅将已建立的普通 WAN <-> LAN 流量送入 flowtable
        iifname $LAN_IF oifname $WAN_IF meta l4proto { tcp, udp } ct state established flow add @f
        iifname $WAN_IF oifname $LAN_IF meta l4proto { tcp, udp } ct state established flow add @f

        ct state established,related accept
        ct state invalid drop

        # MSS 钳制，防止小 MTU 链路出现 HTTPS 卡顿
        tcp flags syn / syn,rst tcp option maxseg size set rt mtu

        # 1. 普通公网出站
        iifname $LAN_IF oifname $WAN_IF accept

        # 2. LAN -> NAS Fake-IP 同网段发夹转发
        iifname $LAN_IF oifname $LAN_IF ip daddr $FAKE_IP_NET accept

        # 3. LAN <-> Tailscale 双向互通（覆盖远程 TS -> NAS Fake-IP）
        iifname $LAN_IF oifname $TS_IF accept
        iifname $TS_IF oifname $LAN_IF accept
    }

    chain output {
        type filter hook output priority filter; policy accept;
    }

    chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;

        # 透明劫持 LAN 内写死外部 DNS 的请求至本机 sing-box:53（必须排除 NAS）
        iifname $LAN_IF ip saddr != $NAS_IP ip daddr != $LAN_IP meta l4proto { tcp, udp } th dport 53 redirect to :53
    }

    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;

        # 1. 普通公网出口 NAT
        oifname $WAN_IF masquerade

        # 2. 发往 NAS Fake-IP 的 Hairpin SNAT（不限 iifname，兼顾 LAN 与远程 TS）
        oifname $LAN_IF ip daddr $FAKE_IP_NET masquerade

        # 3. LAN 主动访问 Tailscale 对端节点时做源地址伪装
        iifname $LAN_IF oifname $TS_IF masquerade
    }
}
```

---

## 4. R3S 端：内核参数、静态路由与 OpenRC 启动顺序

### 4.1 内核参数（`/etc/sysctl.d/90-router.conf`）

> `send_redirects` 在内核中遵循 `all || iface` 或逻辑，必须显式覆盖开机已存在的 `eth0`/`eth1`，防止内核向局域网发送 ICMP Redirect 破坏 Hairpin 路径；`rp_filter` 遵循 `max(all, iface)`，全局设 `0`、默认及物理口设 `2`（宽松模式）以兼容 VPN 与发夹路由。

```ini
# ========== 核心转发 ==========
net.ipv4.ip_forward = 1
net.ipv6.conf.all.forwarding = 0

# ========== 反向路径过滤（纯 L3 + VPN 兼容策略）==========
net.ipv4.conf.all.rp_filter = 0
net.ipv4.conf.default.rp_filter = 2
-net.ipv4.conf.eth0.rp_filter = 2
-net.ipv4.conf.eth1.rp_filter = 2

# ========== 禁用危险协议特性 ==========
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
-net.ipv4.conf.eth0.accept_redirects = 0
-net.ipv4.conf.eth1.accept_redirects = 0

net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
-net.ipv4.conf.eth0.send_redirects = 0
-net.ipv4.conf.eth1.send_redirects = 0

net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
-net.ipv4.conf.eth0.accept_source_route = 0
-net.ipv4.conf.eth1.accept_source_route = 0

# IPv6（若裁剪内核关闭了 IPv6，可给以下条目加 - 前缀）
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0
net.ipv6.conf.all.accept_source_route = 0
net.ipv6.conf.default.accept_source_route = 0
net.ipv6.conf.all.accept_ra = 0
net.ipv6.conf.default.accept_ra = 0
-net.ipv6.conf.eth0.accept_ra = 0
-net.ipv6.conf.eth1.accept_ra = 0

# ========== ICMP 与队列/拥塞控制优化 ==========
net.ipv4.icmp_echo_ignore_broadcasts = 1
net.ipv4.icmp_ignore_bogus_error_responses = 1
net.ipv4.tcp_mtu_probing = 1
net.core.default_qdisc = fq_codel
net.ipv4.tcp_congestion_control = bbr

# ========== 调试与监控 ==========
net.ipv4.conf.all.log_martians = 0
net.ipv4.conf.default.log_martians = 0

# ========== ARP 缓存 ==========
net.ipv4.neigh.default.gc_thresh1 = 512
net.ipv4.neigh.default.gc_thresh2 = 2048
net.ipv4.neigh.default.gc_thresh3 = 4096
net.ipv4.neigh.default.gc_stale_time = 120
```

### 4.2 静态路由脚本（`/etc/local.d/10-static-routes.start`）

赋予可执行权限 `chmod +x /etc/local.d/10-static-routes.start`：

```sh
#!/bin/sh
# 将 Fake-IP 网段直通 NAS NixOS 容器
ip route replace 198.18.0.0/15 via 192.168.10.10 dev eth1
```

### 4.3 显式早加载 `r8169` 模块（`/etc/conf.d/modules`）

确保 `eth1` 在 `nftables` 加载 `flowtable` 前就位，且稳定排在板载 GMAC（`eth0`）之后：

```sh
modules="r8169"
```

---

## 5. NAS 端（NixOS 容器）：放行外部转发入 `tun0`

在 NAS 的 NixOS 容器配置中开启内核转发、宽松 `rp_filter`，并对进入 `tun0` 的转发流量做源地址伪装（满足商业 VPN 客户端对 `tun0` 源 IP 的校验）：

```nix
{
  boot.kernel.sysctl = {
    "net.ipv4.ip_forward" = 1;
    # 必须设为 2（宽松模式），防止商业 VPN 策略路由导致内核静默丢包
    "net.ipv4.conf.all.rp_filter" = 2;
    "net.ipv4.conf.default.rp_filter" = 2;
  };

  networking.nftables = {
    enable = true;
    tables.vpn-forward = {
      family = "ip";
      content = ''
        chain forward {
          type filter hook forward priority filter; policy accept;
          iifname "eth0" oifname "tun0" accept
          iifname "tun0" oifname "eth0" ct state established,related accept
        }

        chain postrouting {
          type nat hook postrouting priority srcnat; policy accept;
          oifname "tun0" masquerade
        }
      '';
    };
  };
}
```

> **排障提示**：若商业 VPN 客户端自带 Killswitch 或独立策略路由表，请在容器内执行 `ip rule show` 和 `nft list ruleset`，确认 `198.18.0.0/15` 的外来转发流量未被 `FORWARD` 链拦截，且能命中指向 `tun0` 的路由表。

---

## 6. 裁剪内核核心 Kconfig 依赖核对（Linux 6.18）

确保自定义内核 `.config` 已启用以下关键项：

```kconfig
# 网卡顺序锁定
CONFIG_DWMAC_ROCKCHIP=y
CONFIG_R8169=m

# nftables 与 flowtable 加速
CONFIG_NETFILTER_INGRESS=y
CONFIG_NF_CONNTRACK=y
CONFIG_NF_NAT=y
CONFIG_NF_TABLES=y
CONFIG_NF_TABLES_INET=y
CONFIG_NFT_CT=y
CONFIG_NFT_NAT=y
CONFIG_NFT_MASQ=y
CONFIG_NFT_REDIR=y
CONFIG_NFT_LIMIT=y
CONFIG_NF_FLOW_TABLE=y
CONFIG_NF_FLOW_TABLE_INET=y
CONFIG_NFT_FLOW_OFFLOAD=y

# 队列、BBR 与系统级 TUN（供 ts0 使用）
CONFIG_TUN=y
CONFIG_NET_SCHED=y
CONFIG_NET_SCH_DEFAULT=y
CONFIG_NET_SCH_FQ_CODEL=y
CONFIG_DEFAULT_FQ_CODEL=y
CONFIG_TCP_CONG_ADVANCED=y
CONFIG_TCP_CONG_BBR=y
CONFIG_DEFAULT_BBR=y
CONFIG_DEFAULT_TCP_CONG="bbr"
```

---

## 7. 上线验收清单

### 7.1 验证网卡顺序与驱动绑定（R3S）

```sh
for dev in /sys/class/net/eth*; do
    printf "%s -> %s\n" "$(basename "$dev")" "$(basename "$(readlink -f "$dev/device/driver")")"
done
```
预期：`eth0 -> rk_gmac-dwmac`，`eth1 -> r8169`。

### 7.2 验证内核参数、队列与拥塞控制（R3S）

```sh
ip link show | grep -E 'eth[01]|ts0'
sysctl net.ipv4.tcp_congestion_control \
       net.core.default_qdisc \
       net.ipv4.conf.{all,default,eth0,eth1}.send_redirects \
       net.ipv4.conf.{all,default,eth0,eth1}.rp_filter
```
预期：`eth0`/`eth1` 显示 `qdisc fq_codel`，拥塞控制为 `bbr`，`send_redirects` 全为 `0`，物理口 `rp_filter` 为 `2`。

### 7.3 验证 DNS 分流与 53 端口透明劫持（局域网终端）

```sh
dig @192.168.10.1 <代理列表内域名>
dig @8.8.8.8 <代理列表内域名>
```
预期：两条命令均返回 `198.18.x.x` Fake-IP。

### 7.4 验证纯 L3 直通与无 `singtun0`（NAS 容器 & R3S）

```sh
# 在 NAS 容器抓包，同时在局域网终端访问代理域名
tcpdump -i tun0 -n net 198.18.0.0/15

# 在 R3S 确认无 singtun0 且防火墙规则表干净
ip link show
nft list ruleset
```
预期：NAS `tun0` 出现双向收发数据包；R3S 仅存在物理口与 `ts0`，无任何第三方自动注入的 `nftables` 规则。