# arm64-mainline-bsp

多设备 ARM64 主线 BSP 构建系统：基于 `allnoconfig + whitelist profile` 的 fragment 内核裁剪，
构建内核、DTB、内核模块与 U-Boot，并按板卡打包成可直接供镜像组装使用的 BSP 资产。

当前主线设备为 **NanoPi R3S（RK3566）**，已在 Fedora / Debian / Gentoo / openSUSE 等
rootfs 上实机运行；内核默认同时构建 **6.18 LTS** 与 **7.3 stable**，各产出 gcc / llvm 两种工具链版本。

## 支持的设备

| BOARD_ID | SoC | 内核系列 | 模式 | 状态 |
|---|---|---|---|---|
| `friendlyelec-nanopi-r3s` | RK3566 | 6.18 / 7.3 | docker | supported |
| `radxa-e20c` | RK3528 | 7.3 | — | testing（暂无实机，暂缓） |

R3S 说明：

- 只构建一个 `docker` profile（作为 minimal 的超集，供所有 rootfs 统一使用）；
- `KERNEL_RELEASE = <ver>-friendlyelec-nanopi-r3s-<YYYYMMDD>-<sha8>`（末尾 `KERNEL_BUILD_ID` 为唯一构建标识，同版本重建也会得到新 kver），工具链不进入 `uname -r`；
- 网口顺序固定：`eth0=WAN`（板载 GMAC，`=y`），`eth1=LAN`（PCIe RTL8111H，`CONFIG_R8169=m`）；
- rootfs-overlay feature（`kernel/features/common/50-root-overlay.cfg`）内置：
  - `CONFIG_BLK_DEV_INITRD=y`、`CONFIG_RD_GZIP=y`
  - `CONFIG_BLK_DEV_LOOP=y` + `CONFIG_BLK_DEV_LOOP_MIN_COUNT=8`
  - `CONFIG_SQUASHFS=y`、`CONFIG_SQUASHFS_ZSTD=y`
  - `CONFIG_OVERLAY_FS=y`
  - 供 SquashFS + OverlayFS 启动链使用。

## 目录结构

```text
platforms/<soc_vendor>/<soc>/
├── kernel.cfg                 # SoC 片上 IP 驱动
├── overlays/                  # SoC 级模式 DTS Overlay
└── boards/<vendor>/<board>/
    ├── board.toml             # 单板元数据（kernel_series / modes / uboot / dtb / console）
    ├── kernel.cfg             # 板载外设驱动
    ├── uboot.cfg              # 单板 U-Boot 片段
    └── overlays/              # 板卡常开 DTS Overlay

kernel/
├── versions.toml              # 内核系列与精确 tag（当前 6.18.70 / 7.3.10）
├── modes.toml                 # minimal / docker / nas / ... 模式定义
├── profiles/                  # allnoconfig + whitelist / auto-deny fragment
├── features/                  # Kconfig 片段（common + SoC/板级）
└── series/                    # 系列补丁与 extra.cfg

uboot/                         # U-Boot 版本、rkbin commit、公共 fragment
scripts/                       # gen-matrix / build-kernel / build-uboot / package-bsp / check-config ...
tests/golden/                  # CI 预期 .config（仅做 diff 对比）
docker/                        # 本地构建容器
output/                        # BSP 产物（不入库）
```

## 快速开始

要求 Python 3.11+（标准库 `tomllib`）：

```bash
python3 scripts/gen-matrix.py
python3 scripts/gen-matrix.py --all
python3 scripts/gen-matrix.py --target-board friendlyelec-nanopi-r3s
```

`GITHUB_OUTPUT` 存在时会写入 CI 使用的矩阵输出。本地编译示例：

```bash
bash scripts/build-uboot.sh
bash scripts/build-kernel.sh
bash scripts/package-bsp.sh --board-dir ... --kernel-build ... --uboot-bin ... \
  --dtb ... --mode docker --output output/<name> --tar
# kver 唯一化：gen-matrix 默认用 <UTC日期>-<git sha8>；可显式覆盖
KERNEL_BUILD_ID=20261229-abc12345 python3 scripts/gen-matrix.py --target-board friendlyelec-nanopi-r3s
bash scripts/verify-bsp.sh --bsp output/<name>.tar.zst
```

## BSP 产物

```text
output/
├── <board_id>-<kver>[-gcc|-llvm]/
│   ├── BOARD_META.env
│   ├── boot/
│   │   ├── Image -> vmlinuz-<kernel_release>
│   │   ├── vmlinuz-<kernel_release>
│   │   ├── config-<kernel_release>
│   │   ├── System.map-<kernel_release>
│   │   └── dtbs/<soc_vendor>/<dtb>.dtb
│   ├── bootloader/u-boot-rockchip.bin
│   └── lib/
│       ├── modules/<kernel_release>/
│       └── firmware/
└── <board_id>-<kver>[-gcc|-llvm].tar.zst
```

镜像仓库（`nanopi-r3s-img`）直接消费 `<board_id>-<kver>-{gcc,llvm}.tar.zst`。

## CI

| Workflow | 触发 | 说明 |
|---|---|---|
| `build-kernel.yml` | 每日定时（UTC 02:30）+ 手动 | 固定 R3S / rk3566 / docker；同时构建 6.18 & 7.3 × gcc & llvm（4 个 job），覆盖 `build-YYYYMMDD` Release 下 `<board_id>-<kver>-{gcc,llvm}.tar.zst` |

- 不再保留单独的通用 manual build 工作流，统一由 `build-kernel.yml` 完成；
- 不使用 Actions artifacts；资产直接上传 GitHub Release；
- 源码 / rkbin / ccache 使用 Actions cache；
- `scripts/check-config.sh` 对各模式最终 `.config` 做正/负向断言（网络、容器、overlay-root、loop 等）。

## 文档

- 架构与裁剪规则：[docs/architecture.md](docs/architecture.md)、[docs/arm64-bsp.md](docs/arm64-bsp.md)
- R3S 裁剪说明：[docs/nanopi_r3s.md](docs/nanopi_r3s.md)
- R3S 路由指南：[docs/nanopi-r3s-router-guide.md](docs/nanopi-r3s-router-guide.md)
