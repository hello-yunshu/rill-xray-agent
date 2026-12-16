# Rill Xray Agent 全量 Zig 原生化 — 迁移账本摘要

- 基线：`main` @ `a3e929be72f496c03ff615c1fdd627c1306ed272`
- 候选分支：`trae/agent-full-zig-native-xtp4l5zt`
- 机器可读账本：[ledger.json](ledger.json)
- 验收证据：[acceptance.md](acceptance.md)、[真实 systemd 来宾日志](evidence/g6-debian12-systemd.txt)
- **最终状态：`BLOCKED`**（真实 systemd 验收已通过；Manager 编排与 ARM 真机仍未闭环）

## 已完成并验证

| 生产入口 | 原生模块 | 状态 |
| --- | --- | --- |
| `rill-xray-agent` CLI | `main_cli.zig` | 原生化，真实 Runtime IPC 全命令通过 |
| `rill-xray-agent-apply` | `apply.zig` + `route_compiler.zig` + `root_txn.zig` + `proc.zig` | 真实 systemd root oneshot 提交成功（generation 0→1） |
| `rill-xray-agent-observe` | `observer.zig` + `topology.zig` | 真实 systemd 下幂等观察、topology v2 |
| `rill-xray-agent` rillml 子命令 | `rillml_lifecycle.zig` | 原生验签/选择/下载/事务/探测；来宾 `status` 通过 |
| `rill-xray-agent-verify` | `main_verify.zig` + `verify.zig` | 原生载荷/ELF/bundle/config/release 校验 |
| `rill-xray-agent-inspect` | `main_inspect.zig` + `inspect.zig` | 无解释器 JSON/Unix socket/新鲜度探针 |
| bootstrap / install / uninstall | 原生 helper + shell | 无 Python 来宾完成安装、服务启动与卸载 |

分发：三架构 × 9 入口，Bundle `58dad251eb84…`，78 个成员，无任何 Python 载荷或 Python 启动器。

## 关键证据

- `zig build test`：88/88
- Python 回归：618 passed + 41 subtests
- Debian 12 + systemd 252 PID1 来宾：无 `python3`、无 `zig`，`bootstrap → install → runtime/agent → CLI → observer → apply → uninstall` 全链路 `PASS`
- 全新安装后 `health.status=ready`；修复了安装期 `.upgrade-*` 暂存目录被误判为未完成事务的问题
- aarch64 / armv7 静态产物在 QEMU 用户态执行并通过 native payload 校验

## 明确未完成 / 阻塞

1. **Manager 全量原生编排未完成**：JSON/socket/新鲜度已原生，mode transaction、candidate guard 仍由 Shell 围绕原生 CLI/root-policy 编排。
2. **ARM 真机未验证**：无 ARM 硬件，仅有交叉编译与 QEMU 用户态证据。
3. **Ubuntu 24.04 专项未执行**：已完成 Debian 12 真实 systemd 验收。
4. **RillML 真实 root/网络安装**：单测、沙箱真实索引 E2E 与来宾 `status` 通过；来宾无外网，未复验真实下载安装。
5. **12 小时 Soak 未重跑**：按任务书复用源码/构建参数/二进制身份未变的既有证据。

因此最终仍标记 `BLOCKED`，不宣称 `FULL_ZIG_READY_TO_MERGE`。
