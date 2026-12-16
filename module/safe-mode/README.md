# bwl safe-mode

safe-mode 置位时，bwl **全部停写**：

- `service.sh` 不建原始快照、不做半写修复、不启动 inotifyd 守护；
- 事件处理器（debounce 之后）与 P1 熄屏低频兜底都不调用 `bwl apply`；
- `bwl watch start` 拒绝启动。

日志仍然会写（只写自己的 `$BWL_DATA/log/bwl.log`），用来留痕"为什么停了"。
safe-mode 从不改动任何系统文件，也不回滚已写入的内容。

## 判定来源（任一存在即置位）

| 路径 | 说明 |
|---|---|
| `$BWL_DATA/state/safe-mode` | 数据目录开关，跨模块升级保留 |
| `$BWL_MODULE/safe-mode/ON` | 模块目录硬开关，数据目录异常时也能用 |
| `$BWL_MODULE/disable` | KernelSU 标准禁用标记 |

## 用法

```sh
sh /data/adb/modules/bwl/safe-mode/on.sh "升级前停写"   # 置位并立刻停守护
sh /data/adb/modules/bwl/safe-mode/status.sh            # 只读，置位返回 0
sh /data/adb/modules/bwl/safe-mode/off.sh               # 解除（重启或 bwl watch start 恢复）
```

解除后不会自动恢复写入：重启后 `service.sh` 会重新挂守护，或手动执行 `bwl watch start`。
