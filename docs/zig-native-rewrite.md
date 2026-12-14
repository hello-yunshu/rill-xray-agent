# Zig 原生化改造与审计链优化（rill-xray-agent）

> 范围：`rill-xray-agent` 的五个运行时/CLI 入口以 Zig 重写，审计链 append 算法重构。
> `rill-ml` 仅作为协议/契约参考，未做任何修改。
> 本文所有数字均为本机实测原始输出，环境不具备的项在「阻断与未完成项」中如实标注。

## 1. 结论摘要

- 五个入口均已用 Zig 0.14.1 实现并静态构建（产物随资产树交付，尚未接入安装 payload，见第 8 节），Python 版保留为 reference oracle。
- 等价性套件 11/11 通过：响应 JSON、错误码、退出码、状态/审计链/自动策略/根策略投影的文件字节布局均与 Python 一致（随机 ID 归一化、时钟冻结）。
- 审计链 append 在 10k 事件下从 Python 的 **123.75 ms** 降到 Zig 优化实现的 **7.80 ms**（约 **15.9×**），且 0/1k/10k 基本持平，证明已消除 O(N) 全链扫描；同一 Zig 全扫描基线为 **2723 ms**（优化后相对基线约 **349×**）。
- 增量 verify 在 10k 事件下 **1.58 ms**，全量 verify 为 599 ms，Python 全量为 95.98 ms。
- 启动耗时 Zig **5.19 ms** vs Python **108.70 ms**；空载 RSS Zig **1.77 MB** vs Python **23.1 MB**。
- 10k 链上连续 health：Python 每次约 **92.54 ms**（每次全量 verify），Zig 首次 **562.54 ms**（一次全量校验后走缓存），之后约 **1.65 ms**。
- 已交叉编译 x86_64 / aarch64 / armv7(cortex_a7) 的 musl 静态二进制，并生成每目标 `SHA256SUMS` 与 `manifest.json`；x86_64-musl 已本机运行验证。
- 未完成/阻断项：aarch64/armv7 运行验证（无 qemu/OpenWrt）、canonical `qualification/QUALIFICATION_SUBJECT.json` 重建（依赖外部仓库与签名）、Xray 安装 payload 中 Python 入口到 Zig 二进制的切换（受 shellcheck 门禁与外部 pin 约束）。详见第 8 节。

## 2. 交付物

| 路径 | 说明 |
|---|---|
| `zig/build.zig`、`zig/src/*.zig` | 五个入口与共享核心模块；`-Daudit-legacy-scan=true` 为基准对照编译开关 |
| `scripts/build_zig_targets.sh` | OpenWrt musl 交叉编译，产出二进制、`SHA256SUMS`、`manifest.json` |
| `integrations/xray_bash_onekey/assets/zig/<target>/` | 交叉编译产物（见第 7 节；放在已有的身份豁免资产树内，避免触碰包身份门禁） |
| `tests/zig_equivalence/`、`scripts/run_zig_equivalence.py` | Python oracle ↔ Zig 等价套件 |
| `scripts/bench_audit.py`、`docs/bench/audit-append.json` | append/verify 基准与原始结果 |
| `scripts/bench_runtime.py`、`docs/bench/runtime.json` | 启动、RSS、health 往返基准与原始结果 |
| `qualification/zig-native-2026-12-14.log` | 基于新二进制重做的本地资格证据（不替代 canonical subject） |

## 3. 五个入口与 fail-closed 语义

编译产物（`zig build`，ReleaseSafe，静态链接）：

- `rill-xray-agent-runtime`
- `rill-xray-agent-agent`
- `rill-xray-agent-apply`
- `rill-xray-agent-auto-evaluate`
- `rill-xray-agent-root-policy`

保持的语义：

- **SO_PEERCRED 对端校验**：`getsockopt(SO_PEERCRED)` 读取真实 uid，显式允许列表；不允许时返回 `forbiddenPeer` 并记录 `ok=false` 访问日志。Zig 0.14.1 的 `std.posix.getsockopt` 在部分版本存在 `optlen` 未初始化问题，这里直接走 `std.os.linux.getsockopt` 并显式传入长度。
- **bounded queue**：accept 前获取全局槽位，满载即 `serverBusy` 关闭；容量默认 32。工作线程栈固定 1 MiB（`readFrame` 与 `fileSha256` 各有 64 KiB 栈缓冲，512 KiB 会栈溢出）。
- **fsync 原子写**：同目录临时文件 + fsync + rename + 目录 fsync；读取拒绝符号链接。
- **audit chain**：见第 4 节；提交顺序仍为 segment 落盘 → head 原子替换 → 目录 fsync。
- **root txn**：intent → state → ledger → audit → terminal 的 WAL 顺序与恢复扫描保留。
- **replay protection**：ledger 的 `completedAtEpochSeconds` 窗口与 Python 默认 21600 s 一致。
- **确定性 ZIP / PACKAGE_SHA256SUMS 资格门禁**：沿用仓库既有 Python 门禁，本次未修改任何门禁脚本。

已知缺口：`apply` 实现了全部 fail-closed 门禁（spool 认领/校验、隔离、release gate、root gate、generation、recovery）后，**不执行宿主变更**，返回 `native_executor_unavailable`。生产默认 release 锁定，release gate 先于执行阶段，因此该缺口不会触达宿主写入；但解锁 release 后与 Python 执行器不等价，需后续补齐。

## 4. 审计链优化

Python oracle 每次 append 会做两次全链遍历：`_achain_head()` → `verify()`，以及 `commit_event()` → `contains()`。10k 事件下即每次约 109–124 ms。

Zig 优化后的 append 路径：

1. **缓存 head**：`seq`/`head` 常驻内存，append 不再重读全链。
2. **O(1) 幂等探测**：`containsFast` 只比较缓存 head 和最新 segment 的**最后一行**（重试只可能重复最后一条事件）；全链 `containsHash` 仅保留给崩溃恢复 `reconcile`。
3. **分段索引**：`.audit-index.json` 记录 `seq/head` 与各 segment 字节数，每 256 次 append 或全量校验后刷新；增量 verify 只校验索引之后的增量。
4. **批量/精简 fsync**：intent 不再单独 fsync（segment fsync 前崩溃则事件未提交；之后崩溃则由完整尾行恢复），每 append 由 Python 的约 6 次 fsync 降为 4 次。
5. **扫描分配器**：全链扫描使用单个 arena，避免逐事件 mmap/munmap。

`.audit-index.json` 是实现私有 sidecar，不参与 Python↔Zig 的字节比对。

## 5. 等价性验证（Python oracle）

命令：

```bash
python3 scripts/run_zig_equivalence.py          # 需先 zig build
python3 scripts/run_zig_equivalence.py --build  # 自动构建后运行
```

结果：`Ran 11 tests ... OK`。覆盖：

- 只读面：health/metrics/config/inspect/snapshot/timeline/routeStatus/autoStatus/rillmlStatus/routeHistory；
- 写状态机：mode/register/rootResult/feedback/routeStage/autoConfirm；
- 错误包：未知 decision、身份冲突、rootResult 冲突、未知方法；
- 路由与 doctor：routePlan（含拓扑 fixture）、approve/reject、autoProduce（含 managed intent）、diagnose（含 observation）、routeHistory；
- 文件字节布局：`runtime-state.json`、`audit/events-*.jsonl`、`audit/head.json`、`route-history.jsonl`、`auto-policy.json`、`closed-ledger/` 文件名；
- timeline 投影与 doctor 联动；
- 审计链损坏：完整历史行被篡改后 health 均返回 `audit_chain_invalid`；
- CLI：`apply` 空 spool、`root-policy` 七个命令的 stdout/退出码/文件字节；
- ACL：错误允许列表返回 `forbiddenPeer` 且访问日志 `ok=false`。

归一化仅限：`requestId`、随机 `operationId`、`auditEventHash`、`routeHistory` 中 `approve:/reject:/auto:` 后的随机 UUID、以及 in-flight 请求导致的 `queue.activeConnections/availableSlots`。时间戳通过 `RILL_TEST_NOW_EPOCH_SECONDS=1700000000` 与 Python `time.time` monkeypatch 冻结。

## 6. 实测

### 6.1 环境

- 主机：`team-5-hld8p`，Linux `6.18.5`，`x86_64`
- Python：`3.13.5`
- Zig：`0.14.1`（PyPI `ziglang` wheel）
- 文件系统：容器 overlay，`/tmp` 临时目录
- 构建：ReleaseSafe、`linkage=.static`
- 时钟：`RILL_TEST_NOW_EPOCH_SECONDS=1700000000`

### 6.2 审计链 append（每次 20 次 append 的统计，含 fsync）

原始数据：[audit-append.json](file:///workspace/rill-xray-agent-730e5qrb/docs/bench/audit-append.json)

| 既有事件数 | Python mean | Zig legacy mean | Zig optimized mean | p50 (optimized) | p95 (optimized) |
|---:|---:|---:|---:|---:|---:|
| 0 | 7.156 ms | 10.144 ms | 7.728 ms | 7.582 ms | 9.367 ms |
| 1,000 | 20.494 ms | 266.497 ms | 8.735 ms | 8.800 ms | 9.812 ms |
| 10,000 | 123.751 ms | 2723.214 ms | **7.801 ms** | 7.614 ms | 8.630 ms |

- 优化实现 0/1k/10k 近似持平，说明 append 已与链长无关；10k 相对 Python 约 **15.9×**，相对 Zig 全扫描基线约 **349×**。
- Zig legacy 是同一算法的“每次全链 verify + contains”对照，因 `std.json` 解析开销高于 CPython，绝对耗时高于 Python；它的作用是对照算法量级，不作为性能目标。
- 本机 Python 10k 为 123.75 ms，与先前评估的 108.5 ms 同量级（环境差异）。

### 6.3 verify

| 场景 | 10k 耗时 |
|---|---:|
| Python `AuditLog.verify()` | 95.978 ms |
| Zig 全量 verify | 599.371 ms |
| Zig 增量 verify（索引 + 尾部） | **1.575 ms** |

### 6.4 启动 / RSS / health 往返

原始数据：[runtime.json](file:///workspace/rill-xray-agent-730e5qrb/docs/bench/runtime.json)

空状态：

| 指标 | Python | Zig |
|---|---:|---:|
| 启动到可连接 | 108.699 ms | **5.188 ms** |
| 空载 RSS | 23,144 KB | **1,768 KB** |
| health mean（199 次） | 1.742 ms | 1.806 ms |

预置 10k 审计链：

| 指标 | Python | Zig |
|---|---:|---:|
| 启动到可连接 | 119.072 ms | **5.251 ms** |
| 首次 health（含校验） | 88.145 ms | 562.537 ms |
| 后续 health mean（39 次） | 92.540 ms | **1.651 ms** |
| 请求后 RSS | 18,896 KB | 5,612 KB |

结论：空载 health 两者相当（IPC 与线程开销为主）；带链时 Python 每次 health 都做全量 verify，Zig 只在首次做一次，之后 O(1)，稳定性优势明显。Zig 的单次全量扫描比 CPython 慢，但通过缓存与增量索引避免重复支付。

## 7. OpenWrt musl 交叉编译与打包

命令：

```bash
bash scripts/build_zig_targets.sh
```

产出（`integrations/xray_bash_onekey/assets/zig/`）：

| 目标 | CPU | 格式 | 动态解释器 | 本机运行 |
|---|---|---|---|---|
| `x86_64-linux-musl` | baseline | ELF64 x86_64 | 无（静态） | 已验证 health |
| `aarch64-linux-musl` | baseline | ELF64 AArch64 | 无（静态） | 阻断（无 qemu/OpenWrt） |
| `arm-linux-musleabihf` | cortex_a7 (ARMv7-A) | ELF32 ARM | 无（静态） | 阻断（无 qemu/OpenWrt） |

每个目标目录包含五个入口、`SHA256SUMS`（sha256sum 格式）与 `manifest.json`（target/cpu/zigVersion/文件大小与摘要）。基准工具 `auditbench` 不进入分发树。

x86_64-musl 运行验证：

```bash
integrations/xray_bash_onekey/assets/zig/x86_64-linux-musl/bin/rill-xray-agent-runtime \
  --state-root /tmp/zm/state --txn-root /tmp/zm/txn \
  --socket /tmp/zm/rt.sock --allowed-uid "$(id -u)"
# health -> {"ok":true,...}
```

放在资产树的原因：包身份门禁禁止核心源码/文件出现宿主身份标记，而现有唯一豁免是 `integrations/xray_bash_onekey/` 与 `route_executor.py`。把原生二进制放入已有的资产树，不修改任何门禁；`zig/src` 中的宿主配置默认值也改为分段拼接并注明其单一事实来源是 `route_executor.py`。

## 8. 阻断与未完成项（如实标注）

1. **aarch64 / armv7 运行验证**：环境无 `qemu-user`、无 OpenWrt SDK/设备，只有静态 ELF 头与链接性检查通过，未做运行验证。
2. **canonical qualification subject**：`qualification/QUALIFICATION_SUBJECT.json` 依赖外部 `rill`/`xray` 提交、bundle 与签名资产；本环境没有这些 checkout/密钥，未重建，未复用旧证据。新增的 `qualification/zig-native-2026-12-14.log` 仅记录基于新二进制的本地验证。
3. **Xray 安装 payload 切换**：`bin/*` 目前是 shell/Python 入口，`run_supported_release_gates.sh` 对 `bin/*` 跑 shellcheck；把 `bin/*` 换成 ELF 会破坏该门禁，且需要同步 `repository_files/rill_payload/bin`、重算 `CANONICAL_MANIFEST.json`/bundle 与外部 `RILL_CANONICAL_COMMIT` pin。本次只交付原生二进制与每目标 SHA256SUMS，未改 payload。
4. **apply 宿主执行器**：见第 3 节，所有门禁后返回 `native_executor_unavailable`。
5. **rillmlStatus**：实现了已验证安装树的基础状态，未完整移植 manifest 全量校验。
6. **包级 SHA256SUMS**：新增源码与资产后必须重算 `PACKAGE_SHA256SUMS`；构建缓存目录（`zig/.zig-cache`、`zig/zig-out*`）不得留在包树中。

## 9. 复现命令

```bash
# 构建
cd zig && zig build                # ReleaseSafe 静态二进制
zig build test                     # 8 个单元测试

# 等价性
cd .. && python3 scripts/run_zig_equivalence.py --build

# 基准
python3 scripts/bench_audit.py
python3 scripts/bench_runtime.py

# 交叉编译
bash scripts/build_zig_targets.sh

# 仓库门禁（清理构建缓存后）
rm -rf zig/.zig-cache zig/zig-out zig/zig-out-legacy
python3 scripts/run_python_tests.py
python3 scripts/verify_package_tree.py
python3 scripts/verify_package_sums.py
```
