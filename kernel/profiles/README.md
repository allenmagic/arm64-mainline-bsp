# Kernel profiles

`kernel/profiles/<soc_vendor>/<soc>/<series>/<mode>/` 是**纯 fragment 的裁剪 profile**。

存在该目录时，构建流程变为：

```text
make allnoconfig
  → 按文件名顺序合并 profile/*.cfg
  → extra_features（若 mode 声明了 profile + extra_features）
  → SoC kernel.cfg
  → Board kernel.cfg（多板并集）
  → Series extra.cfg
  → CONFIG_LOCALVERSION = "-<kernel_group>[-<mode>]-<build_id>"
  → make olddefconfig
  → golden config diff / check-config.sh
```

此时 `modes.toml` 的 mode features 会被跳过，因为 profile 已经完整表达了该模式的配置。

### profile 变体

mode 可以在 `kernel/modes.toml` 中通过 `profile = "<other-mode>"` 复用另一个
mode 的 profile，并通过 `extra_features` 叠加 feature 片段。叠加片段在全部
profile fragment 之后合并，因此可以覆盖 `30-auto-deny.cfg` 中的 deny，但不会
重复整份 profile。当前 `minimal-systemd` 就是这样复用 `minimal` 并追加
`kernel/features/common/40-systemd.cfg`。

mode 还可以通过 `variants` 声明其在 CI 中展开后的产物集合。`minimal` 声明为
`["minimal", "minimal-systemd"]`，因此 CI 选择 `TARGET_MODE=minimal` 时会构建
两个内核产物；单独选择 `TARGET_MODE=minimal-systemd` 时只构建 systemd 变体。

## kver 唯一化（KERNEL_BUILD_ID）

`20-values.cfg` 里的 `CONFIG_LOCALVERSION` 只是基础值；`gen-matrix.py` 会生成完整的
`KERNEL_LOCALVERSION`（`build-kernel.sh` 用 `KERNEL_LOCALVERSION` 覆盖 profile 值），
末尾追加唯一构建标识：

```text
CONFIG_LOCALVERSION=-<kernel_group>[-<mode>]-<YYYYMMDD>-<sha8|nogit>
uname -r = <版本号>-<kernel_group>[-<mode>]-<YYYYMMDD>-<sha8|nogit>
```

- 默认：UTC 当天 `YYYYMMDD` + `GITHUB_SHA` 前 8 位（本地回退 `git rev-parse --short=8 HEAD`）；
- 覆盖：`KERNEL_BUILD_ID=...` 环境变量或 `gen-matrix.py --kernel-build-id ...`；
- 目的：同一内核版本重建（配置/补丁/模块变化）会得到不同 kver，p2
  `/lib/modules/<kver>` 不会覆盖设备上活跃/上一版本模块目录；
- `package-bsp.sh` 按 `<version>-<group>[-<mode>]-<YYYYMMDD>-<token>` 解析
  `KERNEL_VERSION`（制品/资产名仍用基础版本）与 `KERNEL_BUILD_ID`；
- `scripts/diff-config.sh` 比较 golden 时忽略 `CONFIG_LOCALVERSION` 末尾的构建标识。

## 文件约定

| 文件 | 内容 |
|---|---|
| `10-whitelist.cfg` | 所有需要启用的 `=y` / `=m` 项 |
| `20-values.cfg` | 非 tristate 的字符串/整数/hex 值 |
| `30-auto-deny.cfg` | `allnoconfig + whitelist` 自动打开、但不需要的项；`select`/隐藏符号写入后会被忽略 |
| `40-safe-cuts.cfg` | 在 whitelist 之后的安全裁剪项 |

## 当前 profile

### minimal

```text
rockchip/rk3566/6.18/minimal/
```

- `allnoconfig + profile + SoC/Board/Series` 产出 851 `=y` + 6 `=m`；
- 实测 `Image` 约 9.6 MiB；
- 非 systemd 变体：`FHANDLE`、`NAMESPACES`、`NET_NS`、`UTS_NS` 保持关闭；
- golden 对照：`tests/golden/rockchip/rk3566/6.18/minimal.config`。

### minimal-systemd

```text
复用 rockchip/rk3566/6.18/minimal/，追加 kernel/features/common/40-systemd.cfg
```

- 面向 Debian/Ubuntu 等 systemd 发行版 rootfs；
- 追加 `FHANDLE`、`NAMESPACES`、`NET_NS`、`UTS_NS`（systemd-localed/hostnamed 的
  `PrivateNetwork=`、udevd/timesyncd 的 `ProtectHostname=`）；
- 其余与 `minimal` 完全一致；`check-config.sh --mode minimal-systemd` 会断言这些项。

### minimal-nixos

```text
复用 rockchip/rk3566/6.18/minimal/，追加 40-systemd + 40-nixos
```

- 面向 `nanopi-r3s-nixos` 仓库：BSP 只产出内核/模块/DTB/U-Boot，NixOS 负责镜像；
- **无 initrd**：不启用 `BLK_DEV_INITRD`/`RD_ZSTD`，`check-config.sh --mode minimal-nixos`
  会显式断言它们为 n；
- 追加 NixOS systemd 所需 `CRYPTO_USER_API_HASH/HMAC/SHA256`、`AUTOFS_FS`、
  `TMPFS_XATTR/POSIX_ACL`、`SYSVIPC`、`IPC_NS/PID_NS/USER_NS` 和 cgroup 控制器；
- golden 对照：`tests/golden/rockchip/rk3566/6.18/minimal-nixos.config`。

### docker

```text
rockchip/rk3566/6.18/docker/
```

- 产出 912 `=y` + 16 `=m`；
- 实测 `Image` 约 10.9 MiB，BSP tar 6.4 MiB，17 个模块；
- 保留 Docker/Podman 容器栈：namespaces、cgroups v2、overlayfs、veth、bridge、macvlan、ipvlan、seccomp；
  （不启用 `BINFMT_MISC`：项目只运行 aarch64 镜像，不需要 qemu-user 异构执行）
- 保留 `NFT_FIB` / `NFT_FIB_IPV4` / `NFT_FIB_IPV6` / `NFT_FIB_INET`（netavark）；
- 仍然是纯 nftables：`NETFILTER_XTABLES` / `IP_NF_*` 不启用；
- golden 对照：`tests/golden/rockchip/rk3566/6.18/docker.config`。

注意：

- minimal/docker 都保留 `NFT_QUEUE` / `NETFILTER_NETLINK_QUEUE`，因为 minimal 也要运行 sing-box；
- minimal 的 `40-safe-cuts.cfg` 关闭 `NFT_FIB_*`，docker 的 `40-safe-cuts.cfg` **不关闭**；
- 保留 `LEDS_TRIGGER_NETDEV`（rootfs 网口灯）和 `LEDS_TRIGGER_HEARTBEAT`（SYS LED）。

## 大版本升级

1. 用新内核执行上述流程；
2. `scripts/diff-config.sh` 与 golden 配置比较；
3. 新符号分三类处理：
   - 需要启用：加入 `10-whitelist.cfg`
   - 非 tristate 值：加入 `20-values.cfg`
   - 自动打开但不需要：加入 `30-auto-deny.cfg`（若被 `select` 锁定，记录为不可关闭）
