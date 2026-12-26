# Muse 04 · 订阅与节点界面离线复核（2026-12-25）

分支 `codex/muse-04-subscription-ui`，共同基点 `fb5f496`，接续点 `3194efb`，最终测试版本 `af7bce0`。五项二审要求在离线范围内闭环。核心与本次列出的 16 个关联脚本通过；指定四项、网络交接一项及扩展检查一项在基点同样失败。未构建、安装或启动模拟器，未合并、变基或推送。待 Codex-C 独立复测。

`git show --stat 3194efb` 只新增 `tools/test-subscription-ets-offline.cjs`（77 行），并非交接口径的 7 文件 206 行。`fb5f496..3194efb` 共 35 个提交，改动 24 文件，+3220/−834。二审修复在前序提交，不能把它们归到最后一笔。`af7bce0` 仅加固写序测试，未改变生产行为。

## 1. 官方文档依据

下列为华为开发者联盟 HarmonyOS 文档检索标识和 Node.js 官方章节。右栏是本仓的实现选择，不是平台提供的跨文件事务保证。

| 官方资料与约束 | 对应检查 |
| --- | --- |
| `harmonyos-guides/data-persistence-by-preferences`：默认 XML 模式写入实例后需 `flush()` 持久化；GSKV 的写入语义不同。 | `PreferencesStore.ets:61` 只指定名称；`putStringDurable` 等待共享刷新结果。不能把缓冲写或缺少存储当作删除确认。 |
| `harmonyos-guides/arkts-language-guide-async-concurrency`：`Promise.allSettled` 等待所有分支完成，分别给出成败。 | 注册表和活动 ID 同轮发出，两键都结算才放行下一轮；一成一败需区分，不能将先完成的一键当整轮结果。 |
| `harmonyos-references/js-apis-file-fs`：`fileIo.fsync`、`rename` 分别异步同步文件数据和重命名。 | 临时文件写入、同步、关闭、回读、代次检查、重命名与注册表确认分开验证。重命名完成不代表元数据已持久化。 |
| `harmonyos-references/ts-custom-component-lifecycle`：`aboutToDisappear` 不允许改变状态变量。`harmonyos-guides/arkts-rendering-control-lazyforeach`：键唯一且稳定，数据源通过监听器更新。 | 销毁时作废代次并清理定时器，重新出现时清理草稿；节点行以端点身份为键，同键内容由 `@Observed` / `@ObjectLink` 更新，成员变化通知列表。 |
| Node.js `Process` → `Event: 'beforeExit'`：事件循环无工作时触发，显式退出等情形不触发。 | 离线脚本校验完成标记，防止未结算的 Promise 被当成正常结束；有活跃句柄的挂起还需外层超时。 |

## 2. 二审修复与关联路径

| 打回项 | 代码与复核结果 |
| --- | --- |
| 交叉失败的持久化与请求计数 | `f1e267c`、`2d00c52`，`Subscriptions.ets:1417`、`:1485`、`:1780`。请求代次决定谁计入成功，`yaml` 和 `pool` 各自记录仍有效的发布。批量 A 已写入两节点，随后手动 A 失败回退、B 失败：批量成功 0/2、失败名单 A/B；仍提交 1 次快照，通知和发布各 1 次，预热 0 次。注册表首次 `flush` 失败时显示保存失败，仅重试本地快照；移除解析缓存再读原 YAML 仍得两节点。 |
| 跳过、会话生效、持久生效 | `ec753e3`，`Subscriptions.ets:1001`、`AppCoordinator.ets:5335`、`CoordinatorHelpers.ets:424`。目标缺失或排队期间已删除返回 `SKIPPED`，不读活动缓存、不应用、不发成功提示；真正异常有失败提示。`SubscriptionActivation.SESSION_ONLY` 明示仅本次和保存失败；只有底层 `RegistryWrite.DURABLE` 才能让 `setActive` 返回 `SubscriptionActivation.DURABLE`，并使用“已切换当前订阅”。内核忙或失败另示未完成；补存不重复应用。 |
| Cycle 26 确定性时序 | `7972fc9`，`test-cycle26-r4-p0-wifi-and-proxy-core.cjs:127`、`:159`。等待派发信号和实际 `writeRawYaml` 返回；`:167` 断言原文件已存在，再删除并释放后续逻辑，最终内存和磁盘均空。 |
| 无持久化能力时保守拒绝 | `7028a1d`，`Subscriptions.ets:1539`、`:2038`。无存储或只有 `putString` 时，删除在暂存任一键之前拒绝。重复删除合流，保留两份缓存、原活动 ID 和既有重试时间。部分写入用当前有效快照补偿，补偿失败再重试。普通刷新和切换可保留会话内结果，但不能宣称已持久化。 |
| 清理旧完成判据 | `aa1ec12`、`9af3520`，`ShellPanels.ets:667`、`SubscriptionSheet.ets:224`、`:296`。主机返回真实 Promise，按操作和生命周期代次收尾；删除行与 25 秒保护超时可释放等待，超时不代表请求成功或被取消。旧 `didSubscriptionRefreshComplete` 及其起始计数字段已无引用。 |

关联路径：`SubscriptionUpdater` 将注册表补存与联网节流分离，10 分钟后可在 8 小时空闲窗内仅补存；`ProxyManager.ets:10791` 接受仍有效的池发布，前台恢复成功后再调度积压工作。节点列表覆盖筛选空态、同名端点替换、滚动期间延后更新、迟到测量和行回调绑定。未以静态或离线结果推断真机帧率。

## 3. 故障注入与回归对比

在仓库根目录用 Node.js `v26.15.1`、本地 TypeScript `4.9.5` 执行 `node tools/<文件名>`。测试使用合成记录、内存文件系统和模拟平台边界；转译执行不等于 ArkTS 编译或设备 Hypium。`git diff --check fb5f496..af7bce0` 无输出，11 个改动的 CJS 文件均通过 `node --check`。

| 核心脚本 | 结果与范围 |
| --- | --- |
| `test-subscription-write-order.cjs` | 48/48，包含下表三套矩阵。 |
| `test-cycle26-r4-p0-wifi-and-proxy-core.cjs` | 20/20。额外把写入延后 2048 个微任务和一次事件循环仍通过；移除 `written.resolve` 后退出 1，命中未结算保护。 |
| `test-wave8-b2-ui-sub.cjs` | 10/10 组，4 组同步、6 组异步。 |
| `test-subscription-ets-offline.cjs` | 单测 `AuditPass1SubKernel` 29/29 + `SubscriptionsPoolCache` 6/6 = 35/35；`SubscriptionModePool` 10/10；`ohosTest` 的池缓存镜像 6/6，共 51 次。另以内存入口复跑模式镜像 10/10。两对镜像仅导入路径不同，不重复算独立覆盖。 |
| `check-subscription-faults.cjs` | 8/8 逻辑变异、6/6 UI 悬挂均被预期断言检出，父进程退出 0。单点复现：`node tools/check-subscription-faults.cjs --inject 0`，编号 0–13，子进程应退出 1。 |

8 个变异依次为漏批量保存、丢池发布、预热过期请求、清掉待保存标志、绕过跳过守卫、虚报持久切换、允许缓冲删除、接受分裂写。6 个悬挂入口为 `testSubscriptionSheet`、`testAutoRefreshPool`、`testManualRefreshResults`、`testSubscriptionDeletion`、`testQuietPrewarmLifecycle`、`testLateNodeProbe`。另对 `3194efb` 的离线脚本在内存中模拟少注册、用例不结算、用例抛错、入口丢失，四次均退出 1 并命中各自诊断。

**本次发现并修补的漏检。** 本次补正严格区分两层状态：`RegistryWrite.PARTIAL` 是注册表和活动 ID 两键一成一败的底层写入结果，不是 `setActive` 的返回值；只有 `RegistryWrite.DURABLE` 才允许 `setActive` 返回上层的 `SubscriptionActivation.DURABLE`，`RegistryWrite.PARTIAL` 必须落入 `SubscriptionActivation.SESSION_ONLY`，并保留保存失败与重试语义。旧脚本仍通过 48/48。`af7bce0` 的 `checkRegistryInterleavings` 从故障位独立推导删除成败、补偿占用的写位、刷新保存标志、激活返回值、待重试及写次数。同一变异在第 28 例的 `remove → refresh → activate`、掩码 16 失败（期望 `SubscriptionActivation.SESSION_ONLY`，实际 `SubscriptionActivation.DURABLE`）；撤去变异恢复 48/48。该探针单列，不算入固定 8 项。

| 矩阵 | 组成及实测 |
| --- | --- |
| 32 | 刷新 B 后删除 A，4 种刷新双键结果 × 4 种删除双键结果 × 2 种回执顺序；半轮不能让出队列。 |
| 384 | 删除 A、刷新 B、切换 C 的 6 种顺序 × 64 个掩码；192 组补偿，128 组重试。 |
| 1536 | 同 6 种顺序 × 256 个掩码；768 组补偿，1088 组重试，其中 384 组再次重试。前 64 个掩码与上一矩阵重叠，不相加为独立场景数。 |

两套交错矩阵都核对写入键序、队列释放、重启后成员、活动 ID、时间戳、节点数和启用状态。以独立的四进制逐对解码交叉核对实测补偿与重试次数。各组的失败掩码按写入顺序编号，最低位对应第一次写注册表，下一位对应第一次写活动 ID。

### 关联脚本 16/16

交接仅给出数量，未在仓内找到原清单。以下是本轮实际执行清单，统一加前缀 `tools/test-`、后缀 `.cjs`：

| 方向 | 脚本名中段 |
| --- | --- |
| 交互与交接 | `cycle23-capsule-ui-typography`、`cycle24-handoff-preserve-and-budget`、`proxy-control-availability`、`wave2-dispose-and-sub-handoff` |
| 更新与导入 | `muse-sub-updater-backoff`、`muse-subscriptions-durability`、`muse-subscription-parser-p0`、`subscription-flow-roundtrip`（42 通过、0 失败） |
| 操作与节点 | `subscription-inline`、`subscription-live-apply`、`subscription-pool-revert`、`node-explorer-chunked-rebuild`（5000 节点） |
| 绑定与异步 | `node-explorer-row-binding`、`wave4-muse-taskpool-async-io-lazyforeach`、`wave7-a4-coordinator-ui-wiring`、`wave7-a5-sub-filter` |

### 基点对照：四项指定失败与另外两项分列

五个交接脚本在 `3194efb` 与 `fb5f496` 文件内容相同。在独立 Node 进程中用 `git show fb5f496:<路径>` 将变更过的 ETS 和脚本读取替换为基点内容，其余沿用相同文件；未检出其他分支。`af7bce0` 仅更改独立写序测试。扩展的 Cycle 16 用基点的全部 20 个被读取 ETS 文件对照 `af7bce0`。各项均为两端同位置退出 1，仅说明首个失败已存在，不代表失败之后的断言通过。

| 类别 | `tools/` 下的脚本与行号 | 两端相同的首个失败 |
| --- | --- | --- |
| 指定 1 | `test-wave8-b1-edge-fixes.cjs:234` | 网络变化后提示集合实际 2，期望 0。 |
| 指定 2 | `test-muse-pool-signature-dedup.cjs:40` | 正则要求双参数配置写入，源码另传 `activeConfigOwner`。 |
| 指定 3 | `test-pool-target-settings.cjs:452` | `more` 分支重载实际 0，期望 1。 |
| 指定 4 | `test-muse-startup-recovery.cjs:92` | 离线加载缺 `@kit.ArkWeb`，未进入相应恢复验证。 |
| 交接另列 | `test-network-handoff.cjs:260` | 夹具查找 80 ms，`NetworkWatcher.ets:63` 的 `ONLINE_DEBOUNCE_MS` 为 50 ms。 |
| 本次扩展另列 | `test-cycle16-r2-p0-p1-fixes.cjs:384` | 多重复核调用实际 5，期望 4；第二次采样抛错后有回退采样。 |

扩展检查独立于 16 项，9/10 通过。通过项为 `cycle11-ui-hygiene`、`cycle14-startup-sheets-hygiene`、`cycle25-chain-save-smartfilter-dropdowns`、`muse-fluidity-hygiene`、`muse-proxy-tab-copy`、`proxy-memory-bounds`、`render-memory-hygiene`、`settings-transition-hygiene`、`ui-jank-regressions`。未放宽上述任何失败断言。

## 4. 剩余风险与交接

- **集成由主模型终审。** 交接记载 `8a2d846`，本地无法解析该对象。只读核验 `origin/main` 先为 `0e0c110`，后为 `33472c6`，后者与 `git ls-remote origin refs/heads/main` 一致。以 `33472c6` 为固定快照，`3194efb...33472c6` 左右各 35/68 个提交，基点仍为 `fb5f496`。本分支未同步主线。
- 两侧同改 `ProxyManager.ets` 和 `tools/test-proxy-control-availability.cjs`。前者改动行段不同，仍需合看前台恢复、定时下载和端口调度；后者在第 63 行对空态按钮有不同预期。只在内存中用 `33472c6` 的该脚本对本分支 UI 运行，确实在 `:63` 失败；本分支配套脚本通过。这是跨版本探针，不是合并结果或基点失败。集成后按最终空态行为复测两套约束。
- **一致性边界。** 两键、YAML 和解析缓存没有跨介质事务。补偿和重试依赖进程继续运行；断电、进程被杀、真实文件系统和原生内核应用仍需设备验证。离线夹具通过脚本文本截取复用加载器，入口格式改变时应先查加载器。
- **Codex-C 复测顺序。** 先核对本分支与基点，执行五个核心脚本和关联清单；复查掩码 16、无持久化删除、过期激活、改名后删除，再独立对照失败位置。设备阶段另验刷新超时后重试、草稿关闭重开、同名节点替换与滚动复用、前后台切换和补存后的重启恢复。

### 六维自审

| 维度 | 结论与去向 |
| --- | --- |
| 单一事实来源 | 发现并修正：原矩阵依赖实际删除结果推断预期，容易漏检；已改为从故障位独立推导。 |
| 死码与注释 | 旧完成函数无残留。`Subscriptions.ets:1440` 的旧批量说明未区分请求成功与仍有效发布，属局部注释偏差；以实现和交叉失败用例为准。 |
| 重复、命名、常量 | 两对 ETS 镜像仅导入层级不同；保留各自套件入口，不重复计算独立覆盖。 |
| 越界与夹带 | 本次只改写序测试与本报告，无生产、合约、签名、安装包、日志或备份改动。 |
| 吞错 | 新增生产行未发现空异常处理器；双键失败、补偿失败及异步未结算均有负向覆盖。 |
| 单字母变量 | 本次新增测试局部量均按用途命名，未发现新增无意义单字母局部量。 |
