# Rill Xray Agent 全量 Zig 原生化 — 验收矩阵

基线 `a3e929be72f496c03ff615c1fdd627c1306ed272`；候选分支 `trae/agent-full-zig-native`。
所有结果均为本工作区实际执行，未使用 mock 替代真实二进制（单元测试内的 systemctl 注入已明确标注为测试专用）。

## 环境

| 项 | 值 |
| --- | --- |
| OS / PID1 | Debian 13 容器 / `tini` |
| systemd | `systemctl is-system-running` → `offline`（无 systemd PID1） |
| 架构 | `x86_64` |
| Zig | `0.17.1`（`~/.local/zig/zig-x86_64-linux-0.17.1`） |
| Python（仅开发/测试） | `3.13.5` |
| Docker / VM | 不可用 |

## G1 工具链与原生单测

```
$ zig version
0.17.1
$ zig build test --summary all
Build Summary: 4/4 steps succeeded; 88/88 tests passed
```

覆盖：util/fsutil/ipc/policy/route/route_compiler/root_txn/health/payload/observer(18)/verify(15)/inspect(3)/apply(5)/rillml_lifecycle(19) 等。

## G2 既有回归（Python 参考实现仅用于测试）

```
$ PYTHONPATH=python python3 -m pytest -q --tb=no tests
618 passed, 41 subtests passed in 88.30s
```

安装链、observer、事件日志、route/topology、root policy、事务恢复、安全门禁均包含在回归中。

## G3 CLI ↔ 真实 Runtime IPC 闭环

启动原生 Runtime（临时 state/txn/socket），逐命令调用原生 CLI：

```
$ rill-xray-agent --socket ... --json status        # rc=0 ready
$ rill-xray-agent --socket ... --json health        # rc=0
$ rill-xray-agent --socket ... --json config        # rc=0 observe-only, routeAssist=false
$ rill-xray-agent --socket ... --json snapshot      # rc=0 schemaVersion=4
$ rill-xray-agent --socket ... --json route-status  # rc=0 blockedBy=[mode_observe_only]
$ rill-xray-agent --socket ... --json auto-status   # rc=0 policyIntegrity=valid
$ rill-xray-agent --socket ... --json rillml-status # rc=0
$ rill-xray-agent --socket ... diagnose            # rc=0 人类可读诊断
```

## G4 原生 Apply 真实事务（生产二进制）

沙箱内以真实 `rill-xray-agent-apply` 处理一条 manual ApplyRequest：

```
结果：status=committed
generation：0 -> 1
managed config：写入 rill-managed 规则，用户规则保留
事务目录：state.json = committed，commit-bundle.json 存在
交付：/var/lib/rill-xray-agent-runtime/delivery/route-delivery.json 存在
```

负向（原生单测，真实二进制同一路径）：

- `xray run -test` 失败 → `rejected` + `candidate_pre_validation_failed`，配置与 generation 均未变。
- `systemctl restart` 失败 → 回滚；离线 PID1 环境下实际观测到 `rollbackUnverified`（安全失败方向），未伪造成功。
- sourceConfigSha256 不匹配 → `blocked` + `config_hash_mismatch`，未发生写入。
- release 门禁未开放 → `blocked` + `feature_not_released`。
- 空 spool → `blocked` + `no_pending_request`，与 Python 参考契约逐字段一致（`tests/zig_equivalence`）。

## G5 Observer / topology

真实 `rill-xray-agent-observe` 沙箱演练（host root、generation、observer 路径全部指向 /tmp）：

```
第一次运行：baseline_observed，1 条事件
第二次运行：事件数仍为 1（exactly-once）
observation：xrayConfig.present=true safe=true；nginxConfig.present=true safe=true
topology：schemaVersion=2, routingRulesCount=1, configurationGeneration=5
权限：observation/topology/meta 0640，事件段 0644，lock 0600
managedId：Zig == Python（2d44e426…061e）
```

## G6 分发与 Python 清理

```
$ scripts/build_zig_targets.sh
x86_64-linux-musl: 9 binaries          native payload ok
aarch64-linux-musl: 9 binaries         native payload ok
arm-linux-musleabihf: 9 binaries       native payload ok

$ python3 scripts/build_canonical_manifest.py --check
canonical payload sync passed: 78 files, bundle 5a6d41aa61c1, native payloads 3 targets
```

- Bundle SHA256：`5a6d41aa61c1e35e51a60fb144732d386923c77abff8e55482419befd6850d03`
- Canonical digest：`91709ebde37e7f9bf2855982ebb2aec03b16617eaafb1c90613acbccd0cab9fa`
- payload sourceSha256：`9fbab4ab582d2f7b39b34866f2352406ba02a4417790a57b7aec2d82a4715f83`
- Bundle 内无 `python/`、无 `rill_xray_agent_observe.py`、无 `native_payload_check.py`、无 Python shebang 启动器。

真实 bootstrap → DESTDIR 安装（无 Python 参与）：

```
$ RILL_XRAY_AGENT_BUNDLE_FILE=... RILL_XRAY_AGENT_BUNDLE_SHA256=... DESTDIR=... \
    bash rill_xray_agent_bootstrap.sh
Rill Xray AI 运维助手静态安装校验通过
Rill Xray AI 运维助手已暂存安装到 ...
$ ls .../opt/rill-xray-agent/bin
rill-xray-agent  rill-xray-agent-agent  rill-xray-agent-apply
rill-xray-agent-auto-evaluate  rill-xray-agent-inspect  rill-xray-agent-observe
rill-xray-agent-root-policy  rill-xray-agent-runtime  rill-xray-agent-verify
$ find ... -name '*.py'   # 空
```

DESTDIR 卸载：

```
Rill Xray AI 运维助手已卸载；Xray 配置未被修改
rc=0
```

旧 `--impl python`：

```
错误：Python 实现已从正式发布中移除 … 迁移说明 …
exit 64
```

## G7 未验证项（阻塞）

| 门禁 | 结果 | 证据/原因 |
| --- | --- | --- |
| Debian 12 / Ubuntu 24.04 真实 systemd PID1，未安装 Python/Zig | **BLOCKED** | 本环境 PID1=`tini`，systemd `offline`；无 Docker/VM 后端 |
| ARM64 / ARMv7 真机运行 | **BLOCKED** | 仅交叉编译 + manifest/ELF 校验 |
| RillML 真实 root/systemd 生命周期 | **BLOCKED** | 单测与沙箱 E2E 通过；真实主机未复验 |
| 12 小时 Soak | 未重跑 | 任务书禁止重复；仅在源码/构建参数/二进制身份不变时复用既有证据 |

## 结论

`BLOCKED`。原生代码、生产入口、分发 Bundle 与 Python 载荷清理已完成并通过本仓可执行的全部门禁；
但任务书要求的真实 systemd PID1 与 ARM 真机验收无法在本环境执行，Manager 业务编排仍有部分留在 Shell。
在补齐上述证据前不宣称 `FULL_ZIG_READY_TO_MERGE`。
