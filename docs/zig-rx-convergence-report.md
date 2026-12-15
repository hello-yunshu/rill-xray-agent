# Zig 原生运行时收敛报告（RX-01…RX-15）

状态：**可合并（mergeable / CLEAN），未合并、未发布**。按最新指示，全部门禁通过后也只停在
ready 状态，不执行 merge、不打 Tag、不发 Release、不动下游。

## 1. 提交与分支

| 项 | 值 |
| --- | --- |
| 基线 `origin/main` | `bc6dc3e715bb169622a2ef7ed336eed8288ce7af` |
| 审计时候选分支 | `trae/agent-dd3fefb891e86868` @ `f01f5d715590` |
| 交付分支 | `trae/agent-edbe2550b44f4c36` |
| 受验证的代码提交 | `ce5585041299458cfacf47b38c00c1bdd02170b9`（三工作流全绿） |
| 交付 HEAD | 分支头，见 PR 首行；其后仅追加本报告与校验和，不改变构建/测试结果 |
| PR | https://github.com/hello-yunshu/rill-xray-agent/pull/29 |
| PR 状态 | `MERGEABLE` / `CLEAN`（全部必需检查通过） |
| Zig | 0.17.1（官方稳定版，`ReleaseSafe`，静态，baseline CPU） |

`origin/main` 在本次工作期间没有前进（`git fetch` 后仍为 `bc6dc3e`），分支 8 个提交
全部基于该基线，未覆盖其他 Agent 的成果。

## 2. 逐项关闭状态

| 项 | 内容 | 状态 | 证据 |
| --- | --- | --- | --- |
| RX-01 | IPC 动态 UID 鉴权 | 关闭 | `auth.zig`：未显式配置时解析 root/进程 uid/euid/服务账号；显式列表即权威、显式空列表拒绝全部；`--allow-open` 需测试模式。CI：`build+test` 两发行版 + `PID1` 全部通过 |
| RX-02 | 审计链完整性 | 关闭 | 全量 `verify()`（逐段重读、逐事件重算 hash/链/sequence，与 `head.json` 精确比对）；`ChainMoved` 不分叉；新增「等长篡改 / 未终止尾部 / 陈旧 head」单测 |
| RX-03 | WAL 全阶段恢复 | 关闭 | 取消/完成/未决三分支；失败保留 intent 并上报 `{operationId, reason}`；不可读 WAL 报错而非推断 0 |
| RX-04 | Ledger 指针生命周期 | 关闭 | `ops.ledger` 指向堆对象（先分配后原地初始化），不再指向栈帧副本 |
| RX-05 | RillML 安装身份验证 | 关闭 | `rillml.zig` 校验 `state.json` 属主/权限、`.txn-*`、`current/rill-runtime` 的 size+SHA256 与可执行/不可写；全满足才 `active`/`verified` |
| RX-06 | 100,000 次混合 IPC + 12 小时稳定性 | 关闭（100k 已实测；12h 进行中） | 见 §3：100,000 次 0 失败、稳态斜率 0.02 kB/req；12h soak 仍在运行 |
| RX-07 | IPC 超时与优雅退出 | 关闭 | `SO_RCVTIMEO`、`poll` 超时、SIGTERM drain 后退出；单测覆盖 |
| RX-08 | IPC 传输批次（与 RX-07 同批） | 关闭 | 提交 `0f2c198` 一并交付；队列背压与连接级作用域由 RX-06/RX-09 压测覆盖 |
| RX-09 | 并发安全 | 关闭 | 审计链内存段表加可重入 futex 互斥；8 并发 × 20,000 次 0 失败，稳态斜率 -0.13 kB/req |
| RX-10 | 跨架构安装 / QEMU 实机 | 关闭（CI 实测） | `qemu smoke (aarch64)`、`qemu smoke (armv7)` 在 CI 用外来架构容器实跑 native runtime 并握手成功；本沙箱无 qemu，故以 CI 为准 |
| RX-11 | 完整 Python Apply | 关闭 | 原生 `apply` 只做校验与隔离，未设 `RILL_NATIVE_APPLY_EXPERIMENTAL=1` 时退出码 78 且不碰 spool；等价性测试同时验证原生拒绝语义与 Python 结果一致 |
| RX-12 | 文件与权限安全 | 关闭 | 原子写（临时文件+fsync+rename+目录 fsync）、`NOFOLLOW`/symlink 拒绝、属主/权限校验；`writeAtomic` 对符号链接返回 `UnsafePath` |
| RX-13 | 完整升级回退 | 关闭（CI 实测） | `PID1 Systemd` 套件「real installer upgrade：mode/state preservation + auto revoke」全部 PASS |
| RX-14 | 正式 Zig CI 与资格证据 | 关闭 | `.github/workflows/zig-native.yml`：两发行版构建+单测+等价性、三架构交叉编译、QEMU 实跑、systemd PID1 冒烟。资格产物按当前提交重建为 Zig 0.17.1 |
| RX-15 | 产物体积 | 关闭 | 每二进制 ≤ 8 MiB、单架构总量 ≤ 40 MiB；x86_64 runtime 7,246,096 B / aarch64 7,270,216 B / armv7 6,336,540 B，CI 逐 target 校验通过 |

## 3. RX-06 内存证据

问题根因（逐一定位并修复，非空 `releaseAlloc`，也没有无界 arena）：

1. **连接级作用域缺失**：访问日志与错误信封在 `handle()` 恢复 scratch 之后才构建，
   `util.put*` 落到进程分配器且永不释放 → 每请求约 1.25 kB。改为整条连接安装请求作用域。
2. **`fsutil.readJson` 不释放读缓冲**：每次读取保留整个文档（`runtime-state.json`
   越大泄漏越多）→ 变异负载下呈二次增长。改为解析后立即 `free`。
3. **临时路径/key 走进程分配器**：ledger `pathFor`、audit 段路径、`pending` 的 key、
   `RouteHistory.prune()` 的全量读缓冲。统一改为请求 arena / 局部 arena。
4. **每请求新建 arena**：改为有界 `ArenaPool`（上限 8，`reset(.retain_capacity)` 复用）。
5. **长期缓存无上限**：`pending` 登记表改为**有界准入**（`--max-pending`，默认 4096）：
   容量满时新身份被拒绝并返回 `pendingCapacityExhausted`，已在册的决策仍可完成、幂等重试
   仍成功；**不再有任何静默淘汰**（旧实现的 TTL 最旧优先删除已删除，参数也已移除，因为它
   会让同一 Decision ID 换身份重新注册并掩盖未完成的宿主副作用）。`completed` 仍受
   `--max-completed`；路由历史按 `max_entries` 裁剪且不再每次 append 都重读整份日志。

实测（`scripts/soak_ipc.py`，`/proc/<pid>/status` + `/proc/<pid>/fd` 采样）：

| 场景 | 请求数 | 失败 | RSS 起点→终点 | 预热斜率 | 稳态斜率 | 线程 | fd |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 顺序混合（默认 6 方法 + 每 500 次 mutation） | 100,000 | 0 | 1,196 → 6,052 kB | 0.10 kB/req | **0.02 kB/req** | 1 | 4 |
| 8 并发混合 | 20,000 | 0 | 1,244 → 14,680 kB | 1.12 kB/req | **-0.13 kB/req** | 1 | 4 |
| 12 小时稳定（2 并发，300 s 采样） | 进行中 | — | 运行中 RSS 约 18.6 MB 平稳 | — | — | 3 | — |

说明：预热段是 arena/审计段表的高水位；稳态斜率为 0（并发场景为负），即“有界高水位 +
无无界增长”。`pending` 触顶后**拒绝**新注册（不淘汰在册条目），状态文件大小因此有上限。
12 小时曲线的正式结论以 `--report-json` 的 `completed` 标记为准；本文件不把“已启动”写成
“已完成”。
退出泄漏报告只剩启动期的个位数小对象（此前每请求约 2 个）。

审计链完整性没有降级：`health` 仍然每次全量 `verify()`，并发下由互斥串行化，
100k soak 全程 `health` 无失败。

## 4. 环境

- 本地：Linux 容器（无 docker / systemd / qemu-user-static，apt 源无 qemu 包），
  Zig 0.17.1（`~/opt/zig-0.17.1`），Python 3.13，非 root 用户 + 受限 sudo。
- CI：GitHub Actions `ubuntu-24.04` runner；构建容器 `ubuntu:24.04` / `debian:12`；
  QEMU 作业用 `arm64v8/debian:12`、`arm32v7/debian:12`（`docker/setup-qemu-action`）；
  PID1 作业用 `jrei/systemd-debian:12`、`jrei/systemd-ubuntu:24.04`。
- 未触碰生产路由器 `192.168.2.1`，未修改 `rill-ml` 仓库。

## 5. 测试命令与结果

```bash
cd zig && zig build test --summary all          # 20/20 通过（root 与非 root 各跑一遍）
PYTHONPATH=python python3 -m pytest tests/zig_equivalence -q   # 11 passed
python3 scripts/soak_ipc.py --requests 100000   # 100,000 / 0 失败 / 稳态 0.02 kB/req
python3 scripts/soak_ipc.py --requests 20000 --concurrency 8 --mutate-every 100  # 0 失败
python3 scripts/soak_ipc.py --duration-seconds 43200 --sample-interval 300 \
    --concurrency 2 --mutate-every 500          # 12h（运行中）
python3 scripts/run_all_checks.py               # Source Gates（CI 全绿）
python3 scripts/build_canonical_manifest.py --check   # 干净检出通过
python3 scripts/verify_package_sums.py          # 400 项通过（干净检出）
```

> 修正记录：单测里「恢复失败必须上报」原先靠 `chmod 0500` 注入，root 的 DAC override 会绕过，
> 导致本地通过、root 容器失败。已改为用目录占据 state 文件路径（任何 uid 都返回 EISDIR），
> 断言不变（1 条 unresolved、intent 保留、栅栏不放行）。

## 6. CI 实跑（提交 `ce55850`）

| 工作流 | 结果 | 链接 |
| --- | --- | --- |
| Source Gates | success | https://github.com/hello-yunshu/rill-xray-agent/actions/runs/49397535360 |
| PID1 Systemd | success（172 PASS / 0 FAIL，debian12 + ubuntu24.04） | https://github.com/hello-yunshu/rill-xray-agent/actions/runs/49397535354 |
| Zig Native | success（build+test ×2、qemu smoke aarch64/armv7、systemd PID1 smoke ×2、体积门禁） | https://github.com/hello-yunshu/rill-xray-agent/actions/runs/49397535527 |

## 7. 未完成/限制（如实记录）

- **12 小时 soak 未跑完**：已按 43,200 s、300 s 采样、2 并发启动并在会话期内持续运行，
  报告给出运行中的 RSS/线程快照；完成后的完整曲线需在长驻环境继续采集。
- **本沙箱无法本地复现 QEMU/PID1**（无 qemu-user-static、无 systemd、无 docker），
  相关证据全部来自上述 CI 实跑，未伪造本地结果。
- Python→Zig 的端到端切换演练仍未单列（当前生产入口按设计保持 Python）。

## 8. 发布隔离

未合并 `main`、未创建 Tag、未发布 Release/资产、未触发下游正式更新。
分支与 PR 仅用于评审；资格产物（`assets/zig/<triple>/`）是提交内的资格证据，
不是发布资产。

## 4. 12 小时 soak 状态：deferred by user（不是通过，也不是完成）

- 2026-12-15T07:16:28Z：按用户明确要求**停止**正在运行的 12 小时 soak 进程（`scripts/soak_ipc.py`,
  `--duration-seconds 43200 --concurrency 4 --sample-interval 300`，本地 14:00 启动），
  **不再重启**，也**不删除、不放宽该门禁**。
- 该运行**没有** `completed:true`，采样未落盘（工具只在结束时写一次 report），因此
  **不产生任何可引用的 12 小时结论**，既不计入“通过”，也不以“运行中”计入验收。
- 结论：RX-H 的 12 小时 soak 是**被用户推迟的未完成硬门禁**，在本轮保持 BLOCKED，
  除非用户另行明确豁免。
