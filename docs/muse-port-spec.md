# Muse → ChatGPT / Gemini / Omni：逐提交移植规格

本次只交付 Muse 测试和分析。下面是主模型审核后供目标仓执行的规格，不是已在三仓应用的补丁。**先验证退出阻断和竞态，再迁移缓存与时序；禁止按时间线直接 cherry-pick 整批提交。**

## 范围和复现

依据 `docs/task-progress-2026-12-21.md` 的 O1–O4，以最后一组有记录的推广基准 `839b9e5071e91b84b95563f7523abaf88fa12558` 为左开边界。它不是四仓的 Git 共同祖先。右边界是 Muse 产品快照 `fb5f496` 加本轮五个测试提交，固定为 `88d7da505b91eafc2b9d9411274ffa6810fae7f9`；不递归比较本规格自身。历史记录只用来划范围，不据此推定任何功能已移植。

|目标|只读 HEAD（本地 main）|额外工作区风险，未纳入 blob 比较|
|---|---|---|
|ChatGPT|`a1f2a2f13a3d423e0045095f8b959312b6a35e0e`|`AGENTS.md` 有改动|
|Gemini|`765e81558fd25f6aa3f32d528d849a976649cf1f`|`AGENTS.md`、`entry/build-profile.json5` 有改动|
|Omni|`f227ece1198777a91d77dd5a7e71dcc569a20cbe`|除规则和构建配置外，`app/GeminiCoordinator.ets`、`profiles/SessionIsolator.ets`、`tools/test-network-handoff.cjs`、`tools/test-omni-{account-coordinator,bug1-coldboot,cloud-push}.cjs` 已标脏；先与持有人对齐，不能覆盖或代为暂存|

从 Muse 本工作树运行，Python 3.11、Git、本地三仓历史即可。默认兄弟仓根目录 `F:/xiangmu`，可用 `--repos-root` 指定。代码仅用本地 Git 读取对象；不下载、签出、启动应用或改写任何索引。

```powershell
python -B tools/muse_port_matrix.py
python -B tools/muse_port_matrix.py --commit 04372cf
python -B tools/muse_port_matrix.py --commit e95bdb1 --ranges
python -B tools/muse_port_matrix.py --json | ConvertFrom-Json -Depth 12 | Where-Object priority -eq P0
```

默认命令核对图中 SHA 集合、父版本数、[逐提交索引](muse-port-index.md) 和目标 HEAD；HEAD 漂移时停止，不能用旧结论放行。`--commit` 输出一条记录的所有源文件、操作、父 blob、提交后 blob、Muse 最终 blob 和三个目标路径及 blob。新增或删除用 Git 零值，当前缺失为 `null`。`--ranges` 还为同路径可比较的源代码列出 `[操作, 目标起, 目标止, Muse起, Muse止]`，从零起算、右端不含，按行忽略换行符；比较的是目标快照与 Muse **最终版**，不是单次提交补丁。`--json` 输出全部明细。单次原始差异另在 Muse 用 `git show --stat <SHA>`、`git diff <SHA>^ <SHA> -- <已审核源码路径>`，合并用 `git show --cc <SHA> -- <路径>`。不要对配置、二进制或凭据执行内容转储。

## 清单读法

索引按依赖在先的拓扑顺序，230 条非合并提交，49 条合并。共 902 个「提交 × 文件」记录（普通变更 892，组合差异 10），涉及 333 个不同路径。合并使用 Git combined diff，只列相对所有父版本都有变化的路径；这并不证明发生了冲突，也不覆盖只取某一父版本的决策。路径改名按删、增各一条列出。

- `P0` 31 条：阻断、所有权、回滚或数据安全，先做负向用例；`P1` 54 条：恢复、缓存、时序及配套 UI；`P2` 41 条：其余平台或体验适配。等级是审查优先级，不是漏洞断言。
- `T0` 5 条为本轮回归，先映射再随对应行为迁移；`T` 20 条为其他测试，按被测特性配套。`N` 29 条为通知相关单元，先做产品边界审核；`X` 50 条没有通用代码移植任务。`M` 40 条不重放；`MC` 9 条只核对组合差异。
- 每个目标列是该提交所有文件的状态集合。`S` 与 Muse 最终版同 blob，跳过文件复制；`E` 仅匹配中间版本，继续追后继；`B` 与某个父版本相同，具备对照起点；`D` 同路径内容分叉，逐函数移植；`A` 同名路径不存在，先查等效实现；`R` 已指定不同或多个承接文件，需改写；`Z` 在 Muse 最终版已消失，不复活也不据此删除目标文件；`X` 排除云端、包信息、二进制、规则或文档；`-` 无组合差异。缺文件不等于缺功能，同文件不等于上下游一致。
- 优先级基于风险清单与路径、主题分流；多主题提交按子功能拆开。`04b6692` 只取所需的代理和输入法片段，禁止一起带入推送；`7bc6547` 不搬 `.so`。ChatGPT/Gemini 的多个 `tools/mihomo/` 文件已与 Muse 同 blob，不能据此推定已安装内核相同。

## 实施队列与退出条件

下文 `.ets` 相对 `entry/src/main/ets/`，`core/` 简写仅指 `proxy/core/`。每批先用索引定位涉及的 **全部** 源文件，读目标的对应函数及调用者，在目标独立工作树中复现一条失败路径；已经等效的行为只补回归。以下顺序优先于索引顺序。每批按目标仓规则独立审核，任一失败留在该批，不靠修改产品门限使测试通过。

|顺序 / Muse 依据|最小移植单元|必须通过的负向与正向条件|
|---|---|---|
|0 出口：`c711263`、`e498dc3`、`e9bdc8a`、`95a7ee5`、`843da8a`、`d0676a7`、`9842291`、`825ff49`|`core/WebEgressGate.ets`、`entry/src/main/cpp/web_egress_gate.cpp`、协调器和 Web 宿主联查；区分暂挂与清空，重装入口只认当前端口与身份|空键、空网号、过期读回、旧回调均不放行；重复暂停不延长首次截止；直连须新的明确授权；失败时不自旋|
|1 内核与代次：`14905fc`、`09fef41`、`644002e`、`572133b`、`6810dfc`、`3964509`、`07364d7`、`f36cd95`、`d9b2e87`|`core/{MihomoCore,ProxyManager,ProxyProbeScheduler,HandoffProofDeadline}.ets`、`entry/src/main/cpp/napi_init.cpp`；按代次隔离取消、停止屏障和备用内核所有者|模拟启动、就绪、链读取各阶段切网；无新所有者只停孤儿，有新所有者不得停；挂起停止时拒绝并发启动，停止真正结束后可再启动；取消后新轮立刻可进|
|2 证明与回滚：`b884a88`、`fc3afcf`、`9ddadde`、`4538751`、`037ad18`、`825ff49`|`core/{ProxyManager,ProxyRecoveryPolicy,ValidatedPoolCache}.ets`、`proxy/chain/StickyHealthController.ets`。先限定网络和选择版本，再串行选择、读回、全新代理请求和二次读回|单有延迟不能放行；同 URL 成对比较；备用 URL 有独立可执行时间；候选写入、证明或最终改名失败必须恢复并复证，恢复失败保持阻断；能力探测 405 不应暂停|
|3 数据与账号：`da34303`、`89cdb18`、`7c50124`、`751df4f`、`a17d546`、`862ca56`、`40e32c4`、`62343b5`|按清单分别审核安全存储、账号切换、订阅解析、链构造和监听端口；不复制产品身份|取消时旧账号结果不可落入新账号；读失败不得当空值写回；拒绝循环和错误协议，坏订阅不覆盖好缓存；端口占用不沿用失效入口|
|4 生命周期：`87c2174`、`04372cf`、`9e73acd`、`5e10818`|`entryability/EntryAbility.ets` → 各自协调器 → 页面；后台时长参数优先，无参数时才尝试存储回退；用本产品键|一次恢复只消费一次；重复页面和 Ability 回调不重复计时、抢后台资源；销毁后迟到启动、下载和自动化不复活|
|5 网络与展示：`2af01d1`、`cc9f285`、`50d1fee`、`e95bdb1`、`5a187d1`、`fb5f496`|`core/{NetworkWatcher,ProxyConstants,MihomoCore,ProxyManager,ValidatedPoolCache}.ets` 及协调器。先区分暖提示、失败和本代实测，再单独评估缩短预算|旧成功值可排序和展示但活节点数为零；已确认失败仍显示 0；新成功只提升对应节点；未证明出口不开放。用假钟覆盖边界前后及重复事件，不承诺端到端耗时|

`MC` 的 `498d101` 查 Ability；`4091f1e`、`83111e7`、`3528d5a` 查协调器；`309aaf7` 查 `app/ShellPanels.ets`；`3c80344` 查首页和主宿主；`05c7dc8`、`026b775`、`5f4dc6d` 查测试整合。其余 P1/P2 附在相应子系统之后，先核对产品交互再移植。N 类在 ChatGPT/Gemini 不导入 Muse 账户、域名或推送服务；Omni 保留既有云端路由策略，仅对齐授权、过期和服务隔离检查。

## 三仓具体落点

|路径 / 证据|ChatGPT|Gemini|Omni|
|---|---|---|---|
|`core/NetworkWatcher.ets`|`:61` 为 80 ms；`:500` 用 `cellularValidationDueAt` 锚定已验证蜂窝首次事件，保留 `a1f2a2f`，没有同名等待函数|`:62` 为 80 ms；`:323` 等待签名是 `(expectedNetId, expectedNetworkKey, timeoutMs, settleMs)`，不是 Muse 的 `(timeout, abort)`；保留 `765e815` 首事件锚点|80 ms，未找到同名验证等待；先补注册、失效及当前网号校验，不能直接复制调用点|
|`core/ProxyManager.ets`|`:10478` 切网，`:10502` 清延迟；先保留 `3b57fd5` 的共享取消隔离、`12220c8` 的端口修复后刷新|`:10346` 切网，`:10354` 清延迟；`:7705` 已调用本仓验证函数；已有热重载能力探测，不叠加第二个|`:10119` 切网，`:10129` 清延迟；保留 `f557632` 备用去重、`f227ece` 有效模式和 `bca4466` 的网站证明|
|`core/MihomoCore.ets` / `core/ProxyProbeScheduler.ets`|`:277` 直接等待 `stopBarrier`；补有界等待，不解除原屏障。调度器 `:102/117/126` 分别取消备用、队列、在途|`:314` 由 `awaitBoundedStop` 包装，停止超时 6000 ms；另核对下一次启动是否仍互斥。调度器 `:251` 是 `cancelQueued(maxPriority)`|`:305/326` 为 `stopAsync/stopKernelAsync`；调度器 `:201/205/222/465` 分级取消、失效和终止，终止不能替代普通切网|
|`core/WebEgressGate.ets`、原生门|`:241` 已拒绝空代理键；重点核对 C++ `:1719/1725/1731` 的重设时限路径|`:246` 已拒绝空代理键；保留 `dd2bb52`、`9e8393b`，C++ `:1711` 已检查原截止，不反向覆盖|`:155` 的 `beginHandoff(stableIngressKey)` 另带入口键，`:214/218` 已校验；C++ `:1650/1660/1684` 检查重复暂停延长风险|
|Ability、协调器和 Web|`app/AppCoordinator.ets:6968`、`pages/Index.ets`、`app/WebHostBridge.ets`；下载在 `app/WebDownloadService.ets`，不能整搬 Muse 宿主|`app/GeminiCoordinator.ets:7173`、`web/GeminiWebHost.ets`、`web/WebOverlayNavigation.ets`；保留 Gemini 身份与前后台队列|`app/GeminiCoordinator.ets:7255`、`web/{GeminiWebHost,OmniWebDeck,OmniDeckState}.ets`；逐服务校验激活页和后台页，不能把 Muse 脚本注入另外两站|

三个目标的 `PIPELINED_SLOT0_MAX_WALL_MS` 均为 3200、`HANDOFF_RESERVE_DELAY_MS` 为 250、`HANDOFF_SETTLE_MS` 为 500；目标原生等待宏默认 12000，Muse 为 15000。它们不是同一层截止。Gemini 启动探测 8500、ChatGPT 引用 `CHAIN_PROBE_BUDGET_MS`（7500）、Omni 引用 `PROBE_TIMEOUT_MS`（6000）。不得用 Muse 的 50/75/25/200/1600 等常量全局替换这些值。三个目标在证明成功分支都已有 `recordMeasuredDelay(selected, measured)`，仍要检查 `measured` 的实际来源。

## 测试移植与执行

三仓均存在且已分叉的是 `tools/test-network-handoff.cjs` 和 `tools/test-handoff-proof-race.cjs`。优先在各自夹具中移植 `377f581` 的未结算保护、双探测和预检/提交区分，再按各仓假钟移植 `6d4291b` 的双读回、截止、过期样本及明确报告非代理连接时的拒绝逻辑。另三条 T0 没有同名文件：`a680f42` 的孤儿矩阵落入内核/启动测试，`f4df55f` 进入本地生命周期测试，`88d7da5` 进入探测覆盖和切网测试；不要复制依赖 Muse 模块、键或私有字段的整个夹具。

以下是**后续**在各目标干净、获准的独立工作树根目录执行的轻量回归入口。本轮仅核对其存在，不把未执行的目标测试列为通过。先检查脚本不会触发构建、安装或设备动作；退出码以外还须核对最后一条预期断言/汇总实际出现。

```powershell
$app = 'ChatGPT' # 或 Gemini、Omni
$extra = @{
  ChatGPT = 'handoff-speed-contract','final-lifecycle','wave8-background-keeper-races','chat-p0-probe-filter-cache'
  Gemini = 'online-handoff-deadline','cycle13-lifecycle-startup','wave9-background-keeper-races','gemini-handoff-fallback'
  Omni = 'handoff-proof-deadline','cycle13-lifecycle-startup','wave9-background-keeper-races','omni-3in1-core'
}
$common = 'network-direct-authorization','handoff-boot-supersession','handoff-probe-cancellation','manual-probe-coverage','network-handoff','handoff-proof-race'
foreach ($case in ($common + $extra[$app])) {
  node "tools/test-$case.cjs"
  if ($LASTEXITCODE -ne 0) { throw "$app failed: $case" }
}
```

每个目标按「旧实现失败或等效证据 → 最小改动 → 同用例通过 → 相邻回归 → 人工复核差异」记录结果。禁止从静态差异推断真实网络出口、设备冻结、平台授权或实际恢复速度。需要设备的验证另行授权。
