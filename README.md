# arm64-mainline-bsp

多设备 ARM64 主线 BSP 构建系统。

当前状态：**骨架（skeleton）**。目录结构、声明式元数据与矩阵生成器已就位；R3S minimal 已切换到
`allnoconfig + whitelist profile` 的纯 fragment 裁剪；minimal 约 9.6 MiB，docker profile 约 10.9 MiB（BSP tar 分别为 5.4 / 6.4 MiB）。

## 当前设备

| BOARD_ID | SoC | 内核系列 | 状态 |
|---|---|---|---|
| `friendlyelec-nanopi-r3s` | RK3566 | 6.18 / 7.3 | supported |
| `radxa-e20c` | RK3528 | 7.3 | testing |

> `radxa-e20c` 暂无实物机器，暂时只保留骨架，不作为近期构建目标。


## 目录结构

```text
platforms/<soc_vendor>/<soc>/boards/<board_vendor>/<board>/
├── board.toml        # 单板元数据（family/soc/modes/uboot/kernel/console/image）
├── kernel.cfg        # 板载外设驱动
├── uboot.cfg         # 单板 U-Boot 片段（可选）
└── overlays/         # 板卡常开 DTS Overlay（可选）

platforms/<soc_vendor>/<soc>/
├── kernel.cfg        # SoC 片上 IP 驱动
└── overlays/         # SoC 级模式 DTS Overlay

kernel/
├── versions.toml     # 内核系列与精确 tag
├── modes.toml        # minimal/minimal-systemd/docker/nas/media/full-desktop 模式
├── profiles/         # 纯 fragment 裁剪 profile（allnoconfig + whitelist）
├── features/         # Kconfig 片段：common + <soc_vendor>[/<soc>]
└── series/           # 按 MAJOR.MINOR 的补丁与 extra.cfg

tests/golden/         # CI 用的预期 config（只做 diff，不作为构建输入）

uboot/
├── versions.toml     # U-Boot 默认仓库 + rkbin commit
└── fragments/        # 所有板卡共享的 U-Boot 片段
```

## 快速开始

要求 Python 3.11+（使用标准库 `tomllib`）：

```bash
python3 scripts/gen-matrix.py            # 校验配置并打印矩阵
python3 scripts/gen-matrix.py --all      # 包含 testing/developing 板卡
python3 scripts/gen-matrix.py --target-board radxa-e20c
```

脚本在 `GITHUB_OUTPUT` 存在时会写入 CI 矩阵：

```text
kernel_matrix / uboot_matrix / package_matrix
```

## 输出目录

`output/` 只保留标准 BSP 产物；内核/U-Boot 构建树、模块 staging 等中间产物都在 `cache/build/`。

```text
output/
├── <board_id>-<mode>-<kver>/
│   ├── BOARD_META.env
│   ├── boot/
│   │   ├── Image -> vmlinuz-<kernel_release>
│   │   ├── vmlinuz-<kernel_release>
│   │   ├── config-<kernel_release>
│   │   ├── System.map-<kernel_release>
│   │   └── dtbs/<soc_vendor>/<dtb_output_name>
│   ├── bootloader/
│   │   └── u-boot-rockchip.bin
│   └── lib/
│       ├── modules/<kernel_release>/
│       └── firmware/
└── <board_id>-<mode>-<kver>.tar.zst
```

`KERNEL_RELEASE = <KERNEL_VERSION>-<KERNEL_GROUP>`，默认 `KERNEL_GROUP = BOARD_ID`，
例如 R3S 单 docker 模式：`7.3.9-friendlyelec-nanopi-r3s`。多模式板卡才追加
`-<MODE>`，避免同名冲突；制品目录名仍使用基础版本 `<kver>`。

`build-bsp-llvm` 固定 `friendlyelec-nanopi-r3s / rk3566 / docker`，触发时无参数；
同时用 GCC 与 LLVM 各编译一份，但工具链不进入 `uname -r`，
只体现在制品名 `<board_id>-<mode>-<kver>-gcc.tar.zst` / `...-llvm.tar.zst`
和 `BOARD_META.env` 的 `KERNEL_TOOLCHAIN`。

当前 R3S minimal 产物：

```text
output/friendlyelec-nanopi-r3s-minimal-6.18.66/
output/friendlyelec-nanopi-r3s-minimal-6.18.66.tar.zst
```

## CI

`.github/workflows/build-bsp.yml`：

- `push` / `workflow_dispatch` → `setup` → `build-board`（每板一个 job）
- 每个 board job：U-Boot 编译 1 次，然后逐个 mode 构建内核、合成 DTB、打包 BSP
- **不使用 Actions artifacts**；最终 `.tar.zst` 直接上传 GitHub Release
- Release tag：tag push 用 tag；其他触发用 `build-YYYYMMDD`（LLVM 每日构建与主 BSP 共用同一个 Release，GCC/LLVM 资产并存）
- 源码 / rkbin / ccache 分别使用 Actions cache

## 本地构建环境

```bash
docker build -t arm64-bsp-builder docker/
docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp \
  -v "$PWD:/work" -w /work arm64-bsp-builder bash
```

## 设计文档

- 完整设计：[docs/architecture.md](docs/architecture.md)
- R3S Phase 0 构建验证：[docs/phase0-r3s.md](docs/phase0-r3s.md)

## 待办

- [x] 目录结构、`board.toml` 元数据、矩阵生成器
- [x] `scripts/apply-dtso.sh` 编译期 overlay 合成
- [x] `scripts/check-config.sh` / `scripts/verify-bsp.sh` 基础校验
- [x] R3S minimal Phase 0 纯主线构建与 BSP 打包
- [x] R3S minimal 切换为 `allnoconfig + whitelist profile`
- [x] R3S minimal 安全裁剪（`40-safe-cuts.cfg`）
- [ ] R3S 实机启动验证（网口顺序、MAC、SD/eMMC）
- [x] 为 docker 生成 profile（保留 `NFT_FIB_*`）
- [ ] 为 nas/media 生成 profile
- [ ] 实现 `scripts/merge-kconfig.sh` 的 6 级合并与 `=y` 升格保护
- [ ] 把基础校验脚本和 `scripts/package-bsp.sh` 接入 CI
- [x] 打通 GitHub Actions 的 kernel/U-Boot 构建与 BSP Release assets 发布
- [ ] E20C 接入（暂缓，等待实物）
