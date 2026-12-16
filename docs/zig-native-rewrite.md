# Zig 原生实现（收敛中）

本文件描述 `zig/` 目录下原生实现（runtime / agent / apply / auto-evaluate /
root-policy）的**当前**状态。它不是发布说明：原生二进制目前是**资格化产物**，
生产入口仍然是 Python。

## 1. 工具链与构建

- Zig **0.17.1**（官方最新稳定版，取自 `ziglang.org/download/0.17.1/`，SHA256
  由官方 index 校验；当前环境校验值
  `3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a`）。
- 默认优化模式 **ReleaseSafe**；目标为静态 musl（`x86_64` / `aarch64` /
  `armv7`）。
- 0.17 移除了 `std.fs.File`/`std.fs.Dir`、`std.io`、`std.net`、`std.time`、
  `std.crypto.random`、`std.Thread.Mutex` 等同步 API，并把
  `std.json.ObjectMap` 改为显式传入 gpa 的非托管容器。本目录已完整迁移：
  `fsutil.zig` 直接用 Linux 系统调用实现文件/目录层；网络与套接字走
  `std.os.linux`；`util.zig` 提供 `Buf` 编码器、`SpinLock`、`randomBytes`、
  `nowMillis` 等替代实现。

```bash
cd zig
zig build                       # Debug（静态）
zig build --release=safe        # ReleaseSafe（发布用）
zig build test                  # 原生单元测试
zig build --release=safe -Dtarget=aarch64-linux-musl
zig build --release=safe -Dtarget=arm-linux-musleabihf -Dcpu=cortex_a7
```

跨架构产物与体积门禁：

```bash
python3 scripts/check_zig_payload_size.py --dist zig/zig-out
```

## 2. 生产边界

- `bin/rill-xray-agent-*` 保持 **Python 入口**，`systemd/*.service` 指向它们。
  Xray 载荷镜像（`rill_payload/bin`）必须与 `bin/` 逐字节一致；原生二进制
  只作为资格产物提交在 `integrations/xray_bash_onekey/assets/zig/<triple>/`
  （Zig 0.17.1 / ReleaseSafe / 静态 / baseline CPU），不进入生产安装路径。
- `rill-xray-agent-apply`（原生）**不是**生产 apply：它只做校验与隔离，
  在没有 `RILL_NATIVE_APPLY_EXPERIMENTAL=1` 时以退出码 78 拒绝运行并且
  不触碰 spool，避免 `native_executor_unavailable` 变成静默回退。
- 对端授权：`--allowed-uid` / `--operator-user` / `--service-user` /
  `--strict-allowlist`。显式给出的列表即权威列表（不会被生产身份放大），
  显式空列表拒绝全部对端；未给出任何列表时按生产身份动态解析（root、
  进程 uid/euid、`/etc/passwd` 中的服务账号），绝不硬编码 UID。
  `--allow-open` 需要 `RILL_ALLOW_OPEN_TESTS=1` 才会被接受。

## 3. 完整性语义（与 Python 参考实现对齐）

- 审计链：`verify()` 是**完整验证**——逐段重读、逐事件重算
  `eventHash`/`previousEventHash`/`sequence`，再与 `head.json` 精确比对。
  不再存在增量检查点索引，因此“等长内容篡改”“未终止尾部”“陈旧 head”
  “被替换/新增的段”都能在运行中被发现。
- 追加：写入新行 → fsync → 原子替换 head → 目录 fsync；任何 fsync 失败
  都会向上传播。构建事件前会把内存 head 与磁盘 head 对比，若期间有其它
  写入者（例如 Python 回退）推进了链，则重新完整校验；`commitEvent` 在锁内
  再次校验 `previousEventHash`，不一致返回 `ChainMoved`，绝不分叉。
- 操作 WAL：恢复全程持写锁；任何阶段失败都保留 intent 并上报
  `{operationId, reason}`，不再 `catch {}` 吞错；`pendingCount`/列举区分
  “不存在 WAL 目录”与“不可读 WAL”。
- 台账（closed ledger）：`RuntimeService` 先分配后原地初始化，
  `ops.ledger` 指向堆对象而非栈帧副本。
- RillML 状态：`rillml.zig` 校验 `state.json` 的属主/权限、是否存在
  `.txn-*`、`current/rill-runtime` 的 size+SHA256 及可执行/不可写权限；
  只有全部满足才报告 `active`/`verified`。
- 内存作用域：每个连接一个请求 arena（`ArenaPool` 有界复用，上限 8，
  `reset(.retain_capacity)`），连接级请求作用域覆盖访问日志与错误信封；
  审计链的内存段表由一个可重入 futex 互斥保护（并发 `health` 全量校验与
  `register` 追加并发时不再互相释放段名）。长期缓存都设上限：
  `completed` 受 `--max-completed` 约束，`pending` 受 `--max-pending`
  （默认 4096）与 `--pending-ttl-seconds`（默认 86400，最旧优先失效）
  约束，路由历史按 `max_entries` 裁剪。

## 4. 测试与证据

```bash
zig build test                                   # 60 个原生单元测试（58 pass / 2 skip）
PYTHONPATH=python python3 -m pytest tests/zig_equivalence -q   # 11 个等价性测试
python3 scripts/soak_ipc.py --requests 100000                  # 顺序混合 100k
python3 scripts/soak_ipc.py --requests 8000 --concurrency 8 --mutate-every 100
python3 scripts/soak_ipc.py --duration-seconds 3600 --sample-interval 300 \
    --concurrency 2 --mutate-every 500                          # 60 分钟稳定性
```

12 小时 soak 门禁已废止；最终冻结候选只执行一次 60 分钟真实混合负载，不复用
上一轮二进制身份的数据（见 `docs/zig-rx-convergence-report.md`）。
soak 输出记录 RSS（预热/稳态斜率）、线程数、fd 数与逐次采样，
`rss_slope_steady_kb_per_req` 用来区分预热高水位与无界增长。

原生单元测试覆盖：等长历史篡改、未终止尾部、跨写入者 `ChainMoved`、
WAL 三种恢复分支（取消 / 完成 / 未决 + 写失败）、RillML 身份校验与
001/002 发布者密钥绑定、对端授权 fail-closed、优雅退出 drain（含 SO_RCVTIMEO）。

**证据规则**：`qualification/` 下与更早提交（Zig 0.14.1 时代）对应的日志
不代表当前提交，不得复用。当前提交的证据必须由
`.github/workflows/zig-native.yml` 在对应 SHA 上重新生成（Ubuntu 24.04 +
Debian 12 构建/单测/等价性、三架构交叉编译与 QEMU 实机、systemd PID1
启动/停止冒烟）。

## 5. 尚未关闭

- 生产载荷已全部为静态 musl ELF（三架构 × 10 入口），安装/运行/升级/卸载
  均不需要 Python 或 Zig；`python/` 仅作参考与等价性 oracle，禁止随包发布。
- 60 分钟负载已在冻结 x86_64 Runtime（`36fc3dee…`）上重跑一次：
  159,276 请求 / 3,600.1 s、0 失败、RSS 5,416→9,272 KB（稳态斜率
  0.09 KB/req）、线程 17 与 fd 6 稳定（`docs/full-zig/evidence/
  convergence-soak-60m.json`）。历史 `9e4cc266…` 的数据只标注为历史证据。
- 跨架构：CI 在 arm64v8/arm32v7 Debian 12 容器内通过真实 bootstrap 安装并
  执行原生 IPC（`qemu install+ipc` 双架构通过）；ARM 真机与 ARM systemd
  PID1 仍未验证。
- systemd PID1：CI 在 Debian 12 与 Ubuntu 24.04 通过安装、无 Python、
  启动/停止冒烟与冻结 Bundle 安装；本沙箱无 Docker/QEMU，本地以 DESTDIR
  暂存安装 + 原生 CLI/Runtime IPC 验证。
- 真实 Xray 服务重启：Native Apply 事务矩阵用隔离 fixture 驱动 restart，
  真实 Xray 26.11.9 只用于验证产物配置（`xray run -test`）；目标机上
  systemd 管理真实 Xray 的重启尚未纳入门禁。
- 下游 `Xray_bash_onekey`（main 9560f39）仍调用已移除的 Python observer，
  pin 无 `nativeHelpers`，且先解包后校验；兼容改法与发布顺序见
  `docs/full-zig/downstream-handoff.md`。

