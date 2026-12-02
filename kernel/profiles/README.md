# Kernel profiles

`kernel/profiles/<soc_vendor>/<soc>/<series>/<mode>/` 是**纯 fragment 的裁剪 profile**。

存在该目录时，构建流程变为：

```text
make allnoconfig
  → 按文件名顺序合并 profile/*.cfg
  → SoC kernel.cfg
  → Board kernel.cfg（多板并集）
  → Series extra.cfg
  → CONFIG_LOCALVERSION
  → make olddefconfig
  → golden config diff / check-config.sh
```

此时 `modes.toml` 的 mode features 会被跳过，因为 profile 已经完整表达了该模式的配置。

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
- golden 对照：`tests/golden/rockchip/rk3566/6.18/minimal.config`。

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
