# NanoPi R3S (RK3566) 内核安全裁剪指南

本文档基于 `config-6.18.67-friendlyelec-nanopi-r3s-minimal` 整理，适用于 **FriendlyElec NanoPi R3S**（RK3566，4 核 Cortex-A55，双千兆网口：GMAC + PCIe RTL8111H），并满足以下前提：

* **用户态兼容**：同时兼容标准 Linux 发行版（Gentoo、Alpine、Void、Debian、Ubuntu、Fedora、NixOS 等，包含 OpenRC / runit / systemd）。
* **USB 接口用途**：仅用于给外围设备提供 5V 供电（官方 DTS 中 `vcc5v0_usb` 已配置 `regulator-always-on;` 与 `regulator-boot-on;`）。
* **网口顺序固定**：保持 `CONFIG_R8169=m` 与 `CONFIG_MODULES=y`，避免将其编入内核导致启动探测顺序变化、将 LAN 口错误枚举为 `eth0`。

---

## 一、可安全关闭的配置项（`--disable`）

以下配置项属于当前配置中的空壳子系统、非 RK3566 架构代码或不再需要的 USB 协议栈，可直接关闭：

| 分类 | 配置项 | 裁剪说明 |
| :--- | :--- | :--- |
| **USB 与 PHY** | `CONFIG_USB_SUPPORT` | DTS 已锁定 `vcc5v0_usb` 常开供电，关闭后可连带移除 XHCI、DWC3 及 USB 网卡框架等所有 USB 协议栈代码 |
| | `CONFIG_PHY_ROCKCHIP_INNO_USB2` | 仅用于 USB 2.0，关闭 USB 子系统后不再需要 |
| | `CONFIG_EXTCON` | 底下未启用任何 extcon 驱动，关闭 USB2 PHY 后可一并移除 |
| **空壳子系统** | `CONFIG_HWMON` | 底下所有传感器驱动及 `THERMAL_HWMON` 均已关闭，属于纯空壳 |
| | `CONFIG_POWER_SUPPLY` | R3S 无电池，底下无任何电池/充电芯片驱动 |
| | `CONFIG_NLS` | FAT/NTFS/ISO9660 及所有字符集均已关闭，无需本地化字符集框架 |
| | `CONFIG_SCSI_MOD` | `CONFIG_SCSI` 已关闭，无 SCSI/USB 存储设备需求 |
| **非 RK3566 架构与勘误** | `CONFIG_ARM_GIC_V5` | RK3566 使用 GICv3，GICv5 仅用于未来 ARMv9+ 平台 |
| | `CONFIG_ARM64_ERRATUM_843419` | 仅针对 Cortex-A53（RK3566 为 Cortex-A55） |
| | `CONFIG_ARM64_ERRATUM_2051678` | 仅针对 Cortex-A510 等新一代核心 |
| | `CONFIG_ARM64_ERRATUM_2077057` | 仅针对 Cortex-A510 |
| | `CONFIG_ARM64_ERRATUM_2658417` | 仅针对 Cortex-A510 |
| | `CONFIG_ARM64_ERRATUM_2441009` | 仅针对 Cortex-A510 |
| **冗余测试与旧接口** | `CONFIG_NET_SELFTESTS` | 仅用于 `ethtool -t` 网络自测，生产环境无用 |
| | `CONFIG_PCI_SYSCALL` | 遗留的旧式 PCI 系统调用，现代 Linux 不使用 |
| | `CONFIG_GPIO_GENERIC_PLATFORM` | RK3566 使用专用的 `CONFIG_GPIO_ROCKCHIP` |

---

## 二、可缩减数值的配置项（`--set-val`）

| 配置项 | 当前值 | 建议值 | 说明 |
| :--- | :--- | :--- | :--- |
| `CONFIG_NR_CPUS` | `256` | `4` | 匹配 RK3566 实际 4 核数量，减少静态 `cpumask` 与 per-CPU 内存占用 |
| `CONFIG_LOG_BUF_SHIFT` | `18` | `15`（或 `14`） | 将 `dmesg` 环形缓冲区从 256KB 缩减至 32KB（或 16KB） |
| `CONFIG_SERIAL_8250_NR_UARTS` | `8` | `4` | R3S 调试串口为 UART2，4 个槽位足够 |
| `CONFIG_SERIAL_8250_RUNTIME_UARTS` | `8` | `4` | 与 `NR_UARTS` 保持一致 |

---

## 三、必须保留的关键项与发行版兼容建议

### 1. 硬件与网口关键保留项
* **`CONFIG_R8169=m` 与 `CONFIG_MODULES=y`**：保持 `r8169` 为内核模块加载，确保板载 GMAC 与 PCIe RTL8111H 的网口顺序稳定（防止 LAN 口变为 `eth0`）。
* **`CONFIG_PHY_ROCKCHIP_NANENG_COMBO_PHY=y`**：**切勿关闭**。RK3566 的 Naneng Combo PHY 同时服务于 PCIe 控制器，关闭会导致挂在 PCIe 上的 RTL8111H 网口无法识别。
* **`CONFIG_REGULATOR_FIXED_VOLTAGE=y`、`CONFIG_GPIO_ROCKCHIP=y`、`CONFIG_PINCTRL_ROCKCHIP=y`**：保证内核能够解析 DTS 中的 `vcc5v0_usb` 节点并拉高 `GPIO0_PA6` 维持 USB 5V 常开供电。
* **`CONFIG_ARM64_ERRATUM_1530923=y` 与 `CONFIG_ROCKCHIP_ERRATUM_3568002=y`**：属于 Cortex-A55 及 Rockchip 平台专用勘误，建议保留。

### 2. 多发行版（systemd）兼容项
* **必须保留**：`CONFIG_CGROUPS=y`、`CONFIG_DEVTMPFS=y`、`CONFIG_DEVTMPFS_MOUNT=y`、`CONFIG_INOTIFY_USER=y`、`CONFIG_SIGNALFD=y`、`CONFIG_TIMERFD=y`、`CONFIG_EPOLL=y`、`CONFIG_TMPFS=y`。
* **建议补回**：`CONFIG_FHANDLE=y`（`systemd-udevd` 及部分新版 `systemd` 组件依赖 `open_by_handle_at()` 系统调用，开启可避免 Debian/Fedora/NixOS 等系统启动报错）。

---

## 四、一键裁剪命令

在内核源码根目录下执行以下命令，并重新同步依赖：

```bash
# 1. 关闭 USB 与相关 PHY
./scripts/config --disable CONFIG_USB_SUPPORT
./scripts/config --disable CONFIG_PHY_ROCKCHIP_INNO_USB2
./scripts/config --disable CONFIG_EXTCON

# 2. 关闭空壳子系统
./scripts/config --disable CONFIG_HWMON
./scripts/config --disable CONFIG_POWER_SUPPLY
./scripts/config --disable CONFIG_NLS
./scripts/config --disable CONFIG_SCSI_MOD

# 3. 关闭非 RK3566 / Cortex-A55 的架构支持与勘误
./scripts/config --disable CONFIG_ARM_GIC_V5
./scripts/config --disable CONFIG_ARM64_ERRATUM_843419
./scripts/config --disable CONFIG_ARM64_ERRATUM_2051678
./scripts/config --disable CONFIG_ARM64_ERRATUM_2077057
./scripts/config --disable CONFIG_ARM64_ERRATUM_2658417
./scripts/config --disable CONFIG_ARM64_ERRATUM_2441009

# 4. 关闭冗余测试与旧接口
./scripts/config --disable CONFIG_NET_SELFTESTS
./scripts/config --disable CONFIG_PCI_SYSCALL
./scripts/config --disable CONFIG_GPIO_GENERIC_PLATFORM

# 5. 缩减核心数、日志缓存与串口槽位
./scripts/config --set-val CONFIG_NR_CPUS 4
./scripts/config --set-val CONFIG_LOG_BUF_SHIFT 15
./scripts/config --set-val CONFIG_SERIAL_8250_NR_UARTS 4
./scripts/config --set-val CONFIG_SERIAL_8250_RUNTIME_UARTS 4

# 6. （可选）补回 systemd 推荐项
./scripts/config --enable CONFIG_FHANDLE

# 7. 重新同步依赖配置
make ARCH=arm64 olddefconfig
```

---

## 五、刷机后验证步骤

1. **检查双千兆网口及顺序**：
   ```bash
   ip link
   lsmod | grep r8169
   ```
   确认 `eth0` 与 `eth1` 顺序符合预期且 `r8169` 模块正常加载。

2. **检查 USB 5V 供电常开状态**（开机 1 分钟后执行，确保已过内核 `regulator_late_cleanup` 阶段）：
   ```bash
   grep -H "" /sys/class/regulator/regulator.*/name /sys/class/regulator/regulator.*/state
   ```
   找到 `vcc5v0_usb` 对应的稳压器节点，确认其 `state` 保持为 `enabled`，且外接设备供电稳定。