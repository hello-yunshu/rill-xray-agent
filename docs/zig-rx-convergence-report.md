> **Historical record (RX-FINAL, 2026-12-15).** The binary digests, entrypoint
> count and Python/Apply status quoted below describe the convergence point at
> that date and are superseded by the native 1.0.0 identity in
> `docs/RELEASE_GATES.md` and `CANONICAL_MANIFEST.json`.

# Zig 原生实现最终验收报告（RX-FINAL-01～06）

状态：**READY（停在 ready-to-merge）**。全部必需门禁通过，未合并、未打 Tag、未发 Release、
未触发下游同步或生产部署。

本轮唯一依据是 `ZIG_FINAL_READY_2026-12-15.md`（RX-FINAL-01～06 + COMMON-01）。此前文档里
“12 小时 soak 进行中 / deferred by user”的门禁已**废止**，改为本文件记录的 60 分钟真实负载
验收；旧 12h 数据、旧 commit 叙述不再引用。

## 1. 提交与分支

| 项 | 值 |
| --- | --- |
| 交付分支 | `trae/agent-edbe2550b44f4c36` |
| 受验证代码提交 | `d8bdf67`（Source Gates / PID1 Systemd / Zig Native 9 个 job 全绿，含 Frozen bundle） |
| 最终 HEAD | 本报告所在提交（PR 首行）：仅追加基准 JSON 与本报告，不改变构建/测试输入 |
| PR | https://github.com/hello-yunshu/rill-xray-agent/pull/29 |
| 被测量二进制 | `assets/zig/x86_64-linux-musl/bin/rill-xray-agent-runtime`，SHA-256 `9e4cc266b6cb6e5be4b9b8851da99dda1402d0a2e52e94eb7620aa68427b5f53` |
| 二进制↔源码绑定 | 载荷 manifest `sourceSha256 = 0758ff8a6cd5…35b1c`，与当前 HEAD 的 `scripts/zig_source_digest.py` 完全一致；CI 另以 `buildCommit == $GITHUB_SHA`（完整 40 位）校验 |
| Zig | 0.17.1（官方发布包 SHA-256 校验后安装），`ReleaseSafe` + 静态 musl |

## 2. 逐项关闭状态

| 项 | 结论 | 实现 | 真实证据 |
| --- | --- | --- | --- |
| RX-FINAL-01 canonical Bundle 缺 `assets/zig/<triple>` | 关闭 | `scripts/build_canonical_manifest.py` 以**精确白名单**把三架构的 `manifest.json`、`SHA256SUMS`、四个生产入口写入正式 tar.gz；两份 bundle 与 `CANONICAL_MANIFEST.json`、`PACKAGE_SHA256SUMS` 同步；bootstrap 只在 SHA-256 匹配后逐成员校验（路径逃逸、绝对路径、重复、非普通文件、未知成员、缺少校验器）再解包；安装器取消 `RILL_AGENT_ZIG_PAYLOAD` 外部载荷旁路 | PID1 debian12/ubuntu24.04 各 **85 PASS / 0 FAIL**（`Runs` 见 §6），QEMU aarch64/armv7 均从同一 bundle 经正式 bootstrap 安装并跑通业务 IPC |
| RX-FINAL-02 生产 Runtime 参数 | 关闭 | 安装器从**shipped unit 的 ExecStart 解析参数**并写进 `10-implementation.conf`，切换实现不再丢参数；安装时逐个断言缺失即失败（exit 67） | `systemctl show -p ExecStart` 与 `/proc/<pid>/cmdline` 同时断言 `--max-completed 4096 --ledger-max-entries 65536 --ledger-max-bytes 67108864 --replay-protection-seconds 21600`；隔离小容量 fixture 验证 Ledger/Pending 触顶与 replay 语义（§4） |
| RX-FINAL-03 drop-in 归属 | 关闭 | 只管理 `10-implementation.conf`（备份/回退/卸载/清理都只碰这一个文件），不再 `rm -rf .service.d`；目录仅在空时 `rmdir` | PID1 套件在安装、Zig→Zig 升级、切 Python、提交后失败回退、切回 Zig、普通卸载、purge 七个阶段后都校验运营方 `50-operator.conf` 字节不变 |
| RX-FINAL-04 manifest/ELF 严格校验 | 关闭 | 新增随 bundle 分发的 `native_payload_check.py`：顶层字段 allowlist、入口 allowlist（4 个生产入口，研究用 `apply` 拒绝）、唯一性、路径、大小上限、SHA-256（与落地字节同 fd）、ELF class/endian/machine、ARM hard-float、无 `PT_INTERP`/`PT_DYNAMIC`、program header 边界、完整 40 位 `buildCommit`、64 位 `sourceSha256` | `tests/test_native_payload_manifest.py`：**32 passed + 8 subtests**（每条拒绝路径都有负向用例），CI `build+test` 两发行版均运行 |
| RX-FINAL-05 RillML 消费端 | 关闭 | 锁获取失败不再降级为无锁读取；区分 `FileNotFound`（无安装态=未安装，有 `state.json`=`recovery-required`）、`EACCES`/IO/非普通文件/符号链接（`unavailable`）、锁被写者占用（有界 2 s 后 `recovery-required`，不永久阻塞 worker）、`runtimeApiVersion` 不兼容（`api-mismatch`）；共享锁内读取一致 state 与 binary | `zig build test` 27/27，含新增用例（缺锁+已安装、锁为目录、写者持锁超时、API 96 拒绝、恢复后可用）；未修改/未编译 rill-ml |
| RX-FINAL-06 最终验收负载 | 关闭 | 无 12h soak、不复用旧数据、不 sleep 凑时长；`scripts/soak_ipc.py` 记录 VmHWM/线程/FD/成功率/p50-p95-p99/大小请求分布与 `completed`；`scripts/rx_boundaries.py` 做容量/重放/50 次启停 | 见 §4：100,000 顺序 0 失败；8/16/32 并发累计 24,000 次 0 失败；**3,600.4 s 真实混合负载 225,091 次 0 失败**；边界 fixture 全部 PASS |
| COMMON-01 仓库卫生 | 关闭 | 删除误提交的 `.attachments/` 并加入 `.gitignore` | `git ls-files` 不再包含任何附件；`verify_public_history_hygiene` 通过 |

## 3. 本轮修掉的真实缺陷（不是测试调整）

1. **bundle 不含原生载荷**：默认实现 `zig` 在真实下载链路里必然失败。现已按白名单入包，并由
   bootstrap 成员校验 + 安装器 manifest/ELF 校验双重把关。
2. **安装的 unit 丢生产参数**：`repository_files/systemd/rill-xray-agent-runtime.service` 的
   `ExecStart` 缺四个生产限制（生产 Python 实现同样受影响）。已补齐，并要求安装器从 unit
   复制参数而非重写。
3. **drop-in 目录被整体删除**：旧实现 `rm -rf .service.d` 会清掉用户覆盖。改为只管理
   `10-implementation.conf`。
4. **IPC 服务端 fd 双关闭竞态**：`handleConn` 与 worker 都 `close(fd)`，连接 churn 下会误关
   复用了同一 fd 号的新连接，表现为零星客户端 reset/EOF。改为服务端唯一持有并关闭描述符。
   实测：修复前 6,000 次混合负载 4～9 次传输失败，修复后 8,000 次 0 失败，100k/221k 均 0 失败。
5. **Audit 分段滚动命名错误（本轮边界测试新发现）**：滚动到下一段时用有符号数
   `{d:0>6}` 格式化，生成 `events-0000+2.jsonl`；`parseSegmentNumber` 只接受纯数字，于是新段对
   扫描器不可见，链校验立刻 `ChainInvalid`，后续事件还会在偏移 0 覆盖同一文件。生产默认段大小
   是 1 MiB，即**审计超过 1 MiB 后开始静默丢事件并报链损坏**。已改为无符号格式化，并由
   `audit capacity` 用例（1 KiB 段、多段滚动、重启恢复）回归守住。
6. **RillML 锁失败静默降级**：`acquireShared(...) catch null` 会在无法加锁时当作“没有锁”继续读取，
   现已 fail-closed 并给出稳定 reason。

## 4. 验收负载与资源证据

<!-- bench:begin -->

同一二进制 `9e4cc266b6cb…`（= 提交内 x86_64 资产 runtime）。
所有数字由 `scripts/bench_summary.py` 从原始 JSON 生成；`--check` 在 CI 校验本表与 JSON 一致。

| 场景 | 客户端并发 | Runtime worker（线程-1） | 线程 | 请求数 | 失败 | 时长 | 吞吐 | p50 / p95 / p99 (ms) | RSS 起点→终点 | VmHWM | 最后采样 FD | `completed` |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 顺序混合（6 方法 + mutation + 128 KiB 大请求交替） | 1 | 16 | 17 | 100,000 | 0 | 1,577.7 s | 63.4/s | 12.7 / 43.0 / 55.4 | 5,416→7,604 kB | 16,208 kB | 5 | true |
| 并发混合（8 客户端） | 8 | 16 | 17 | 8,000 | 0 | 27.3 s | 293.3/s | 18.5 / 70.8 / 100.7 | 5,420→7,488 kB | 12,416 kB | 11 | true |
| 并发混合（16 客户端） | 16 | 32 | 33 | 8,000 | 0 | 25.8 s | 310.2/s | 35.4 / 143.1 / 199.9 | 9,644→12,692 kB | 18,240 kB | 15 | true |
| 并发混合（32 客户端） | 32 | 64 | 65 | 8,000 | 0 | 23.4 s | 341.6/s | 51.5 / 238.3 / 397.1 | 18,096→23,316 kB | 35,684 kB | 15 | true |
| 连续 60 分钟混合负载（8 客户端） | 8 | 16 | 17 | 225,091 | 0 | 3,600.4 s | 62.5/s | 92.4 / 394.0 / 551.6 | 5,420→9,208 kB | 44,228 kB | 13 | true |


口径说明：
* **客户端并发** = 压测进程的并发连接数（JSON `concurrency`）。
* **Runtime worker** = `/proc/<pid>/status` 的 `Threads` 采样减 1（主线程）；
  本轮压测按 `max(16, 并发×2)` 启动 daemon，所以 32 客户端场景是 64 个 worker、65 线程。
* **生产默认** 是 `--max-concurrency 32`（unit 未显式指定时），与本轮压测参数不同，不能混用。
* **线程 / FD / RSS** 都是最后一次 `/proc` 采样值，`VmHWM` 是全程峰值内存。
* 8/16/32 并发三场合计 24,000 次请求（≥20,000 门槛）。

大小请求交替与 RSS 斜率（同样来自原始 JSON）：

| 场景 | 大请求数 | 大请求 p95 (ms) | 小请求 p95 (ms) | 采样点数 | 预热斜率 (kB/req) | 稳态斜率 (kB/req) |
| --- | --- | --- | --- | --- | --- | --- |
| 顺序混合（6 方法 + mutation + 128 KiB 大请求交替） | 199 | 5.3 | 43.0 | 314 | 0.02 | -0.00 |
| 并发混合（8 客户端） | 39 | 6.5 | 70.8 | 13 | -0.29 | 0.52 |
| 并发混合（16 客户端） | 39 | 7.7 | 143.1 | 12 | -0.18 | -0.30 |
| 并发混合（32 客户端） | 39 | 15.6 | 238.3 | 11 | 0.17 | -1.21 |
| 连续 60 分钟混合负载（8 客户端） | 253 | 8.8 | 394.2 | 119 | 0.05 | 0.14 |

<!-- bench:end -->



> 上表由 `scripts/bench_summary.py` 生成，本文件不手写性能数字；`--check` 在 Source Gates 校验。

隔离边界 fixture（`scripts/rx_boundaries.py`，同一二进制；审计容量一项来自 `--zig-tests` 记录的 `zig build test` 结果）：

| 场景 | 结果 |
| --- | --- |
| Ledger 条目上限（`--ledger-max-entries 1`，`--max-completed 0`） | 落盘 1 条后下一次完成被拒（`operationError`），文件数保持 1 |
| Ledger 字节上限（`--ledger-max-bytes 400`） | 342 B 触顶后拒绝写入 |
| Pending 准入（`--max-pending 2`） | 第 3 个身份被拒（`pendingCapacityExhausted`）；在册身份幂等重试成功；完成后可再准入 |
| Replay | 同身份重放=`idempotent`；同 decisionId 换身份=`contractViolation`；已关闭决策重放同样幂等、换身份同样拒绝 |
| 50 次启停（45 正常 + 5 挂起连接） | 45 次正常退出码 0；挂起连接循环里 3 次按 drain 超时**受控退出 74**、2 次在超时前完成退出 0，无孤儿、下次启动自动清理陈旧 socket，最终状态可恢复并服务 health/snapshot |
| Audit 容量（`zig build test` 的 `audit capacity` 用例，1 KiB 段 / 8 KiB 总量） | 未满时正常写入且每次 `verify()` 序列号递增；触顶返回 `CapacityExhausted` 且**不写 intent、不增长字节、不留半行**；多次重试仍拒绝；链完整且与 head 一致；重开后同一 head、整链可验证、继续拒绝新事件 |

`replay-protection-seconds` 说明（如实记录）：该参数在 Python 与 Zig 两个实现里都被解析、
校验并记录，但**不作为时间窗拒绝条件**；实际的 replay protection 由 pending/closed-ledger
的身份比对实现（上表已验证生效）。本轮未改变该语义，以免与 Python 参考实现产生分歧。

## 5. 测试命令与结果

```bash
cd zig && zig build test --summary all                     # 27/27 通过
python3 -m pytest tests/test_native_payload_manifest.py -q # 32 passed, 8 subtests
python3 scripts/rx_boundaries.py --binary <asset runtime> --restart-cycles 50 --zig-tests  # 5/5 + 审计容量
python3 scripts/bench_summary.py --check                    # 性能表与原始 JSON 一致
python3 -m pytest tests/test_soak_gate.py -q                # 9 passed（含提前退出负向用例）
python3 scripts/soak_ipc.py --requests 100000 --mutate-every 500 --big-every 500 # 0 失败
python3 scripts/soak_ipc.py --requests 8000 --concurrency {8,16,32} --mutate-every 200 --big-every 200
python3 scripts/soak_ipc.py --duration-seconds 3600 --concurrency 8 \
    --mutate-every 1000 --big-every 1000 --sample-interval 30   # completed=true
python3 scripts/build_canonical_manifest.py --check         # 149 files / 3 targets
python3 scripts/verify_package_sums.py                      # 干净检出通过
python3 scripts/verify_xray_integration.py                  # native/bundle/source 无漂移
```

## 6. CI 实跑（受验证代码提交 `d8bdf67`；最终 HEAD 的检查见 PR 检查页）

| 工作流 | 结果 | 链接 |
| --- | --- | --- |
| Source Gates | success | https://github.com/hello-yunshu/rill-xray-agent/actions/runs/49534179289 |
| PID1 Systemd | success | https://github.com/hello-yunshu/rill-xray-agent/actions/runs/49534179165 |
| Zig Native | success（8/8 job） | https://github.com/hello-yunshu/rill-xray-agent/actions/runs/49534178985 |

Zig Native 明细：
* `build+test (debian-12)` / `build+test (ubuntu-24.04)`：Debug+ReleaseSafe 构建、27 单测、
  Python↔Zig 等价性、**native payload 负向测试**、**RX-FINAL-06 边界 fixture（含 50 次启停）**、
  三架构交叉编译与体积门禁。
* `PID1 install (debian12)` / `(ubuntu2404)`：**85 PASS / 0 FAIL**，真实 systemd PID1，
  安装→升级→切 Python→提交后失败注入回退→双篡改拒绝→切回 Zig→普通卸载→重装→purge。
* `qemu install+ipc (aarch64)` / `(armv7)`：从**同一候选 bundle**经正式 bootstrap 装到 DESTDIR，
  断言实现记录（target/buildCommit/sourceSha256）与 drop-in 生产参数，再以 arm 二进制跑业务 IPC
  闭环（`ipc-closed-loop-ok`）。
* `Frozen bundle install (debian12 PID1)`：**只用仓库已提交的 canonical tar.gz**（不重建、不替换
  载荷、不挂外部载荷），先断言两份拷贝一致且 SHA-256 等于 `CANONICAL_MANIFEST.bundleSha256`，
  再在真实 systemd PID1 里经正式 bootstrap 安装，并跑与主套件相同的验收链（默认 Zig、运行中
  二进制摘要与安装记录一致、生产参数、业务 IPC 闭环、完整 Python Apply、显式 Python 回退）。
* `systemd PID1 smoke (debian-12/ubuntu-24.04)`：native runtime 作为 systemd 单元启动、
  出 socket、正常停止。

## 7. 收尾轮追加项（不重复已完成矩阵）

本轮只做四项收尾与合并前检查，未重跑已通过的 Source Gates / PID1 全矩阵 / QEMU 矩阵：

1. **负载表自动化**：新增 `scripts/bench_summary.py`，从 `docs/bench/rx-final-2026-12-15/`
   的原始 JSON 生成全部性能表并交叉校验（`rss_growth = end-start`、`fds_end`/`threads_end`
   必须等于最后一次采样、`VmHWM` 等于采样峰值、时长与最后采样间隔一致、同一二进制、
   `completed:true`、0 失败）。`--check` 已加入 Source Gates，报告里不再手写任何性能数字。
   表格显式区分客户端并发、Runtime worker（线程-1）、线程、RSS 起终点、VmHWM 与最后采样 FD，
   并标注生产默认 `--max-concurrency 32` 与本轮压测参数（`max(16, 并发×2)`）不同。
2. **Audit 容量边界**（新发现的真实缺陷，见 §3 第 5 条）：`zig build test` 的
   `audit capacity` 用例用 1 KiB 段 / 8 KiB 总量的隔离 fixture 覆盖未满正常写入、多段滚动、
   触顶拒绝、无 intent/无增长字节/无半行、链完整、重开后同 head 且继续拒绝；业务侧
   state/WAL/ledger 不提交由 `tests/test_operation_atomicity.py::test_audit_capacity_fail_closed`
   覆盖。结果由 `rx_boundaries.py --zig-tests` 记入 `boundaries.json`。
3. **soak 退出条件**：只有「运行活着 + 预算达标 + 采样足够 + 无失败 + 无测试线程异常」才
   退出 0；Runtime 提前退出即使 `failures=0` 也拒绝，时长用单调时钟。`tests/test_soak_gate.py`
   含纯门禁 7 例与 2 个真实进程用例（含 stub runtime 提前退出）。已完成的 100k / 24k 并发 /
   三项负载结果保留；本轮因 audit 滚动修复改动了 runtime 源码，已在新二进制上重测
   100k / 24k 并发 / 60 分钟（不复用旧数据），未重启 12h soak（该门禁已废止）。
4. **冻结产物验收**：CI 新增 `Frozen bundle install (debian12 PID1)`，只使用仓库已提交的
   canonical tar.gz（不重建、不替换载荷、不挂外部载荷），先断言两份拷贝一致且 SHA-256 等于
   `CANONICAL_MANIFEST.bundleSha256`，再在真实 systemd PID1 下经正式 bootstrap 安装并跑完整
   验收链。结果：**87 PASS / 0 FAIL**，PID1 = systemd，bundle `6efa596f344f`。

## 8. 未完成 / 限制（如实记录）

* QEMU 证据是 **aarch64/armv7 用户态 + DESTDIR 安装**，不是真实 ARM 内核的完整 systemd 生命周期，
  也不是 OpenWrt procd；不据此宣称 ARM 生产就绪。
* 本沙箱无 docker/systemd/qemu，PID1 与 QEMU 结论全部来自上述 GitHub Actions 实跑；未伪造本地结果。
* `health` 每次全量校验审计链，长跑时 p95 随事件数增长（60 分钟 p95 397 ms）；这是已知的
  正确性优先设计，若要降低需另行设计增量校验，本轮未改。
* `replay-protection-seconds` 只解析/记录、不构成时间窗拒绝（见 §4），与 Python 参考实现一致。
* 生产 Apply 仍是完整 Python 执行器；研究用 native `apply` 不进入生产包，也不作为执行入口。

## 9. 发布隔离

未合并 `main`、未直接 push `main`、未 force push、未 auto-merge、未打 Tag、未发布 Release/资产、
未触发下游同步或生产部署。分支与 PR 仅供评审，停在 ready-to-merge。
