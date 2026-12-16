# Rill Xray Agent 全量 Zig 原生化 — 验收矩阵

基线 `a3e929be72f496c03ff615c1fdd627c1306ed272`；候选分支 `trae/agent-full-zig-native-xtp4l5zt`。
所有结果均为实际执行；真实 systemd 验收在 QEMU 虚拟机内完成，ARM 为 QEMU 用户态仿真（非真机）。

## 环境

| 项 | 宿主机 | Debian 12 验收虚拟机 |
| --- | --- | --- |
| 架构 | x86_64 | x86_64 |
| PID1 | `tini` | **`systemd 252`** |
| OS | Debian 13 (trixie) | Debian 12 (bookworm, debootstrap minbase) |
| 内核 | 宿主 | 6.1.0-50-amd64 + initrd |
| Python | 3.13.5（仅开发/测试） | **无 `python` / `python3`** |
| Zig | 0.17.1 | **无 `zig`** |
| 虚拟化 | QEMU 10.0.13 (TCG) + qemu-user-static | — |

## G1 原生构建与单元测试

```
$ zig version
0.17.1
$ zig build test --summary all
Build Summary: 4/4 steps succeeded; 88/88 tests passed
```

覆盖 util/fsutil/ipc/policy/route/route_compiler/root_txn/health/payload/observer(18)/verify(15)/inspect(3)/apply(5)/rillml_lifecycle(19)。

## G2 既有回归

```
$ PYTHONPATH=python python3 -m pytest -q tests
618 passed, 41 subtests passed
```

## G3 CLI ↔ 真实 Runtime IPC 闭环（虚拟机内）

在 Debian 12 systemd 虚拟机中，原生 Runtime 作为 `User=rill-xray-agent` 服务运行：

```
status / health / config / snapshot / route-status / auto-status /
rillml-status / diagnose    → 全部 rc=0
mode normal / route-stage assist → rc=0，config 生效
health.status = ready（全新原生安装后）
```

## G4 原生 Apply 真实事务（虚拟机内 systemd oneshot）

`rill-xray-agent-apply.service`（User=root，`ProtectSystem=strict`）处理真实 spool 请求：

```
PASS: native apply committed under systemd (generation=1)
```

同一次运行中 finish 后：`transactions/*/state.json` 为 `committed`，managed config 写入
`rill-managed` 规则，generation 由 0 提交为 1。

## G5 Observer / topology（虚拟机内 systemd oneshot）

```
PASS: observer wrote observation+topology and exactly-once baseline event
```

两次运行之间事件数不变（幂等）；observation/topology schema v2 生成，权限与契约一致。

## G6 真实 systemd PID1 验收（通过）

完整来宾日志：[g6-debian12-systemd.txt](evidence/g6-debian12-systemd.txt)

```
=== RXA systemd acceptance start 2026-12-16T10:41:17Z ===
pid1=systemd systemd=systemd 252 (252.39-1~deb12u2)
PASS: systemd PID1 present (reported starting while this oneshot runs)
PASS: guest has no python3 and no zig
PASS: host tree, fake xray unit and accept release override installed
bundle sha256=58dad251eb84eed13788ce10219d9972bb9057bf3105a3f3f366b49c8884a338
PASS: bootstrap install completed without python
PASS: implementation.json says zig
PASS: installed tree contains no Python payload
PASS: rill-xray-agent-runtime.service active under systemd
PASS: rill-xray-agent-agent.service active
PASS: cli status/health/config/snapshot/route-status/auto-status/rillml-status/diagnose
PASS: runtime health is ready after a fresh native install
PASS: runtime config transitioned to normal/assist
PASS: root execution policy epoch=2 mode=normal stage=assist
PASS: observer wrote observation+topology and exactly-once baseline event
PASS: native apply committed under systemd (generation=1)
PASS: native rillml status rc=0
PASS: uninstall removed the native install and stopped units
RXA_ACCEPTANCE_PASS
```

说明：Apply 的 `released=true` 仅通过验收专用 systemd drop-in 覆盖
`--release-capabilities` 注入；生产包 `share/release-capabilities.json` 仍是
`released=false`，未扩大自动修改权限。

## G7 分发与 Python 清理

```
$ scripts/build_zig_targets.sh
x86_64-linux-musl / aarch64-linux-musl / arm-linux-musleabihf：各 9 个入口，payload ok

$ python3 scripts/build_canonical_manifest.py --check
canonical payload sync passed: 78 files, bundle 58dad251eb84, native payloads 3 targets
```

- Bundle SHA256：`58dad251eb84eed13788ce10219d9972bb9057bf3105a3f3f366b49c8884a338`
- Canonical digest：`c25da782eed17829be7c64846e922f911579e4dd8211457943dc4e956e650d88`
- payload sourceSha256：`03e8b0bcefa8e7d7b07e74020952f6ea5cb63838b05aae5fb3b266c7285b78f3`
- Bundle 内无 `python/`、无 `.py` 载荷、无 Python 启动器。

## G8 ARM 执行（仿真通过，真机阻塞）

见 [arm-qemu-user.txt](evidence/arm-qemu-user.txt)：

```
qemu-aarch64-static ... rill-xray-agent --help              → rc=0
qemu-aarch64-static ... rill-xray-agent-verify ... --check  → native payload ok (9 个入口)
qemu-arm-static     ... rill-xray-agent --help              → rc=0
qemu-arm-static     ... rill-xray-agent-verify ... --check  → native payload ok (9 个入口)
```

ARM 真机运行仍未验证（环境无 ARM 硬件），只完成交叉编译、manifest/ELF 校验与用户态仿真执行。

## 未完成项

| 项 | 状态 | 说明 |
| --- | --- | --- |
| Manager 全量原生编排 | 未完成 | JSON/socket/新鲜度已原生；mode transaction、candidate guard 仍由 Shell 围绕原生 CLI/root-policy 编排 |
| ARM 真机验收 | 未验证 | 无 ARM 硬件；仅有交叉编译 + QEMU 用户态证据 |
| Ubuntu 24.04 专项 | 未执行 | 已完成 Debian 12 systemd 验收，Ubuntu 未单独跑 |
| RillML 真实 root/网络安装 | 部分 | 单测、沙箱真实索引 E2E、来宾 `rillml status` 通过；来宾无外网，未复验真实下载安装 |
| 12 小时 Soak | 未重跑 | 按任务书要求复用既有 Runtime 证据（源码/构建参数/二进制身份未变） |

## 结论

`BLOCKED`。生产入口、真实 systemd PID1 无 Python 安装/运行/卸载/Apply/Observer 验收已通过；
但 Manager 原生编排未收敛、ARM 真机与 Ubuntu 专项未验证，因此不宣称
`FULL_ZIG_READY_TO_MERGE`。
