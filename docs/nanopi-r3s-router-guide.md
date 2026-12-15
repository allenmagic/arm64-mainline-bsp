# NanoPi R3S 自建路由器项目完整说明

> 基于三个 GitHub 仓库协作构建：`nanopi-r3s-kernel`（内核裁剪）、`nanopi-r3s-rootfs`（多发行版根文件系统）、`nanopi-r3s-img`（镜像组装与发布中心）。

---

## 目录

1. [项目总览](#1-项目总览)
2. [硬件平台 NanoPi R3S](#2-硬件平台-nanopi-r3s)
3. [仓库一：nanopi-r3s-kernel（内核裁剪）](#3-仓库一nanopi-r3s-kernel内核裁剪)
4. [仓库二：nanopi-r3s-rootfs（rootfs 构建）](#4-仓库二nanopi-r3s-rootfsrootfs-构建)
5. [仓库三：nanopi-r3s-img（镜像组装中心）](#5-仓库三nanopi-r3s-img镜像组装中心)
6. [端到端构建流程](#6-端到端构建流程)
7. [关键设计细节](#7-关键设计细节)
8. [常见问题](#8-常见问题)
9. [文档索引](#9-文档索引)

---

## 1. 项目总览

本项目为 NanoPi R3S（RK3566）自建软路由的完整工具链，最终产物是可直接写入 TF 卡启动的 SD 卡镜像 `rk3566-sd-*.img.gz`。三个仓库职责明确：

| 仓库 | 职责 | 主要产物 |
|------|------|---------|
| `nanopi-r3s-kernel` | 基于 Armbian 框架裁剪专用内核（4 种模式） | `armbian-boot-rk3566-<mode>.tar.gz`（vmlinuz / dtb / u-boot / modules / extlinux.conf） |
| `nanopi-r3s-rootfs` | 构建 5 种发行版的最小化 rootfs，内置路由组件配置 | `<distro>-<infra>-aarch64-rootfs.tar.xz` |
| `nanopi-r3s-img` | Secret 存储 + 镜像组装 + CI 发布入口 | `rk3566-sd-<distro>-<infra>-<mode>-YYYYMMDD.img.gz` |

协作关系：

```text
nanopi-r3s-kernel                nanopi-r3s-rootfs
  Armbian 内核裁剪                多发行版 rootfs 构建
  minimal/docker/ebpf/full        alpine/void/debian/devuan/gentoo
  → boot bundle                  → rootfs tar.xz
              \                         /
               \                       /
                ▼                     ▼
          nanopi-r3s-img（构建中心）
          Secret 存储 + assemble-img.sh + verify-img.sh
          → rk3566-sd-<发行版>-<组件>-<内核模式>.img.gz
```

核心设计：内核和 rootfs 均支持“现场构建”或“从 GitHub Release 下载”两种来源，构建过的资产发布到对应仓库的 Release 后即可被反复复用，快速产出镜像。

### 1.1 技术栈

- 硬件：NanoPi R3S（RK3566，2GB RAM，双千兆网口）
- 内核：Linux 6.18 arm64（Armbian rockchip64-current 分支）
- 系统组件：OpenRC / runit / sysvinit / systemd（随发行版）、nftables、dnsmasq、chrony、openssh
- 组网/代理：sing-box（TUN 透明代理 + 分流）、Tailscale / Headscale、WireGuard、cloudflared
- 构建：GitHub Actions（Ubuntu 24.04 / arm runner）、qemu-user-static 跨架构 chroot、sgdisk/dd 分区与烧写、e2fsprogs

### 1.2 产物命名规则

```text
rk3566-sd-<发行版>-<路由组件>-<内核模式>-YYYYMMDD.img.gz
```

示例：`rk3566-sd-alpine-sing-box-minimal-20260701.img.gz`

---

## 2. 硬件平台 NanoPi R3S

| 类别 | 规格 |
|------|------|
| CPU | Rockchip RK3566，四核 Cortex-A55，最高 1.8GHz |
| 内存 | 2GB LPDDR4/LPDDR4X |
| 网络 | 原生千兆（RTL8211F）+ PCIe 千兆（RTL8111H），共 2 × GbE |
| 存储 | MicroSD（UHS-I SDR104） |
| USB | USB 3.2 Gen1 Type-A × 1；USB-C（供电 5V/2A + 数据） |
| 调试串口 | Debug UART（3Pin 2.54mm，3.3V 电平）；系统控制台为 UART2 `ttyS2`，波特率 1500000 |
| 按钮 | MASK（eMMC 烧录）、User、Power |
| LED | SYS（红）、WAN（绿）、LAN（绿） |
| RTC | HYM8563TS，支持电池供电 |

**镜像默认网口约定**（CI 构建时可用 Secrets/环境变量覆盖）：

| 项目 | 默认值 |
|------|--------|
| root 密码 | `root`（CI 时由 `ROUTER_ROOT_PASSWORD` 覆盖） |
| 主机名 | `nanopi-r3s-<发行版>` |
| WAN | eth0（DHCP） |
| LAN | eth1（当前静态 192.168.8.1，DHCP 池 192.168.8.100–200；后续计划 192.168.10.0/24） |

---

## 3. 仓库一：nanopi-r3s-kernel（内核裁剪）

**Repo**：`git@github.com:allenmagic/nanopi-r3s-kernel.git`（MIT License）

### 3.1 定位

NanoPi R3S 路由器专用最小化内核配置工具链。基于 Armbian build framework，将内核配置项从基线 888 项（y/m）按需裁剪至 860～906 项，vmlinuz 从 28.5 MiB 缩减到 9.0 MiB。

### 3.2 目录结构

```text
nanopi-r3s-kernel/
├── trim-r3s-kernel.sh                  # 内核配置裁剪脚本（A-Z + Docker/eBPF 守卫）
├── olddefconfig-r3s.sh                 # Kconfig 依赖解析（make olddefconfig 封装）
├── config-nanopir3s.conf               # R3S 构建参数（Armbian compile.sh 用）
├── config-example.conf                 # Armbian 官方示例配置
├── samples/
│   ├── linux-rockchip64-current.config.baseline  # 裁剪输入基线（888 y/m）
│   └── linux-rockchip64-current.config.base      # 未裁剪的 Armbian 默认 config
├── kernel/rockchip64-current/
│   └── linux-rockchip64-current.config           # 裁剪产物（按 --mode 产出）
├── extensions/nanopir3s-kconfig.sh     # Armbian 扩展钩子（撤销 Armbian opts 注入）
├── .trim-mode                          # 当前裁剪模式标记（钩子读取）
├── docs/
│   ├── r3s-device.md                   # R3S 硬件规格
│   ├── trim-requirement.md             # 裁剪需求清单（不需要的组件清单）
│   ├── build-r3s-alpine.md             # Alpine Linux 集成指南
│   ├── router-nat-config-2026-08-03.md # 路由 NAT 配置记录
│   └── trim-rounds-2026-06-11.md       # 裁剪迭代记录
├── CLAUDE.md                           # AI 辅助指引
└── LICENSE                             # MIT
```

### 3.3 四种裁剪模式

| 模式 | Docker | eBPF | y/m 数量 | 用途 |
|------|--------|------|----------|------|
| `minimal` | ✗ | ✗ | 860 | 纯路由器，最大裁剪（默认） |
| `ebpf` | ✗ | ✓ | 872 | 网络调试 / cilium / bpftrace / bcc |
| `docker` | ✓ | ✗ | 894 | 跑容器化服务 |
| `full` | ✓ | ✓ | 906 | 全功能 |

> v2.12 数据：minimal = 785=y + 75=m；ebpf = 794=y + 78=m；docker = 820=y + 74=m；full = 829=y + 77=m。

### 3.4 裁剪效果（minimal 模式 vs 上游 Armbian）

| 指标 | 上游 Armbian | v2.12 minimal | 改善 |
|------|-------------|---------------|------|
| vmlinuz | 28.5 MiB | 9.0 MiB | -68.4% |
| 内核模块 | 15.7 MiB / 412 个 | 2.0 MiB / 68 个 | -87.3% / -83.5% |
| kernel deb 包 | 78 MB | 42 MB | -46.2% |
| 可烧录镜像 | 159 MB | 94 MB | -40.9% |

### 3.5 本地裁剪（无需 Armbian 环境）

```bash
cd nanopi-r3s-kernel

./trim-r3s-kernel.sh                    # 默认 minimal（860 y/m）
./trim-r3s-kernel.sh --mode docker      # 894 y/m
./trim-r3s-kernel.sh --mode ebpf        # 872 y/m
./trim-r3s-kernel.sh --mode full        # 906 y/m
./trim-r3s-kernel.sh --help
```

产物写入 `kernel/rockchip64-current/linux-rockchip64-current.config`，同时把模式写入 `.trim-mode` 标记文件。

裁剪原则：

- 只操作 baseline 中“还开着、需要砍”的项，不重复处理已关闭项；
- 走纯 nftables 路线，整段关闭 `NETFILTER_XTABLES` / `xt_*` / iptables / ipset / ebtables 兼容层；
- 砍掉无线（WLAN/BT）、桌面 GPU、虚拟化、冷门文件系统、服务器存储控制器、IPsec（WireGuard 自包含）等不需要的子系统；
- 保留路由器核心：ext4、TUN、WireGuard、GMAC（DWMAC_ROCKCHIP）、RTC（HYM8563）、nftables/NAT/VLAN/PPPoE/bonding。

### 3.6 裁剪守护（红线检查）

`trim-r3s-kernel.sh` 每次运行后自动校验：

- **必须 =y**：WireGuard 密码学链（CURVE25519/BLAKE2S/CHACHA20POLY1305）、ext4、TUN、GMAC 驱动、HYM8563 RTC；
- **至少 =m**：nftables、Netfilter、NAT、VLAN、PPPoE、bonding；
- **反向检查**：WireGuard 依赖链完整性，任一依赖被 disable 即失败。

### 3.7 在 Armbian 中使用

```bash
# 1. 克隆 Armbian build 框架
git clone https://github.com/armbian/build
cd build

# 2. 将本仓库作为 userpatches
rm -rf userpatches
git clone https://github.com/allenmagic/nanopi-r3s-kernel userpatches
mkdir -p userpatches/{atf,crust,kernel,misc,overlay,u-boot}

# 3. 编译内核（读取 config-nanopir3s.conf）
./compile.sh kernel nanopir3s

# 4. 编译 U-Boot
./compile.sh uboot nanopir3s

# 5. 编译完整镜像
./compile.sh nanopir3s
```

裁剪模式传递优先级：**环境变量 `R3S_TRIM_MODE` > userpatches/.trim-mode 标记文件 > 默认 minimal**。

### 3.8 Armbian 扩展钩子（extensions/nanopir3s-kconfig.sh）

在 Armbian `custom_kernel_config` 阶段运行，解决“仅加 `opts_n` 无效”的关键问题：

1. 从 `opts_y` / `opts_m` 数组中**删除** R3S 不需要的项（防止 Armbian 强制注入）；
2. 追加 `opts_n` 作双重保险（BPF 链、AppArmor、systemd cgroup、调试/BTF/Ftrace/Kprobes 等 295+ 项）；
3. 直接修改 `.config`（合并去重后 `sed` 写入 `# CONFIG_X is not set`），对抗 olddefconfig 的 default y / select；
4. docker/ebpf 模式下，将容器/eBPF 相关符号加入 `keep_set`，在所有过滤环节跳过保护，防止“刚开启又被关掉”。

### 3.9 CI：Build All Trimmed Kernels

手动触发，一次并行编译 4 种模式并统一发布：

```text
prepare（统一 tag: kernel-YYYYMMDD）
  ├── build-uboot（与裁剪模式无关，独立编译）
  ├── build-kernel × 4（matrix 并行，ccache 缓存 2G/模式）
  └── release（成功后才发布）
       资产：armbian-boot-rk3566-<mode>.tar.gz
```

下载地址（免 API 免 token，自动取最新）：

```text
https://github.com/allenmagic/nanopi-r3s-kernel/releases/latest/download/armbian-boot-rk3566-<mode>.tar.gz
```

### 3.10 从构建产物提取文件

在 Armbian 构建树根目录执行，`dpkg-deb -x` 解包 `output/debs/` 下的 deb：

- `linux-image-*` → `boot/vmlinuz-*`、`boot/config-*`、`lib/modules/`
- `linux-dtb-*` → `usr/lib/linux-image-*/rockchip/rk3566-nanopi-r3s.dtb`
- `linux-u-boot-*` → `usr/lib/linux-u-boot-current-nanopi-r3s/u-boot-rockchip.bin`

注意排除同名目录下的 `rk3566-nanopi-r3s-lts.dtb`（只用 non-LTS 主线 DTB）。

---

## 4. 仓库二：nanopi-r3s-rootfs（rootfs 构建）

**Repo**：`git@github.com:allenmagic/nanopi-r3s-rootfs.git`（README 标题为 *router-base*，MIT License）

### 4.1 定位

为 NanoPi R3S（aarch64）构建最小化 rootfs，支持 5 种发行版、3 种 INFRA 路由组件组合、跨架构构建（x86_64 宿主 + qemu-user-static）、自动精简打包（xz 极限压缩）、GitHub Actions 自动构建发布。

### 4.2 支持的发型版

| 发行版 | C 库 | Init 系统 | 包管理器 | 状态 |
|--------|------|-----------|----------|------|
| Void Linux | glibc | runit | xbps | ✅ 成熟 |
| Devuan | glibc | sysvinit | apt（mmdebstrap） | ✅ 成熟 |
| Debian | glibc | systemd | apt（mmdebstrap） | ✅ 成熟 |
| Alpine Linux | musl | OpenRC | apk | ✅ 成熟 |
| Gentoo | glibc | OpenRC | emerge/portage | ✅ 成熟 |

### 4.3 INFRA 模式

`INFRA` 环境变量决定部署的路由组件：

| INFRA | DNS | 包含服务 |
|-------|-----|---------|
| `base` | dnsmasq（阿里云 + 腾讯上游） | ssh / chrony / nftables / dnsmasq / tailscale / cloudflared |
| `sing-box` | sing-box DNS server | 同上 + sing-box（dnsmasq 关闭 DNS 仅保留 DHCP） |
| `landscape` | （规划中，占位） | landscape 自带 DNS/DHCP/分流/隧道，与 sing-box 体系互斥 |

产物命名：`<distro>-<infra>-aarch64-rootfs.tar.xz`，如 `void-sing-box-aarch64-rootfs.tar.xz`。

### 4.4 构建命令

```bash
cd nanopi-r3s-rootfs

# 基础构建（自动 sudo 提权）
sudo ./distros/void/build.sh

# 构建并打包为 .tar.xz
sudo PACK=1 ./distros/void/build.sh

# sing-box 栈 + 国内镜像源
sudo INFRA=sing-box REPO=tuna PACK=1 ./distros/alpine/build.sh

# 自定义参数
sudo BUILD_BASE=/tmp/my-build ROOT_PASSWORD=secret HOSTNAME_VAL=my-router \
  ./distros/debian/build.sh
```

### 4.5 构建环境变量

| 变量 | 默认值 | 说明 |
|------|--------|------|
| `REPO` | 官方源 | 镜像别名（`tuna` / `tsinghua` / `aliyun`）或完整 URL |
| `BUILD_BASE` | `build/<distro>` | 构建输出目录 |
| `ROOTFS` | `build/<distro>/<distro>-rootfs` | rootfs 具体路径 |
| `CACHE_DIR` | `build/<distro>/cache` | 下载缓存 |
| `ARCH` | `aarch64` | 目标架构 |
| `INFRA` | `base` | 路由组件（base / sing-box；landscape 规划中，暂不可选） |
| `PACK` | `0` | `1` 时构建后打包 `.tar.xz` |
| `ROOT_PASSWORD` | `root` | root 用户密码 |
| `HOSTNAME_VAL` | `nanopi-r3s-<distro>` | 主机名 |
| `SUITE` | stable | Debian/Devuan 发行版套件（可 testing） |

### 4.6 密钥注入

全部可选，未设置则跳过：

| 变量 | 注入到 |
|------|--------|
| `SSH_PRIVATE_KEY` | `/root/.ssh/id_ed25519`（路由器出站身份） |
| `SSH_PUBLIC_KEY` | `/root/.ssh/id_ed25519.pub` |
| `TAILSCALE_AUTH_KEY` | `/etc/tailscale/authkey` |
| `HEADSCALE_AUTH_KEY` | sing-box config.json 中 `__ROUTER_HEADSCALE_AUTH_KEY__` 占位符 |
| `CLOUDFLARED_TOKEN` | `/etc/cloudflared/config.yml` 的 token 字段 |

两种方式：

- 命令行直接传：`sudo TAILSCALE_AUTH_KEY=tskey-auth-xxx PACK=1 ./distros/void/build.sh`
- `.env` 文件（推荐，已被 .gitignore 排除）：复制 `.env.example` 编辑后构建时自动加载。

`tools/inject-secrets.sh` 支持两种模式：

- `write <rootfs>`：宿主机执行，把环境变量写入 rootfs 临时目录 `/opt/installer/tmp`；
- 默认 `deploy`：chroot 内执行，从临时目录部署 SSH 密钥（含 gitea/github 的 ssh config）、Tailscale authkey、Headscale 占位符替换、cloudflared token。

### 4.7 三段式 package.list

每个发行版的 `package.list` 分三段：

```text
# ========== base ==========
[pm] openssh
[dl@https://.../cloudflared] /usr/local/bin/cloudflared

# ========== sing-box ==========
[pm] sing-box
[dl@URL] ...

# ========== landscape ==========
```

- `[pm] 包名`：走系统包管理器（apk / xbps / apt / emerge）；
- `[dl@URL] 目标路径`：直接下载安装（tailscale、sing-box、cloudflared 等仓库缺失的二进制）；
- `sing-box` 段仅在 `INFRA=sing-box` 时安装。

### 4.8 目录结构

```text
nanopi-r3s-rootfs/
├── distros/<os>/          # 各发行版构建定义
│   ├── build.sh           #   rootfs 构建入口（下载基础系统 + chroot）
│   ├── setup.sh           #   chroot 内初始化（装包 + 部署配置 + 系统设置）
│   ├── service.sh         #   按 init 系统启用服务
│   ├── network.sh         #   生成发行版原生网络配置
│   ├── check.sh           #   构建完整性检查（服务未启用会中止）
│   └── package.list       #   三段式包列表
├── lib/
│   ├── arch-detect.sh     #   架构识别 / qemu 检测
│   ├── chroot-helper.sh   #   通用 chroot 挂载/卸载/执行
│   ├── download-helpers.sh #  下载函数（_dl_url / _gh_latest_tag）
│   └── slim-rootfs.sh     #   精简（locale/man/缓存/strip）+ xz 打包
├── base/                  # 通用路由器配置（始终部署）
│   ├── dnsmasq.conf + dnsmasq.d/   # DNS + DHCP（占位符由 network.sh 替换）
│   ├── nftables.nft + nftables.d/  # 防火墙（NAT / filter / 防洪水）
│   ├── sysctl.d/          # 80-performance.conf + 90-router.conf
│   ├── modules-load.d/    # 开机加载 tun / wireguard
│   ├── local.d/           # 启动脚本（LED、硬件微调）
│   ├── init/{openrc,runit,sysvinit,systemd}/  # 各 init 服务文件
│   └── tailscale/         # tailscale 基础配置
├── sing-box/              # sing-box 专属配置（INFRA=sing-box 叠加）
│   ├── sing-box/config.json + rules/
│   └── dnsmasq.d/99-disable-dns-server.conf
├── landscape/             # landscape 体系（占位）
├── templates/             # tera 模板（dnsmasq/nftables/sysctl/sing-box 等）
├── schema/                # 三层配置示例（workspace / location / site）
├── network.env            # 网络拓扑唯一数据源
├── tools/
│   ├── render.sh          # tera 渲染主流程（build/runtime 通用）
│   ├── inject-secrets.sh  # 密钥注入
│   ├── chroot-in.sh / chroot-exit.sh
│   └── versions.toml      # 外部二进制版本固化
└── docs/                  # 设计文档与 changelog
```

### 4.9 网络配置体系

`network.env` 是全局网络拓扑唯一数据源（WAN/LAN 接口、DHCP 范围、租期等），各发行版的 `network.sh` 读取后：

1. 替换 dnsmasq.d / nftables.d 中的 `__LAN_IFACE__`、`__LAN_IP__`、`__DHCP_RANGE_*__` 等占位符；
2. 生成该发行版原生网络配置文件（Alpine/Debian 为 `/etc/network/interfaces`，Void/Gentoo 走各自方式）。

另有 schema 驱动的三层配置（`workspace` → `location` → `site`，site 优先级最高），配合 `templates/` 下的 tera 模板，可在一个路由器配置仓库中管理多地点、多设备（DHCP 固定绑定、上游 DNS、时区等）。

### 4.10 防火墙与系统调优（base/ 配置）

**nftables**（`nftables.nft` + `nftables.d/`）：

- `00-inet-vars.nft`：定义 WAN/LAN/WG/TS/TUN 接口、端口（WG 51820、TS 41641、SSH 22、DNS 53）、网段变量；
- `10-inet-nat.nft`：WAN 出口 masquerade + VPN→LAN 访问内网 NAT，PREROUTING 保护代理服务器流量；
- `20-inet-filter.nft`：INPUT/FORWARD/OUTPUT 三条链默认 drop；允许已建立连接；WAN 侧 SYN flood 限速（100/s）并动态黑名单 1h；ICMP 限速；仅放行 LAN/VPN/TUN 的 SSH/DNS/DHCP；flowtable 硬件卸载加速转发；TCP MSS clamping。

**sysctl**：

- `80-performance.conf`：conntrack 超时收紧、TCP/UDP 内存上限（防 2GB 小内存 OOM）、BBR + fq、RPS 多队列、`swappiness=10`；
- `90-router.conf`：IPv4 转发开启、IPv6 全局关闭、rp_filter 三层策略（`all=0` 兼容 tproxy，物理口最终 max(0,2)=2，VPN 口 =0）、ARP 缓存提升、ICMP/redirect/源路由安全加固。

**modules-load.d**：开机加载 `tun`、`wireguard`。

**服务启动顺序**（changelog 2026-07-31 统一）：

```text
nftables → dnsmasq → ssh/chrony → tailscaled/cloudflared → sing-box
```

先加载防火墙，避免网络服务暴露窗口期。

### 4.11 rootfs 精简与打包

`lib/slim-rootfs.sh`：

- 删除 locale / i18n / man / doc；
- 清空包管理器缓存（自动适配 xbps / apt / apk）；
- strip 二进制调试符号（按目标架构自动选 strip 工具）；
- xz 极限压缩打包（`-9e -T0`）；
- 可选 `KEEP_PKG_DB=1` 保留包数据库。

### 4.12 CI：Build Router Rootfs

参数：`distro`（all / 5 个发行版）、`infra`（all / base / sing-box）、`mirror`（default / tuna）。

流程：

```text
prepare（计算 distro × infra 矩阵）
  └── build[]（matrix 并行，ubuntu-24.04-arm）
        ├─ mmdebstrap/debootstrap 或 minirootfs/xbps 基础系统
        ├─ chroot 内 setup.sh（装包、配置串口 ttyS2@1500000、SSH、服务启用）
        ├─ check.sh 构建完整性检查（服务未启用 → 中止）
        └─ slim-rootfs 精简打包
              ↓
        release（tag: nanopi-r3s-rootfs-YYYYMMDD）
```

下载地址：

```text
https://github.com/allenmagic/nanopi-r3s-rootfs/releases/latest/download/<distro>-<infra>-aarch64-rootfs.tar.xz
```

---

## 5. 仓库三：nanopi-r3s-img（镜像组装中心）

**Repo**：`git@github.com:allenmagic/nanopi-r3s-img.git`

### 5.1 定位

镜像构建中心：Secret 存储 + img 组装 + CI 入口。整合另外两个仓库，最终产出可启动的 SD 卡镜像。

### 5.2 快速开始（烧录）

从 [Releases](https://github.com/allenmagic/nanopi-r3s-img/releases) 下载最新镜像：

```bash
gunzip -c rk3566-sd-alpine-sing-box-minimal-*.img.gz | sudo dd of=/dev/sdX bs=4M status=progress
# 或
zcat rk3566-sd-alpine-sing-box-minimal-*.img.gz | sudo dd of=/dev/sdX bs=4M status=progress
```

插入 R3S 上电即可。串口登录：UART2 `ttyS2`，波特率 **1500000**。

### 5.3 目录结构

```text
nanopi-r3s-img/
├── .github/workflows/
│   ├── build-router-imgs.yml        # 主 CI workflow
│   └── test-build-from-kernel-release.yml  # 测试：从内核 Release 快速构建
├── assemble-img.sh                  # 镜像组装（kernel+dtb+uboot+rootfs → .img.gz）
├── verify-img.sh                    # 镜像内容校验
├── local-build.sh                   # 本地构建脚本
├── dashboard/                       # Go 监控面板（Web UI + REST API，嵌入式 index.html）
│   ├── main.go
│   └── index.html
├── scripts/
│   ├── genimage-rk3566.cfg          # genimage 分区布局
│   ├── inject-secrets.sh            # 宿主机直写密钥（release 模式用）
│   ├── kernel-builtin-required.txt  # 内置内核模块检查清单
│   ├── welcome.sh                   # 首次登录欢迎信息
│   └── bin/                         # 运行期管理工具
├── docs/build-guide.md              # 完整构建指南
├── docs/optimize-plan-multi-distro-kernel-mode-img-build.md  # 重构方案
├── README.md
└── AGENTS.md / CLAUDE.md
```

### 5.4 CI：Build Router SD Images

手动触发参数：

| 参数 | 默认 | 选项 |
|------|------|------|
| `kernel_mode` | `minimal` | minimal / docker / ebpf / full |
| `dist_os` | `all` | all / alpine / void / debian / devuan / gentoo |
| `infra` | `base` | base / sing-box |
| `mirror` | `default` | default / tuna |
| `rootfs_source` | `build` | build（现场构建）/ release（从 Release 下载） |
| `kernel_source` | `build` | build（现场编译 Armbian）/ release（从 Release 下载） |

**四种组合模式**：

| kernel_source | rootfs_source | 行为 | 预计耗时 |
|---------------|---------------|------|---------|
| build | build | 全量现场构建 | 60–90 分钟 |
| build | release | 现场编内核 + 下载 rootfs | ~60 分钟 |
| release | build | 下载内核 + 现场构建 rootfs | 10–30 分钟 |
| release | release | 全 Release 快速构建 | ~5 分钟 |

**Job 流程**：

```text
prepare_release（计算矩阵 + 创建 router-YYYY-MM-DD Release）
      ├── build_kernel      （kernel_source=build 时）Armbian 编译 → boot bundle
      ├── build_rootfs[]    （rootfs_source=build 时）matrix 并行 5 发行版
      └── build_dashboard   Go 编译 arm64 binary（UPX 压缩）
               ↓
      build_img[]（每个发行版一个，matrix 并行）
            ├─ 获取 boot bundle / rootfs（artifact 或 Release）
            ├─ 解压 → 密钥注入（release 模式）→ assemble-img.sh 组装
            ├─ verify-img.sh 校验
            └─ 上传 img.gz 到 Release
               ↓
      release（统一发布，任一失败则跳过发布）
```

**Release 约定**：

- tag：`router-YYYY-MM-DD`（同日重复触发自动更新，`overwrite_files: true`）；
- 资产：`rk3566-sd-<distro>-<infra>-<mode>-YYYYMMDD.img.gz` + `.sha256` + dashboard；
- 全部构建成功才发布，任一发行版失败不影响其他发行版发布。

**所需 GitHub Secrets**：

| Secret | 说明 |
|--------|------|
| `ROUTER_ROOT_PASSWORD` | root 用户密码 |
| `ROUTER_SSH_PRIVATE_KEY` | SSH 私钥（注入 `/root/.ssh/id_ed25519`，路由器本机出站身份） |
| `ROUTER_SSH_PUBLIC_KEY` | SSH 公钥（`/root/.ssh/id_ed25519.pub`） |
| `ROUTER_TAILSCALE_AUTH_KEY` | Tailscale auth key |
| `ROUTER_HEADSCALE_AUTH_KEY` | Headscale auth key（替换 sing-box 占位符） |
| `ROUTER_CLOUDFLARED_TOKEN` | Cloudflared token |

> 注意：**不注入 authorized_keys**。SSH 密钥对是路由器本机出站身份；如需从电脑 SSH 登录路由器，烧录后在路由器上手动添加公钥。

### 5.5 镜像组装（assemble-img.sh）

输入目录结构：

```text
input/
  vmlinuz-*               # 内核
  u-boot-rockchip.bin     # U-Boot（idbloader + FIT 合并镜像）
  rk3566-nanopi-r3s.dtb   # 设备树
  lib/modules/            # 内核模块（可选，合并到 rootfs）
  rootfs/                 # rootfs 目录
```

用法：`sudo bash assemble-img.sh <输入目录> [--output 路径] [--distro 发行版]`

流程：

1. 复制 rootfs；
2. 组装 `/boot`（vmlinuz、DTB、u-boot-rockchip.bin）；
3. 合并内核模块（含源/目标完整性校验与 modules.dep 检查）；
4. 生成 `extlinux.conf`（TIMEOUT 10，root=/dev/mmcblk1p1，console=ttyS2,1500000）；
5. `sgdisk` 创建 GPT 分区表（分区 1 从 sector 32768/16MB 开始，type 8300），`dd` 写入 u-boot 到 sector 64（32KB，GPT 保留区）；
6. `mkfs.ext4`（随机 UUID，label `<distro>-root`），挂载后拷贝 rootfs，`losetup -d` 释放；
7. `gzip` 压缩为 `.img.gz`。

> dashboard 安装、密钥注入、服务自启等由 CI 在调用本脚本前后完成（rootfs 构建时注入或 release 模式下由 `scripts/inject-secrets.sh` 直写）。

### 5.6 镜像校验（verify-img.sh）

```bash
sudo bash verify-img.sh ./rk3566-sd-alpine-sing-box-minimal-*.img.gz
```

校验项：

- GPT 分区表；
- u-boot 写入（sector 64 + RK33 magic）；
- extlinux.conf（TIMEOUT / 串口 / root 设备）；
- vmlinuz（ARM64 ELF）；
- DTB（FDT magic）；
- 内核模块数量；
- inittab 串口、`/sbin/init`；
- 关键路由服务（nftables / sing-box / tailscale，INFRA=base 时 sing-box 降级为 WARN）；
- dashboard 二进制；
- SSH 密钥注入状态；
- 根分区可读写挂载。

退出码 0 = 全部必选检查通过；非 0 = 失败数量。CI 中可通过 `VERIFY_ANNOTATIONS=1` 输出 GitHub Annotations。

### 5.7 本地构建（local-build.sh）

前置依赖：

```bash
sudo apt-get install -y gdisk e2fsprogs gzip wget git
# 跨架构构建（x86 宿主）还需要：
sudo apt-get install -y qemu-user-static binfmt-support
docker run --rm --privileged tonistiigi/binfmt --install arm64
```

常用命令：

```bash
# 完整构建：内核 + rootfs + 组装
sudo bash local-build.sh --kernel-mode minimal --dist-os alpine

# 跳过内核编译（复用上次 boot bundle）
sudo bash local-build.sh --skip-kernel --dist-os void

# 跳过 rootfs 构建（使用已有 tar.xz）
sudo bash local-build.sh --skip-kernel --skip-rootfs \
  --rootfs-file ./alpine-sing-box-aarch64-rootfs.tar.xz
```

全部参数：

```text
--kernel-mode MODE   内核裁剪模式 minimal|docker|ebpf|full（默认: minimal）
--skip-kernel        跳过内核编译，复用已有 boot bundle
--dist-os OS         目标发行版 alpine|void|debian|devuan|gentoo（默认: alpine）
--skip-rootfs        跳过 rootfs 构建，需配合 --rootfs-file
--rootfs-file F      本地 rootfs tar.xz 路径
--infra INFRA        路由组件 base|sing-box（默认: base）
--mirror MIRROR      镜像源别名 default|tuna（默认: default）
--armbian-dir DIR    Armbian build 目录（默认: ./armbian-build）
--rootfs-repo DIR    nanopi-r3s-rootfs 目录（默认: 自动 clone）
--dashboard F        dashboard 二进制路径（可选）
```

Secret 通过 `.env` 文件（已 gitignore）或环境变量传入：

```bash
ROUTER_ROOT_PASSWORD=mysecret
ROUTER_SSH_PRIVATE_KEY="$(cat ~/.ssh/id_ed25519)"
ROUTER_SSH_PUBLIC_KEY="$(cat ~/.ssh/id_ed25519.pub)"
ROUTER_TAILSCALE_AUTH_KEY=tskey-auth-xxx
```

产物输出到 `local-build-output/`。

### 5.8 dashboard 监控面板

Go 编写的单二进制 Web 面板（`CGO_ENABLED=0` + UPX 压缩，arm64），`index.html` 通过 `go:embed` 内嵌：

- 页面：深色主题、Tailwind CSS；
- REST API：`/api/health`、`/api/overview`、`/api/network/traffic`、`/api/hosts`、`/api/system`、`/api/services`、`/api/metrics`、`/api/host-aliases`；
- 能力：CPU/内存/磁盘/温度、网口流量、局域网主机发现（dnsmasq 租约 + ARP + 主机名缓存）、服务状态、指标，支持主机别名配置。

### 5.9 运行期管理工具（部署到 /usr/local/bin/）

| 工具 | 说明 |
|------|------|
| `menu` | Whiptail TUI 主菜单（联网设置/广告拦截/代理分流/局域网/日志/LBU 持久化） |
| `network-setup` | 联网向导（DHCP / PPPoE / 静态），更新 nftables 变量 |
| `network-monitor.sh` | 网络连接监控（5 分钟周期，故障自动重启 + failsafe） |
| `service-guardian.sh` | 服务守护（nftables / dnsmasq / sing-box 未运行则自动重启） |
| `client-mgr` | LAN 客户端管理（租约 + 静态绑定） |
| `update-adblock` | 下载 anti-ad.net 广告列表 → dnsmasq 规则 |
| `update-gfwlist.sh` | 下载 GFWList → dnsmasq nftset 分流规则 |
| `update_proxy_nodes.py` | 机场订阅解析（ss:// 等，框架示例） |

另有首次登录 `welcome.sh` 欢迎页（系统信息 + 广告/代理规则计数 + 网络模式提示）。

### 5.10 路由功能

- **防火墙**：nftables NAT + 转发，WAN/LAN 分离，SYN flood 防护 + 动态黑名单，flowtable 卸载；
- **代理**：sing-box TUN 入站（`singtun0`，接管 eth1），默认直连 + 清单域名 `yunshu-domains` 走 NAS proxy（`192.168.10.10:7890`）；R3S 本机不再运行 podman / YunShu；
- **DNS**：base 模式 dnsmasq 上游阿里/腾讯；sing-box 模式由 sing-box DNS 接管（清单域名问 NAS dnsmasq 取 fake-IP，其余本地解析）；
- **VPN**：Tailscale（authkey 注入，`netfilterMode: off` 由 nftables 管理）、Headscale 端点（sing-box tailscale endpoint）、WireGuard；
- **NTP**：chrony；
- **隧道**：cloudflared（token 注入）。

### 5.11 路由策略速览（sing-box）

默认策略是**“默认直连、清单代理”**，而非全局代理：

1. `singtun0` 接管 LAN（eth1）流量，`auto_route` + `auto_redirect`；
2. DNS：清单域名 → NAS dnsmasq（`192.168.10.10:53`，返回 fake-IP）；其余 → 阿里/腾讯 DNS；
3. 路由：清单域名 / `198.18.0.0/15` → `nas-proxy`；Tailscale / 私网 → `direct-out`；
4. DNS 缓存 8192 条，`ipv4_only`。

---

## 6. 端到端构建流程

### 6.1 首次构建（全量）

1. **构建内核**（约 60 分钟，只需一次）：触发 nanopi-r3s-kernel 的 **Build All Trimmed Kernels** → 自动并行编译 4 种模式并发布 `kernel-YYYYMMDD` Release；
2. **构建 rootfs**（每发行版 10–30 分钟）：触发 nanopi-r3s-rootfs 的 **Build Router Rootfs**（distro=all）→ 发布 `nanopi-r3s-rootfs-YYYYMMDD` Release；
3. **组装镜像**（约 5 分钟）：触发 nanopi-r3s-img 的 **Build Router SD Images**，参数选 `kernel_source=release`、`rootfs_source=release`、`dist_os=all`、`infra=base|sing-box`、`kernel_mode=minimal`。

### 6.2 后续构建（快速）

资产已发布后只需执行第 3 步，几分钟内即可产出新镜像；更换 `infra` / `dist_os` / `kernel_mode` 参数无需重新编译任何东西。

### 6.3 本地端到端

```bash
sudo bash local-build.sh --kernel-mode minimal --dist-os alpine --infra sing-box
```

或混合模式（内核/rootfs 分别复用 Release 资产）：

```bash
sudo bash local-build.sh --skip-kernel --skip-rootfs \
  --rootfs-file ./void-sing-box-aarch64-rootfs.tar.xz
```

---

## 7. 关键设计细节

### 7.1 内核裁剪的“双保险 + 直写”机制

单纯向 Armbian 追加 `opts_n` 无效（Armbian 先处理 opts_n 再处理 opts_y/opts_m）。因此扩展钩子采用：

1. **过滤**：从 `opts_y` / `opts_m` 中删除不需要的符号；
2. **追加**：`opts_n` 兜底；
3. **直写**：合并全部禁用清单直接 sed 写入 `.config`，对抗 olddefconfig 的 default y / select；
4. **keep_set**：docker/ebpf 模式下保护容器/eBPF 依赖闭包不被误关。

### 7.2 资产复用与缓存

- 内核 CI 使用 `actions/cache` 按模式隔离缓存（`CCACHE_MAXSIZE=2G`/模式，总量压在 GitHub 免费 10GB 额度内），同模式重复构建 60min → 15–20min；
- Release 资产通过 `/releases/latest/download/<asset>` 免 API 免 token 下载，自动取最新；
- 同日重复触发使用同名 tag，`overwrite_files: true` 自动覆盖，不产生重复 Release。

### 7.3 密钥注入双路径

- **build 模式**：rootfs 构建时（chroot 内）由 `inject-secrets.sh deploy` 注入，产出的 rootfs 资产含密钥；
- **release 模式**：下载的 rootfs 资产是干净的，由 img CI 的 `scripts/inject-secrets.sh` 在宿主机直接写入（无需 chroot）。

### 7.4 镜像布局

```text
sector 0         GPT header
sector 64 (32KB) u-boot-rockchip.bin（GPT 保留区，不进分区表）
16MB             ext4 rootfs（label: <distro>-root，UUID 随机生成）
```

启动链：U-Boot → extlinux.conf → vmlinuz + DTB → rootfs（root=/dev/mmcblk1p1）。

---

## 8. 常见问题

### 8.1 release 模式下载 403？

`/releases/latest/download/<asset>` 免认证不会 403。如遇到请确认：资产名拼写正确（如 `armbian-boot-rk3566-<mode>.tar.gz` 的 mode 与 Release 一致）、对应仓库 Release 已发布（内核/rootfs 首次需先手动构建）。

### 8.2 提示 Node.js 20 deprecated？

所有 workflow 已升级到 Node 24 版本 action（checkout@v6 / upload-artifact@v7 / download-artifact@v8 / softprops@v3），若再看到提示说明有新版本 action 引入，需升级。

### 8.3 verify-img.sh 报服务未启用？

- 确认 `rootfs_source=release` 时 nanopi-r3s-rootfs Release 的资产更新时间晚于服务相关修复提交；
- 服务检查为 warn 级别，不影响发布；真正未启用的 rootfs 会在构建时被 `check.sh` 拦截。

### 8.4 同一天重复触发 Release 会怎样？

同名 tag 自动更新，新资产覆盖旧资产，不会产生重复 Release。

### 8.5 跨架构构建报 qemu 相关错误？

确认已安装 `qemu-user-static binfmt-support` 并执行 `docker run --rm --privileged tonistiigi/binfmt --install arm64`（需要 F flag 才能在 chroot 内自动解析）。

---

## 9. 文档索引

### nanopi-r3s-kernel

- [README.md](nanopi-r3s-kernel/README.md) — 使用说明
- [docs/r3s-device.md](nanopi-r3s-kernel/docs/r3s-device.md) — 硬件规格
- [docs/trim-requirement.md](nanopi-r3s-kernel/docs/trim-requirement.md) — 裁剪需求清单
- [docs/build-r3s-alpine.md](nanopi-r3s-kernel/docs/build-r3s-alpine.md) — Alpine 集成指南
- [docs/trim-rounds-2026-06-11.md](nanopi-r3s-kernel/docs/trim-rounds-2026-06-11.md) — 裁剪迭代记录
- [docs/router-nat-config-2026-08-03.md](nanopi-r3s-kernel/docs/router-nat-config-2026-08-03.md) — NAT 配置记录
- [config-nanopir3s.conf](nanopi-r3s-kernel/config-nanopir3s.conf) — Armbian 构建参数

### nanopi-r3s-rootfs

- [README.md](nanopi-r3s-rootfs/README.md) — 使用说明
- [distros/alpine/README.md](nanopi-r3s-rootfs/distros/alpine/README.md) 等 — 各发行版构建说明
- [base/nftables.d/nftables-rules.md](nanopi-r3s-rootfs/base/nftables.d/nftables-rules.md) — nftables 规则说明
- [base/sysctl.d/配置说明.md](nanopi-r3s-rootfs/base/sysctl.d/配置说明.md) — sysctl 调优说明
- [sing-box/sing-box/sing-box配置说明.md](nanopi-r3s-rootfs/sing-box/sing-box/sing-box配置说明.md) — sing-box 配置说明
- [schema/](nanopi-r3s-rootfs/schema/) — workspace/location/site 三层配置示例
- [docs/network-config-refactor.md](nanopi-r3s-rootfs/docs/network-config-refactor.md) — 网络配置重构
- [docs/landscape-deployment-design.md](nanopi-r3s-rootfs/docs/landscape-deployment-design.md) — Landscape 集成设计
- [docs/wechat-article.md](nanopi-r3s-rootfs/docs/wechat-article.md) — 项目背景文章
- [docs/changelog/](nanopi-r3s-rootfs/docs/changelog/) — 更新记录

### nanopi-r3s-img

- [README.md](nanopi-r3s-img/README.md) — 使用说明
- [docs/build-guide.md](nanopi-r3s-img/docs/build-guide.md) — 完整构建指南（CI 参数、Release 快速构建、本地构建、FAQ）
- [docs/optimize-plan-multi-distro-kernel-mode-img-build.md](nanopi-r3s-img/docs/optimize-plan-multi-distro-kernel-mode-img-build.md) — 多发行版重构方案
- [dashboard/pr.md](nanopi-r3s-img/dashboard/pr.md) — dashboard 相关说明

---

*文档生成时间：2026-08-03，基于三个仓库当前 main 分支内容整理。*
