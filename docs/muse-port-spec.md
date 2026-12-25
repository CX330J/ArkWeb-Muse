# Muse → ChatGPT / Gemini / Omni：逐提交移植规格

Muse `fb5f496` 最近 30 条，89 条文件记录，57 个路径。目标 origin/main：ChatGPT `a1f2a2f` · Gemini `765e815` · Omni `a1b821c`。

**三仓均未改动。先复核快照，再做出口阻断和证明时限，最后迁移缓存与界面。** 派发单和行号对应固定产品树，不按历史顺序整批 cherry-pick。快照门控当前阻断，见[复测报告](muse-port-review.md)。本地追加单不计入产品最近 30 条。

## 最近 30 条派发单

每个编号按仓单独派发。A → B → C → D 依次合入，E/F 可在相关接口确定后实施，不能并行覆盖同一协调器。除 `entry/src/main/cpp/` 和 `tools/` 外，路径相对 `entry/src/main/ets/`；花括号表示同目录下逐个文件。目标列的行号对应上方固定提交。每项先加能失败的轻量用例，已有等效实现只补测试。`--recent --commit <SHA>` 给出该项每个源文件的目标路径及 blob，`A` 先找等效夹具，不直接新建。

|编号 / Muse 提交|文件与最小改动|交付给审核者的判据|
|---|---|---|
|A · P0 `825ff49` `9842291`|`entry/src/main/cpp/web_egress_gate.cpp` 的 `BlockWebEgressGate`、`proxy/core/{WebEgressGate,ProxyManager}.ets` 的暂停、恢复、`fail()`，以及下表各仓宿主。拆分 IME 与出口变更。|直连和有代理两种入口连续暂停都不延长首次截止；临界点仍阻断；空键、旧端口或旧代晚回调不放行；失败不立即递归评估；保留页只重载可重试的 GET。|
|B · P0 `3964509` `d9b2e87` `07364d7` `f36cd95` `572133b`|`proxy/core/{MihomoCore,ProxyManager,ProxyProbeScheduler,HandoffProofDeadline,AutoSwitchPolicy}.ets`；联查 `proxy/chain/{ChainModel,StickyHealthController}.ets`、`proxy/filter/ScreeningPipeline.ets`。只清理失去所有者的启动；完成回调不能抹掉新一轮。|启动、就绪、读链三个挂起点分别取消并模拟新所有者；旧停止超时后不得并发启动。`finish()` 在截止相等和二次晚调用时仍标过期。|
|C · P0 `6810dfc` `4538751` `037ad18`|`proxy/core/{NetworkWatcher,ProxyManager}.ets`、`proxy/filter/ScreeningPipeline.ets`。限定验证等待所属网号与代次；给备用 URL 留出实际可执行窗口；按网络保存已验证记录。|同代复用等待，新代失败后旧成功无效；两次控制器读回包围一次新请求；候选测速 45、证明 260 时只写 260，失败或晚到均不得记为成功。|
|D · P1 `50d1fee` `e95bdb1` `5a187d1` `fb5f496` `8fd5987`|`proxy/core/{MihomoCore,ProxyConstants,NetworkWatcher,ValidatedPoolCache,ProxyManager}.ets` 和各仓协调器。先把显示、排序、存活和授权分开，再评估收紧时限。泛型和并发测试随对应实现调整。|暖值 82 仍可见，活数 0；失败 0 不抹掉；实测 47 后活数 1、仍未授权。切换后同名不同来源不能继承。普通链式预算与切网备用预算分测。|
|E · P0/P1 `87c2174` `04372cf`|`entryability/EntryAbility.ets`、各仓协调器、`app/{CoordinatorHelpers,ProxyAutomationMapper,ProxyLifecycleQueue,ShellPanels}.ets`、`ui/advanced/{AdvancedProxyTabView,ChainedProxyCard,PoolTargetCard}.ets`、`ui/proxy/{NetworkAutomationCard,NodeExplorerView,ProxyTabView,ProxyUiModels}.ets`。|页面与 Ability 前后台交错只消费一次时长，用本仓键清零；销毁后不重启。手选抢占测速不取消无关请求，禁用项与实际可操作状态一致。|
|F · P1/P2 `6ebe456` `46a9b69` `423e67e` `ea7df52`|`proxy/config/ConfigBuilder.ets`、`ui/proxy/{NodeExplorerView,NodeListModel,SubscriptionSheet,SubscriptionSheetLogic}.ets` 和协调器。抽取完整身份匹配、清空筛选、粘贴重导入和延迟应用提示。|合法主机名含 channel 不误杀；纯公告过滤；筛选空集和空订阅入口不同；无 URL 的记录不发起刷新；缓存命中、同步排队、已应用分别显示。|
|T · 随 B/D `11ad59a` `5df4bb6`|源 `tools/test-wave7-a2-core.cjs`、`tools/test-pool-recovery.cjs`；目标先用 `tools/test-network-handoff.cjs` 和 `tools/test-manual-probe-coverage.cjs`。|保留恢复策略委托和真实备用探测；旧测试“跨网不显示”已被后续产品行为替代，应验证显示和存活分离。|
|M / X · 不重放 `53a0386` `6ca2100` `ac98924` `20ef458` `f81270d` `b43b64c` `c67a751`|前六条合并无相对全部父版本均变化的路径；最后一条是 Muse 仓库规则。|只审合并选择，不将 Muse 的 `AGENTS.md` 复制给目标仓。|

## 三仓优先落点

下表 `PM` = `entry/src/main/ets/proxy/core/ProxyManager.ets`，`Deadline` = 同目录 `HandoffProofDeadline.ets`。数字按 `git show <目标 SHA>:<路径>` 从 1 开始。**三仓的备用分支都已经调用独立证明，但 `measured` 在成功后仍取 `best.delay`**。不要只查 `recordMeasuredDelay` 是否存在；核对 `verified` 从产生、过期判断到最终写回的全过程。

|目标|A/B：出口与截止|C/D：证明与网络|E/F：页面与订阅|
|---|---|---|---|
|ChatGPT|原生 `:1719/1725/1731` 重设 `resumeBy`，先补重复暂停测试；`Deadline:47` 只关闭并清理。|`PM:7516` 进入切换，`:7639` 取候选值，`:7648` 写回；`:7866` 复核最终读回，`:6198/6272` 查共享请求和最低预算。保留现有取消隔离。|`entryability/EntryAbility.ets:366/427` → `app/AppCoordinator.ets:6968`，`:2088` 刷新；`ui/proxy/NodeExplorerView.ets:1715` 固定“显示全部节点”；`proxy/config/ConfigBuilder.ets:199` 核群组边界。|
|Gemini|原生 `:1711` 已保留首次截止，先跑负测，避免反向覆盖；`Deadline:48` 补重复结束。|`PM:7493/7602/7622` 改候选样本；保留 `recordVerifiedActiveRoute`，但将恢复预算限制在本轮余量；`:7837` 查终读，`:6076/6107` 查探测。|`entryability/EntryAbility.ets:431/462` → `app/GeminiCoordinator.ets:7173`，`:2200` 刷新；`ui/proxy/NodeExplorerView.ets:1590`、`proxy/config/ConfigBuilder.ets:207`。|
|Omni|原生 `:1843/1852/1862` 的通用暂停与 `:1868` 带键暂停分测，保留 `pausedIngressKey` 匹配；`Deadline:63` 补重复结束。|`PM:7686/7823/7835` 改候选样本；另查 `:7623/7660/7665`，`:7958` 查终读，`:6237/6287` 为 `probeDelay/probeDelayRaw`；保留 `:2745/2769` 的 Wi-Fi 预启动撤权次序。|`entryability/EntryAbility.ets:490/510` → `app/GeminiCoordinator.ets:7295`，`:2075` 刷新；`ui/proxy/NodeExplorerView.ets:1664`、`proxy/config/ConfigBuilder.ets:208`。三个服务分别验证。|

本地追加单（不属于上述 30 条）：`2c52c23` 为 `proxy/core/ProxyProbeScheduler.ets` 增加独立的 `HANDOFF_RESERVE`，在 PM 中仅允许不写缓存的切网备用探测使用短预算，并在 `writeRoute` 最后读回后再查截止。目标仓应先测本仓窗口与最低门槛的关系，不直接复制枚举值。用 `tools/test-muse-slow-chain-probes.cjs` 的真实调度器加 HTTP 替身重放：普通链式 1499/1500、备用 799/800、切网 25+1075、备用证明 699/700/701 ms。`e74b61d`、`54abd57`、`70e93a2` 是配套测试参考，不能代替目标仓回归。

### C/D 追加单：未发包候选的下一轮资格

`1f0c9a9`、`3d684a4`、`6280bfe` 只修正 Muse 的候选记账，不调整后台启动策略。备用请求登记后先排除；即使比较窗口已关闭，消费名单前已确认的未发包结果也须生效。名单限本批次、同一网络和代次，不等待悬空请求，不在消费后重启同一波。三仓的预算不足路径都可能返回 `STICKY_PROBE_OFFLINE`（`-2`），**不得把所有 `-2` 都改为未发包**。须以独立准入信息区分未发送、失败、取消及尚未结算。下列均为固定目标 `ProxyManager.ets` 的静态落点，未在目标运行。

|派发对象|检查准入 → 记录 → 后续筛选|必须保留的差异|
|---|---|---|
|ChatGPT|`:6228/6233/6256/6264` → `:7566/7635` → `:8876`|同时查排队前后与共享请求的剩余量，保留 `:7578` 对明确失败的区分。|
|Gemini|`:6097/6112/6118/6123` → `:7540/7598` → `:8722`|中转已请求不等于落地已测；检查 `:7551` 的全失败判断，不改变默认网首事件锚点。|
|Omni|`:6307/6309/6312` → `:7732/7819` → `:8753`|区分排队、实际执行与整轮预算；检查 `:7750`，分别回归三个服务，不合并身份。|

每仓交付假钟记录：启动时刻、预算、请求节点和 URL、排除名单、独立证明、终读缓存、对外样本、活动节点、授权和未释放请求数。Muse 慢链脚本仍输出 **20 条 PASS**，每组可含多个边界。按各仓实际预算推导下列时点：

- 准入：跨承载余量 800/799 ms 分别发包/跳过。前台同网 1500 ms 接管后，证明 399 ms 成功，400/401 ms 失败。跨承载 1700 ms、同网 1800 ms 才进入恢复时，101 ms 的迟到证明均须拒绝。
- 截止（`4effedb`、`19a5790`）：主证明与恢复证明共用 1800/1900 ms 硬截止。以终读前 1799/1899 ms 为起点，分别让终读或接受前能力查询耗时 0/1/2 ms。仅截止前可接受；恰到或超过截止不得切换活动节点、发布样本或授权。终读超时不得写 `realProbeWallMs`；若终读及时而后续查询超时，及时的内部缓存不能证明已接受。
- 同刻结算（`6280bfe`）：隐藏同网 1000 ms 启动备用，剩 500 ms。主证明两端点在 750/1500 ms 返回 504，两项备用也在 1500 ms 返回 `-3`。排空同刻回调后，首轮零备用请求，仅排除节点 0；下一轮节点 1、2 各测一次主 URL，再独立证明。对照主证明结束于 1501/1900 ms。
- 混合结算：前台备用 1 返回 `-3`，2 返回 `-2` 或失败 `-1`，3 已发但回调未完成。排除 `[0,2,3]`，下一轮主 URL 只测 1；主 URL 失败后允许使用不同的备用 URL。

## 范围和复现

分支交付范围按 `git diff --name-only fb5f496...HEAD` 统计：**20 个路径**，即 3 份 `docs/muse-port-*.md`、2 份 ArkTS（`ProxyManager.ets`、`ProxyProbeScheduler.ets`）、1 个 Python 工具和 14 个 Node 测试。以下历史矩阵和产品最近 30 条是两个固定视图，都不是分支改动文件清单。

历史视图依据 `docs/task-progress-2026-12-21.md` 的 O1–O4，以最后一组有记录的推广基准 `839b9e5071e91b84b95563f7523abaf88fa12558` 为左开边界。它不是四仓的 Git 共同祖先。右边界是 Muse 产品快照 `fb5f496` 加原五个测试提交，固定为 `88d7da505b91eafc2b9d9411274ffa6810fae7f9`；不递归比较本规格自身。历史记录只用来划范围，不据此推定任何功能已移植。

|目标|固定的本地 `refs/remotes/origin/main`（非实时远端）|工作区风险，未纳入 blob 比较|
|---|---|---|
|ChatGPT|`a1f2a2f13a3d423e0045095f8b959312b6a35e0e`|`AGENTS.md` 有改动|
|Gemini|`765e81558fd25f6aa3f32d528d849a976649cf1f`|`AGENTS.md`、`entry/build-profile.json5` 有改动|
|Omni|`a1b821c6336b8b3f78359a366d8d0207f11e3d60`|本地 `f227ece` 落后 165 条。此前发现协调器、会话隔离、构建配置和测试等未提交修改，不得基于旧工作区实施或覆盖本地内容。|

一审复跑时，Omni 跟踪引用从 `098aba4` 前进 16 条。新树的 `EntryAbility` 增加了前台预热代次，`NodeExplorerView` 为搜索和选择增加了序号，`GeminiWebHost` 为重载和初次重试增加了序号。复核 A、E、F 单时保留这些失效保护；旧行号不能直接套用。10 个目标测试入口和 `ProxyManager.ets` 的 blob 未变。

从 Muse 原工作树运行，使用 Python 3.11、Git 和本地三仓历史；默认兄弟仓根目录 `F:/xiangmu`，可用 `--repos-root` 指定。命令不下载、签出、启动应用或改写索引。所有视图均先核对跟踪引用；引用漂移时停止，不能把旧视图或单仓复算当作本次矩阵通过。

```powershell
python -B tools/muse_port_matrix.py
python -B tools/muse_port_matrix.py --recent
python -B tools/muse_port_matrix.py --self-test
python -B tools/muse_port_matrix.py --recent --index
python -B tools/muse_port_matrix.py --recent --commit e95bdb1 --ranges
python -B tools/muse_port_matrix.py --commit 04372cf
python -B tools/muse_port_matrix.py --commit e95bdb1 --ranges
python -B tools/muse_port_matrix.py --json | ConvertFrom-Json -Depth 12 | Where-Object priority -eq P0
```

**检查模式。** 默认汇总 279 条；`--recent` 只汇总 `git rev-list -30 fb5f496`（非 first-parent），以产品树为最终版，不混入 T0 或接续改动。两种模式都对全部 279 条做独立复算：把 `git log --raw -c --no-renames` 的记录与 `git rev-list --topo-order --reverse --parents` 的提交及有序父列表核对，再用 `git ls-tree -r -z` 读取包括左边界在内的 280 个版本。对每条记录从父、子树路径并集重建操作和有序父/子 blob ID，拒绝漏项、多项、重复或错配。还会比对[逐提交索引](muse-port-index.md)、三文档快照行与派发单覆盖。复算的是树中记录的对象 ID，不重新散列文件内容，不验证文件模式或行为等价。

**负测。** `--self-test` 在快照门控通过后执行完整检查，再核对 10 组非法参数的退出码、错误原因和空标准输出，以及 7/40 位有效前缀的一致性。在内存中逐项引入 14 组文档或目标树错配，另对最近 30 条以外的合并提交引入 6 组父序、路径或 blob 错配。每项须命中指定拒绝原因，原件仍能通过。10/14/6 为保留的用例结构，本次未越过门控，详见[审查记录](muse-port-review.md)。

**导出模式。** `--commit`、`--json`、`--index` 仅导出所选视图，不能代替检查模式。`--commit` 输出一条记录的所有源文件、操作、父 blob、提交后 blob、Muse 最终 blob 和三个目标路径及 blob。新增或删除用 Git 零值，当前缺失为 `null`。`--ranges` 还为同路径可比较的源代码列出 `[操作, 目标起, 目标止, Muse起, Muse止]`，从零起算、右端不含，按行忽略换行符；比较的是目标快照与 Muse **最终版**，不是单次提交补丁。`--json` 输出所选范围的明细。`--recent --commit` 只接受这 30 条中的唯一前缀。

所有模式先校验四仓本地 `refs/remotes/origin/main`；脚本不联网，派发前另用 `git ls-remote origin refs/heads/main` 复核各远端。引用变动即停；检查模式下目标本地 HEAD 不同仅提示，不能据此允许在旧工作区实施。单次原始差异另在 Muse 用 `git show --stat <SHA>`、`git diff <SHA>^ <SHA> -- <已审核源码路径>`，合并用 `git show --cc <SHA> -- <路径>`。不要对配置、二进制或凭据执行内容转储。

## 清单读法

索引按依赖在先的拓扑顺序，230 条非合并提交，49 条合并。共 902 个「提交 × 文件」记录（普通变更 892，组合差异 10），涉及 333 个不同路径。合并使用 Git combined diff，只列相对所有父版本都有变化的路径；这并不证明发生了冲突，也不覆盖只取某一父版本的决策。路径改名按删、增各一条列出。

- `P0` 31 条：阻断、所有权、回滚或数据安全，先做负向用例；`P1` 54 条：恢复、缓存、时序及配套 UI；`P2` 41 条：其余平台或体验适配。等级是审查优先级，不是漏洞断言。
- `T0` 5 条为原五组回归，先映射再随对应行为迁移；`T` 20 条为其他测试，按被测特性配套。`N` 29 条为通知相关单元，先做产品边界审核；`X` 50 条没有通用代码移植任务。`M` 40 条不重放；`MC` 9 条只核对组合差异。
- 每个目标列是该提交所有文件的状态集合。`S` 与 Muse 最终版同 blob，跳过文件复制；`E` 仅匹配中间版本，继续追后继；`B` 与某个父版本相同，具备对照起点；`D` 同路径内容分叉，逐函数移植；`A` 同名路径不存在，先查等效实现；`R` 已指定不同或多个承接文件，需改写；`Z` 在 Muse 最终版已消失，不复活也不据此删除目标文件；`X` 排除云端、包信息、二进制、规则或文档；`-` 无组合差异。缺文件不等于缺功能，同文件不等于上下游一致。
- 优先级基于风险清单与路径、主题分流；多主题提交按子功能拆开。`04b6692` 只取所需的代理和输入法片段，禁止一起带入推送；`7bc6547` 不搬 `.so`。ChatGPT/Gemini 的多个 `tools/mihomo/` 文件已与 Muse 同 blob，不能据此推定已安装内核相同。

## 实施队列与退出条件

以下为历史 279 条的背景队列；本次先按最近 30 条派发。下文 `.ets` 相对 `entry/src/main/ets/`，`core/` 简写仅指 `proxy/core/`。每批先用索引定位涉及的 **全部** 源文件，读目标的对应函数及调用者，在目标独立工作树中复现一条失败路径；已经等效的行为只补回归。以下顺序优先于索引顺序。每批按目标仓规则独立审核，任一失败留在该批，不靠修改产品门限使测试通过。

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
|`core/NetworkWatcher.ets`|`:61` 为 80 ms；`:500` 用 `cellularValidationDueAt` 锚定已验证蜂窝首次事件，保留 `a1f2a2f`，没有同名等待函数|`:62` 为 80 ms；`:323` 等待签名是 `(expectedNetId, expectedNetworkKey, timeoutMs, settleMs)`，不是 Muse 的 `(timeout, abort)`；保留 `765e815` 首事件锚点|`:70` 为 80 ms；`:123/506/538` 已有 onlineDueAt 首事件锚点，`:321` 有同步验证；没有同名异步等待，保留 `4d5fab9` 的去抖策略|
|`core/ProxyManager.ets`|`:10478` 切网，`:10502` 清延迟；先保留 `3b57fd5` 的共享取消隔离、`12220c8` 的端口修复后刷新|`:10346` 切网，`:10354` 清延迟；`:7705` 已调用本仓验证函数；已有热重载能力探测，不叠加第二个|`:10408` 切网，`:10418` 清延迟；保留 `098aba4` 的统一切网代次和 `f17f2bc` 的入口修复合并、确认时重新核权|
|`core/MihomoCore.ets` / `core/ProxyProbeScheduler.ets`|`:277` 直接等待 `stopBarrier`；补有界等待，不解除原屏障。调度器 `:102/117/126` 分别取消备用、队列、在途|`:314` 由 `awaitBoundedStop` 包装，停止超时 6000 ms；另核对下一次启动是否仍互斥。调度器 `:251` 是 `cancelQueued(maxPriority)`|`:327/357` 为 `stopAsync/stopKernelAsync`，`:521` 已有 `awaitBoundedStop`；调度器 `:201/205/222/465` 分级取消、失效和终止，终止不能替代普通切网|
|`core/WebEgressGate.ets`、原生门|`:241` 已拒绝空代理键；重点核对 C++ `:1719/1725/1731` 的重设时限路径|`:246` 已拒绝空代理键；保留 `dd2bb52`、`9e8393b`，C++ `:1711` 已检查原截止，不反向覆盖|`:203` 的 `beginHandoff(stableIngressKey)` 另带入口键，`:286/290` 已校验；C++ `:1843/1852/1862` 核对通用暂停|
|Ability、协调器和 Web|`app/AppCoordinator.ets:6968`、`pages/Index.ets`、`app/WebHostBridge.ets`；下载在 `app/WebDownloadService.ets`，不能整搬 Muse 宿主|`app/GeminiCoordinator.ets:7173`、`web/GeminiWebHost.ets`、`web/WebOverlayNavigation.ets`；保留 Gemini 身份与前后台队列|`app/GeminiCoordinator.ets:7295`、`web/{GeminiWebHost,OmniWebDeck,OmniDeckState}.ets`；逐服务校验激活页和后台页，不能把 Muse 脚本注入另外两站|

三个目标的 `PIPELINED_SLOT0_MAX_WALL_MS` 均为 3200、`HANDOFF_RESERVE_DELAY_MS` 为 250、`HANDOFF_SETTLE_MS` 为 500；目标原生等待宏默认 12000，Muse 为 15000。它们不是同一层截止。Gemini 启动探测 8500、ChatGPT 引用 `CHAIN_PROBE_BUDGET_MS`（7500）、Omni 引用 `PROBE_TIMEOUT_MS`（6000）。不得用 Muse 的 50/75/25/200/1600 等常量全局替换这些值。三个目标在证明成功分支都已有 `recordMeasuredDelay(selected, measured)`，但上述备用路径没有把 `verified` 回填到 `measured`。

## 测试移植与执行

### 五组 T0 派发对照

表内名称均为 `tools/test-<名称>.cjs`。A/D 状态指三个固定目标树中的同名路径，不是派发单编号。每仓先补 `network-handoff` 结算保护，再改依赖它的夹具。标为 A 的项目先扩展目标测试，已有入口不足时新增本仓夹具；不要复制 Muse 私有键或模块。

|Muse 提交 / 测试|各仓承接位置|必须能检出的回退|
|---|---|---|
|`a680f42` `wave9-c1-audit-fixes`|A · B 单：从 `handoff-boot-supersession` 的内核替身扩展到标准/链式备用池。|启动、就绪、读链三阶段各测无接管和不同接管者；等待上限不得释放原停止屏障。|
|`377f581` `network-handoff`|D · B/C 单：改各仓同名夹具，分别结算在用和候选请求；按当地去抖及重试时钟断言。|遗漏任一必需回调不得静默退出 0；预检 405 不等于提交成功，旧代重试不得启动。|
|`f4df55f` `ability-lifecycle`|A · E 单：ChatGPT `final-lifecycle`，Gemini/Omni `cycle13-lifecycle-startup` 仅作为相邻回归；另接各仓 EntryAbility 和协调器的页面回调。|数字时长与前台布尔键分开；混合回调和纯页面恢复均只消费一次，销毁后不再触发恢复。|
|`6d4291b` `handoff-proof-race`|D · C 单：各仓同名夹具；另给本仓真实探测调度器接 HTTP 替身，复核本地追加单。|双读回夹住独立证明，拒绝缓存、复用、明确非代理及恰好到期的结果；不能用候选延迟或只被调用的替身证明成功。|
|`88d7da5` `wave8-b1-edge-fixes`|A · C/D 单：在 `manual-probe-coverage` 和 `network-handoff` 分别覆盖样本与默认网代次。|暖值不计存活，失败 0 保留；同代复用、旧代迟到成功不能覆盖新代失败或授权出口。|

矩阵的默认检查和 `--recent` 从历史 T0 的实际提交路径提取五组名称，核对本表、[报告](muse-port-review.md)的提交/测试对照与 `$focus` 顺序，并从目标树检查下列每仓 6+4 个入口互异且存在。检查对象是固定快照，不会运行 Markdown 里的命令；测试终止标记和行为仍需执行者验收。

以下是**后续**在各目标干净、获准的独立工作树根目录执行的轻量回归入口。目标入口存在性来自原固定树核验，不代表当前版本；未执行目标测试。先检查脚本不会触发构建、安装或设备动作；退出码以外还须核对最后一条预期断言/汇总实际出现。

```powershell
$app = 'ChatGPT' # 或 Gemini、Omni
$extra = @{
  ChatGPT = 'handoff-speed-contract','final-lifecycle','wave8-background-keeper-races','chat-p0-probe-filter-cache'
  Gemini = 'online-handoff-deadline','cycle13-lifecycle-startup','wave9-background-keeper-races','gemini-handoff-fallback'
  Omni = 'handoff-proof-deadline','cycle13-lifecycle-startup','wave9-background-keeper-races','omni-3in1-core'
}
$common = 'network-direct-authorization','handoff-boot-supersession','handoff-probe-cancellation','manual-probe-coverage','network-handoff','handoff-proof-race'
foreach ($case in ($common + $extra[$app])) {
  $lines = @(node "tools/test-$case.cjs")
  if ($LASTEXITCODE -ne 0 -or !$lines.Count) { throw "$app failed: $case" }
  if ($case -eq 'network-handoff' -and $lines[-1] -notmatch '^Network handoff: [1-9]\d* behavior tests passed\.$') { throw $case }
  if ($case -eq 'handoff-proof-race' -and $lines[-1] -ne 'PASS returning to the foreground expedites a pending background comparison once') { throw $case }
  "$case : $($lines[-1])"
}
```

每个目标按「旧实现失败或等效证据 → 最小改动 → 同用例通过 → 相邻回归 → 人工复核差异」记录结果。禁止从静态差异推断真实网络出口、设备冻结、平台授权或实际恢复速度。需要设备的验证另行授权。
