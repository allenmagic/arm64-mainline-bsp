# 多设备 ARM64 主线 BSP 构建系统需求文档

## 1. 项目背景与目标

### 1.1 背景

随着支持设备从单一的 NanoPi R3S 扩展至 Radxa E20C 及后续更多 ARM64 开发板（如 R2S、R5S、E52C 等），传统的“单板独立仓库/独立编译内核”模式会导致构建耗时线性增长、内核配置碎片化以及下游镜像制作脚本难以维护。同时，不同硬件的上游主线成熟度存在差异（例如成熟芯片停留在 LTS 分支，而新芯片需跟进较新的主线稳定版），且不同使用场景对内核与设备树的裁剪粒度要求各不相同（如极简路由 `minimal`、容器宿主机 `docker`、轻量存储 `nas`、无头影音转码 `media`、全功能 `full`，文档中暂以 `full-desktop` 占位、组件待定）。

### 1.2 核心目标

构建一套基于 **GitHub Actions** 的声明式、自动化主线 BSP（Board Support Package）构建系统，实现以下核心目标：

1. **按内核系列、裁剪模式与 `kernel_group` 正交共享构建**：同一 SoC 厂商、同一 SoC、同一 `MAJOR.MINOR` 内核系列、同一裁剪模式（`mode`）、同一 `kernel_group` 的板卡共享编译 1 份精简主线 Linux 内核；`kernel_group` 默认等于 `BOARD_ID`，因此默认每块板卡有独立的 `uname -r`（单模式板卡为 `<KERNEL_VERSION>-<KERNEL_GROUP>`，多模式板卡追加 `-<MODE>`），多板卡需要共享时显式设置相同的 `kernel_group`。不同系列或模式在 CI 中并行构建，而 U-Boot 按“板卡 × 内核系列”各编译 1 次，不随模式重复编译。

2. **CONFIG 与 DTS 同构联动裁剪**：摒弃粗粒度的二元“无头/有头”开关，将显示、GPU、VPU、音频等子系统的 Kconfig 裁剪片段与原子 DTS Overlay（`.dtso`）一一对应并在 `modes.toml` 中绑定声明，在构建期通过 `fdtoverlay` 静态合成为单一标准 `.dtb`，彻底消除驱动与设备树错配。

3. **四层配置解耦**：严格隔离“原子特性/模式层”、“SoC 片上 IP 层”、“Board 板级外设层”与“内核系列微调层”，解决同 SoC 板卡外围芯片差异及多场景复用问题。

4. **单板独立 TOML 与可复现构建**：每块板卡通过独立的 `platforms/<soc_vendor>/<soc>/boards/<board_vendor>/<board>/board.toml` 声明全部元数据，配合 `kernel/versions.toml`、`kernel/modes.toml` 与 `uboot/versions.toml`，由 Python 标准库（`tomllib`）零依赖解析并校验；锁定内核 tag、U-Boot tag 与 `rkbin` Commit SHA，确保构建结果完全可复现。

5. **下游统一对接**：输出目录结构完全一致的标准 BSP 归档包及 `BOARD_META.env` 元数据契约，下游 Rootfs/镜像封装流程无需编写任何设备型号、串口号、裁剪模式、Overlay 加载或烧录偏移的硬编码分支。

## 2. 系统总体架构与仓库规范

### 2.1 构建流水线架构

```text
platforms/*/*/boards/*/*/board.toml + kernel/versions.toml + kernel/modes.toml + uboot/versions.toml
                                         │
                                         ▼
                                   [setup]
       (python3 scripts/gen-matrix.py：校验配置，生成 board_matrix)
                                         │
                                         ▼
                [build-board（按 Board × 内核系列并行，一个组合一个 job）]
                     ├─ 编译 U-Boot 1 次（v2026.01 / v2026.07...）
                     └─ for mode in board.build_modes:
                          • (soc_vendor, soc, series, mode, kernel_group) 6 级配置合并
                          • allnoconfig + profile（或 defconfig + features）
                          • DTC_FLAGS="-@" + fdtoverlay 静态合成 DTB
                          • 打包 BSP
                          • 直接上传 GitHub Release asset:
                            <board_id>-<kver>.tar.zst
                                         │
                                         ▼
                              GitHub Release（不使用 actions artifacts）
```

> `build-board` 内部的内核分组键是 `(soc_vendor, soc, series, mode, kernel_group)`；`kernel_group` 默认等于 `BOARD_ID`。为了不依赖 Actions artifact 传递中间产物，同一板卡的不同 mode 在同一个 job 内构建，U-Boot 只编译一次；不同板卡之间不共享内核中间产物。

### 2.2 层级模型与仓库目录结构规范

设备侧严格按 **SoC 厂商（soc_vendor）→ SoC → 板卡制造商（board_vendor）→ 板卡（board）** 组织：

* **soc_vendor** 是 SoC 的命名空间，不是与 SoC 并列的独立维度：一颗 SoC 只属于一个 soc_vendor，同一 soc_vendor 下可以有多颗 SoC。物理路径写成 `platforms/<soc_vendor>/<soc>/`，语义上仍是一个“SoC 平台”节点。
* **board** 通过 board_vendor 归属 SoC，路径为 `platforms/<soc_vendor>/<soc>/boards/<board_vendor>/<board>/`；板卡目录只维护自己的差异：DTS 目标、板载外设、U-Boot 配置、默认 modes、板级常开 Overlay。
* **board_vendor** 是板卡制造商的命名空间，只用于归属与命名，不参与内核共享分组。
* **series 与 mode 是横切的构建维度**，不属于某块板卡的子目录。`board.toml` 只声明该板允许/默认构建的 modes，`kernel/versions.toml` 与 `kernel/modes.toml` 保存全局定义；构建产物是 `(board_id, mode)`，共享内核组是 `(soc_vendor, soc, series, mode)`。

最终 DTB 的构成：**内核树中的板级基础 DTB + SoC 级模式 Overlay + 板卡级常开 Overlay**。模式 Overlay 放在 SoC 目录，避免按板卡复制。

```text
arm64-mainline-bsp/
├── .github/
│   └── workflows/
│       └── build-kernel.yml                     # 核心 CI/CD 流水线
├── scripts/
│   ├── gen-matrix.py                            # 解析 TOML、校验层级/路径、生成 CI 矩阵
│   ├── merge-kconfig.sh                         # 带 =y/=m 升格防降级保护的内核配置合并脚本
│   ├── apply-dtso.sh                            # 编译 .dtbo 并执行编译期 fdtoverlay 静态合成
│   ├── check-config.sh                          # 最终 config 的红线/闭包断言
│   └── verify-bsp.sh                            # BSP 包内容一致性校验
├── platforms/
│   ├── rockchip/                                # 下一级是 SoC
│   │   ├── rk3566/
│   │   │   ├── kernel.cfg                       # SoC 片上 IP：时钟/Pinctrl/Combo PHY/PCIe/GMAC
│   │   │   ├── overlays/                        # SoC 级模式 Overlay（跨板共享）
│   │   │   │   ├── disable-display.dtso         # 禁用 &vop / &hdmi 等显示输出节点
│   │   │   │   ├── disable-gpu.dtso             # 禁用 &gpu 节点
│   │   │   │   ├── disable-vpu.dtso             # 禁用 &vpu / &rkvdec / &vepu / &rga 等节点
│   │   │   │   └── disable-audio.dtso           # 禁用音频相关节点
│   │   │   └── boards/
│   │   │       └── friendlyelec/
│   │   │           └── nanopi-r3s/
│   │   │               ├── board.toml           # 单板元数据（soc_vendor/soc/board_vendor/modes/uboot.tag...）
│   │   │               ├── kernel.cfg           # 板级外设：RK809/TCS4525/HYM8563/RTL8211F/r8169
│   │   │               ├── uboot.cfg            # 可选：单板 U-Boot 微调片段
│   │   │               └── overlays/            # 可选：板卡常开 Overlay
│   │   └── rk3528/
│   │       ├── kernel.cfg                       # SoC 片上 IP：时钟/Pinctrl/Inno USB2 PHY/Combo PHY/GMAC
│   │       ├── overlays/
│   │       │   └── disable-vpu.dtso             # E20C 无显示/音频节点，缺失的 dtso 自动跳过
│   │       └── boards/
│   │           └── radxa/
│   │               └── e20c/
│   │                   ├── board.toml
│   │                   ├── kernel.cfg           # AT24 EEPROM/YT8531C PHY/r8169
│   │                   └── uboot.cfg            # 需补 PCIe/RTL8169（WAN 口）
│   └── sunxi/                                   # 未来 SoC 厂商，目录结构同构
├── kernel/
│   ├── versions.toml                            # 各内核系列的单一版本真源（锁定精确 tag）
│   ├── modes.toml                               # 裁剪模式定义：绑定 features 与 SoC Overlay 名称
│   ├── profiles/                                # 纯 fragment 裁剪 profile（SoC/系列/模式）
│   │   └── rockchip/rk3566/6.18/
│   │       ├── minimal/{10-whitelist,20-values,30-auto-deny,40-safe-cuts}.cfg
│   │       └── docker/{10-whitelist,20-values,30-auto-deny,40-safe-cuts}.cfg
│   ├── features/
│   │   ├── common/                              # 跨厂商功能片段
│   │   │   ├── 10-net-router.cfg                # nftables/TProxy/WireGuard/BBR/VLAN/PPPoE
│   │   │   ├── 20-container.cfg                 # cgroups v2/namespaces/overlayfs/veth/seccomp
│   │   │   ├── 20-storage-nas.cfg               # Btrfs/XFS/FUSE/SMB/NFS/SATA/NVMe/UAS
│   │   │   └── 30-full-desktop.cfg              # 占位：组件待定，尽量设为 =m
│   │   └── rockchip/                            # 厂商专属减法/架构片段
│   │       ├── 00-arch-only.cfg                 # 仅保留 ARCH_ROCKCHIP，裁掉无关厂商 SoC
│   │       ├── strip-display.cfg                # 关 VOP/HDMI/显示输出（不关 DRM 框架）
│   │       ├── strip-gpu.cfg                    # 关 Mali/Panfrost/DRM 核心框架
│   │       ├── strip-vpu.cfg                    # 关视频硬解/编码与 RGA
│   │       ├── strip-audio.cfg                  # 关声卡/I2S/HDMI 音频子系统
│   │       └── 20-media-hwaccel.cfg             # Panfrost/RKVDEC/Hantro/RGA（Rockchip 专属）
│   └── series/                                  # 按 MAJOR.MINOR 隔离的版本专属目录
│       ├── 6.18/
│       │   ├── patches/                         # 按 soc_vendor 分子目录，仅作用于 6.18.y
│       │   └── extra.cfg                        # 可选：6.18 专属 Kconfig 微调
│       └── 7.3/
│           ├── patches/                         # 按 soc_vendor 分子目录，仅作用于 7.3.y
│           └── extra.cfg                        # 可选：7.3 新增/变更的 Kconfig 项
└── uboot/
    ├── versions.toml                            # 默认 U-Boot 仓库 + rkbin Commit SHA（板级 tag 见 board.toml）
    └── fragments/
        └── common.cfg                           # 所有板卡共享的 U-Boot 配置（含 ENV_IS_NOWHERE）
```

**片段解析顺序**：`features` 与 `dts_overlays` 中的名字按“SoC → 厂商 → 公共”逐级查找：

* feature：`kernel/features/<soc_vendor>/<soc>/<name>.cfg` → `kernel/features/<soc_vendor>/<name>.cfg` → `kernel/features/common/<name>.cfg`
* overlay：`platforms/<soc_vendor>/<soc>/overlays/<name>.dtso` → 不存在则跳过；文件存在但引用的 label 在 base DTB 中不存在时也跳过并告警
* **feature 缺失 = 构建失败**（mode 定义或板卡选择有误）；**overlay 缺失 = 跳过**（该 SoC 没有对应硬件属于正常情况）

**路径与字段一致性校验**（`gen-matrix.py`）：

* `board.toml` 的 `board` 必须等于 `boards/<board_vendor>/` 下的目录名；
* `board_vendor` 必须等于 `boards/` 下的目录名；
* `soc_vendor`/`soc` 必须与 `platforms/<soc_vendor>/<soc>/` 路径一致（路径是真源，字段用于自检）；
* `status` 必须在允许枚举内；`uboot.tag`、`kernel_series`、`modes`、`dtb_target`、板级 Overlay 文件均需存在/合法。

## 3. 核心功能需求

### 3.1 单板独立清单 (`platforms/<soc_vendor>/<soc>/boards/<board_vendor>/<board>/board.toml`)

每块板卡在 `platforms/<soc_vendor>/<soc>/boards/<board_vendor>/<board>/` 下维护独立的 `board.toml`，由 `scripts/gen-matrix.py` 在 `ubuntu-24.04` 原生 Python 3.12（标准库 `tomllib`）中零依赖解析，并执行合法性校验（校验 `board` 名与目录名一致、`board_vendor` 与上级目录一致、`soc_vendor`/`soc` 与路径一致、`status` 在允许枚举内、`kernel_series` 存在、`modes` 均在 `kernel/modes.toml` 中定义、`uboot.tag` 非空且可解析、`board_dts_overlays` 文件真实存在）。

**配置结构示例 (`platforms/rockchip/rk3566/boards/friendlyelec/nanopi-r3s/board.toml`)**：

```toml
board = "nanopi-r3s"
# Armbian: BOARD_VENDOR
board_vendor = "friendlyelec"
# Armbian: BOARD_NAME
board_model = "NanoPi R3S"
# Armbian: .conf / .csc / .wip / .tvb（.eos 不纳入构建）
status = "supported"
# Armbian: BOARD_MAINTAINER
maintainer = ["allenmagic"]
# Armbian: INTRODUCED
introduced = 2024
# Armbian: BOARDFAMILY / LINUXFAMILY（rk35xx → rockchip64）+ 由 BOOTCONFIG 派生的 BOOT_SOC
soc_vendor = "rockchip"
soc = "rk3566"
# Armbian: KERNEL_TARGET / BRANCH（current/edge）→ 这里锁精确系列
# 单个字符串或数组均可；数组表示默认同时构建多个系列（如 6.18 + 7.3）
kernel_series = ["6.18", "7.3"]
# 默认参与 push 自动构建的裁剪模式列表（防止全量矩阵爆炸）
# Armbian: HAS_VIDEO_OUTPUT / DEFAULT_OVERLAYS / BUILD_DESKTOP 等零散开关 → 这里收敛为 mode
# 单模式板卡：uname -r 不带 -<mode>，如 7.3.9-friendlyelec-nanopi-r3s
modes = ["docker"]

[uboot]
# 按板卡锁定 U-Boot tag：不同 SoC 的主线成熟度不同，不要求全局一致
# repo 默认取 uboot/versions.toml，可用 uboot.repo 覆盖
# Armbian: BOOTBRANCH（tag:... / branch:...）
tag = "v2026.01"
# Armbian: BOOTCONFIG（Armbian 不含 _defconfig 后缀）
defconfig = "nanopi-r3s-rk3566_defconfig"
# Armbian: BOOT_SCENARIO="spl-blobs" + DDR_BLOB（按 BOOT_SOC 选择）
rkbin_tpl_glob = "rkbin/bin/rk35/rk3566_ddr_1056MHz_v*.bin"
# RK3566 复用 RK3568 的 BL31
# Armbian: BL31_BLOB（按 BOOT_SOC 选择）
rkbin_bl31_glob = "rkbin/bin/rk35/rk3568_bl31_v*.elf"
min_size_bytes = 8912896

[kernel]
# 可选；默认等于 BOARD_ID，与 mode 一起决定 uname -r 后缀
# kernel_group = "friendlyelec-nanopi-r3s"
# 主线基础 DTB 编译目标（构建时统一通过 fdtoverlay 叠加模式与板级 Overlay）
# Armbian: BOOT_FDT_FILE
dtb_target = "rockchip/rk3566-nanopi-r3s.dtb"
dtb_output_name = "rk3566-nanopi-r3s.dtb"
# 可选：无论何种模式均始终叠加的板级专属 Overlay（位于板卡目录的 overlays/）
# Armbian: DEFAULT_OVERLAYS / userpatches/overlay（Armbian 运行期加载，这里编译期静态合成）
board_dts_overlays = []
# Armbian: packages/blobs/<vendor>/（Armbian 打包进 BSP deb，这里按清单拉取）
firmware_files = [
  "rtl_nic/rtl8168h-2.fw",
]

[console]
# Armbian: SERIALCON / DEFAULT_CONSOLE
device = "ttyS2"
baudrate = 1500000

[image]
# Armbian: IMAGE_PARTITION_TABLE
partition_table = "gpt"
# Armbian: BOOT_SCENARIO="spl-blobs" / write_uboot_platform（Rockchip dd seek=64）
bootloader_file = "bootloader/u-boot-rockchip.bin"
bootloader_seek_sectors = 64
first_part_start_mib = 16
```

**字段约束说明**：

| 分组/字段名 | 类型 | 必填 | 说明 |
| ----- | ----- | ----- | ----- |
| `board` | String | 是 | 板卡标识，必须与所在目录名严格一致 |
| `board_vendor` | String | 是 | 板卡制造商（如 `"friendlyelec"`、`"radxa"`），必须与上级目录一致 |
| `board_model` | String | 否 | 板卡展示名（如 `"NanoPi R3S"`、`"Radxa E20C"`） |
| `status` | String | 是 | 板卡支持状态：`supported` / `testing` / `developing`；后两者仅手动构建 |
| `maintainer` | Array | 否 | 维护者 GitHub 登录名列表（对应 Armbian `BOARD_MAINTAINER`） |
| `introduced` | Integer | 否 | 板卡上市年份（对应 Armbian `INTRODUCED`） |
| `soc_vendor` | String | 是 | SoC 厂商（如 `"rockchip"`），必须与 `platforms/` 下的上级目录一致 |
| `soc` | String | 是 | 所属 SoC 型号（如 `"rk3566"`、`"rk3528"`），必须与上级目录一致 |
| `kernel_series` | String / Array | 是 | 目标内核系列号（`MAJOR.MINOR`，须在 `kernel/versions.toml` 中定义）；数组表示默认同时构建多个系列 |
| `modes` | Array | 是 | 该板卡默认构建的裁剪模式列表（须在 `kernel/modes.toml` 中定义） |
| `uboot.tag` | String | 是 | 该板卡锁定的 U-Boot 精确 tag；不同板卡可不同（如 R3S `v2026.01`、E20C `v2026.07`） |
| `uboot.repo` | String | 否 | 覆盖 `uboot/versions.toml` 中的默认仓库 URL |
| `uboot.defconfig` | String | 是 | 主线 U-Boot 默认配置文件名 |
| `uboot.rkbin_tpl_glob` | String | 条件 | Rockchip 板卡必填：`rkbin` 中 DDR TPL 固件的匹配通配符 |
| `uboot.rkbin_bl31_glob` | String | 条件 | Rockchip 板卡必填：`rkbin` 中 TF-A BL31 固件的匹配通配符 |
| `uboot.min_size_bytes` | Integer | 是 | 引导固件体积校验下限，避免硬编码跨平台失效 |
| `kernel.dtb_target` | String | 是 | 主线基础 DTB 编译目标 |
| `kernel.dtb_output_name` | String | 是 | 归档到 BSP 包中的标准 DTB 文件名 |
| `kernel.kernel_group` | String | 否 | 内核共享组，默认等于 `BOARD_ID`；与 `mode` 一起决定 `uname -r` 后缀 |
| `kernel.board_dts_overlays` | Array | 否 | 板卡固定叠加的 `.dtso` 相对路径列表（不随模式变化） |
| `kernel.firmware_files` | Array | 否 | 该板卡硬件必需的 `linux-firmware` 文件路径列表 |
| `console.device` | String | 是 | Linux 串口控制台设备名（如 `"ttyS2"`、`"ttyS0"`） |
| `console.baudrate` | Integer | 是 | 串口波特率（Rockchip 平台固定为 `1500000`） |
| `image.partition_table` | String | 否 | 分区表类型，默认 `"gpt"`（当前仅支持 GPT） |
| `image.bootloader_file` | String | 是 | BSP 包内引导固件相对路径 |
| `image.bootloader_seek_sectors` | Integer | 是 | `dd` 烧录起始扇区偏移（512B/扇区，Rockchip 为 `64`） |
| `image.first_part_start_mib` | Integer | 是 | 第一个分区的起始偏移（MiB，Rockchip 须 $\ge 16$） |

**与 Armbian board 配置的字段映射**（便于从 Armbian 迁移时对照）：

| 我们的字段 | Armbian 对应 | 说明 |
| ----- | ----- | ----- |
| `board_model` | `BOARD_NAME` | 产品展示名 |
| `board_vendor` | `BOARD_VENDOR` | 板卡制造商 |
| `soc_vendor` + `soc` | `BOARDFAMILY` / `LINUXFAMILY` / `BOOT_SOC` | Armbian 的 `rk35xx` 是构建家族，`LINUXFAMILY=rockchip64`，`BOOT_SOC` 由 `BOOTCONFIG` 派生；我们显式拆成两级 |
| `kernel_series` | `KERNEL_TARGET` / `BRANCH` | Armbian 的 `current`/`edge` 是分支别名；我们锁精确系列 |
| `modes` | `HAS_VIDEO_OUTPUT` / `DEFAULT_OVERLAYS` / `BUILD_DESKTOP` 等 | Armbian 用零散开关，我们收敛为显式 mode |
| `uboot.tag` | `BOOTBRANCH` | `tag:...` / `branch:...` |
| `uboot.defconfig` | `BOOTCONFIG` | Armbian 不含 `_defconfig` 后缀 |
| `uboot.rkbin_tpl_glob` / `rkbin_bl31_glob` | `DDR_BLOB` / `BL31_BLOB` + `BOOT_SOC` | Armbian 在 `rockchip64_common.inc` 中按 SoC 选择 |
| `kernel.dtb_target` | `BOOT_FDT_FILE` | 主线 DTB 路径 |
| `kernel.dtb_output_name` | 无直接对应 | Armbian 沿用 DTB 原名；我们允许归档时改名 |
| `kernel.board_dts_overlays` | `DEFAULT_OVERLAYS` / `userpatches/overlay` | Armbian 运行期加载；我们编译期静态合成 |
| `kernel.firmware_files` | `packages/blobs/<vendor>/` | Armbian 打包进 BSP deb；我们按清单拉取 |
| `console.device` / `baudrate` | `SERIALCON` / `DEFAULT_CONSOLE` | Armbian 支持多控制台；我们单控制台 |
| `image.bootloader_file` / `bootloader_seek_sectors` | `BOOT_SCENARIO` / `write_uboot_platform` | Rockchip `spl-blobs` 场景；`dd ... seek=64` |
| `image.first_part_start_mib` | 无直接对应 | `BOOTSIZE` 是 boot 分区大小；我们的 boot 在根分区 |
| `image.partition_table` | `IMAGE_PARTITION_TABLE` | 默认 `"gpt"`；当前仅支持 GPT |
| `status` | `.conf` / `.csc` / `.wip` / `.tvb` | `.conf`/`.csc` → `supported`，`.wip` → `developing`，`.tvb` → `testing`；`.eos` 不纳入构建 |
| `maintainer` | `BOARD_MAINTAINER` | GitHub 登录名列表 |
| `introduced` | `INTRODUCED` | 板卡上市年份 |

### 3.2 内核与引导版本真源管理 (`versions.toml`)

#### 3.2.1 内核版本命名与 `kernel/versions.toml`

系统采用 `MAJOR.MINOR` 作为内核系列标识，严格对齐 Linux 上游稳定分支的兼容性边界：

| 维度 | 命名规范 | 示例 | 约束与边界处理 |
| ----- | ----- | ----- | ----- |
| **Series（系列 ID / 目录名）** | `<MAJOR>.<MINOR>` | `6.18`、`7.3` | 纯数字加点，**不带 `v` 前缀，不带修订号**；作为目录名与 CI 分组键 |
| **Tag（精确锁定版本）** | `v<MAJOR>.<MINOR>.<PATCH>` | `v6.18.66`、`v7.3.2` | `.0` 首发版主线无 `.0` 后缀，须写为 `v7.3`；候选版写为 `v7.4-rc3` |
| **Repo（上游源码树）** | Git URL | `stable/linux.git` | 正式版与稳定点版本统一使用 `stable/linux.git`；仅 `-rc` 候选版切至 `torvalds/linux.git` |
| **Track（生命周期标签）** | `lts` / `stable` / `mainline` | `lts` | 仅作元数据标注用途，**不参与路径拼接**，便于识别维护策略与后续自动跟进更新 |

```toml
# kernel/versions.toml
[series."6.18"]
track = "lts"
tag = "v6.18.66"
repo = "https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git"

[series."7.3"]
track = "stable"
tag = "v7.3.2"
repo = "https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git"
```

> **生命周期注意**：`7.3` 属于 stable 而非 LTS，维护窗口较短。E20C 首期使用 `7.3` 是为了获得 RK3528 的 PCIe 支持（相关使能补丁在 v6.19 进入主线）；应规划在新 LTS 发布后迁移，届时这些支持已自然包含，无需长期停留在 7.3。

* **补丁严格隔离**：所有补丁均按系列存放在 `kernel/series/<MAJOR.MINOR>/patches/` 下，构建时仅应用当前系列的补丁。
* **Kconfig 跨版本复用 + 差异微调**：特性、SoC、Board 片段默认跨版本复用；仅当某大版本存在新增或改名的关键配置项时，补充至 `kernel/series/<MAJOR.MINOR>/extra.cfg`。

#### 3.2.2 U-Boot 与 `rkbin` 版本锁定 (`uboot/versions.toml` + `board.toml`)

U-Boot 版本 **按板卡锁定**，不设全局单一 tag。原因是不同 SoC 的主线 U-Boot 成熟度不同：例如 RK3566（NanoPi R3S）在 `v2026.01` 已可用，而 RK3528（Radxa E20C）在 `v2026.01` 的板级 DTB 缺少 `pcie`/`combphy` 节点，WAN 口不可用，需要 `v2026.04` 以上（建议 `v2026.07`+）。因此：

* `board.toml` 的 `[uboot].tag` 是**版本真源**，每块板卡声明自己的 tag，`gen-matrix.py` 校验该 tag 存在。
* `uboot/versions.toml` 只维护**默认仓库**与 `rkbin` 的 Commit SHA（`rkbin` 对所有 Rockchip 板卡共享）；`board.toml` 可用 `uboot.repo` 覆盖仓库。

为防止上游 `rkbin` 更改固件命名后缀或引入 DDR 初始化回归导致构建不可复现，严禁直接拉取 `rkbin` 默认分支最新提交，必须锁定精确的 Commit SHA：

```toml
# uboot/versions.toml
[uboot]
repo = "https://source.denx.de/u-boot/u-boot.git"

[rkbin]
repo = "https://github.com/rockchip-linux/rkbin.git"
commit = "<40-char-pinned-commit-sha>"
```

```toml
# platforms/rockchip/rk3528/boards/radxa/e20c/board.toml（示例：RK3528 需要较新的 U-Boot）
[uboot]
tag = "v2026.07"
defconfig = "radxa-e20c-rk3528_defconfig"
rkbin_tpl_glob = "rkbin/bin/rk35/rk3528_ddr_1056MHz_v*.bin"
# RK3528 无开源 TF-A，BL31 也必须从 rkbin 取
rkbin_bl31_glob = "rkbin/bin/rk35/rk3528_bl31_v*.elf"
min_size_bytes = 0  # TODO: 按实测填写
```

> RK3528 的 TPL 匹配需排除 `_2L_PCB_`、`_4BIT_PCB_` 等变体；实现上按版本号排序后再按后缀过滤，不能只靠 `sort | tail -1`。

### 3.3 多模式裁剪 (`modes.toml`) 与 CONFIG/DTS 同构联动

#### 3.3.1 细粒度原子特性与模式绑定

由于 DTS 声明“硬件存在及预留内存/电源域”，而 Kernel CONFIG 决定“是否编译驱动”，若 DTS 节点保持 `okay` 而 CONFIG 关闭会造成 CMA/保留内存隐性浪费，反之则导致硬件功能失效。因此系统将减法裁剪按硬件子系统拆分为原子片段，并在 `kernel/modes.toml` 中将 `features` 与 `dts_overlays` 绑定声明：

* **`00-arch-only.cfg`**：仅保留当前 `soc_vendor` 的架构驱动，裁掉无关厂商 SoC；**包括 `full-desktop` 在内的所有模式必选**，保障编译速度。
* **子系统减法解耦**：`strip-display.cfg` 仅禁用显示输出驱动（如 `CONFIG_DRM_ROCKCHIP=n`），**不禁用 `CONFIG_DRM` 核心框架**；只有同时引入 `strip-gpu.cfg` 时才彻底关闭 `CONFIG_DRM`，从而确保 `media` 模式可以在无头状态下启用 Mali/Panfrost GPU 渲染节点与 VPU 硬解。

```toml
# kernel/modes.toml
[modes.minimal]
description = "极简无头路由/网关：仅基础网络与转发栈，关闭显示/GPU/VPU/音频"
features = [
  "00-arch-only",
  "strip-display",
  "strip-gpu",
  "strip-vpu",
  "strip-audio",
  "10-net-router",
]
dts_overlays = ["disable-display", "disable-gpu", "disable-vpu", "disable-audio"]

[modes.docker]
description = "无头路由 + 容器宿主机（Docker / Podman / containerd）"
features = [
  "00-arch-only",
  "strip-display",
  "strip-gpu",
  "strip-vpu",
  "strip-audio",
  "10-net-router",
  "20-container",
]
dts_overlays = ["disable-display", "disable-gpu", "disable-vpu", "disable-audio"]

[modes.nas]
description = "无头存储/轻量 NAS + 容器"
features = [
  "00-arch-only",
  "strip-display",
  "strip-gpu",
  "strip-vpu",
  "strip-audio",
  "10-net-router",
  "20-container",
  "20-storage-nas",
]
dts_overlays = ["disable-display", "disable-gpu", "disable-vpu", "disable-audio"]

[modes.media]
description = "无头影音转码/硬件加速：关闭显示与音频，保留 GPU 与 VPU/RGA"
features = [
  "00-arch-only",
  "strip-display",
  "strip-audio",
  "10-net-router",
  "20-container",
  "20-media-hwaccel",
]
dts_overlays = ["disable-display", "disable-audio"]

[modes.full-desktop]
# 占位模式：具体组件清单待后续评审（见下方说明），当前 features 仅作机制示意
description = "占位模式：后续定义 full 模式的具体组件"
features = [
  "00-arch-only",
  "10-net-router",
  "20-container",
  "20-storage-nas",
  "20-media-hwaccel",
  "30-full-desktop",
]
dts_overlays = []
extra_firmware_files = []
```

> **模式清单的阶段性约定**：首期只冻结 `minimal` 与 `docker`；`full-desktop` 目前仅作为模式机制的**占位定义**，具体组件清单尚未定稿。后续 `full` 模式包含哪些组件（显示/GPU/VPU/音频、是否含 eBPF/landscape/BTF 等）将单独评审后再写入本文档，在此之前不作为构建承诺。`nas`/`media` 同理，首期不承诺。
>
> 另外，`media` 等片段涉及 SoC 专属符号：RK3566 的 GPU 是 Mali-G52（Panfrost），RK3528 是 Mali-450（Lima），不能假设单个跨 SoC fragment 通用，需要按 SoC 拆分或在片段中声明适用 SoC。

#### 3.3.2 严格 6 级 Kconfig 合并顺序（先减后加）与防降级保护

`build-kernel` 按 `(soc_vendor, soc, kernel_series, mode, kernel_group)` 分组并行执行，每个分组严格按照以下 6 级顺序合并配置：

1. **主线基线**：若存在 `kernel/profiles/<soc_vendor>/<soc>/<series>/<mode>/`，从 `make allnoconfig` 开始并按文件名顺序合并该目录下的 profile fragments（此时跳过 mode features，因为 profile 已完整表达该模式）；否则 `make defconfig`。
2. **减法裁剪层**：当前 `mode.features` 中的架构与子系统减法片段（`00-arch-only`、`strip-*`）
3. **加法特性层**：当前 `mode.features` 中的功能片段（`10-net-router`、`20-container`、`20-storage-nas`、`20-media-hwaccel`、`30-full-desktop`）
4. **SoC 片上 IP 层**：`platforms/<soc_vendor>/<soc>/kernel.cfg`（仅含片上控制器：时钟、Pinctrl、TSADC、GMAC、PCIe、USB/Combo PHY，严禁混入板载独立芯片）
5. **Board 板级外设层**：`platforms/<soc_vendor>/<soc>/boards/<board_vendor>/<board>/kernel.cfg`（PCB 外挂独立芯片：PMIC、DCDC、外部 PHY、PCIe/USB 网卡、RTC、EEPROM）
6. **内核系列微调层**：`kernel/series/<series>/extra.cfg`

> **纯 fragment profile**：R3S minimal 使用 `allnoconfig + 10-whitelist/20-values/30-auto-deny/40-safe-cuts`，最终产出 851 `=y` + 6 `=m`，`Image` 约 9.6 MiB。`30-auto-deny` 处理 Kconfig `select`/默认值自动开启的符号；`40-safe-cuts` 在保留 sing-box（`NFT_QUEUE`/`NETFILTER_NETLINK_QUEUE`）和 LED `HEARTBEAT`/`NETDEV` 的前提下继续裁剪。docker profile 为 912 `=y` + 16 `=m`，保留容器栈与 `NFT_FIB_*`，仍是纯 nftables。CI 用 `tests/golden/` 做最终 config diff。
>
> **`uname -r` 规则**：`uname -r = <KERNEL_VERSION>-<kernel_group>[-<mode>]-<build_id>`，其中 `build_id = <YYYYMMDD>-<sha8|nogit>` 为唯一构建标识（`KERNEL_BUILD_ID`，由 `gen-matrix.py` 生成：CI 取当日 UTC 日期 + `GITHUB_SHA` 前 8 位；本地可 `--kernel-build-id` / 环境变量覆盖）。单模式板卡不追加 `-<mode>`（R3S 只构建 docker，例如 `7.3.9-friendlyelec-nanopi-r3s-20261229-abc12345`）。工具链（gcc/llvm）不进入 `uname -r`。默认 `kernel_group = BOARD_ID`；多块板卡需要共享同一内核时，在各自 `board.toml` 中设置相同的 `kernel_group`。**同一内核版本重建（配置/补丁/模块变化）会得到新的 kver**，避免 p2 `/lib/modules/<kver>` 目录覆盖活跃版本。

**配置合并硬性约束**：

1. **稳定运行底线**：所有模式均必须保留硬件看门狗（`CONFIG_DW_WATCHDOG`）与片上温控框架（`THERMAL` / `ROCKCHIP_THERMAL`）。
2. **固件加载时机强制约束 (`=m` vs `=y`)**：
   * **依赖外部固件的驱动必须强制设为 `=m`**：凡是依赖 `/lib/firmware` 微码文件的驱动（如 `CONFIG_R8169=m`），在无 initramfs 的轻量系统中若编译为 `=y`，会在根分区挂载前触发 `Direct firmware load failed`。
   * **非启动必需外设统一设为 `=m`**；**早期上电与挂盘必需项设为 `=y`**（PMIC、核心 DCDC、MMC/SD 控制器、根文件系统驱动）。
3. **防范 `merge_config.sh` 降级冲突**：通过 `scripts/merge-kconfig.sh` 实施升格保护——在多板合并阶段，只要任意板卡片段声明了 `=y`，最终配置强制保留 `=y`，不允许被后续板卡片段的 `=m` 覆盖降级。
4. **固件取并集与镜像精简**：
   * 固件清单自动取该组所有板卡 `board.toml` 的 `firmware_files` 与当前 `mode.extra_firmware_files` 的去重并集，使用 `git sparse-checkout` 按需拉取。
   * 坚持输出未压缩的 `Image`（避免部分新主线化板卡 U-Boot 缺失 `kernel_comp_addr_r` 导致 `Image.gz` 解压失败）；执行 `modules_install` 时启用 `INSTALL_MOD_STRIP=1` 并清理 `build` 软链接。
5. **产物级配置断言**：每个 `(soc_vendor, soc, series, mode)` 构建完成后，必须对最终 `boot/config-*` 做正向/负向断言，而不是只检查脚本输出或片段内容：网络红线（TUN、WireGuard、nftables/policy routing、IPv6、VLAN、PPPoE、BBR、GMAC）、容器闭包（cgroups v2、namespaces、overlayfs、veth 等），以及当前模式必须关闭的项（如纯 nftables 路线的 `NETFILTER_XTABLES`/`IP_NF_*`）。任何一项不符即构建失败。`olddefconfig` 与 Kconfig 依赖会静默改写配置，这是唯一可靠的闸门。
6. **共享组成员**：一个 `(soc_vendor, soc, series, mode)` 组的 Board 层并集，来自所有匹配该组且声明该 mode 的板卡；手动 `target_mode` 时按 `target_board`/矩阵目标确定参与板卡。

### 3.4 编译期 `fdtoverlay` 静态合成与硬件设备树规范

1. **编译期静态合成流程 (`scripts/apply-dtso.sh`)**：
   * 编译主线基础 `.dtb` 时统一传入 `DTC_FLAGS="-@"`，保留 `__symbols__` 符号表。
   * 遍历当前 `mode.dts_overlays` 列表，按 `platforms/<soc_vendor>/<soc>/overlays/<name>.dtso` 查找对应原子 Overlay。**若某 SoC 原生无该硬件子系统（如 RK3528 无显示/音频节点），对应 `.dtso` 文件不存在时自动跳过**。注意：文件存在但其中引用的 label 在 base DTB 中不存在时，`fdtoverlay` 仍会失败；`apply-dtso.sh` 需先检查 base DTB 的 `__symbols__`，命中缺失 label 时跳过并记录日志。
   * 依次追加 `board.toml` 中声明的 `kernel.board_dts_overlays`（板卡固定 Overlay）。
   * 使用 `dtc -@ -I dts -O dtb` 将所有命中的 `.dtso` 编译为 `.dtbo`，随后调用 `fdtoverlay -i <base.dtb> -o <output.dtb> <*.dtbo>` 在构建期静态合成为一份单一 `.dtb` 归档，下游无需配置 U-Boot 运行时 Overlay。
2. **原子 `.dtso` 编写底线**：
   * 关闭 GPU/VOP/HDMI/VPU/音频等节点时仅设置 `status = "disabled";`，**严禁删除共享 PMIC regulator 或电源域节点**，且必须保留 `tsadc`、`thermal-zones` 与看门狗节点。
3. **eMMC 节点与存储设备号规范**：
   * 主线 Rockchip DTS 通过根节点 `aliases`（如 `mmc0 = &sdhci; mmc1 = &sdmmc0;`）强制固定块设备编号。即使通过板级 `.dtso` 将 `&sdhci` 设为 `status = "disabled";`，TF/SD 卡设备路径**仍固定为 `/dev/mmcblk1`**，不会飘移为 `/dev/mmcblk0`。
   * 默认推荐保留 `&sdhci` 为 `"okay"` 以兼容同型号有无 eMMC 两种硬件版本；严禁重排 `mmc0`/`mmc1` 别名。
4. **串口控制台规范**：
   * 同为 Rockchip 平台，不同 SoC 串口号不同（RK3566 为 `ttyS2`，RK3528 为 `ttyS0`），但闭源 `rkbin` DDR TPL 硬编码波特率为 `1500000`。**严禁在 U-Boot/内核中单方面修改波特率为 `115200`**。

### 3.5 多板卡 U-Boot 并行构建与安全约束

1. **单板单次构建**：`build-uboot` 仅按 `board_id` 并行，**不随 `mode` 重复构建**；U-Boot tag 取自该板 `board.toml`，产物按 `board_id` 隔离，不同板的 tag 不同不会冲突。
2. **配置叠加与环境变量保护**：基于 `uboot.defconfig` 依次叠加 `uboot/fragments/common.cfg` 与 `platforms/<soc_vendor>/<soc>/boards/<board_vendor>/<board>/uboot.cfg`。`common.cfg` 中显式启用 **`CONFIG_ENV_IS_NOWHERE=y`**，防止 `saveenv` 误覆写分区表或 `/boot`。
   * **注意 U-Boot 没有模块机制**：内核侧的 `CONFIG_R8169=m` 用于让 PCIe 网卡晚于 GMAC 注册；U-Boot 侧对应的 `CONFIG_RTL8169` 只能 `y/n`。若不需要 U-Boot 通过 PCIe 网卡联网，应在板级 `uboot.cfg` 中显式关闭；R3S/E20C 的 DTS 都有 `ethernet0 = &gmac1`，GMAC 固定为首选网口。
3. **MAC 地址持久化与体积校验**：主线 U-Boot（v2026.01）的 CPU-ID→`ethaddr` 派生在 `arch/arm/mach-rockchip/board.c` 中，依赖 `CONFIG_MISC_INIT_R` + `CONFIG_HASH` + `CONFIG_SHA256` + `CONFIG_ROCKCHIP_OTP/EFUSE`，**不是 `CONFIG_NET_BOARD_ETHADDR`**。每块板卡必须在 `uboot.cfg` 中显式声明这些前置项，并在实机验证 MAC 稳定（`fdt print /aliases` 与内核 `ip link`）；内核侧基于 OTP 的 MAC 方案截至 7.3 尚未合入，不能作为兜底。E20C 的 WAN 口 MAC 由 RTL8111H 自身提供。构建完成后使用 `board.toml` 中声明的 `uboot.min_size_bytes` 校验 `u-boot-rockchip.bin` 完整性。
4. **E20C 的 U-Boot PCIe 使能**：RK3528 的 `radxa-e20c-rk3528_defconfig` 需在 `uboot.cfg` 中补充 `CONFIG_PCIE_DW_ROCKCHIP=y`、`CONFIG_PCI=y`、`CONFIG_CMD_PCI=y`、`CONFIG_RTL8169=y`，并使用包含 `pcie`/`combphy` 节点的 U-Boot tag（≥ `v2026.04`，建议 `v2026.07`+）；否则 WAN 口在 U-Boot 阶段不可用。

### 3.6 标准化 BSP 产物与下游对接契约 (`BOARD_META.env`)

`package-bsp` 按 `(board_id, mode)` 并行（`board_id = <board_vendor>-<board>`），合并对应内核产物与 U-Boot 产物，清理非当前板卡 DTB，并自动生成 `BOARD_META.env` 打入 `<board_id>-<kver>.tar.zst`（mode 仅用于构建，不进入制品名）：

```text
<board_id>-<kver>.tar.zst
├── BOARD_META.env                       # 下游唯一元数据契约（可直接在 Shell 中 source）
├── bootloader/
│   └── u-boot-rockchip.bin              # 完整引导固件
├── boot/
│   ├── Image -> vmlinuz-<kernel_release>
│   ├── vmlinuz-<kernel_release>
│   ├── config-<kernel_release>
│   ├── System.map-<kernel_release>
│   └── dtbs/<soc_vendor>/<dtb_output_name>  # 编译期 fdtoverlay 静态合成后的单一 DTB
└── lib/
    ├── modules/<kernel_release>/        # 精简后的内核模块
    └── firmware/                        # 板卡与模式所需微码固件
```

`<kernel_release> = <KERNEL_VERSION>-<KERNEL_GROUP>[-<MODE>]-<BUILD_ID>`（`BUILD_ID = <YYYYMMDD>-<sha8|nogit>`；单模式板卡不追加 `-<MODE>`，默认 `KERNEL_GROUP = BOARD_ID`），对应 `uname -r`；制品目录名/资产名仍使用基础版本 `<KERNEL_VERSION>`。

**Host 侧输出约定**：`output/` 只保留 `<board_id>-<kver>/` 与同名 `.tar.zst`；内核/U-Boot 构建树、模块 staging 等中间产物放在 `cache/build/`，避免与发布产物混杂。

**`BOARD_META.env` 内容规范**：

```ini
SOC_VENDOR="rockchip"
SOC="rk3528"
BOARD_VENDOR="radxa"
BOARD="e20c"
BOARD_ID="radxa-e20c"
BOARD_MODEL="Radxa E20C"
BOARD_STATUS="testing"
KERNEL_SERIES="7.3"
KERNEL_MODE="docker"
KERNEL_VERSION="7.3.2"
# R3S 单模式：KERNEL_RELEASE="7.3.9-friendlyelec-nanopi-r3s-20261229-abc12345"
# 多模式板卡：在 group 后追加 -<mode>
KERNEL_RELEASE="7.3.2-radxa-e20c-docker-20261229-abc12345"
KERNEL_BUILD_ID="20261229-abc12345"
KERNEL_GROUP="radxa-e20c"
UBOOT_VERSION="v2026.07"
DTB_PATH="rockchip/rk3528-radxa-e20c.dtb"
CONSOLE_DEV="ttyS0"
CONSOLE_BAUD="1500000"
IMAGE_PARTITION_TABLE="gpt"
BOOTLOADER_FILE="bootloader/u-boot-rockchip.bin"
BOOTLOADER_SEEK_SECTORS="64"
FIRST_PART_START_MIB="16"
```

**下游镜像封装与系统运行约定**：

1. **引导与分区布局**：按 `IMAGE_PARTITION_TABLE`（当前为 GPT）创建分区表，按 `BOOTLOADER_SEEK_SECTORS`（64 扇区 / 32 KiB）烧录 `BOOTLOADER_FILE`，第一个分区起始偏移严格遵循 `FIRST_PART_START_MIB`（$\ge 16\text{ MiB}$）。
2. **动态引导与根分区挂载**：下游直接 `source BOARD_META.env`，动态生成 `fdt /boot/dtbs/${DTB_PATH}`、串口 `getty`（`${CONSOLE_DEV}` / `${CONSOLE_BAUD}`），并用 `${KERNEL_RELEASE}` 对应 `/boot/vmlinuz-*`、`/lib/modules/*` 与 `uname -r`；可依据 `${KERNEL_MODE}` 校验下游 Rootfs 需求。`extlinux.conf` 与 `/etc/fstab` **必须使用 `PARTUUID=` 或 `UUID=`**，严禁硬编码 `/dev/mmcblk*`。
3. **网卡命名与时钟同步**：建议下游通过 udev/mdev 按物理总线路径固定 `wan`/`lan` 映射；针对无电池 RTC 的板卡，网络服务启动前需允许 NTP 时间跳变同步。

## 4. 首期目标设备适配规格

| 对比维度 | NanoPi R3S (RK3566) | Radxa E20C (RK3528A) |
| ----- | ----- | ----- |
| **目标内核系列 (`kernel_series`)** | `["6.18", "7.3"]`（同时构建 LTS + Stable） | `7.3` (Stable，如 `v7.3.2`；非 LTS，需规划迁移) |
| **默认启用模式 (`modes`)** | `["docker"]` | `["minimal", "docker"]` |
| **板卡制造商 (`board_vendor`)** | `friendlyelec` | `radxa` |
| **板卡状态 (`status`)** | `supported` | `testing` |
| **串口控制台 (`console`)** | `ttyS2` / `1500000` | `ttyS0` / `1500000` |
| **主线 U-Boot Defconfig** | `nanopi-r3s-rk3566_defconfig` | `radxa-e20c-rk3528_defconfig` |
| **锁定 U-Boot 版本 (`uboot.tag`)** | `v2026.01` | `v2026.07`+（`v2026.01` 缺 `pcie`/`combphy`，WAN 不可用） |
| **主线基础 DTS 与 Overlay** | `rockchip/rk3566-nanopi-r3s.dts` + `platforms/rockchip/rk3566/overlays/*.dtso` 按模式静态合成 | `rockchip/rk3528-radxa-e20c.dts`（原生无显示/音频，自动跳过缺失 `.dtso`） |
| **双千兆网口组合** | GMAC1 (RTL8211F) + PCIe (RTL8111H) | 内置 GMAC (YT8531C/Motorcomm) + PCIe (RTL8111H) |
| **网卡微码依赖** | `rtl_nic/rtl8168h-2.fw`（`R8169=m`） | `rtl_nic/rtl8168h-2.fw`（`R8169=m`） |
| **rkbin 匹配注意点** | BL31 复用 `rk3568_bl31_v*.elf` | TPL 必须写 `rk3528_ddr_1056MHz_v*.bin`，精确跳过 `_2L_PCB_` 与 `_4BIT_PCB_` 变体；BL31 使用 `rk3528_bl31_v*.elf` |
| **SoC 层配置要点** | `platforms/rockchip/rk3566/kernel.cfg`：RK3566 时钟、Pinctrl、Naneng Combo PHY、PCIe/GMAC | `platforms/rockchip/rk3528/kernel.cfg`：RK3528 时钟、Inno USB2 PHY、Naneng Combo PHY、EHCI/OHCI |
| **Board 层配置要点** | `platforms/rockchip/rk3566/boards/friendlyelec/nanopi-r3s/kernel.cfg`：RK809 PMIC、TCS4525 (`FAN53555`)、HYM8563 RTC、RTL8211F PHY、`R8169=m` | `platforms/rockchip/rk3528/boards/radxa/e20c/kernel.cfg`：板载 I2C2 EEPROM (`AT24=m`)、`MOTORCOMM_PHY=y`（YT8531C LAN PHY）、`R8169=m` |

> 注：Radxa 官方文档对 E20C LAN PHY 的表述（RTL8211F）与主线 `rk3528-radxa-e20c.dts`（YT8531C）存在冲突。以上游 DTS 为准，并在实物上核对 PHY 丝印；为兼容硬件版本，`kernel.cfg` 可同时保留 RTL8211F 与 MOTORCOMM_PHY 驱动。

## 5. CI/CD 流水线与产物发布

1. **触发方式与构建矩阵**：
   * **每日定时 + 手动**：`build-kernel.yml` 每日 UTC 02:30 探测 kernel.org，并支持 `workflow_dispatch` 手动触发；不接受 `target_*` / 内核 tag / U-Boot tag 覆盖。
   * **固定目标**：BOARD_ID / SoC / 裁剪模式固定为 `friendlyelec-nanopi-r3s` / `rk3566` / `docker`。
   * **多系列 × 多工具链**：`DEFAULT_SERIES` 默认 `"6.18 7.3"`，`KERNEL_TOOLCHAINS` 默认 `"gcc llvm"`；一次运行展开为 4 个 `board-<board_id>-<series>-<toolchain>` job。
   * 所有系列/工具链并入同一个 `build-YYYYMMDD` Release，工具链只体现在制品名（`-gcc`/`-llvm`）与 `KERNEL_TOOLCHAIN`，不进入 `uname -r`；定时任务按系列检查当日 Release 中 gcc/llvm 资产是否齐套，齐套才跳过该系列。
2. **作业结构**：
   * `setup`：运行 `gen-matrix.py` 校验配置，输出 `board_matrix`（每板卡 × 每系列一项）。
   * `build-board`（按 Board × 内核系列 × 工具链并行，一个组合一个 job）：
     1. 编译 U-Boot **1 次**（该系列 job 内复用）；
     2. 对该板卡的每个 `mode`：6 级配置合并 → `check-config.sh` → `Image/modules/DTB` → `fdtoverlay` → 固件 → `package-bsp.sh` → `verify-bsp.sh`；
     3. 直接上传 GitHub Release asset。
   * **不使用 `actions/upload-artifact` / `download-artifact`**，最终 BSP tar 就是 Release asset；避免 artifact 存储配额导致 CI 失败。
   * Release tag：tag push 使用 tag 本身；其他触发使用 `build-YYYYMMDD`。所有系列与 gcc/llvm 工具链共用同一个 Release；多个 job 并发创建时采用“view/create 失败也继续 upload”的容错方式。
3. **缓存与容错**：
   * 源码缓存：`linux-src-<tag>`、`uboot-src-<tag>`、`rkbin-<commit>`。
   * ccache：`ccache-board-<board_id>-<kernel_tag>-<uboot_tag>-<hash>`，`hash` 覆盖 `kernel/**`、`platforms/**`、`uboot/**`。
   * 所有矩阵作业 `fail-fast: false`；单个板卡失败不影响其他板卡发布。
   * **取舍**：因为不通过 artifact 传递中间产物，同一板卡的不同 mode 在同一个 job 内构建，U-Boot 只编译一次；不同板卡之间不共享内核构建产物。

## 6. 未来扩展性设计

1. **跨厂商 ARM64 扩展（如 Allwinner / Amlogic / Raspberry Pi）**：
   * 在 `platforms/<soc_vendor>/<soc>/boards/<board_vendor>/<board>/board.toml` 中设置对应的 `soc_vendor`（如 `"sunxi"`、`"meson"`）与 `board_vendor`（如 `"radxa"`、`"pine64"`）。
   * `build-kernel` 按 `(soc_vendor, soc, kernel_series, mode)` 组合键分组运行，不同厂商隔离架构裁剪片段与 `platforms/<soc_vendor>/<soc>/overlays/`；`kernel/series/<MAJOR.MINOR>/` 保持统一目录，厂商专属补丁归档至 `patches/<soc_vendor>/` 子目录。
   * `build-uboot` 根据 `soc_vendor` 调用对应的引导固件合成逻辑（如 Rockchip 使用 `rkbin`，Allwinner 使用主线 TF-A `bl31.bin`）。
2. **新 LTS 平滑迁移与模式演进**：
   * 当新 LTS 发布并完整支持目标板卡时，新增对应 `kernel/series/<新LTS>/` 目录并在 `kernel/versions.toml` 注册，逐块板卡验证通过后修改各自 `board.toml` 中的 `kernel_series` 即可无缝切换；新增业务场景（如 `kvm`、`router-wifi`）仅需在 `kernel/features/` 与 `platforms/<soc_vendor>/<soc>/overlays/` 增加对应原子片段并在 `kernel/modes.toml` 注册组合。