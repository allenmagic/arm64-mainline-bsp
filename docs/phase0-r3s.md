# Phase 0：NanoPi R3S 纯主线构建验证

日期：2026-12-02

## 范围

- 板卡：`friendlyelec/nanopi-r3s`（RK3566）
- 模式：`minimal`
- 内核：Linux `v6.18.66`
- U-Boot：`v2026.01`
- rkbin：`3e288fe814e059dd06833495f845cab04ac20a5c`
- 构建环境：`docker/Dockerfile`（Ubuntu 24.04 + aarch64 交叉工具链）

## 两轮结果

| 方案 | 内核配置 | Image | 模块 | BSP tar |
|---|---|---|---|---|
| 第一轮：`make defconfig` + 粗粒度 features | 2475 `=y` + 585 `=m` | 33 MiB | 720 个 / 28 MiB | 22 MiB |
| 第二轮：`allnoconfig` + whitelist profile | 871 `=y` + 8 `=m` | 9.7 MiB | 8 个 / 452 KiB | 5.4 MiB |
| 第三轮：profile + `40-safe-cuts` | **851 `=y` + 6 `=m`** | **约 9.6 MiB** | **6 个** | 约 5.4 MiB |

第三轮使用纯 fragment profile：

```text
kernel/profiles/rockchip/rk3566/6.18/minimal/
├── 10-whitelist.cfg      # 879 个 y/m
├── 20-values.cfg         # 6 个非 tristate 值
├── 30-auto-deny.cfg      # allnoconfig 自动开启但不需要的项
└── 40-safe-cuts.cfg      # 安全裁剪：NFT_FIB/NF_LOG/XZ/RK808 RTC 等
```

`40-safe-cuts` 保留：

- `NFT_QUEUE` / `NETFILTER_NETLINK_QUEUE`：minimal 也要支持 sing-box；
- `LEDS_TRIGGER_NETDEV` / `LEDS_TRIGGER_HEARTBEAT`：网口灯与 SYS LED。

验证结果：`allnoconfig + profile + SoC/Board/Series` 与已验证配置对比：

```text
missing=0  extra=0  value_diff=0
```

whitelist 来源是现有 `nanopi-r3s-kernel` 的 `trim-r3s-kernel.sh --mode minimal`
结果（输入 baseline 为 Linux 6.18.35 / Armbian rockchip64-current），
再用 `v6.18.66` 校验。

## 最终产物

| 项目 | 结果 |
|---|---|
| 内核 `Image` | 约 9.6 MiB，ARM64 boot executable |
| 内核 release (`uname -r`) | `6.18.66-friendlyelec-nanopi-r3s-minimal` |
| 内核配置 | 851 `=y` + 6 `=m` |
| 模块 | 6 个 `.ko`（`INSTALL_MOD_STRIP=1`） |
| DTB | 111 KiB，`DTC_FLAGS=-@`，4 个 mode overlay 合成成功 |
| U-Boot | 9,479,168 bytes（`min_size_bytes` 8,912,896 校验通过） |
| BSP 归档 | `friendlyelec-nanopi-r3s-minimal-6.18.66.tar.zst`，约 5.4 MiB |
| `check-config.sh` | minimal 红线断言通过 |
| `verify-bsp.sh` | 通过 |

## Docker profile

```text
kernel/profiles/rockchip/rk3566/6.18/docker/
├── 10-whitelist.cfg
├── 20-values.cfg
├── 30-auto-deny.cfg
└── 40-safe-cuts.cfg      # 不关闭 NFT_FIB_*
```

| 项目 | 结果 |
|---|---|
| 配置 | 912 `=y` + 16 `=m` |
| `Image` | 11,395,080 B（约 10.9 MiB） |
| 模块 | 17 个（veth/bridge/macvlan/ipvlan/binfmt_misc/fuse/vxlan/r8169/nft_queue/...） |
| BSP tar | `friendlyelec-nanopi-r3s-docker-6.18.66.tar.zst`，6.4 MiB |
| `uname -r` | `6.18.66-friendlyelec-nanopi-r3s-docker` |

容器闭包已验证：

```text
NAMESPACES=y USER_NS=y CGROUPS=y MEMCG=y
OVERLAY_FS=y VETH=m BRIDGE=m
MACVLAN=m IPVLAN=m BINFMT_MISC=m SECCOMP=y
NFT_FIB_INET=y NFT_QUEUE=m NETFILTER_NETLINK_QUEUE=m
NETFILTER_XTABLES=(not set)   # 纯 nftables
```

golden 对照：

```text
tests/golden/rockchip/rk3566/6.18/docker.config
```

## 已验证的 DTB 状态

合并 `minimal` 的 4 个 overlay 后：

```text
vop@fe040000          disabled
hdmi@fe0a0000         disabled
gpu@fde60000          disabled
video-codec@fdea0400  disabled   # vpu
video-codec@fdee0000  disabled   # vepu
rga@fdeb0000          disabled
```

aliases：

```text
ethernet0 -> /ethernet@fe010000   # GMAC1
mmc0      -> /mmc@fe310000        # eMMC
mmc1      -> /mmc@fe2b0000        # SD
```

## 构建期间确认/修正的问题

1. **RK8xx regulator 符号名**：内核是 `CONFIG_REGULATOR_RK808`，不是 `CONFIG_REGULATOR_RK8XX`。
2. **Rockchip PCIe 符号名**：内核是 `CONFIG_PCIE_ROCKCHIP_DW_HOST`，不是 `CONFIG_PCIE_DW_ROCKCHIP`（后者是 U-Boot 的写法）。
3. **网口顺序**：
   - 内核：`CONFIG_R8169=m`，PCIe RTL8111H 晚于内置 GMAC 加载，GMAC 先注册为 `eth0`。
   - U-Boot：没有模块机制；R3S 的 `uboot.cfg` 已显式 `# CONFIG_RTL8169 is not set`，U-Boot 阶段只用 GMAC。
   - DTS 的 `ethernet0 = &gmac1` 是第二层保护。
4. **U-Boot MAC 派生**：v2026.01 的实际依赖是
   `CONFIG_MISC_INIT_R + CONFIG_HASH + CONFIG_SHA256 + CONFIG_ROCKCHIP_OTP/EFUSE`，
   不是 `CONFIG_NET_BOARD_ETHADDR`。R3S 的 `uboot.cfg` 已显式声明。
5. **裁剪 profile**：单纯从 `make defconfig` + 少量 features 出发无法接近 9 MiB；
   当前以 `kernel/profiles/.../minimal/{10-whitelist,20-values,30-auto-deny}.cfg`
   的纯 fragment profile 承载，构建基线为 `allnoconfig`。
6. **`uname -r`**：由 mode profile 的 `20-values.cfg` 设置
   `CONFIG_LOCALVERSION="-friendlyelec-nanopi-r3s-<mode>"`，因此
   `KERNEL_RELEASE=<KERNEL_VERSION>-friendlyelec-nanopi-r3s-<mode>`；
   `BOARD_META.env` 同时包含 `KERNEL_VERSION`（基础版本）与 `KERNEL_RELEASE`（`uname -r`）。

## 已知限制

- 还没有在 R3S 实机上验证启动、网口顺序和 MAC 稳定性。
- `kernel/features` 仍然只是骨架；`minimal` 已切换到纯 profile，`docker`/`nas`/`media` 尚未生成对应 profile。
- profile 的 `30-auto-deny.cfg` 需要随内核大版本升级重新核对；CI 应增加 `tests/golden/` diff。
- E20C 暂无实物，暂不参与近期构建。

## 产物

```text
cache/build/linux-r3s-minimal-profile2/
cache/build/linux-r3s-docker-profile/
cache/build/uboot-r3s/u-boot-rockchip.bin
output/friendlyelec-nanopi-r3s-minimal-6.18.66/
output/friendlyelec-nanopi-r3s-minimal-6.18.66.tar.zst
output/friendlyelec-nanopi-r3s-docker-6.18.66/
output/friendlyelec-nanopi-r3s-docker-6.18.66.tar.zst
```

`output/` 只保留标准 BSP 目录与 tar；合并后的 DTB 位于
`output/friendlyelec-nanopi-r3s-minimal-6.18.66/boot/dtbs/rockchip/`。
`cache/` 和 `output/` 均在 `.gitignore` 中，不进入仓库。
