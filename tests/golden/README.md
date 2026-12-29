# Golden configs

这些配置**只用于 CI 对比**，不是构建输入。

构建输入是：

```text
allnoconfig + kernel/profiles/<soc_vendor>/<soc>/<series>/<mode>/*.cfg
```

用途：

- 检测 Kconfig `select` / 默认值变化导致的静默漂移；
- 大版本升级时快速定位新增/删除/改名符号；
- 对比命令（`diff-config.sh` 会忽略 `CONFIG_LOCALVERSION` 末尾的
  `-<YYYYMMDD>-<sha8>` 构建标识，只比较基础 LOCALVERSION）：

```bash
scripts/diff-config.sh \
  --actual cache/build/.../.config \
  --golden tests/golden/rockchip/rk3566/6.18/minimal.config
```

当前 golden：

```text
tests/golden/rockchip/rk3566/6.18/minimal.config
```
