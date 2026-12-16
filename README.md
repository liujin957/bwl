# bwl — ColorOS 电池白名单锁

KernelSU 模块：把分散在 8 层系统 XML 里的电池白名单、Doze、后台优化、通知/关联启动和自启动状态，收敛成 `bwl on/off`、`bwl layer` 和 KernelSU WebUI 开关。不常驻 App；核心 CLI 是 Rust 静态二进制 `bwl-rs`，保留 toybox shell 回退。

> 适配范围：目前在 ColorOS 17 / OnePlus 13（PJZ110）上真机验证。其它机型、ROM 或系统版本未验证。模块只按固定路径和固定 XML 标签做最小改动，不是通用 ROM 适配工具。

## 安装

1. 从 `dist/bwl-v0.4.2.zip`（或 Release 页的下载链接）下载模块包。
2. 在 KernelSU 管理器中刷入并重启。
3. 首次启动会建立 `/data/adb/bwl/backups/orig` 原始快照；卸载时模块按安装时的快照恢复 `/data` 下的白名单文件。

## 主要功能

- `bwl on/off/freeze/unfreeze`：整包放行/冻结，按固定层序写入
- `bwl layer <pkg> <layer>=on|off ...`：逐层控制；目标保存到 `state/desired-layers.tsv`
- `bwl apply`：按 `state/desired.json`（整包目标）与 `state/desired-layers.tsv`（逐层目标）收敛漂移
- `bwl watch`、`bwl profile`、`bwl backup/list/restore/revert-all`
- KernelSU WebUI：应用 / 保护 / 系统三个页签
- 安装原始快照、写前基线门禁、原地写、写后校验、自动回滚、账本和 safe-mode

## 安全边界

- 只原地写固定层路径：不换 inode，不改属主、权限或 SELinux 标签
- 不杀进程、不 `pm disable`、不改分区或系统预置
- 写入前必须已有 `backups/orig/manifest.tsv`，且清单覆盖全部 9 个可写层文件
- 任一目标写入、校验、记账或写后自检失败，回滚本次已写目标并返回非 0
- safe-mode 置位时全部停写；首次安装的原始快照用于卸载和 `revert-all`

## 没有匹配到名单内容时

这里“名单”指各层系统 XML 白名单。模块不认识内容时会优先拒绝修改，不做猜测性写入。

| 情况 | 行为 |
|---|---|
| `on`，目标包在某层没有条目 | 按该层终态添加条目：`allowprohibit` 写入 `<allow>`，`oplusdoze`/`doze` 加白名单，`optstatus` 写 on 值，`startnotify` 三文件都加；`startup` 只移除 `<prevent>`，没有该条目就跳过，不报错 |
| `off`，目标包在某层没有条目 | `doze`/`oplusdoze`/`startnotify` 跳过；`optstatus` 不新建条目；`startup` 不新增；`allowprohibit` 默认仍写入 `<prohibit>`（防止系统把包重新加回），`--no-prohibit` 可关闭 |
| 整次操作 0 个文件需要写 | 仍先过写前门禁；整包 `on/off/freeze` 会更新 `state/desired.json`，输出 `OK ...: 0 file(s) written (already in target state)`，返回 0；`bwl layer` 则保存逐层目标到 `state/desired-layers.tsv`，`apply` 会按它收敛 |
| 某层文件缺失或不可读 | 规划阶段报 `层文件不可读`，返回 1，不写任何目标文件 |
| 所需的 XML 标签/结构找不到（如缺 `</gs>`、`</config>`、`</pkgStatus>`） | 需要新增条目的层会因差异自检失败而中止（`差异自检失败`），返回 1，零写入；只做删除或无需改动的层保持原样 |
| 无 orig 基线、基线缺可写层记录、文件元数据变化 | 写前门禁拒绝并返回 1，零写入；`bwl doctor` 报告缺失/不一致项 |
| 未适配的 ROM 或未知文件格式 | 不会自动迁移或改造 XML；缺路径、缺锚点、缺基线时拒绝写入 |

写入前可先用 `bwl --dry-run <命令>` 查看 `PLAN` / `SKIP` 结果，dry-run 不落盘。`bwl status`、`bwl doctor` 和 WebUI 用于只读检查。

通过 dumpsys 通道修改 Doze 时，`system_server` 会延迟约 5 秒才把状态写入 `deviceidle.xml`；`bwl layer` / `on/off` / `apply` 会在写操作结束后等待文件反映目标状态（默认最多 10 秒，可用 `BWL_DUMPSYS_WAIT_SECS` 调整，设为 0 关闭），避免 WebUI 在系统落盘前误报“部分修改未生效”。

整包命令 `on/off/freeze/unfreeze` 会清掉该包的逐层目标，由整包目标接管；逐层命令会移除该包的整包目标，只保留逐层目标。

CLI 只校验包名字符，不校验包是否已安装；WebUI 只列出 `/data/system/packages.list` 中的已安装应用。手工输入包名时请使用真实包名。

注意：`bwl` 的“冻结”只控制白名单层，不会杀进程或强制停止应用；实际进程是否被系统冻结，以 Android 运行态为准。

## 使用

真机 root shell 中 `bwl` 指 `/data/adb/modules/bwl/bin/bwl`。

```sh
bwl status com.tencent.mm
bwl --dry-run on com.example.app
bwl on com.example.app
bwl layer com.example.app startnotify=on
BWL_ALLOW_STARTUP_WRITE=1 bwl on com.example.app
```

安装后可在 root shell 中先运行 `bwl status`、`bwl doctor` 检查基线；写入前用 `bwl --dry-run <命令>` 预览。备份、恢复和回滚命令见 `bwl --help`。

## 构建

```sh
sh scripts/build-rust.sh     # 构建 module/bin/bwl-rs
```

仓库包含模块运行文件、Rust 源码和构建脚本；离线测试素材与 fixture 不在本仓库中。

## 许可证

本项目以 **GNU General Public License v3.0（GPL-3.0-only）** 开源，见 [LICENSE](LICENSE)。
