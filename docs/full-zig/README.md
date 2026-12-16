# Rill Xray Agent 全量 Zig 原生化 — 迁移账本摘要

- 基线：`main` @ `a3e929be72f496c03ff615c1fdd627c1306ed272`
- 候选分支：`trae/agent-full-zig-native`
- 机器可读账本：[ledger.json](ledger.json)
- 验收证据：[acceptance.md](acceptance.md)
- **最终状态：`BLOCKED`**（未宣称 READY，原因见下）

## 本轮完成

| 生产入口 | 原生模块 | 状态 |
| --- | --- | --- |
| `rill-xray-agent` CLI | `main_cli.zig` | 原生化，IPC 闭环通过 |
| `rill-xray-agent-apply` | `main_apply.zig` + `apply.zig` + `route_compiler.zig` + `root_txn.zig` + `proc.zig` | 完整原生 Apply（预检/备份/重启/校验/提交/回滚/恢复） |
| `rill-xray-agent-observe` | `main_observer.zig` + `observer.zig` + `topology.zig` | 原生 Observer（journal/checkpoint/拓扑） |
| `rill-xray-agent` rillml 子命令 | `rillml_lifecycle.zig` | 原生资产验签/选择/下载/事务/探测 |
| `rill-xray-agent-verify` | `main_verify.zig` + `verify.zig` | 原生载荷/ELF/ELF 静态链接/bundle/config/release 校验 |
| `rill-xray-agent-inspect` | `main_inspect.zig` + `inspect.zig` | 无解释器 JSON/Unix socket/新鲜度探针 |
| bootstrap / install / uninstall / verify shell | 原生 helper + shell | 移除全部内联 `python3`，仅保留薄引导 |
| 分发 | 三架构 × 9 入口 + 单一 Canonical Bundle | 通过 `build_canonical_manifest.py --check` |

`--impl python` 与 `RILL_AGENT_IMPL=python` 现在明确拒绝并给出迁移说明；`--impl zig` 幂等保留。正式 Bundle 不再包含任何 Python 载荷或 Python 启动器。

## 明确未完成 / 阻塞

1. **G6 真实 systemd PID1 验收未执行**：当前 PID1 为 `tini`，`systemctl is-system-running` 返回 `offline`；无 Docker/VM 后端可启动 systemd 来宾。未以 DESTDIR/mock systemctl 冒充真实验收。
2. **G7 ARM 真机未验证**：aarch64/armv7 仅完成交叉编译与 manifest/ELF 校验。
3. **Manager 仍有部分业务编排在 Shell**：JSON 读写、socket 探测、观察新鲜度已原生化；mode transaction / candidate guard 等规则仍由 Shell 围绕原生 CLI/root-policy 编排，尚未收敛到单一原生 manager helper。
4. **RillML 生命周期缺少真实 root/systemd 验收**：原生实现与单测/沙箱 E2E 已完成，但真实主机安装路径未在本环境复验。
5. **12 小时 Soak 未重跑**：按任务书要求，复用源码/构建参数/二进制身份未变的既有 Runtime 证据。

因此最终只能诚实标记 `BLOCKED`，不能标记 `FULL_ZIG_READY_TO_MERGE`。
