# Rill Xray Agent 1.0.1

> 本地优先、fail-closed（默认关闭）的 Xray 管理脚本观测与决策支持代理。
> 唯一业务实现是 `zig/` 下的原生程序：运行时、受限 Agent、CLI、Apply 执行器、
> 观察器、管理/安装器、Root Policy 与 RillML 生命周期。
> 目标机不需要 Python、Zig 或 Rust。

[English](./README_EN.md) · [使用说明](./docs/USAGE.md) · [发布门禁](./docs/RELEASE_GATES.md) · [测试迁移映射](./docs/TEST_MIGRATION.md)

## 它是什么

RillML Xray Agent（简称 Rill Xray Agent）面向 Xray 管理脚本主机提供观测、
审计与受限的决策支持。它不接管 Xray 配置所有权：配置校验、重载、回滚与服务
生命周期仍由 Xray 宿主项目负责。

## 安全默认

- 默认 `observe-only`（仅观测），路由辅助（Route Assist）与自动执行（bounded auto）关闭
- 不上传 Xray 配置，不采集用户密钥
- 所有 Apply 请求都绑定当前 generation、配置摘要与 root 策略 epoch，失败即拒绝

## 实现与产物

| 组件 | 说明 |
| --- | --- |
| `zig/src/main_runtime.zig` | `rill-xray-agent-runtime`：状态、审计链与决策生命周期 |
| `zig/src/main_agent.zig` | `rill-xray-agent-agent`：受限 Unix socket 方法集 |
| `zig/src/main_cli.zig` | `rill-xray-agent`：`status` / `health` / `metrics` / `config` / `snapshot` / `mode` / `inspect` 与 RillML 生命周期 |
| `zig/src/main_apply.zig`、`main_observer.zig`、`main_manage.zig`、`main_install.zig`、`main_root-policy.zig`、`main_auto-evaluate.zig`、`main_rillml.zig` | 其余生产入口 |
| `integrations/xray_bash_onekey/` | 下游（Xray_bash_onekey）集成源：payload 脚本、systemd、Canonical Manifest 与三架构冻结资产 |

`bin/` 只是指向本地构建产物的薄转发器，不包含第二套实现。

## 构建与测试

需要 Zig 0.17.1（CI 校验下载摘要）。

```bash
cd zig
zig build --release=safe          # 本机架构全部生产入口
zig build -Dtarget=x86_64-linux-musl --release=safe
zig build test                    # 原生单元测试
```

源码与制品门禁（需要先构建或使用已提交的原生载荷）：

```bash
python3 scripts/verify_package_tree.py
python3 scripts/verify_package_sums.py
python3 scripts/run_all_checks.py      # schema/集成/清单/摘要/bench 汇总
```

Python 仅作为开发与验收工具语言（构建清单、跨仓同步、黑盒测试驱动），
不参与安装或运行；详细边界见 [docs/TEST_MIGRATION.md](./docs/TEST_MIGRATION.md)。

## 下游同步

`integrations/xray_bash_onekey/` 是 Xray_bash_onekey 的唯一生成源：

```bash
bash scripts/build_zig_targets.sh        # 三架构冻结资产（ZIG=...）
python3 scripts/sync_xray_payload.py        # payload 镜像 + 确定性 bundle
python3 scripts/build_canonical_manifest.py --check
python3 scripts/verify_zig_distribution.py --commit <sha> --assets integrations/xray_bash_onekey/assets/zig \
  --bundle integrations/xray_bash_onekey/assets/rill-xray-agent-xray-bundle.tar.gz --sha-file /tmp/bundle.sha
```

## 安装入口

在 Xray 主机上通过 Xray 的 Rill 子菜单（`9)`）或非交互参数安装：
`--rill-agent`、`--rill-agent-status`、`--rill-agent-safe-disable`、
`--rill-agent-verify`、`--rill-agent-uninstall`。安装走 Canonical Pin v2 校验
的 native helper 链，详见 [docs/USAGE.md](./docs/USAGE.md)。

## 状态

**1.0.1**。发布门禁与验收证据见 [docs/RELEASE_GATES.md](./docs/RELEASE_GATES.md)；
历史决策见 [docs/full-zig/final-convergence.md](./docs/full-zig/final-convergence.md)。
