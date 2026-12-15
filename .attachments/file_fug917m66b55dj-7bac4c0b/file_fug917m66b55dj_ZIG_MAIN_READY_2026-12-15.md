# Zig 候选分支最终收敛与 main 合并资格验收

> 适用于 Trae Goal 模式。基于 2026-12-15 最新专项复审。本文替代此前的 ZIG_MAINLINE_CONVERGENCE.md 和 ZIG_CANDIDATE_REMEDIATION_2026-12-15.md。之前任何允许合并 main 的指令均失效。

## 0. 任务目标与不可越过的边界

目标不是再开展一轮全面重写，而是关闭最新候选版本仍存在的缺陷，形成**可以合并 main、但尚未合并**的候选提交及真实验收证据。

| 仓库 | 本轮目标 | 最终状态 |
| --- | --- | --- |
| hello-yunshu/rill-xray-agent | 真正完成 Zig 生产候选安装链，修复剩余安全、并发及恢复问题 | 候选 PR 达到 main 合并资格，等待用户授权 |
| hello-yunshu/rill-openwrt-packages | 完成 Zig SDK 构建、可信资格体系及试验隔离 | 候选 PR 达到 main 合并资格；正式 Runtime 仍为既有实现 |
| hello-yunshu/mira-mouse | 结束 Zig 试点，核查剩余清理项 | 无废弃 Zig 依赖或残留；不制造无意义提交 |
| hello-yunshu/mira-mouse-plugins | 仅核查是否存在 Zig 试点联动残留 | 无残留即可结束 |
| hello-yunshu/rill-ml | **完全排除**，已有其他 Agent 负责 | 不审计、不开发、不构建、不操作 Git，不更新其版本或资产 |

硬性限制：

- 禁止合并 main、直接 push main、force push、启用 auto-merge、加入 merge queue 或调用任何可自动合并的机制。即使所有测试通过，也不得合并。
- 禁止正式发布、打 Tag、改正式版本号以触发发布、推广资格资产、同步正式下游仓库或更改生产设备。可以上传明确隔离的 CI 测试 artifacts，不是 Release 资产。
- 允许更新独立候选分支及已有 PR（Rill Xray Agent 优先复用 PR #29），必要时创建独立 PR。只在用户明确另行授权后执行合并或发布。
- 不修改 RillML。Agent 与 OpenWrt 包可以使用已经存在的、固定且可信的上游正式资产或本仓库隔离 fixture 做消费测试；不追踪 RillML 正在开发的 HEAD，不要求其 Agent 改动，不擅自更换 upstream pin。
- 不删除或弱化既有门禁，不通过 fallback、SKIP、空测试、虚构资格、隐式替换二进制或修改断言来制造通过结果。
- 合并资格和发布资格是两个不同状态。OpenWrt Zig 试验基础设施可以达到源码合并资格，但其探针永远不得取得正式 Runtime 发布资格。没有生产签名密钥不应阻塞安全隔离的研究基础设施验收，但正式生产资格必须保持拒绝。

## 1. 最新源码基线与协作

开始时 fetch 最新分支、PR、检查记录，核对下列复审基线。若有新提交，以最新实际代码为准，只处理仍存在的问题。不得覆盖其他 Agent 的有效工作，不要重复审计已关闭事项。

| 仓库/分支 | 复审时 SHA | 备注 |
| --- | --- | --- |
| rill-xray-agent/main | `bc6dc3e715bb169622a2ef7ed336eed8288ce7af` | 原正式主线 |
| rill-xray-agent/trae/agent-edbe2550b44f4c36 | `2bd4ad75fa51e0f627976c7659d2e80ab3e4239c` | 最新整改候选，领先 main 21 提交，PR #29 |
| rill-xray-agent/trae/agent-dd3fefb891e86868 | `f01f5d7155903b50ec862fc647fda3352149da12` | 已过时的试点，仅供历史参考，不从此重新开始 |
| rill-openwrt-packages/main | `4b1d961507edaef6ae6f978637ed610086125f5f` | 当前主线 |
| rill-openwrt-packages/trae/zig-qualification | `356776c89b10ec8ea76705548459e27562faedf7` | 主要参考候选，领先 4、落后 2 |
| rill-openwrt-packages/trae/zig-feasibility | `9aaccd95354f418f5af0030d245e5a5acb8d4727` | 另一分叉试验分支，领先 3、落后 2 |
| mira-mouse/main | `1ce860577232ae1c44c7c1d14c712be35f1ff867` | 已无 Zig 路径，原试点分支已不在远端列表 |
| mira-mouse-plugins/main | `051601b81055505aa3f3f63b3d1ed2e3ebda19a9` | 已无 Zig 路径 |

参考：

- Xray Agent PR：https://github.com/hello-yunshu/rill-xray-agent/pull/29
- 最新原生 CI：https://github.com/hello-yunshu/rill-xray-agent/actions/runs/49400659900
- 最新正式入口 PID1 CI：https://github.com/hello-yunshu/rill-xray-agent/actions/runs/49400659860
- 最新 Source Gates：https://github.com/hello-yunshu/rill-xray-agent/actions/runs/49400659901
- OpenWrt Stable CI（Zig job skipped）：https://github.com/hello-yunshu/rill-openwrt-packages/actions/runs/49373048105

Xray Agent 已完成 Zig 0.17.1 迁移、基本 UID 鉴权、Ledger 稳定地址初始化、独立 Zig CI 等有效整改；这些不再作为重写任务。现有 PR 的 CI 全绿不能替代新增生产入口切换验收。OpenWrt 两个 Zig 分支不是简单的祖先后继关系，不要直接互相合并；从最新 main 建立干净候选，逐项移植确实需要的改动，保护 main 已有 r12、版本解析和其他有效修复。可复用已有工作树但禁止改写他人分支历史。

## 2. 工具链与环境

- Zig 使用执行时官方最新稳定版（复审基线为 0.17.1，两个候选均已使用），从 https://ziglang.org/download/ 核对并 pin 精确版本及官方摘要；如未变化不要重复迁移。禁止 nightly、浮动 latest 及无意义的旧 Zig 兼容层。
- Xray Agent 以 ReleaseSafe 为生产候选构建，Debug 用于边界、故障及内存测试；OpenWrt 实验可比较 ReleaseSmall / ReleaseSafe，但必须准确记录真实参数，不以关闭安全检查掩盖缺陷。
- 可用 Ubuntu `.223`（优先 Linux、Docker、QEMU、长期测试、故障注入、OpenWrt SDK），Windows `.87`（Hyper-V Linux VM 等备用），MacBook Pro 本机（开发与补充测试），GitHub Actions（跨发行版、真实 CI）。具体连接、权限、磁盘和架构以实际探测为准，不假定远程一定可用，不硬编码未知账号、密码或 IP 前缀。
- 可用子 Agent 并行处理两个仓库，单仓库安排一个整合负责人。不同工作树、输出目录、测试状态目录及 SDK 缓存隔离。避免同时修改相同文件。
- 遇到缺工具、无 Docker、无 QEMU、无 systemd、网络不通时：先实际排查，再转移到另一已有环境或 GitHub Actions；在有授权的隔离环境补依赖，使用可校验的官方镜像/同 commit 镜像。不得修改生产路由器、主机网络服务或泄露凭据。
- 必要门禁不能因为环境阻碍变成通过。可独立推进其他任务，最终记录无法验证项及影响。长时测试在可持续运行的授权环境执行，必须收集真实完成结果，不以“已经启动”替代完成。
- 只重跑受改动影响的必要测试、最终候选的强制门禁。有效且可证明对应相同构建输入的历史证据可引用，但不得把旧 HEAD 的绿色状态直接当作新 HEAD 的资格。

# A. Rill Xray Agent：完成真正的 Zig 生产候选

## A0. 目标架构与完成边界

- Zig：Runtime、Agent、Auto Evaluate、Root Policy（各自按现有职责及对外契约验证）。
- Python：完整 Apply 执行器、操作员 CLI、可信 RillML 生命周期管理及明确可执行的回退路径。不要追求 Python-free，不重写上游 RillML。
- 目标是候选分支在隔离宿主上通过**真实安装默认使用 Zig**的完整链路，而不是仅将 Zig 二进制放进 assets 或额外增加一个 demo unit。主线及当前正式线上入口不受本轮影响。
- 以实际生产调用路径、持久化契约和行为对齐为主；不添加无关功能。

## RX-A（P0）：实际安装、架构选择、切换与回退

依据：`.github/workflows/zig-native.yml` 当前 QEMU 主要验证 Socket 创建及停止；systemd smoke 只验证服务启动/停止；旧 PID1 正式安装套件主要跑 Python 入口。`docs/zig-rx-convergence-report.md` 明示 Python→Zig E2E 尚未单列。

1. 基于现有 installer、systemd unit、Canonical Manifest、PACKAGE_SHA256SUMS 和 bundle 契约建立真实候选安装路径。候选构建/安装必须能明确选择 Zig（并作为候选默认），Python 回退是独立、显式、经过验证的选择，不能静默 fallback 使测试通过。
2. x86_64、aarch64、armv7 hard-float 按支持契约选取真实产物，绑定 target、CPU、ELF、libc、SHA256、构建提交及工具链。架构不匹配、文件损坏、签名/摘要错误或不支持的架构必须失败或进入明确的已验证回退。不要把 x86_64 包复制给 ARM。
3. 正式 Apply 始终走完整 Python 实现，不能让实验 Zig Apply 的退出码 78 或 native_executor_unavailable 替代实际功能。检查根目录 bin、repository_files/rill_payload、bundle、systemd ExecStart、CLI 调用、自动评估及 root policy 的真实路由，清理分发清单中无用的实验 Apply（如仍用于研究则留在隔离测试产物）。
4. 在 Ubuntu 24.04 与 Debian 12 PID1 下通过同一真实 installer 进行 Python 正式基线→Zig 候选升级、Zig→Python 回退、Zig→Zig 更新、全新安装、卸载及故障回滚，验证工作模式、配置、UID/权限、审计链、WAL、Ledger、Apply spool、自动评估、root policy 及 RillML 消费状态。
5. 每次测试用实际 ExecStart、`/proc/<pid>/exe`、ELF/摘要及 IPC 请求证明运行的确实是本次 Zig 构建。执行完整原有 PID1 业务断言，而非仅启动/health/--help。Python 套件继续保留并通过。
6. ARM 架构至少使用实际 QEMU 宿主/虚拟机执行真实安装和业务 IPC，而不是只验证可执行或 Socket；若支持范围中某项无法达到，明确区分构建合格、执行合格、安装合格，并不得将其宣称已完成。OpenWrt musl 能执行不代表支持 procd/UCI，不擅自扩大产品平台契约。
7. CI 必须由最终候选源码重建，验证真实装入的分发产物与构建结果一致。生产签名若不可获得，只用明确标注的隔离测试资格，正式发布链继续关闭。若主线源码合并会触发正式发布或影响现有安装，则先在候选修正隔离机制，不触发该流程。

验收：真实 Zig E2E 日志、安装前后实现身份、功能测试结果、失败回退结果均有证据；旧的 Python PID1 绿灯不计为 Zig 完整生命周期通过。

## RX-B（P0）：IPC worker 生命周期与退出

位置：`zig/src/ipc.zig`（workerMain 约 L157–164，drain/serveWithQueue 约 L180–275）。当前 defer 逆序释放额度、减少 active、再通过 w.server.alloc 释放 worker。active==0 与 worker 最后一次共享访问之间仍存在竞态。

- 使 worker 结束登记发生在最后一次共享对象访问之后；确保释放顺序、allocator 所有权、queue、ctx、Server、socket 的生命周期一致。
- 优先清晰的可 join 工作线程或固定线程池；若保留 detach，必须有可证明的退出屏障，不能依赖 sleep 或恰好未崩溃。
- drain 超时不能仅泄漏 Server 后返回给可能释放 ctx/queue 的调用者；区分正常退出、超时受控退出和仍需恢复的事务，保证不会提前销毁共享状态，不在不明状态下提交持久化结果。
- 监听 FD 必须关闭，Socket 只删除本进程拥有的实例；覆盖 spawn 失败、排队饱和、信号、启动失败、并发连接、重复启动、慢连接、正在执行事务及多次启动/停止。
- 通过高并发重复退出压力、可控调度/屏障测试及 Debug/ReleaseSafe 验证。不能仅增加普通启动 smoke。

## RX-C（P0）：审计链写入、预留、恢复完整性

位置：`zig/src/audit.zig`（refresh/verifyFull L115–265；achainHead/reserve/commitEvent L290–416；containsFast/containsFull L431–480；reconcile L522–535），对照 `python/rill_xray_agent/audit.py`。新版 health 已做完整内容验证，保留这一成果。

- `achainHead` 当前在磁盘 head 与缓存一致时使用快捷路径；构建/提交事件前必须达到原 Python 的真实完整性契约，不能只比对 head、长度或 mtime。明确何时验证以及锁覆盖范围。
- `containsFull` 将读失败转为 false、跳过解析错误；必须区分 absent、corrupt、unreadable。WAL 恢复不能把无法验证的事件当作不存在。缓存命中也不能掩盖篡改；先刷新真实段清单及验证所需链，再判断事件身份。
- `commitEvent` 存在 intent 时部分 head 一致性检查被绕过；`reconcile` 使用尾部快速判断并直接更新 head。统一预留→校验→持久化→提交→清理的契约，严格核对 intent/event/previousHash/sequence/hash 自洽及真实链位置。避免重复追加、覆盖旧尾部或分叉。验证 hash 长度及内容、序号范围、segment 位置后才切片或计算。
- 与 Python 回退共享明确的文件锁协议，覆盖跨进程刷新、外部 writer、缓存陈旧及冲突。注意进程内锁不能替代跨进程锁；避免锁顺序死锁。不可读目录、权限错误、部分写入、fsync、unlink 失败不得伪装成功。
- 核查审计 intent 早于 WAL intent 的崩溃窗口、两者所有权及恢复顺序；不允许尚未记录业务 intent 的孤立审计事件造成虚假操作记录。以 Python 持久化协议和既有宿主契约为准，必要时对本仓库两实现共同加固并明确兼容语义。
- health、危险操作与恢复均在异常时 fail-closed，保留可诊断原因。保留已有链格式和正式用户数据，不重写历史、不清空数据。
- 测试：运行中同长度篡改（不先调用 health，直接尝试写）、陈旧 head、意外 intent、缺失/不可读 segment、短/非法 hash、截断尾部、重复事件、两进程竞争、Python/Zig 切换、各持久化阶段故障及重复恢复。
- 正确性成立后再优化 `verifyFull` 调用 `refresh` 后可能重复扫描同一链的成本；可以去重但不能减少真实安全语义。按相同数据集和语义重新测量。

## RX-D（P1，涉及破坏性恢复时提升 P0）：WAL 剩余边界

位置：`zig/src/operation.zig`（execute L101–185，recover L249–310，recoverOne/finish L314–430），以及 `runtime_service.zig`、`fsutil.zig`。新版已引入恢复锁及大部分错误传播，不要退回旧实现。

- intent 文件名、operationId、schema、kind、statePath、pre/post hash、ledger mutations、auditEvent、terminal 的结构和身份必须相互匹配。对允许的状态文件集合和根目录做明确校验，禁止路径越界、符号链接及未知 intent 操作任意文件。不要信任任意 JSON 路径。
- 验证 postState 的 canonical bytes 与 postStateSha256 一致，恢复写后再核对结果；terminal 不是无条件覆盖后续状态的许可。若已有不同有效状态、terminal 不匹配或部分副作用不确定，保留 intent 并进入 recovery-required，避免覆盖新事务。
- 核查 `recoverOne` 的 recovered/cancelled ID 及 `unresolvedEntry` 中的字符串所有权：不能引用随后 deinit 的 parsed 或局部 arena。将长期恢复报告深拷贝到明确拥有的 allocator，并有对称释放；用 Debug 分配器及 recovery 后多次 health/inspect 验证。
- `intentsStrict` 只在契约允许的确实不存在时返回空；NotDir、权限错误、I/O 错误、非正常目录类型必须阻断。恢复报告和 root transaction scan 失败必须被 health 与危险操作正确感知，不得 catch null 后继续健康运行。
- 关键路径严格传播 chmod/fsync/rename/unlink 等错误。原子写与目录 fsync 顺序、文件存在判断及跨进程锁必须统一，恢复完毕后验证 state/ledger/audit/terminal，才删除 intent。
- 复用已有故障注入；补足 audit reserve 前后、WAL intent、state、ledger、audit、terminal、cleanup 等边界的 SIGKILL、ENOSPC、EIO、EROFS、权限错误及重启。至少验证每类路径的正确恢复/拒绝、重复恢复幂等、数据与原 Python oracle 的兼容，不用清空目录制造通过。

## RX-E（P1）：Pending 容量、过期与防重放契约

位置：`zig/src/state.zig` trimPending L330–367，`runtime_service.zig` txRegister L298–356。默认 max-pending=4096、TTL=86400 秒；直接静默删除身份可能改变原来业务语义。当前新增参数不是已经认可的产品契约。

- 明确 pending 注册、迟到 rootResult/feedback、幂等重试、已获 root 结果未完成反馈、关闭 Ledger 及重放保护之间的关系。
- 优先有界准入（容量满明确拒绝新的注册、允许完成旧决策）；若确需过期，设计可持久化的显式过期/最小身份 tombstone，与现有防重放窗口、容量、清理及原 Python 状态格式一致。不得通过 silent eviction 允许同 Decision ID 不同 identity 重新注册。不能误删有未完成宿主副作用的决策。
- 资源分配失败不得吞掉并报告 registered；检查 TTL/容量参数边界（含零、负数、溢出、时钟变化），保持可诊断的错误码。避免仅为 soak 测试而引入静默淘汰。
- 测试满容量、同 ID 重试、不同 identity、过期、迟到结果、重启/回退、并发注册及真实业务闭环。若存在对既有公开语义的必要改变，保持 fail-closed 并记录作为评审项，不擅自放宽安全边界。

## RX-F（P1）：RillML 消费端状态与安全文件路径

本项仅修改 Xray Agent 消费实现。参照 `zig/src/rillml.zig`、`runtime_service.zig` rillmlStatus 和 `python/rill_xray_agent/rillml_artifact.py` 的 `_lifecycle_lock` / `status` / `native_status`。

- 保留已经实现的实际文件 SHA256、大小、权限及 pending transaction 校验。补齐与 Python 安装生命周期共享锁及稳定快照，避免读到安装切换中的 state 与 binary 混合状态。
- 检查所有祖先目录、文件类型、权限及属主边界；`O_NOFOLLOW` 只保证最终路径组件时，需要可信目录 FD 及逐级安全打开（或等效约束），避免 symlink 祖先、rename 竞态。对同一 FD 验证并 hash，避免 stat/open 不同对象。同步核查 WAL、审计、policy、spool 等敏感目录中的同类剩余问题，不无差别重写所有 FS API。
- 不把静态 musl Agent 自身编译 ABI 当作宿主 libc；复用或对齐 Python 的真实宿主检测。核对版本/架构/API/libc 和可信安装记录的身份，缺失或不一致必须拒绝或明确降级；遵循现有安装信任链，不重新发明联网签名验证。
- 缺失、损坏、权限异常、安装进行中、符号链接、平台不支持时的状态与错误码一致。用本仓库 fixtures 与固定可信上游消费资产测试；不得访问 RillML 开发仓库或更改其版本。

## RX-G（P1）：IPC deadline、并发资源与日志边界

位置：`zig/src/ipc.zig` applySocketTimeouts、readFrame/writeFrame，`main_runtime.zig` handleConn，`runtime_service.zig` logAccess 及共享状态。

- 已有 SO_RCVTIMEO/SO_SNDTIMEO 不是请求绝对截止时间；用单调时钟管理读/写/请求生命周期的总 deadline，防慢速滴流、持续写阻塞及等待队列无限延长。处理 setsockopt/poll 的失败，严守 frame size，避免重复全文扫描造成不必要的平方级成本。
- 在不破坏已有错误信封与请求 ID 契约的前提下，尽量早完成 peer auth、严格限制未授权请求的解析成本；禁止 allow-open 生产化。已有动态 UID 修复保持，检查 strict/explicit/default UID 参数及实际服务账号语义，只有发现差异才修。
- 明确 queue 容量、工作线程数量、请求 Arena、最大持久化状态与日志容量的边界。access log 使用 O_APPEND 仍需核查轮转与并发完整性；共享 policy/history/ledger 采用可证明的锁或单写者规则，不因普通压测绿灯就认为全部并发安全。
- 测试慢速滴流、空连接、超大/畸形 frame、未授权连接、并发饱和、写端阻塞、客户端断开、SIGTERM 与 active transaction，验证超时后恢复资源和准确状态。

## RX-H（P1）：完成稳定性验收与真实性能复测

最新报告已经提供 100k 顺序及 20k 并发请求证据，但 12h soak 尚未完成；报告中 0.02 kB/request 不应直接写成零增长。不要重复无关基准。

- 修正 ArenaPool retain_capacity 的单 Arena 保留字节上限（不能仅限制池数量 8），超大请求完成后释放高水位或按有界策略回收。核查 containsFull 读缓冲、失败恢复及临时路径等残余分配；使用所有权明确的局部 arena 或对称释放。
- 最终 Zig 候选以真实生产入口进行 100,000 次混合 IPC、至少 8 并发的 20,000 次请求、12 小时持续运行。正常/拒绝/故障负载分别统计，含 register→rootResult→feedback 闭环、health、审计增长、日志轮转、容量压力、重启等。不可把预期拒绝算成功业务，也不可只测空读请求。
- 持续记录 RSS/PSS（可用时）、FD、线程、持久化状态大小、延迟分位数及错误，给出预热后趋势及高水位回收。明确设备与负载，保存完整日志/采样文件及最终完成标志。测试失败必须解释并处理；12h 进行中不是完成。
- 同口径对比 Python / Zig（相同机器、数据集、功能与安全语义），特别是 startup、idle RSS、混合负载 RSS、audit append/full verify、P95/P99；不要拿旧版关闭安全检查的数字作验收结果。优化 duplicate verify、静态产物体积和分发重复，保持实际收益和可维护性，不设脱离功能的强制速度倍数。任何明显性能退化解释并修复可避免部分，不以牺牲正确性换指标。
- 资格产物清单、SHA256 与实际候选源码一致。尽量避免重复提交大二进制，但须维持现有分发和宿主契约；不改写历史。若必须保留资产，记录原因、体积及来源。CI 不得只检查大小就认定通过完整资格。

## A9. Xray Agent 合并资格硬门禁

- RX-A/B/C 所有阻断项关闭；RX-D～H 中影响安全、功能、持久化、资源边界、稳定性或实际安装的事项全部关闭并有证据。非阻断的体积/性能改进可留下清楚说明，不得假称完成。
- 实际 Zig 候选通过两发行版完整 PID1、架构相关真实安装/执行、Python→Zig→Python 回退及 Zig→Zig 升级；Python Apply 和既有正式路径测试通过。
- Debug/ReleaseSafe、独立从源码构建、等价与新增负向测试、WAL/audit 故障恢复、退出竞态、并发、12h soak 全部有结果。所有必需测试无意外 SKIP，无隐式 fallback。
- 最终 HEAD 的 Source Gates、Zig Native、真实候选安装 Gate、正式入口回归及必要安全检查全部成功。PR #29（如仍适用）可审查、无冲突、无自动合并，保留明确的 candidate 说明。仍未合并、未发布。

# B. rill-openwrt-packages：Zig 构建与可信资格基础设施

## B0. 本轮技术决策

此仓库是 OpenWrt 打包、分发及资格验证项目，不是 Runtime 功能实现仓库。当前正式 `package/rill-runtime/Makefile` 仍由 Cargo 构建 Rust Runtime，保留它、现有 Runtime Manager、schema 4 正式资格及 Stable 发布契约。不得重写 RillML、不得擅自改变现有 upstream pin、不得把 Zig 探针替换正式 Runtime。

现有报告中 12/12 指纯 Zig 探针 SDK 构建证据，Zig+Wasmtime 只有 2/12 的包构建证据，并非完整 Runtime 功能、跨架构真机或正式发布资格。保留其科研/工程价值，不扩大为第二套 Runtime。

在最新 main 上整理一个干净候选分支，综合两个已经分叉的 Zig 试验分支的有效改动。不要把 main 已有的版本、依赖、Manager 及签名修复回退；不碰其他 verify/manager、pin 或 fix 分支。已有 0.17.1 工具链及已修复的 ARM triple/APK 冲突声明可以复用，不重复做。

## OW-A（P0）：独立签名信任根与 fail-closed

位置：`scripts/qualification_attestation.py`、`sign_qualification.py`、`build_qualification.py`、`verify_qualification.py`。目前签名和公钥都来自待验证文件，`keySource` 也由文件声明，签名有效不代表签名者可信。

- 区分签名数学正确性与生产授权信任。生产资格校验必须使用独立可信的公钥/指纹/算法策略（受保护 CI 配置、受控外部信任库或独立可信 pin），不能以待验证 JSON 的 publicKey 或自报 keySource 为信任根。
- 本地/CI 测试密钥只允许验证明确的 PoC 证据，永远不产生 releaseEligible=true。缺失生产信任根必须拒绝生产资格；无需申请、生成或读取真正生产密钥来完成本轮研究代码合并资格。
- usign/openssl 工具及格式明确 allowlist，签名字段编码、canonicalization、key ID 与可信身份绑定；拒绝未知工具、重复关键 JSON 键、畸形签名和错误算法。安全临时文件、错误传播，私钥不进仓库或 artifact/log。
- 负向测试：自生成密钥伪装 external、重签篡改数据、换公钥/签名/算法、local key 标成生产、删签名、错误 trusted pin、无信任根、跨 profile/commit replay；正确的测试密钥仅在明确 PoC 模式通过。禁止以文件内 hash 自洽替代可信根。

## OW-B（P0）：探针与正式资格/产物永久隔离

位置：`docs/zig-feasibility/probe/runtime_probe.zig`、`wasmtime_probe.zig`，`collect_zig_qualification.py` L185–202，`build_qualification.py` assemble_zig，`verify_qualification.py` schema 5。

- 现有探针不实现 Bandit Runtime，也不实现真实完整 WASM host 契约；修正默认 `runtimeFeatures=["bandit"]`、`defaultFeatures=True` 等超出真实能力的声明。只能记录实际通过的 CLI/hash/签名/组件创建等测试。
- 明确工具链可构建、探针可执行、Runtime 功能合格、正式可推广的不同层次；具体字段名沿用合理现有结构，避免为本次修复引入过度复杂的 schema。
- 目前两个 Zig 探针始终是 experimental/probe，任何矩阵完整、非本地执行、合法签名、手工修改 flag 都不能将其提升为正式 Runtime。构建者、验证者、正式 consumer、promotion 和 release 入口均明确拒绝实验 profile，默认 fail-closed。不要建立本轮用不到的生产 Zig Runtime 资格授权路径。
- 实验包采用独立包名、可执行路径、版本/manifest 命名空间及独立输出目录，避免占用 `/usr/bin/rill-runtime` 或冒充 Stable；不得写入 Stable channel marker 或同名 feed。若为验证真实 ELF/IPK/APK 契约需要保留仿真配方，必须在隔离 SDK/rootfs 内且无正式发布入口。
- `qualified_runtime_artifacts.py` 当前扩展接受 schema 5；重新检查调用者与所有 promotion/release/workflow 入口。保持正式消费严格 schema 4 或现有批准契约；不要因为需要读取 PoC evidence 而让正式消费接受它。验证普通 Stable 下游未受影响（仅本仓库 fixture，不更新下游）。
- 测试全矩阵探针+有效测试签名、假 releaseEligible、改名正式包、签名正确但错误 profile、模拟正式 workflow/consumer 全部拒绝；正式既有资格仍正常消费。

## OW-C（P1，若可越权推广则 P0）：证据与实际构建输入绑定

位置：`scripts/verify_qualification.py` schema 5（约 L204–468）、`collect_zig_qualification.py`、`build_qualification.py`。

- 严格核对调用方要求的 packageCommit、当前候选 checkout、runId/runAttempt、workflow/registry、profile、target、packageVersion、packageRelease、toolchain pin、SDK archive/feed commit、config/recipe、源闭包及实际产物。当前 SHA 格式正确不代表对应提交；必须验证 `--package-commit` 等现有参数真正生效。
- 源闭包不能只依赖简单 @import 正则。绑定完整实际构建输入，包括构建脚本/配方、编译器及摘要、entry、所有本地模块/嵌入文件、SDK sysroot、C headers、实际链接库、优化模式、link mode、CPU、完整受控 flags。可采用干净可复现工作区和可检查输入 manifest，不需要实现通用 Zig 编译器解析器。
- `build_payload` 真实重建参数和 SDK 包构建保持一致；两次独立重建需隔离缓存/输出并匹配真实包内 payload SHA256。声明的 `checked/runs/byteIdentical/shippedBinarySha256/rebuiltBinarySha256` 与目标行 binarySha256 严格关联，缺失或伪造不能获得完整重建资格。
- 无 `artifacts-dir` 时明确仅为结构/签名检查，不能宣称实际包字节验证已通过；任何需要完整资格的本轮 gate 必须提供并检查真实 IPK/APK。校验文件名、路径、目标、大小、摘要、ELF 及包元数据，拒绝路径逃逸/重复身份/错误架构/错误 loader。
- schema 5 不应弱于现有 v4 正式身份证据；保留 schema 4 原有工作流。针对错误 commit、错误 compiler、伪造重建字段、缺少真实文件、错误链接库/参数及过时证据添加测试。签名成功不能跳过这些验证。

## OW-D（P1）：修正构建脚本与 SDK 工作区隔离

位置：`scripts/build_zig_payload.sh`、`docs/zig-feasibility/probe/sdk-package.Makefile`、`metadata/zig-toolchain.json`。当前脚本硬编码 1.5.6-r11，而候选配方与 metadata 已为 r12；直接覆盖 `$sdk/package/rill-runtime`，用 `find ... -print -quit` 拿首个匹配包。

- 不复制旧 r11 pin；正式版本从现有单一版本解析机制读取且不修改，实验包使用清晰独立的身份/版本命名空间。避免同名旧产物、冲突、污染正式配方。
- 使用独立 SDK 工作区或隔离 staging 配方，精确选择预期 target、包格式、包名与版本的实际新构建产物，匹配数量必须唯一，禁止依赖 find 顺序。构建失败/找不到/多产物立即报错；日志不要混入脚本约定的路径输出。
- 严格参数、路径、引用、SDK/工具链来源、实际优化与 linker 参数；消除文档支持而脚本不解析的选项。验证 IPK 与 APK，避免共享 SDK 缓存及 stamp 复用错误。
- 不破坏现有 `rill-runtime`/preview ownership、IPK/ APK 冲突和包版本契约。实验配方不修改正式 Makefile；必要的通用工具改动通过正式回归。

## OW-E（P1）：真实 Zig CI、完整 registry 与证据聚合

位置：`.github/workflows/qualify.yml` zig-profile L718–851。现有普通 Stable CI 全绿，Zig job skipped；当前仅 2 个 IPK target、同名 artifact、签名路径不一致、仅上传 IPK、每行单独 assemble。

- 将 Zig 资格做成明确的独立、非发布 Gate；受影响源码/配方/工具链/资格脚本的 PR 与候选 push 必须自动验证，或有明确强制的同 HEAD 完整 dispatch gate，不能只靠用户忘记触发的 opt-in。轻量源码验证可常跑，完整 SDK 矩阵按路径和候选验收运行；避免无关文档触发高成本全构建。
- 从 `metadata/openwrt-targets.json`/现有 registry 动态导出矩阵，不重复维护另一份平台列表。当前 24.10.8 IPK、25.12.6 APK 共 12 行（x86_64、aarch64 各目标及 ARMv7），若 registry 已更新，按最新支持契约执行。
- 每行上传唯一名称（profile+release+target/subtarget+arch+pkgtype+run/attempt），IPK/APK 均保存真实包、record、日志及摘要；聚合 job 检查同一提交与 attempt、行集合、重复/缺失、实际文件字节，再用隔离测试密钥签名和验证。不同目标的同名 APK 不得覆盖；所有输出明确 experimental，不能被现有 Stable artifact finder 误识别。
- 修复 CI 生产密钥分支路径错误；本轮 Zig 实验工作流**不读取生产签名 secret**，只使用临时测试密钥；生产信任策略通过单元/负向测试验证。正确区分签名工具路径及公私钥配对。
- 使用官方 SDK 摘要、真实 feed 身份、Zig 官方版本 pin；checkout/action 依赖沿用现有安全约束。实际运行并取得最终候选的完整 Zig Gate，不能将 Stable 工作流绿灯当成 Zig Gate。
- 完整回归现有 Stable 构建、schema 4、包 ownership/state preservation、签名负向、Runtime Manager 现有 IPK/APK 相关门禁及正式版本解析。只重跑受影响的正式测试，不修改 Runtime Manager 功能。

## OW-F（P1）：Wasmtime、运行验证和真实性能边界

- 现有 schema 5 的 `build.wasmEngine.asset` 是单值，无法表达架构不同的引擎资产。若保留 zig+wasmtime profile，将真实 engine asset/headers/library SHA256、target、实际 feature 与构建方法下放到 target row 或等效架构映射；全局只保留确实共享的引擎版本及通用字段。禁止通过重复填写同一个 asset 或盲目放宽一致性检查解决。
- 预编译引擎 URL/sha 声明不能替代实际链接资产与 ABI/feature 证明。Cargo-built 的 lock/dependency graph/advisory snapshot 必须绑定真实 shipped 子集；报告中 v49.0.6 的 cargo-build 有未通过审计的依赖，不以预编译方式绕过风险，不伪造零漏洞。若不能在本仓库且不修改上游 pin 的条件下解决，明确标为**实验/未获安全资格**，阻断该引擎的正式资格，不为此修改 RillML 或开启新的 Runtime 重写。
- ARM32 没有真实已验证的 armv7-musl Wasmtime 资产，`pulley` 字段不是执行证据。若当前环境可安全取得对应引擎，测试实际 component 创建及非空受控 WASM 运行；否则明确 unsupported/unqualified，测试资格拒绝路径。不得把其列为成功运行。
- 12 行纯 Zig 探针要求真实 SDK 构建、包内二进制比对及 feed 身份校验；针对 x86_64、AArch64、ARMv7 在两个包格式的支持环境实际执行探针（QEMU 或隔离设备），验证包管理器安装/卸载及失败边界。能验证的 WASM 目标执行相应探针并检查真实 stdout/exit code，而不是只检查能链接；探针错误必须非零退出，不得静默 return 成功。
- 使用当前包管理器和真实 loader；不把 QEMU 结果描述为实体路由器测试。若缺少某架构运行环境，主动尝试 .223/.87/Actions 后如实标注，不能给该行完整执行资格。对非必需 WASM 探索保留明确边界即可，合并实验基础设施不以无意义地凑全 ARM32 引擎为条件。
- 性能对比仅对等功能/构建模式/设备/引擎。纯 Zig 193 KB 与含 WASM Rust 7.75 MB 不具可比性；Zig+Wasmtime 15.87 MB 也只是探针。记录真实构建耗时、启动、包大小、运行能力和安全差异，不宣称已证实 Zig 完整 Runtime 更快或更小。

## B9. OpenWrt 包仓库合并资格硬门禁

- OW-A/B 的信任与试验隔离通过所有负向测试；没有可信生产密钥、没有正式 Runtime 功能、完整矩阵但仅探针等情况均不能推广或被正式 consumer 接受。
- OW-C/D 身份绑定、真实构建输入、独立 SDK、包名与输出隔离正确。OW-E 的实际 Zig 资格 Gate 按最新 registry 完整构建并验证真实证据；必要探针执行/安装验证真实完成。
- OW-F 中已保留的 Wasmtime 能力必须按实际目标及安全证据准确表示；无法解决的研究目标只能明确标为非资格/不支持并且有拒绝门禁，不能进入默认、发布或正式可用声明。不得为满足研究矩阵而阻塞或修改独立 RillML 项目。
- 既有 Stable 生产链、schema 4、签名、IPK/APK、ownership/state preservation 和上游 pin 不回退。main 新增的有效变更全部保留。
- 候选 PR 无冲突，当前 HEAD 必需检查通过，说明“研究基础设施可合并”与“Zig Runtime 不具备正式发布资格”的区别。未合并、未发布、未变更任何正式 feed 或下游。

# C. Mira Mouse：清理尾项并结束 Zig 试点

远端两仓库 main 已无 Zig 文件路径，原试点 `trae/agent-8ed5ed89aaf442b8` 已不在远端分支列表。其他 Trae 分支与各自 main 一致（不要把依赖更新分支当成废弃试点）。本项不安排新的产品开发。

- 核查原试点是否还有打开的 PR；若确认仅 Zig 废弃试点且无其他有效成果，关闭该 PR，记录编号与最后 SHA。若混有有效成果，先保护并明确报告，不能误删。对已不存在的分支不重复删除、不重建。
- 在有访问权限的已知本地工作区中检查专属于试点的 worktree、本地分支、zig-pilot、oracle/脚本、缓存、生成产物和环境引用。删除前检查 git status、未提交/未 push 内容、其他 Agent 占用及实际路径；只清理可确认无价值的试点残留，不清全局 Zig 工具链或两个其他项目的缓存，不使用粗暴 `git clean -xfd`。
- 核查 `mira-mouse-plugins` 中是否存在指向废弃 Zig CLI、签名或 CI 的引用，保护原 Rust 插件工具、MIRA_PLUGIN_CLI、HID、Tauri、正式发布能力。没有影响则不修改、不提交。
- 不修改 main。若确实发现主线残留需要源码修改，建立独立候选 PR，做最小受影响回归，等待用户授权。不为了清理而生成空提交，不重新做整套 Mira Mouse 审计。
- 无权访问的本地机器标注未核实；不能宣称其缓存已删除。远端若已干净，记录无需操作即可结束。

# D. 执行、验收、交付

## D1. 执行顺序

1. 确认基线、PR、未提交变更及各环境；更新候选任务清单，过滤已关闭问题。
2. 并行推进 Xray RX-B/C/D 等关键安全整改和 OpenWrt OW-A/B/C；Mira 只做快速残留核查。
3. Xray 建立实际 Zig installer/回退及新增 E2E 门禁，完成 pending、消费端和资源边界；OpenWrt 完成 SDK/CI/真实证据及正式链隔离。
4. 在真实环境进行必要故障、并发、跨架构与升级验证。尽早启动最终代码的 12h soak，合理安排长时间测试和其他独立工作；代码变更影响 soak 时重新取得有效证据。
5. 收敛文档与构建身份，重新 fetch main，在候选中整合必要更新；仅重跑受影响测试与强制最终 gate。
6. 推送候选并保持 PR 可审查。核对最终 SHA、CI、PR mergeability、分支保护和发布触发条件。**停在 ready-for-review / ready-to-merge，禁止实际合并。**

## D2. 完成状态必须区分

- `READY`：适用的硬门禁全部通过，代码与真实证据对应最终 HEAD，PR 无冲突，无关键问题，待用户合并授权。
- `BLOCKED`：安全/功能/必需环境/测试/证据未关闭，保留候选与诊断，不标 READY。说明已经尝试哪些替代环境、剩余阻碍与最小解决路径。
- `CLEAN / NO CHANGE`：Mira 已确认无需要修改的远端源码或试点残留；本地未授权核查单独注明。
- `EXPERIMENTAL / NOT RELEASE ELIGIBLE`：OpenWrt 探针/未完成 Wasmtime 资格始终保持该状态。该状态与合格的研究基础设施 PR 达到 READY 并不矛盾。

GitHub 显示 MERGEABLE/CLEAN 或 CI 全绿是必要信息，不是充分验收。严禁把 12h running、QEMU socket smoke、Python 安装、探针全矩阵、无真实 artifact 的结构检查、测试签名或旧提交 CI 作为替代证据。安全缺陷及用户要求的实质目标不能通过降低测试门槛关闭。

## D3. 最终提交与报告（每仓库一份简洁报告）

- 初始/最终 main SHA、候选 SHA、分支、PR 链接、实际 Zig 版本及摘要；记录最终 HEAD 的必需 CI 链接、环境与命令。
- 按 RX-A～H、OW-A～F、MM 清理逐项给出关闭/未关闭、源码位置、测试断言、实际结果；已关闭的历史 RX-01～15 只需列证据，不再写长篇重复审计。
- Xray 额外提供生产候选二进制身份、真实安装/升级/回退矩阵、故障注入、12h/100k 结果、同口径性能与资源曲线。
- OpenWrt 额外提供完整 registry 构建/运行状态表、两次重建及实际包 SHA、信任根与负向测试、Wasmtime 实际已验证/未验证范围、正式 schema 4 回归证据及实验永久不可推广证明。
- Mira 仅记录实际核查范围、已清理项/无需操作、无法访问项与保留正常功能说明。
- 明确 READY/BLOCKED 状态及剩余非阻断问题、实际限制和决策。不要将待验证写成通过。不要生成大量重复报告。
- 最后明确：main 是否保持未合并、是否无自动合并、是否无 Tag/Release/正式 feed 或下游更新、RillML 是否完全未操作。若发现已有非本轮操作改变 main，记录并重新核对候选，不擅自回滚他人提交。

最终任务完成标准：两个候选分别达到本文件规定的 main 合并资格并留在独立 PR；Mira 结束 Zig 试点；RillML 不操作。仅交付待合并状态与验收证据，等待用户单独授权。

---

## Trae Goal 启动词（可直接复制）

```text
/goal

完整执行 ZIG_MAIN_READY_2026-12-15.md，以本文为唯一当前任务边界，废止此前任何允许合并 main 的指令。

从最新 GitHub 候选代码开始，不从旧 Zig 试点重做。Rill Xray Agent 优先继续 PR #29 的最新候选，完成 RX-A～H：真正的 Zig 候选生产安装链、退出竞态、审计写入/恢复、WAL、Pending 防重放、RillML 消费安全、IPC deadline、长期稳定性和同口径性能验收；保留完整 Python Apply 与可信回退。必须证明真实安装运行的是本次构建的 Zig，而不是 Python 或独立 smoke。

rill-openwrt-packages 基于最新 main 整理独立候选，完成 OW-A～F：可信签名根、探针与正式发布永久隔离、真实构建身份证据、SDK 构建、完整 Zig CI 和跨架构验证。保留现有 Rust Runtime、Stable schema 4、正式 upstream pin 及 Manager 契约；探针绝不取得正式 Runtime 发布资格。Wasmtime 未获资格目标明确拒绝，不能伪造通过。

Mira Mouse 正式放弃 Zig，只核查废弃 PR、本地试点残留及插件仓库引用。远端已干净则不重复清理、不制造提交。RillML 已有专门 Agent，完全排除，不修改、不审计、不构建、不进行任何 Git 操作。

允许子 Agent 并行，主动使用 Ubuntu .223、Windows .87、MacBook Pro 本机、GitHub Actions 和可用隔离环境，解决环境问题而不是遇到阻碍就停止。复用已有有效证据，不重复全面审计；严格以实际源码、测试和最终 HEAD 的真实 CI 为准。必须完成必要故障、安装、升级、回退、跨架构及长期测试，不能把进行中、跳过、隐式回退或旧提交通过当成验收。

持续自主推进直到达到 main 合并资格。只允许在独立候选分支开发、push、更新或创建 PR；即使全部门禁通过，也必须停在 READY / ready-to-merge，等待用户授权。绝对禁止合并 main、直接 push main、auto-merge、merge queue、正式发布、打 Tag、推广正式资产或触发下游更新。若关键门禁仍无法关闭，则保留 BLOCKED 状态及真实证据，不强行标记 READY。
```
