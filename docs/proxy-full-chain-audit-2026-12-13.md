# ArkWeb 三应用代理与网页恢复审计

2026 年 12 月 13 日。核对的本地 main 基线为 Muse 3d335cc3fcdf、ChatGPT 111e5d42e729、Gemini fef25a198c6d。只读审计源码，新增文件仅为本报告和[离线回放脚本](F:/xiangmu/ArkWeb-Muse/.codex-work/phone_20261213/proxy-audit-offline.cjs)。没有访问远端、安装软件或操作设备。文中每个源码链接指向绝对路径的首个证据行，标签内的其他数字为同一文件的补充行号。

三个目标目前无法同时验收。正常切网会主动终止已有隧道，旧网络迟到事件会重复中断。三仓均能在离线回放中出现代理重试成功但网页仍被阻断、外层出口选择失败却报告选优成功等状态。Gemini 在明确开启代理却加载失败时把意图改回直连。没有真机出口观测，不能据此断言运行时已泄漏 IP，也不能证明从未直连。

**证据分级**　“回放”指运行仓库 ArkTS 逻辑，替换系统、内核、HTTP、计时器等边界，个别用例直接驱动内部方法。“静态”指可按代码复核的条件分支。“待实测”指回调顺序、时间或端到端结果尚缺设备证据。P0 优先修复保护意图和验证提交，P1 修复会话中断、卡死及错误状态，P2 修复可恢复的性能、数据和诊断问题。

## 三项目标和验收指标

|目标|现状与约束|分方向验收|
|---|---|---|
|不断连|保留 DOM、保住传输连接、保住服务端会话是三个层次。当前切网关闭传输连接。手机离开原承载、地址改变时，不能假设普通 TCP 连接可跨网迁移。|分 Wi-Fi 到移动、移动到 Wi-Fi，统计每次切换的原连接存活率、额外关闭次数、HTTP/2 连接及流结束、WebSocket 关闭和重新订阅、SSE 最后事件序号与缺口、回复缺失和重复、草稿与滚动位置、无操作整页重载次数。迟到非默认网事件导致的额外中断应为 0。|
|不泄漏|直连路由绑定网络只能限制承载，访问目标仍可见该出口。严格模式必须对两个方向、所有 SSID、未知网络和恢复分支一致约束。|在获得授权的受控环境下按请求关联代理出口观测与本地路由事件。未经批准直达目标的请求、旧证明批准新路由的次数均须为 0。覆盖 DNS、IPv4/IPv6、网页、媒体、流式连接及实际启用的其他传输。日志仅留匿名事件序号、布尔判定和耗时。|
|迅速|去抖、辨认网络、等控制接口、选路、内核重启、首包是独立阶段。不能用单个节点的延迟代表恢复所需时间。|每一方向分别记录默认网络变更、阻断、新网络可用、策略稳定、出口确认、接纳新连接、首字节、首个继续显示的回复片段。报告中位数、P95、最慢值和失败率。把无网时长与可用后恢复耗时分开。达到零误放行和零重复发送后，再比较基线变化。|

**保留连接的条件**　若事件对应非默认网络，原批准网络及路由仍一致，可忽略无关事件。若新旧网络短时并存，只有已建立的代理隧道可证明仍由同一获准出口承载、未切换账户或策略、原路径仍可用时，才考虑让旧流限时完成，同时冻结新建请求直至新路由验证。当前原生层按全局代际管理所有套接字，缺少逐连接的上游归属和独立排空能力。HTTP/2 旧连接还可承载新流，透传层无法只凭套接字可靠区分新旧流。若不能证明新流同样满足约束，必须关闭。旧网物理中断、原路由直连、核心重置、策略不符或归属不明时应先阻断。保留显示的对话，连接恢复后由应用协议或服务端支持的事件游标续接，缺少游标时按会话重新对账，禁止自动重发不确定是否已提交的对话请求。仅调用 setNetworkAvailable(true) 不能保证服务端续接。

## 优先修复的状态与路由问题

### 01 · P0 · Gemini 开启代理失败后恢复直连意图（静态）

用户点开启后，加载返回空或失败时，协调器同时写入 proxyRequired=false 和 manualDirectIntent=true，随后重新计算网页门控。判断没有限定模拟器。若本地入口和批准的网络都可用，将走直连路径。另一个自动获取分支只更新提示，文案也称保持直连，操作含义不同。

应保留用户开启代理的意图，失败显示阻断和可操作的重试。严格模式禁止自动生成直连意图。分别模拟缺少内核、加载异常、临时失败后成功，检查意图、提示和路由一致，包括此前正在直连的情况。

[Gemini · GeminiCoordinator.ets 3654、3682、3684、3685、3687、4742](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/app/GeminiCoordinator.ets:3654)
[Gemini · ProxyRecoveryPolicy.ets 57、65、69](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/ProxyRecoveryPolicy.ets:57)
[Gemini · WebEgressGate.ets 121、125、134](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/WebEgressGate.ets:121)

### 02 · P0 · 三仓验证完成时未重新核对默认网络（回放，设备时序待测）

切网验证前检查默认网络 ID，等待出口验证后只检查事件代际、生命周期和 settled。若系统已切换而通知尚未送达，回放得到旧 ID 与当前 ID 不同、pending=false、ready=true。另一个回放模拟后台错过通知，前台执行 KEEP，未重新验证就保留旧 verified 并更新批准 ID。前台先刷新门控再执行存活检查，自动化关闭时也没有统一的网络对账。networkKey 对移动网统一取值，同名 Wi-Fi 也可能复用，探测上下文只比较该键时不足以区分代际。

将默认网络 ID、承载、策略、配置版本、内核代际与选中出口绑定为一次验证的身份。前台、首次安装监听后、每次异步结果提交前核对真实默认网络，变化时关闸并重排最新评估。回归同名 Wi-Fi、移动网络 ID 变化、后台丢事件、验证即将完成时换网。该回放证明状态过期，未证明有真实直达请求。

[Muse · ProxyManager.ets 8327、8355、8363、8379、8384、8399、8186](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/core/ProxyManager.ets:8327)　[ChatGPT · ProxyManager.ets 8373、8400、8408、8424、8429、8444、8231](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/core/ProxyManager.ets:8373)　[Gemini · ProxyManager.ets 8305、8329、8337、8353、8358、8373、8163](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/ProxyManager.ets:8305)
[Muse · AppCoordinator.ets 6831、6833、6845、6861](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/app/AppCoordinator.ets:6831)　[ChatGPT · AppCoordinator.ets 6467、6469、6487、6503](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/app/AppCoordinator.ets:6467)　[Gemini · GeminiCoordinator.ets 6568、6570、6588、6604](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/app/GeminiCoordinator.ets:6568)
[Muse · NetworkAutoRuleEngine.ets 217、220、223](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/core/NetworkAutoRuleEngine.ets:217)　[ChatGPT · NetworkAutoRuleEngine.ets 217、220、223](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/core/NetworkAutoRuleEngine.ets:217)　[Gemini · NetworkAutoRuleEngine.ets 217、220、223](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/NetworkAutoRuleEngine.ets:217)

### 03 · P0 · 三仓双层选择只检查第一项结果（回放）

链式自动选优并发提交候选组叶子和外层出口组，结果只检查索引 0。回放让第一项成功、第二项拒绝，方法返回成功并报告新节点。常规入口随后可设置 verified。记忆路由启动检查了全部返回值，普通竞速和后台切换没有同等校验。若外层本已指向正确组仍可工作，故不能断言每次拒绝都实际换错出口。

统一核对两项写入，并从实际出口逐级回读到叶子，再通过网页实际使用的入口完成轻量验证。部分成功时仅保留可复核的旧路径，否则阻断。覆盖两项分别失败、返回成功但回读不一致、外层已正确、叶子可测但实际入口不可用。

[Muse · ProxyManager.ets 7221、7228、7235、6173、6433、7731](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/core/ProxyManager.ets:7221)　[ChatGPT · ProxyManager.ets 7263、7270、7277、6215、6475、7776](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/core/ProxyManager.ets:7263)　[Gemini · ProxyManager.ets 7198、7205、7212、6133、6393、7708](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/ProxyManager.ets:7198)

### 04 · P0 · 三仓热加载缺乏统一提交和回退语义（回放及静态）

buildActiveConfig 在控制接口接受前就更新策略和池上下文，候选文件以 rename 替换正式配置。控制接口明确拒绝时运行内核可能仍持有旧池，磁盘已写入新候选。超时则无法仅凭请求失败确定内核状态。控制接口接受后，若原叶子仍在但重选被拒或回读不符，代码仅告警，最后仍可返回 true。回放确认重选拒绝时返回 true 且 verified=true。若叶子已消失且重选失败，返回 false 的同时新配置可能已经生效，补池日志却称保留旧池。定时更新和手动重建分别使用不同回退方式。

把候选和已验证配置分开。核对代际、当前选择、完整路由和实际入口后才提交文件与内存。区分明确拒绝、结果未知、已应用但验证失败，在不确定期间冻结新建连接。使用虚拟文件及控制接口覆盖拒绝、超时但已应用、回读失败、叶子消失、并发停机。这里只模拟了重选拒绝，未对真实配置文件写入。

[Muse · ProxyManager.ets 5705、5746、5809、4896、4898、8094、8124、8128、8141、8158](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/core/ProxyManager.ets:5705)　[ChatGPT · ProxyManager.ets 5738、5785、5851、4916、4918、8139、8169、8173、8186、8203](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/core/ProxyManager.ets:5738)　[Gemini · ProxyManager.ets 5671、5712、5775、4868、4870、8071、8101、8105、8118、8135](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/ProxyManager.ets:5671)

### 05 · P1 · 三仓切网后手动重试成功，网页仍被挡住（回放）

新网络验证失败时保留屏障是合理的，但评估已清掉 pendingAutomationEval。自动化关闭时，重试直接走 enable。成功仅写 verified 和验证代际，没有重新执行唯一会清 networkTransitionPending 的收尾。回放模拟内核重新验证成功，所得 ok=true、verified=true、pending=true、ready=false。处于 RUNNING 后继续点击也可能因 shouldFallbackEnableOnRetry 直接跳过。

成功后统一执行当前网络提交，若身份变化则重新评估，禁止简单清掉屏障。覆盖自动化关闭、KEEP、切网失败后重试、重试途中再次切换和连续点击，要求每个最新有效成功只触发一次恢复。

[Muse · ProxyManager.ets 8338、8389、8399、6175、2700](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/core/ProxyManager.ets:8338)　[ChatGPT · ProxyManager.ets 8384、8434、8444、6217、2705](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/core/ProxyManager.ets:8384)　[Gemini · ProxyManager.ets 8313、8363、8373、6135、2693](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/ProxyManager.ets:8313)
[Muse · AppCoordinator.ets 2436、2446、2458](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/app/AppCoordinator.ets:2436)　[ChatGPT · AppCoordinator.ets 2463、2473、2485](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/app/AppCoordinator.ets:2463)　[Gemini · GeminiCoordinator.ets 2518、2537、2549](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/app/GeminiCoordinator.ets:2518)
[Muse · ProxyRecoveryPolicy.ets 57、69](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/core/ProxyRecoveryPolicy.ets:57)　[ChatGPT · ProxyRecoveryPolicy.ets 57、69](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/core/ProxyRecoveryPolicy.ets:57)　[Gemini · ProxyRecoveryPolicy.ets 57、69](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/ProxyRecoveryPolicy.ets:57)
[Muse · CoordinatorHelpers.ets 401](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/app/CoordinatorHelpers.ets:401)　[ChatGPT · CoordinatorHelpers.ets 401](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/app/CoordinatorHelpers.ets:401)　[Gemini · CoordinatorHelpers.ets 401](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/app/CoordinatorHelpers.ets:401)

### 06 · P1 · 三仓每次切网主动关闭现有传输（静态，属于现行保护策略）

beginHandoff 无条件调用 native block。原生 BlockLocked 递增代际、shutdown 所有已登记套接字，并清理尚未接纳的连接。HANDOFF_WAIT_MS=12000 只供切换过程中随后接纳的新客户端等待。原有 HTTP/2、WebSocket、SSE 共用该转发层时均会丢失传输，保留网页只能避免立即重建页面。原生入口最多接纳 64 个客户端，切换时排队上限与超时也可能影响恢复。应用内的非紧急主动选优与网络切换是两种不同机制，前者已有保留连接的设计。

先修无关事件，再实现有条件的旧流排空。无法证明旧路由仍符合严格策略时优先阻断。双向分别测试短期双网共存、旧网立即失效、新路由验证超过等待窗口和多路流并发。统计旧流存活、新请求排队超时和是否需要用户操作。

[Muse · ProxyManager.ets 2547、2551](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/core/ProxyManager.ets:2547)　[ChatGPT · ProxyManager.ets 2555、2559](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/core/ProxyManager.ets:2555)　[Gemini · ProxyManager.ets 2547、2551](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/ProxyManager.ets:2547)
[Muse · WebEgressGate.ets 107、112](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/core/WebEgressGate.ets:107)　[ChatGPT · WebEgressGate.ets 107、112](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/core/WebEgressGate.ets:107)　[Gemini · WebEgressGate.ets 107、112](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/WebEgressGate.ets:107)
[Muse · web_egress_gate.cpp 27、30、398、427、488、510、520、570](F:/xiangmu/ArkWeb-Muse/entry/src/main/cpp/web_egress_gate.cpp:27)　[ChatGPT · web_egress_gate.cpp 27、30、398、427、488、510、520、570](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/cpp/web_egress_gate.cpp:27)　[Gemini · web_egress_gate.cpp 27、30、398、427、488、510、520、570](F:/xiangmu/ArkWeb-Gemini/entry/src/main/cpp/web_egress_gate.cpp:27)
[Muse · ProxyRecoveryPolicy.ets 96](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/core/ProxyRecoveryPolicy.ets:96)　[ChatGPT · ProxyRecoveryPolicy.ets 96](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/core/ProxyRecoveryPolicy.ets:96)　[Gemini · ProxyRecoveryPolicy.ets 96](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/ProxyRecoveryPolicy.ets:96)

### 07 · P1 · 三仓迟到的旧网事件和旧监听实例重复切断新路径（回放）

netLost 不检查事件携带的 handle，netUnavailable 与 Wi-Fi 断开同样强制进入屏障。首次变更稳定发布后 transitionPending 重置，迟到的旧网络丢失会再次执行切断。双向回放均为一次正常 block 加一次额外 block。另一个用例在 stop 后重建监听，再送达旧注册的回调，也触发了一次新屏障。去抖无法撤销已发生的关闭。连续能力变更还会反复重置计时器，单次 SSID 重试的上限不等于整个事件风暴的时限。

注册时捕获监听代际，丢弃已注销来源。比较受影响 handle、当前默认网和批准网，只有能确认完全无关时才忽略。状态不明时保留屏障。稳定窗口增加最长等待和重新采样，不能超时放行。覆盖旧 lost 早到、迟到、重复、无 handle、先断后连、关闭后重建、持续元数据更新。

[Muse · NetworkWatcher.ets 107、114、117、151、229、235、253、317、348、485](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/core/NetworkWatcher.ets:107)　[ChatGPT · NetworkWatcher.ets 107、114、117、151、229、235、253、317、348、485](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/core/NetworkWatcher.ets:107)　[Gemini · NetworkWatcher.ets 107、114、117、151、229、235、253、317、348、485](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/NetworkWatcher.ets:107)

### 08 · P1 · Muse 和 ChatGPT 旧启动复核覆盖手选（回放）

记忆路由首探正值后开始后台任务，350 ms 后对同一路由再测。后台只检查生命周期与 RUNNING，手选不会改变生命周期。回放通过真实 tryPipelinedRememberedBoot 入口，第二次探测待决时手选成功，随后旧结果把快照改回原节点。后台成功分支未重新提交选择，此时显示与内核可分离。慢成功超过墙钟门槛也按降级处理并启动另一次竞速，可能引发首航切路。Gemini 在首次正值且墙钟满足门槛时复用同一结果，回放仅一次探测、未覆盖手选。

后台任务携带选择版本、网络和配置身份，任何新意图都让旧任务失效。可复用刚完成且满足同一质量条件的首探，后续巡检由统一调度接管。覆盖旧成功、旧失败、第二次探测中手选、切网和禁用。

[Muse · ProxyManager.ets 6438、6462、6544、6557、6592、7242](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/core/ProxyManager.ets:6438)　[ChatGPT · ProxyManager.ets 6480、6504、6586、6599、6634、7284](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/core/ProxyManager.ets:6480)　[Gemini · ProxyManager.ets 6399、6404、6433、6506、6521](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/ProxyManager.ets:6399)

### 09 · P1 · 三仓后台巡检可在停机后发布 RUNNING（回放）

stickyTick 在外层等待结束后才检查生命周期，stickySwitch 已经在多次异步操作后更新快照并发布。模拟等待探测时切换到下一代 IDLE，迟到结果会重新发布 RUNNING。isBusy 只看 busy 和 autoSelecting，不能阻止该交错。外层检查无法撤销已经发出的事件。热加载同步读取活动叶子也会修改共享快照，需一起核对。

将代际传入内部切换和同步读取，写控制器、写快照、持久化、发布之前均复核。停机时先取消该代所有待决操作。覆盖切换中禁用、重启、销毁、进入待机测速后旧结果返回，断言不会复活旧状态。

[Muse · ProxyManager.ets 7651、7657、7713、7755、7756、6724](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/core/ProxyManager.ets:7651)　[ChatGPT · ProxyManager.ets 7696、7702、7758、7800、7801、6766](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/core/ProxyManager.ets:7696)　[Gemini · ProxyManager.ets 7628、7634、7690、7732、7733、6701](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/ProxyManager.ets:7628)

### 10 · P1 · 三仓选路失败沿用旧验证与旧延迟（回放）

标准手选先写选择，后测失败仍保存新节点、延迟归零、清错误、发布成功。链式池内手选也只有 preferredSelection 非空时才预检。巡检切换后探测失败则尝试历史正延迟并再写入测量缓存。回放中标准手选失败仍返回成功且 verified=true，巡检新探测失败时用合成历史 90 ms 发布成功。故障转移耗尽也只写错误并保留 RUNNING。缓存用作候选排序合理，不能用作刚刚成功的证明。

把内核存活、已选路由、近期可达和网页加载拆开。手选尽量先测，再提交并回读。对新鲜失败记录失败或未知，保留历史时间，禁止把旧正值写成新样本。覆盖失败、离线哨兵、全部备选耗尽、原节点仍能工作、新选择已生效但探测不可用。

[Muse · ProxyManager.ets 3509、3514、3548、3631、3639、3670、7744、7754、7885](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/core/ProxyManager.ets:3509)　[ChatGPT · ProxyManager.ets 3532、3537、3571、3654、3662、3693、7789、7799、7930](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/core/ProxyManager.ets:3532)　[Gemini · ProxyManager.ets 3484、3489、3523、3606、3614、3645、7721、7731、7862](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/ProxyManager.ets:3484)

### 11 · P1 · 三仓胶囊、面板与网页状态投影不同（静态）

切网会保留内核运行状态，同时将 verified 清为 false 并设网络切换中。边缘胶囊的环色只看运行状态和模式。中枢在延迟为零时写已连接，否则仍可能展示旧延迟。代理页仅显示运行中。网页门控另查切网和验证状态。主文档失败也不一定代表代理整体离线，因此不能把所有站点错误直接改成代理异常。

共享一份视图模型，明确显示切换中、验证中、已阻断、代理可用但网页加载失败等状态。旧延迟标为历史或隐藏。针对四种状态同时断言胶囊、面板、网页遮罩和可执行重试动作。

[Muse · Index.ets 490](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/pages/Index.ets:490)　[ChatGPT · Index.ets 3123](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/pages/Index.ets:3123)　[Gemini · Index.ets 465](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/pages/Index.ets:465)
[Muse · EdgeControlPill.ets 448、854](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/ui/shell/EdgeControlPill.ets:448)　[ChatGPT · EdgeControlPill.ets 448、854](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/ui/shell/EdgeControlPill.ets:448)　[Gemini · EdgeControlPill.ets 448、854](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/ui/shell/EdgeControlPill.ets:448)
[Muse · ControlHubSheet.ets 399、419](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/ui/hub/ControlHubSheet.ets:399)　[ChatGPT · ControlHubSheet.ets 399、419](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/ui/hub/ControlHubSheet.ets:399)　[Gemini · ControlHubSheet.ets 399、419](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/ui/hub/ControlHubSheet.ets:399)
[Muse · ProxyTabView.ets 174](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/ui/proxy/ProxyTabView.ets:174)　[ChatGPT · ProxyTabView.ets 174](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/ui/proxy/ProxyTabView.ets:174)　[Gemini · ProxyTabView.ets 174](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/ui/proxy/ProxyTabView.ets:174)
[Muse · ProxyRecoveryPolicy.ets 57、69](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/core/ProxyRecoveryPolicy.ets:57)　[ChatGPT · ProxyRecoveryPolicy.ets 57、69](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/core/ProxyRecoveryPolicy.ets:57)　[Gemini · ProxyRecoveryPolicy.ets 57、69](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/ProxyRecoveryPolicy.ets:57)

### 12 · P1 · Muse 和 Gemini 本地错误页被当作首载成功（静态）

主文档错误后清空导航状态并载入本地错误页。onPageEnd 只排除空白页和不匹配的 HTTP 页面，本地页也会写 firstLoadCompleted、调用成功恢复逻辑并安排预热。此后即便收到新切路 tick，也会因首载已结束而跳过。错误页没有目标地址，无历史时只能刷新自身，有历史时后退也可能回到上一个会话。ChatGPT 的本地页带有重试目标，行为不同。

保留受信任的失败主文档目标和导航身份。本地页只完成错误展示，不计业务加载成功。验证恢复后最多自动重试一次幂等首航，手动按钮由宿主再次核对门控。覆盖无历史、有旧会话历史、切路早于或晚于本地页完成。

[Muse · MuseWebHost.ets 1712、1732、2103、2119、2120、1045](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/web/MuseWebHost.ets:1712)　[Gemini · GeminiWebHost.ets 1761、1781、2160、2175、2176、1061](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/web/GeminiWebHost.ets:1761)
[Muse · web_error.html 133、138、141、144](F:/xiangmu/ArkWeb-Muse/entry/src/main/resources/rawfile/web_error.html:133)　[ChatGPT · web_error.html 99](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/resources/rawfile/web_error.html:99)　[Gemini · web_error.html 134、139、142、145](F:/xiangmu/ArkWeb-Gemini/entry/src/main/resources/rawfile/web_error.html:134)

### 13 · P1 · 同 URL 旧错误缺少请求身份（回放，现场因果待测）

三仓回调读取的是收到错误时的 gate 代际。旧请求和新请求目标相同时，旧回调没有携带原请求的代际，回放可被接受。Muse 和 Gemini 在切路 tick 中 stop 后立即重新派发，同 URL 旧回调可能替换新页面。该时序与提供的 -100 相容，但也可能是新请求真实失败。既不能确定根因，也不能归咎于更晚发生的补池。Gemini 正常记忆启动路径通常不产生第二次探测。

优先使用可关联的导航身份。平台无法关联时，取消后处于替换期的同址错误先暂存，核对后续主文档开始、提交、首绘和超时再决定，不能全局忽略 -100。仅增加一个在回调时读取的全局计数器无法识别旧请求。验证同址旧错误早到、晚到、新请求自身失败及异址跳转。

[Muse · HandoffNavigation.ets 15、35](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/web/HandoffNavigation.ets:15)　[ChatGPT · HandoffNavigation.ets 15、30](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/web/HandoffNavigation.ets:15)　[Gemini · HandoffNavigation.ets 15、30](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/web/HandoffNavigation.ets:15)
[Muse · MuseWebHost.ets 1045、1054、1059、1093、1716、1718](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/web/MuseWebHost.ets:1045)　[ChatGPT · Index.ets 959、1004、1006、3040](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/pages/Index.ets:959)　[Gemini · GeminiWebHost.ets 1061、1070、1075、1223、1765、1767](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/web/GeminiWebHost.ets:1061)

### 14 · P1 · ChatGPT 未绘制首航在重开后可能错失恢复（静态，时序待测）

关闸时没有已呈现内容的分支只写日志。设置重载标记依赖后续错误回调，但取消类错误提前返回。如果错误直到开闸后才到，设置的重载标记要等下次开闸才消费。载入本地错误页又会主动清空该标记。管理器发出切路 tick，当前 Index 不消费它。于是未完成首航可能卡在空白、错误页或过期请求上。网关暂存的新连接成功时不应无条件重载。

关闸时保存未提交首航的目标和身份，重开后等待其明确提交或在有限窗口内重试，迟到错误也能触发当前恢复。已有内容时只恢复缺失请求。覆盖无错误、只收到取消、开闸前后才报错以及暂存连接获批后自然成功。

[ChatGPT · Index.ets 860、880、889、901、923、1017、2134、2137、2665、3034、3041](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/pages/Index.ets:860)
[ChatGPT · ProxyManager.ets 6675、7286](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/core/ProxyManager.ets:6675)
[ChatGPT · AppCoordinator.ets 841](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/app/AppCoordinator.ets:841)

### 15 · P1 · 三仓首次导航派发异常后未撤销已启动标记（静态）

主页面调用控制器前就记录已开始。Muse 的派发返回 false 但首次加载调用方未处理，Gemini 和 ChatGPT 的派发异常直接返回。若控制器抛错且没有后续页面回调，正常首航入口会认为已经处理，用户可能停在空白或加载中。该结论针对主首航，通知路径另有处理。

让派发返回成功标志，仅成功后提交已启动状态。同步失败回退待处理目标，控制器就绪后限次重试。对三仓注入一次 loadUrl 抛错且不发任何回调，断言最终只产生一次成功导航。

[Muse · MuseWebHost.ets 1212、1215、1223、1230、1339](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/web/MuseWebHost.ets:1212)　[ChatGPT · Index.ets 1099、1101、1104、1412、1421、1455](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/pages/Index.ets:1099)　[Gemini · GeminiWebHost.ets 1343、1346、1354、1360、1406](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/web/GeminiWebHost.ets:1343)

### 16 · P1 · 应用销毁后任务仍能推进（回放）

Gemini 的自动化任务读取配置期间应用销毁，返回启用策略后仍进入一次模拟 startCore。其 shutdown 将 poolTasksStopped 置真，但评估、enable 和 startCore 入口缺少相应拦截。另两仓同一回放为零次。实际内核能否成功启动仍需设备测试。Muse 队列则在等待空闲期间被销毁后仍执行一次 executor，另两仓在等待后复核 disposed。多数协调器执行器另有防护，这一例证明队列契约不一致，不代表所有任务都会修改状态。

Gemini 应在等待返回和任何启动、保存之前重查销毁与代际。Muse 补齐等待后处置判断。再测销毁后快速创建新实例、旧任务晚到、读配置中销毁、内核启动中销毁，要求旧实例不能影响新实例。

[Muse · ProxyManager.ets 2577、2730、5883、8411](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/core/ProxyManager.ets:2577)　[ChatGPT · ProxyManager.ets 2586、2735、5925、8454](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/core/ProxyManager.ets:2586)　[Gemini · ProxyManager.ets 2578、2585、2722、2775、5848、8381、8415](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/ProxyManager.ets:2578)
[Muse · ProxyLifecycleQueue.ets 283、351、361](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/app/ProxyLifecycleQueue.ets:283)　[ChatGPT · ProxyLifecycleQueue.ets 283、351、352](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/app/ProxyLifecycleQueue.ets:283)　[Gemini · ProxyLifecycleQueue.ets 283、351、352](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/app/ProxyLifecycleQueue.ets:283)

### 17 · P1 · 三仓同标签候选会跨提供方匹配（回放）

有明确提供方的目标缺席时，选择函数最后仍按标签取第一个其他来源成员。回放中只给另一个提供方的同名合成项，结果选中了它。元数据索引又按标签覆盖为最后一项，可能让展示、缓存或共享主机判断指向另一项。该问题没有证明退成直连。后台主动优化排除相同前置主机属于现有策略，与此错配不同。

有来源身份时只允许精确匹配，缺失则走补池或返回不可用。历史无来源数据只在唯一匹配时迁移。用两个来源、同名不同参数、相同服务器不同端口及顺序倒置测试，检查选择、测量与持久化归属。

[Muse · ProxyManager.ets 1552、1585、1605、1632、1656](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/core/ProxyManager.ets:1552)　[ChatGPT · ProxyManager.ets 1552、1585、1605、1632、1656](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/core/ProxyManager.ets:1552)　[Gemini · ProxyManager.ets 1552、1585、1605、1632、1656](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/ProxyManager.ets:1552)
[Muse · ProxyManager.ets 3851、7477](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/core/ProxyManager.ets:3851)　[ChatGPT · ProxyManager.ets 3871、7522](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/core/ProxyManager.ets:3871)　[Gemini · ProxyManager.ets 3823、7454](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/ProxyManager.ets:3823)
[Muse · StickyHealthController.ets 3161、3181、3216、3239](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/chain/StickyHealthController.ets:3161)　[ChatGPT · StickyHealthController.ets 3161、3181、3216、3239](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/chain/StickyHealthController.ets:3161)　[Gemini · StickyHealthController.ets 3161、3181、3216、3239](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/chain/StickyHealthController.ets:3161)

### 18 · P2 · 三仓补池结束未消费延迟的订阅变更（回放）

补池执行期间 notifyPoolChanged 设置 pendingPoolChanged 后返回，补池 finally 只清运行标记。离线回放让独立补池检查返回空并等待微任务，pending 仍为 true。若没有其他操作触发排空，用户已更新的订阅与运行池可能长期不同。补池冷却时间还在实际成功前就写入，繁忙返回或失败时也会影响下一轮。

补池释放占用后统一调用排空函数。将失败节流和成功冷却区分。测试补池空返回、异常、控制器拒绝及订阅连续更新，最终最新变更只应用一次。

[Muse · ProxyManager.ets 4863、4940、5364、6232、8089](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/core/ProxyManager.ets:4863)　[ChatGPT · ProxyManager.ets 4883、4960、5390、6274、8134](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/core/ProxyManager.ets:4883)　[Gemini · ProxyManager.ets 4835、4912、5330、6192、8066](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/ProxyManager.ets:4835)

### 19 · P2 · 三仓竞速超预算后仍发起新探测（回放）

外层超时只兑现空结果，没有让内部 wave 的 settled 置真。单并发合成回放在截止时已经发出一次探测，释放失败结果后又发出第二次，并记录了一次迟到样本。切换期间可能抢占新的验证资源。提前选出赢家后允许在途样本用于统计，与超时后继续派发新任务应分开处理。

把截止时间和取消状态传给 worker，发起每次探测前复核。返回时核对网络、候选与生命周期。覆盖超时、已选出赢家、用户禁用、同名网络切换。要求超时后新增探测数为零，旧代样本不计入新代。

[Muse · StickyHealthController.ets 2135、2140、2159、2266、2275、2285、2327](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/chain/StickyHealthController.ets:2135)　[ChatGPT · StickyHealthController.ets 2135、2140、2159、2266、2275、2285、2327](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/chain/StickyHealthController.ets:2135)　[Gemini · StickyHealthController.ets 2135、2140、2159、2266、2275、2285、2327](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/chain/StickyHealthController.ets:2135)

### 20 · P2 · Gemini 一次记忆探测计为两份健康样本（回放）

快速启动先记录记忆探测，后台分支复用同一延迟和墙钟后再次调用 recordProbe。回放中 Gemini 一次探测、两次记样，Muse 和 ChatGPT 两次探测、两次记样。每次记样都会追加历史并更新信誉，可能改变成功率、置信度和排序。

复用首次结果时只完成调度与发布，避免重复写历史。用一个成功样本加一份既有失败历史断言样本数、成功率、主机信誉和持久化结果。

[Gemini · ProxyManager.ets 6413、6433、6506、6521、6533](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/ProxyManager.ets:6413)
[Gemini · StickyHealthController.ets 1233、1257、1270、1288](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/chain/StickyHealthController.ets:1233)

### 21 · P2 · 三仓前台重算会清除手动覆盖（静态）

规则允许手动覆盖保留至网络变化，但前台自动重算与用户主动应用共用 applyAutomationNow，方法先把相同网络的手动覆盖键清空。用户在同一网络手选模式后切到后台再回来，可能被自动化立即改回，造成不必要重启或与预期不同的路由。Muse 的 Ability 与页面还都调用 onPageShow，若两者先后执行，可能重复排入检查。队列合并的是等待任务，无法撤销已执行的一次。

区分前台被动对账和用户明确重新应用，只有后者重置手动覆盖。前台入口按可见状态代际合并。测试同一网络返回、实际换网返回、尊重手动开关两值及双生命周期回调。

[Muse · AppCoordinator.ets 6821、6845、6861](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/app/AppCoordinator.ets:6821)　[ChatGPT · AppCoordinator.ets 6461、6487、6503](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/app/AppCoordinator.ets:6461)　[Gemini · GeminiCoordinator.ets 6562、6588、6604](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/app/GeminiCoordinator.ets:6562)
[Muse · ProxyManager.ets 5401、5405](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/core/ProxyManager.ets:5401)　[ChatGPT · ProxyManager.ets 5427、5431](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/core/ProxyManager.ets:5427)　[Gemini · ProxyManager.ets 5367、5371](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/ProxyManager.ets:5367)
[Muse · NetworkAutoRuleEngine.ets 238、267](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/core/NetworkAutoRuleEngine.ets:238)　[ChatGPT · NetworkAutoRuleEngine.ets 238、267](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/core/NetworkAutoRuleEngine.ets:238)　[Gemini · NetworkAutoRuleEngine.ets 238、267](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/NetworkAutoRuleEngine.ets:238)
[Muse · EntryAbility.ets 333、336](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/entryability/EntryAbility.ets:333)
[Muse · Index.ets 145、146](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/pages/Index.ets:145)

### 22 · P2 · ChatGPT 主文档失败日志包含完整地址（静态）

主框架网络错误会直接拼入失败 URL。本地错误页也把完整目标编码进查询串。地址可能包含会话标识或查询参数。没有读取真实日志或账户数据，无法判断实际落盘范围。

日志仅保留错误码、导航代际和来源类别。重试目标可在宿主内存保存，以一次性本地标识关联。用虚构的查询参数检查日志、错误页地址和诊断导出，确保不携带原始目标。

[ChatGPT · Index.ets 3037、2134、2666](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/pages/Index.ets:3037)

## 启动、耗时与策略边界

**冷启动顺序**　三仓先加载设置和本地入口，再接入偏好、保险库与订阅，恢复活动订阅并准备核心。Muse、ChatGPT 等待异步库加载，Gemini 非代理分支会后台预载。开启时重取设置和候选，构造配置，启动核心，检查控制接口，准备实际组或预置组，验证记忆节点或执行竞速。协调器还要求初始化完成、没有网络屏障、代理运行及验证成功，再向本地门控提交路由。页面可预先挂载。冷启动存在两个需单独验证的窗口，一是初次刷新门控早于注册网络监听，二是前台先刷新门控再探测内核。内核库在成功及进行中均有复用，不能把两次 ensure 计为两次加载。

[Muse · AppCoordinator.ets 1727、1732、1745、1755、1772、1536、1552、2331](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/app/AppCoordinator.ets:1727)　[ChatGPT · AppCoordinator.ets 1730、1737、1754、1766、1785、1519、1535、2352](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/app/AppCoordinator.ets:1730)　[Gemini · GeminiCoordinator.ets 1748、1758、1775、1810、1818、1840、1519、1535、2410](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/app/GeminiCoordinator.ets:1748)
[Muse · ProxyManager.ets 5882、5964、5984、6022、6104、6127、6173](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/core/ProxyManager.ets:5882)　[ChatGPT · ProxyManager.ets 5924、6006、6026、6064、6146、6169、6215](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/core/ProxyManager.ets:5924)　[Gemini · ProxyManager.ets 5848、5924、5944、5982、6064、6087、6133](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/ProxyManager.ets:5848)
[Muse · MihomoCore.ets 125、129、133](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/core/MihomoCore.ets:125)　[ChatGPT · MihomoCore.ets 125、129、133](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/core/MihomoCore.ets:125)　[Gemini · MihomoCore.ets 125、129、133](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/MihomoCore.ets:125)
[Muse · WebEgressGate.ets 34、60、73、121](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/core/WebEgressGate.ets:34)　[ChatGPT · WebEgressGate.ets 34、60、73、121](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/core/WebEgressGate.ets:34)　[Gemini · WebEgressGate.ets 34、60、73、121](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/WebEgressGate.ets:34)

**验证强度**　记忆节点依然需要新探测，未见只靠持久化可用数就开闸的证据。控制器版本接口证明控制面有响应，节点测速证明指定候选对一个探测目标可用。两者均不能独立证明网页实际入口、外层选择、站点握手和长连接全部正常。建议在受控环境分别模拟控制面可用但数据入口失败、目标站点独立故障、核心退出、升级后旧设置缺字段和订阅变化。将入口可用、出口身份和页面错误分开记录。覆盖安装未在本轮实际执行。

[Muse · ProxyManager.ets 5426、5434、6438、6675](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/core/ProxyManager.ets:5426)　[ChatGPT · ProxyManager.ets 5452、5460、6480、6717](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/core/ProxyManager.ets:5452)　[Gemini · ProxyManager.ets 5392、5400、6399、6652](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/ProxyManager.ets:5392)
[Muse · ProxyRecoveryPolicy.ets 47、57、69](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/core/ProxyRecoveryPolicy.ets:47)　[ChatGPT · ProxyRecoveryPolicy.ets 47、57、69](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/core/ProxyRecoveryPolicy.ets:47)　[Gemini · ProxyRecoveryPolicy.ets 47、57、69](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/ProxyRecoveryPolicy.ets:47)

**双向规则与边界**　默认自动化关闭，启用后的默认移动动作是普通代理，默认 Wi-Fi 为 KEEP。链式选项会升级普通代理动作，但显式关闭代理并未自动改成链式。已有产品允许手动直连、按网络关闭代理和恢复上次直连。移动到 Wi-Fi 的关闭规则可主动停机，Wi-Fi 到移动可重新启动。KEEP 也可能继承直连。要满足全程不向目标暴露本地出口，需要统一的严格策略约束当前模式、保存的意图、自动化、未知网络和所有失败回退。用户明确允许的直连是产品选择，不能同时承诺该段隐藏出口。

三仓原生构建都打开网络绑定。直接路径按已批准 ID 解析并绑定套接字，失败则放弃对应连接。代理路径连接本地混合端口，未展示内核外连如何绑定。不能据此推定核心已迁移或已钉住特定网络。能力列表多承载时按 Wi-Fi、有线、移动优先，离线模拟无法证明与所有设备实际默认路由一致。

[Muse · NetworkAutoRuleEngine.ets 235、239、240、274、299](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/core/NetworkAutoRuleEngine.ets:235)　[ChatGPT · NetworkAutoRuleEngine.ets 235、239、240、274、299](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/core/NetworkAutoRuleEngine.ets:235)　[Gemini · NetworkAutoRuleEngine.ets 235、239、240、274、299](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/NetworkAutoRuleEngine.ets:235)
[Muse · AppCoordinator.ets 2047、2092](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/app/AppCoordinator.ets:2047)　[ChatGPT · AppCoordinator.ets 2068、2113](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/app/AppCoordinator.ets:2068)　[Gemini · GeminiCoordinator.ets 2126、2171](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/app/GeminiCoordinator.ets:2126)
[Muse · ProxyManager.ets 1155、1157](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/core/ProxyManager.ets:1155)　[ChatGPT · ProxyManager.ets 1155、1157](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/core/ProxyManager.ets:1155)　[Gemini · ProxyManager.ets 1155、1157](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/ProxyManager.ets:1155)
[Muse · NetworkWatcher.ets 374、385、420、438](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/core/NetworkWatcher.ets:374)　[ChatGPT · NetworkWatcher.ets 374、385、420、438](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/core/NetworkWatcher.ets:374)　[Gemini · NetworkWatcher.ets 374、385、420、438](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/NetworkWatcher.ets:374)
[Muse · web_egress_gate.cpp 181、186、211、215、445](F:/xiangmu/ArkWeb-Muse/entry/src/main/cpp/web_egress_gate.cpp:181)　[ChatGPT · web_egress_gate.cpp 181、186、211、215、445](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/cpp/web_egress_gate.cpp:181)　[Gemini · web_egress_gate.cpp 181、186、211、215、445](F:/xiangmu/ArkWeb-Gemini/entry/src/main/cpp/web_egress_gate.cpp:181)

[Muse · CMakeLists.txt](F:/xiangmu/ArkWeb-Muse/entry/src/main/cpp/CMakeLists.txt:11)　[ChatGPT · CMakeLists.txt](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/cpp/CMakeLists.txt:11)　[Gemini · CMakeLists.txt](F:/xiangmu/ArkWeb-Gemini/entry/src/main/cpp/CMakeLists.txt:14)

**启动预算**　以下为代码配置，均非设备实测。网络在线去抖 350 ms，离线 1200 ms，未知 Wi-Fi 可再等 600 ms。启动有 20 秒外层计时器，控制接口就绪循环以 6 秒为检查预算，单次调用仍有独立超时。持续端口冲突时，核心层可重试一次，管理器层再重试一次，协调器 ERROR 路径还会整段重启一次。若每一层都走满且未提前超时，一次协调器请求理论上可进入 8 次底层启动。启动进行中 stop 可仅记录取消请求，普通 stop 则同步调用内核，真实主线程占用要测。建议把端口重试归并到一层，区分确定配置错误和暂态失败，共享总截止时间。

启动竞速的目标成功数为 1，单探测预算 5500 ms，总竞速预算 10000 ms，可再走一次 5500 ms 有界回退。曾经固定或指定的候选先串行探测，成功后仍执行整轮竞速，最后才覆盖赢家。手动目标为 6，首个成功后宽限 1200 ms。两跳延迟来自控制器，调用墙钟还含排队、控制面往返及重试，前置和全链分别测试的差值也不能视为后跳独立实测。启动日志的 fastGateOpen 可能早于协调器真正开闸。建议按一次操作记录加载、停止、启动、控制器、路由提交、首个网页响应及首绘，不把常量相加作实测结果。

[Muse · NetworkWatcher.ets 58、65、68](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/core/NetworkWatcher.ets:58)　[ChatGPT · NetworkWatcher.ets 58、65、68](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/core/NetworkWatcher.ets:58)　[Gemini · NetworkWatcher.ets 58、65、68](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/NetworkWatcher.ets:58)
[Muse · ProxyRecoveryPolicy.ets 179、182、190、243](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/core/ProxyRecoveryPolicy.ets:179)　[ChatGPT · ProxyRecoveryPolicy.ets 179、182、190、243](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/core/ProxyRecoveryPolicy.ets:179)　[Gemini · ProxyRecoveryPolicy.ets 179、182、190、243](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/ProxyRecoveryPolicy.ets:179)
[Muse · MihomoCore.ets 184、218、228、246](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/core/MihomoCore.ets:184)　[ChatGPT · MihomoCore.ets 184、218、228、246](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/core/MihomoCore.ets:184)　[Gemini · MihomoCore.ets 184、218、228、246](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/MihomoCore.ets:184)
[Muse · napi_init.cpp 514、617、635](F:/xiangmu/ArkWeb-Muse/entry/src/main/cpp/napi_init.cpp:514)　[ChatGPT · napi_init.cpp 514、617、635](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/cpp/napi_init.cpp:514)　[Gemini · napi_init.cpp 514、617、635](F:/xiangmu/ArkWeb-Gemini/entry/src/main/cpp/napi_init.cpp:514)
[Muse · ProxyManager.ets 360、372、397、405、420、432、455、477、486、487、557、568](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/core/ProxyManager.ets:360)　[ChatGPT · ProxyManager.ets 360、372、397、405、420、432、455、477、486、487、557、568](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/core/ProxyManager.ets:360)　[Gemini · ProxyManager.ets 360、372、397、405、420、432、455、477、486、487、557、568](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/ProxyManager.ets:360)
[Muse · ProxyManager.ets 5984、6001、6336、7142、7162](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/core/ProxyManager.ets:5984)　[ChatGPT · ProxyManager.ets 6026、6043、6378、7184、7204](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/core/ProxyManager.ets:6026)　[Gemini · ProxyManager.ets 5944、5961、6296、7119、7139](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/core/ProxyManager.ets:5944)
[Muse · AppCoordinator.ets 3700、3716](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/app/AppCoordinator.ets:3700)　[ChatGPT · AppCoordinator.ets 3719、3741](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/app/AppCoordinator.ets:3719)　[Gemini · GeminiCoordinator.ets 3798、3820](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/app/GeminiCoordinator.ets:3798)

**评分与补池**　优先级、样本量、成功率、抖动、节点与主机历史、同主机排除和切换收益门槛都可能使选择不同于延迟列表首行。只测少量候选即返回符合当前竞速目标。建议在用户界面区分“探测延迟”和“本次综合选优”，不要把记录的单次 -100 直接归因于评分权重或后续补池。

[Muse · StickyHealthController.ets 1187、1196、1681、1749、3161、3216](F:/xiangmu/ArkWeb-Muse/entry/src/main/ets/proxy/chain/StickyHealthController.ets:1187)　[ChatGPT · StickyHealthController.ets 1187、1196、1681、1749、3161、3216](F:/xiangmu/ArkWeb-ChatGPT/entry/src/main/ets/proxy/chain/StickyHealthController.ets:1187)　[Gemini · StickyHealthController.ets 1187、1196、1681、1749、3161、3216](F:/xiangmu/ArkWeb-Gemini/entry/src/main/ets/proxy/chain/StickyHealthController.ets:1187)

## 覆盖矩阵与复核顺序

|场景|Muse|ChatGPT|Gemini|证据边界|
|---|---|---|---|---|
|启动、配置、内核加载与门控|静态及局部回放|静态及局部回放|静态及局部回放|未执行安装、升级、真实启动和端口故障|
|双向换网、重复 lost、漏通知、重试|回放|回放|回放|实际系统回调先后和网络连通性待测|
|首载失败、同址重派、错误页|静态及导航函数回放|静态及导航函数回放|静态及导航函数回放|没有实际 ArkWeb 回调现场，-100 未归因|
|后台启动复核覆盖手选|已回放|已回放|该例未发生|Gemini 另有样本重复|
|销毁中异步操作|队列继续执行|两个销毁反例均未触发|自动化进入启动|未启动真实内核，未验证内存释放|
|手选、竞速、巡检、热加载、池更新|局部回放|局部回放|局部回放|未改写真实候选和正式配置，未做真实 HTTP 调用|
|真实出口、绑定、长连接、流式恢复|代码检查|代码检查|代码检查|未抓包、未测服务端、不保证无泄漏或零断连|
|其他网络能力、通知、OAuth、媒体、上传下载|部分入口|部分入口|部分入口|未完成所有通道的端到端验证及第三方内核内部审计|

**可复核回放**　在 Muse 仓库执行以下命令。脚本从现有用例读取模拟环境，逐一加载三仓实际模块，不访问真实网络和账户。输出是当前观察到的行为，命令成功不代表这些异常已修复。

```powershell
node .codex-work/phone_20261213/proxy-audit-offline.cjs
node tools/test-network-handoff.cjs
```

本轮第二条命令只在 Muse 仓运行，已有 15 项用例全部通过。已有用例覆盖未结束切换中的迟到回调、屏障内忙碌和失败保持关闭等。没有覆盖已稳定后旧 lost、真实默认网先于事件变化、同址重派、重试成功后屏障释放、热加载部分成功、队列销毁和内部 worker 继续派发。回放的内核启动、控制器和监听均为合成替身。原有测试还将切换失败后的保持关闭视为正确终点，本次继续验证了之后重试的活性。

**建议修复顺序**

1. 先落实严格代理意图和当前网络审批，修复 01–04。给所有入口复用相同的路由确认与提交逻辑，防止把旧缓存或部分写入当成新证明。
2. 完成 05、07–10、16、17 的重试、任务失效和身份核对，确保停机与新选择不能被旧任务覆盖。同步修复 11 的错误状态展示。
3. 修复 12–15 的网页恢复，保留前台页面并避免重复发送。完成 06 的受控双网实测，再决定是否支持按连接排空。
4. 处理 18–22 的排队、预算、样本、前台和诊断问题。双向分别以相同负载复测，报告实际成功率和时间分布。


主会话复核：独立重跑三仓离线回放，观察结果与报告一致；此次核验未做真实网络切换。上述问题尚未修复，不将脚本退出成功计为功能通过。
