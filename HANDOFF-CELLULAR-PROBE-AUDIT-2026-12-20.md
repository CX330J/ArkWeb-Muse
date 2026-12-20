# ArkWeb-Muse 蜂窝代理获取与全节点测速失败审计交接

后续实施与复验已更新至 [加载时延根因与真机复验](HANDOFF-CELLULAR-LOAD-ROOT-CAUSE-2026-12-20.md)。修复已实施并安装，以下“尚未实施、USB 已断开”等内容保留为原始审计时点的记录。完整两到三秒加载目标仍有未达标场景。

更新时间：2026-12-20（+08:00）
状态：**根因审计已完成，修复方案已定位，但尚未实施任何源码/测试改动**。真机已被用户拿走（USB 调试断开），等待设备恢复后再实施、编译与真机复验。
主工作仓：`F:/xiangmu/ArkWeb-Muse`；`main` = `83ec962e2609a51361913132afee4b5521bac521`（`Let chained cold boots use the full race budget before independent web verification`），与 `origin/main` 一致（已用 `git ls-remote origin refs/heads/main` 核验）。

本文件只记录审计证据、根因、待实施方案和恢复步骤；除本交接文档外，本轮没有修改任何文件。

---

## 1. 用户问题与目标

1. 原始要求：通读 Muse 工程，用 USB 调试 + 日志定位两个真机场景：
   - **场景 1**：移动网络（蜂窝）下打开 Muse，代理获取耗时多少、阻塞原因。
   - **场景 2**：Wi-Fi 直连下打开网页并等页面全部加载完成，然后通过 USB 调试关闭 Wi-Fi 切到蜂窝，观察代理切换速度以及慢的原因，并修复。
2. 追加要求（本轮重点）："你继续检查所有 bug 问题，这个到底是代理检测测速哪里的问题还是哪里的问题？测速现在为什么一个节点都测不出来了？明明都可以使用，就是测测测不出来，是不是改坏了？我手机就先拿走了"。

---

## 2. 结论先行

- **不是订阅/节点失效，也不是 mihomo 内核或代理本身坏了。** 经端口映射后直接对控制器调用 `/proxies/<name>/delay`，真实 2-hop 链式节点可成功返回（墙钟约 5.5–6.1 s）。
- 内核侧很快：真机冷启动日志里配置构建约 213–325 ms，mihomo 启动约 79–142 ms，内核总启动约 100–300 ms；Wi-Fi→蜂窝时内核热状态保持（`standbyReuse=1`）。
- **真正的阻塞在所有 App 侧探测/验证/测速/出口证明的预算都小于本机真实 2-hop 链路墙钟耗时（约 5.5–6.1 s）**：
  - 3.5 s `pingNode`、4.5 s 批量测速、1.2 s 手动自动选优、2.2–2.4 s sticky/归因、3.0 s 静默筛查、5.5–6.0 s sticky 健康策略、10 s 启动总预算但出口证明只留 1.5 s、7.5 s 热重载/自动切换证明、6.0 s 智能筛查管线。
  - 触发后 mihomo 返回 504/503 或 App 侧 `-1`，所有节点看起来都“测不出来”。
- **失败的 `-1` 结果还被 `ManualProbeProgress` 持久化 24 小时，且 `resume()` 把 `-1` 当作“已完成”跳过**，导致一次失败扫描后，后续扫描直接显示“已测 …”并跳过这些节点——这是“明明都能用却一个都测不出来 / 像被改坏了”的直接放大器。
- 为什么 `mihomo` 的 `/delay` 看起来只慢在“几秒”而日志里的 `unified-delay` 只有几百毫秒：上游 `URLTest` 在 `unified-delay: true` 时会在同一连接上做第二次 HEAD 请求，**只上报第二次请求的耗时（约 300–800 ms）**，而超时预算覆盖的是“拨号 + TLS + 两次 HEAD”的完整墙钟（实测 5.5–6.1 s）。因此所有按上报延迟（1.2–6 s）设置的预算都会提前 504。
- 当前结论来自真机日志、控制器直连实测与源码审计；**修复尚未写代码，也尚未真机验证修复效果**。

---

## 3. 当前仓库、设备与工作区状态（交接时核验）

- 当前分支：`main`；本地 `HEAD` = `83ec962e2609a51361913132afee4b5521bac521`；`origin/main` 同 SHA。
- `git status --short`（必须保持原样，不得用 `git add -A`）：
  - `M AGENTS.md`（用户/项目既有本地改动，禁止提交）
  - `?? HANDOFF-SWARM-PAUSE-2026-12-17.md`（旧交接，保持未跟踪）
  - `?? artifacts/proxy-netdebug/`（本轮真机证据与含密钥的 `mihomo_active.yaml`，禁止提交）
  - `?? artifacts/stress/`、`?? artifacts_emulator_sync_20261212/`、`?? artifacts_emulator_sync_20261212_v2/`、`?? artifacts_real_sync_20261212/`、`?? tools/benchmark-node-filter.cjs`（禁止提交）
- 已有受跟踪交接文档：`HANDOFF-PROXY-OPTIMIZATION-2026-12-17.md`、`HANDOFF-OPTIMIZATION-PAUSE-2026-12-18.md`。
- 本轮未改源码/测试；仅新增本交接文档（按 AGENTS.md 单独暂存、提交、推送并核对远端 SHA）。
- 受保护只读目录：`F:\xiangmu\Muse\`、`F:\xiangmu\openwrt\`、`F:\xiangmu\ArkWeb-Muse\_refs\`。
- 设备：真机 LMR-AL00（PURA 80 Pro），HarmonyOS 7 / API 26，CST +08:00；约 17:31 起 `hdc` 断开（用户拿走手机）。断开前状态：Wi-Fi 已重新启用，蜂窝 cut `epoch=9`，路由已打开直连（`wifi:out`），`netChangeToGateOpenMs=199`。
- 构建环境（PowerShell）：
  - `$env:DEVECO_SDK_HOME='C:\Users\jxy\AppData\Local\Huawei\DevEcoSdkOverlay'`
  - `& 'D:\DevEco Studio\tools\hvigor\bin\hvigorw.bat' assembleHap -p product=default -p buildMode=debug --no-daemon`
  - ohpm：`D:\DevEco Studio\tools\ohpm\bin\ohpm.bat`（必要时先 `ohpm install`）
  - 构建产物：`entry/build/default/outputs/default/entry-default-signed.hap`
- hilog 域：应用 `0x4D55`、native mihomo `0x3200`、Chromium `0x4510`。`hdc shell` 里没有 `curl/nc/awk`，主机 Python/curl 走 `hdc fport`；设备路径注意 `MSYS_NO_PATHCONV=1`。当时映射示例：`tcp:19091 -> 39685`（controller）、`tcp:19092 -> 43001`（mixed）；恢复时端口可能变化，需重新查询。`hdc shell power-shell timeout -o 2147483647` 曾用于保持常亮。

---

## 4. 真机实测证据（2026-12-20）

### 4.1 代理拓扑与 mihomo 行为

- 真机 mihomo 配置：约 625 个代理（357 vless、202 http、40 trojan、18 hysteria2、8 vmess）、36 个 select 组；`自动容灾优选` 约 60 个成员、全部是带 `dialer-proxy` 的 `http` 类型 2-hop 链；另有 `Muse · 链式出口` selector 和备用探测内核的 663 成员组。配置含 `unified-delay: true`、`dns: {enable: false}`、`mode: rule`。
- 上游 `mihomo` `/proxies/<name>/delay?timeout=<ms>&url=<url>`：创建 `context.WithTimeout(context.Background(), timeout)`（不跟随请求 context，客户端取消不会中止 URLTest），调 `proxy.URLTest(ctx,url,expectedStatus)`；`ctx.Err()` → HTTP 504；err 或 delay==0 → HTTP 503 `An error occurred in the delay test`；成功 → `{"delay": delay}`。`UnifiedDelay` 在同一 client 上发第二次 HEAD，只上报第二次的耗时；超时覆盖拨号 + TLS + 两次 HEAD。

### 4.2 单节点/并发 `/delay` 实测

- 经 `fport 19091` 直连 controller，`timeout=12000`，健康 60 池节点（`自动容灾优选` 当前节点）：
  - `PRIMARY_PROBE_URL`（favicon 类 200 地址）：成功，墙钟 6126 ms，上报 delay 806 ms；
  - `FALLBACK_PROBE_URL`：成功，墙钟 5724 ms，上报 delay 804 ms；
  - 另一候选：成功，墙钟 5543 ms，上报 delay 824 ms。
  - 同一代理实际 HTTPS 页面：HTTP 3.85 s、HTTPS 首字节 6.12 s。
- 60 池全量普查，8 并发、`timeout=3500`：**0/60 成功**（37×504，23×503）。
- 663 成员组的快节点单点探针：solo 1505 ms 成功（delay 294）；×2 并发 2.38 s 成功；×4 并发 2.0 s 全成功；×8 并发 1.98 s 全成功。历史证据：12 路争用 2-hop 探测 0/48；4 路 + 5500 ms 恢复 38/48。

### 4.3 场景 1：蜂窝冷启动（约 16:51）

- 冷启动日志：init total 352 ms；config 213–325 ms；mihomo startup worker 79–142 ms；`kernelStartMs` 81/267；`verify=19268ms probeWall=18963ms fastGate=0 slot0=0`；随后进入一次受限期重试，最终 FAIL CLOSED：`代理节点/链式出口测速均不可用，已阻止直连防泄露`；全程约 40 s。
- 说明：内核启动并非瓶颈；阻塞全部在“探测验证 → 出口证明”阶段，且防直连闸门保持关闭（安全）。

### 4.4 场景 2：Wi-Fi 直连 → 关闭 Wi-Fi 切蜂窝（约 17:04:57）

- Wi-Fi 直连页面正常加载；关闭 Wi-Fi 后：
  - `cut epoch=7` @ 17:04:57.447；
  - 自动化：`enable_chained matched=false key=cellular chain=enforced` @ 17:04:58.423；
  - `standbyReuse=1` @ 17:04:58.454（复用备用内核，没有重修配置/重启内核）；
  - `handoff proof primary=5326ms total=8513ms remembered=1 reserve=0 ok=0 reserveReady=-1ms expired=0 reserves=7 visible=1` @ 17:05:06.973；
  - `cold-boot exit verification failed; bounded retry 1/1` @ 17:05:06.990；
  - 重试：`config=25ms kernel=1ms ready=0ms applyTotal=1ms applyJoin=0ms verify=19296ms probeWall=18991ms fastGate=0 fastGateOpen=-1ms total=19325ms slot0=0` @ 17:05:17.754；
  - 报错 @ 17:05:17.763。切换总阻塞约 20 s，其中内核/控制器自身工作 <1 s。
- 17:06:56 重新启用 Wi-Fi：`cut epoch=9`，`disable_proxy matched=true key=wifi:out`，17:06:59.184 直连路由打开（`netChangeToGateOpenMs=199`）。

### 4.5 诊断事件分布（`artifacts/proxy-netdebug/`）

- `proxy_diagnostics_cellular.jsonl`：183 行，16:15:43–16:51:53：
  - 101×`control_fail` code=503（duration 102–6324 ms，p50 676 ms；多数是立即失败的 `dial`/`delay` 类错误）；
  - 44×`control_fail` code=504（486–9039 ms，p50 4905 ms）；
  - 35×`control_fail` code=-1（701–15989 ms）；
  - 3×`handoff_start`（code 1/2/3）。
- `proxy_diagnostics_handoff.jsonl`：50 行，16:51:49–17:05:24：
  - 23×`control_fail` code=503（146–2489 ms）；
  - 12×`control_fail` code=504（154–8761 ms，多次约 8.5 s）；
  - 13×`control_fail` code=-1（960–16407 ms）；
  - 2×`handoff_start`（code 1/2）。
- 日志中的 `handoff_start` 时间点：16:35:09、16:35:43、16:43:10、17:03:34、17:04:57。
- 注意：`ProxyDiagnostics` 只记录白名单事件（`ALLOWED_EVENTS`：enable_start/ok/fail、disable_ok、handoff_start/ok/fail、hot_reload_*、control_fail、auto_select_ok/fail、manual_select_ok/fail、failover_switch/exhausted、kernel_recovery_ok/fail）；其它事件名会变成 `unknown`。新增事件必须同步更新白名单。且 `control_fail` 已记录非零统计，但 `probeWebRoute` 内部的失败（`null`/非 2xx/异常）目前**完全无日志**，这是 5326 ms 的 primary proof 失败无法继续细分的原因之一。

---

## 5. 根因清单与待实施修复方案

行号均基于当前 `HEAD`（`83ec962`）。第 5.15 节列出“已决定不改”的项。

### 5.1 全局常量（`entry/src/main/ets/proxy/core/ProxyManager.ets:540–741`）

现状：

- `STARTUP_PROBE_TIMEOUT_MS = 8500`（:561，保持）
- `PIPELINED_BG_VERIFY_HEADSTART_MS = 350`（:566）
- `PIPELINED_SLOT0_MAX_WALL_MS = 3200`（:578）
- `PIPELINED_REMEMBERED_PROBE_TIMEOUT_MS = 2200`（:591）
- `STARTUP_TOTAL_BUDGET_MS = 10000`（:642）
- `MANUAL_PROBE_CONCURRENCY = 8`（:644）
- `MANUAL_PROBE_TIMEOUT_MS = 1200`（:650）
- `MANUAL_TARGET_SUCCESSES = 2`、`MANUAL_GRACE_AFTER_FIRST_MS = 0`、`MANUAL_WAVE_SIZE = 12`（:651–653）
- `MANUAL_TOTAL_BUDGET_MS = 7500`（:654）
- `AUTO_SELECT_FALLBACK_RESERVE_MS = 1500`（:655）
- `STARTUP_FALLBACK_RESERVE_MS = 500`（:656）
- `STARTUP_ROUTE_PROOF_RESERVE_MS = 1500`（:657）
- `MANUAL_ROUTE_PROOF_RESERVE_MS = 2500`（:658）
- `MANUAL_BATCH_PRIMARY_TIMEOUT_MS = 3500`、`MANUAL_BATCH_FALLBACK_TIMEOUT_MS = 1000`（:659–660）
- `COLD_BOOT_VERIFY_RETRY_BUDGET_MS = 12000`（:741）
- `SILENT_SCREEN_PROBE_TIMEOUT_MS = 3000`（:1943）
- `PATROL_BATCH_SIZE = 4`（:828）
- `PROBE_READ_TIMEOUT_PAD_MS = 600`（:518）

拟改：

- `STARTUP_TOTAL_BUDGET_MS`：`10000 → 18000`
- `COLD_BOOT_VERIFY_RETRY_BUDGET_MS`：`12000 → 18000`
- `STARTUP_ROUTE_PROOF_RESERVE_MS`：`1500 → 8500`
- 新增链式手动预算：
  - `MANUAL_CHAINED_TOTAL_BUDGET_MS = 25000`
  - `MANUAL_CHAINED_ROUTE_PROOF_RESERVE_MS = 8500`
- `fastBootRaceConfig`（:677–696）：手动分支 `probeTimeoutMs: chained ? STARTUP_PROBE_TIMEOUT_MS : MANUAL_PROBE_TIMEOUT_MS`（保持链式并发 4、标准 8/1200）。
- 注释同步更新（原注释里的“1.45–2.20 s”是旧设备/旧网络经验值，本机蜂窝实测 5.5–6.1 s，说明预算应覆盖 8.5 s 探测 + 独立出口证明）。

### 5.2 `pingNode`（:4521–4569）——单节点测速必然超时

- 现状：主/备 URL 两次 `probeDelay(measuredName, ..., PROBE_TIMEOUT_MS)`，其中 `PROBE_TIMEOUT_MS = 3500`（`ProxyConstants.ets:41`）；链式下 `pingNode` 还要先 `fetchGroupMembersDetailed`，但 2-hop 实测 5.5–6.1 s → 必然 `-1` → `resolvePingVerdict` 判超时/不可用，UI 显示“测速超时”。
- 拟改：`const probeTimeout = chained ? STARTUP_PROBE_TIMEOUT_MS : PROBE_TIMEOUT_MS;`，主、备 URL 两次均使用该值。
- 关联：`AppCoordinator.ets:4140 pingSingleNode` / `4384 batchPingVisibleNodes` 走 `proxyManager.pingNode` 与 `createManualProbeScan`。

### 5.3 批量测速 `createManualProbeScan`（:5243–5385）——链式批量全部超时

- 现状（`measureNode` :5301–5313）：`candidateBudget = chained ? 4500 : 3500`，主探针超时 `Math.min(MANUAL_BATCH_PRIMARY_TIMEOUT_MS(3500), candidateBudget - MANUAL_BATCH_FALLBACK_TIMEOUT_MS(1000))`，备探针只剩 1000 ms。
- `measure` 的 `ProbeRoundOptions`（:5348–5357）：`width = chained ? 4 : 8`，`roundBudget = chained ? 4500 : 3500`，`deadlineAt = Date.now() + ceil(remaining.length / width) * roundBudget`，`probeTimeoutMs = roundBudget`。
- 结果：链式每个节点预算 4.5 s，小于真实 6 s 链 → 全部 `-1`；并且 `-1` 被 `ManualProbeProgress.record` 持久化（见 5.4）。
- 拟改：
  - `primaryTimeout = chained ? STARTUP_PROBE_TIMEOUT_MS : MANUAL_BATCH_PRIMARY_TIMEOUT_MS`
  - `fallbackTimeout = chained ? STARTUP_PROBE_TIMEOUT_MS : MANUAL_BATCH_FALLBACK_TIMEOUT_MS`
  - `candidateBudget = primaryTimeout + fallbackTimeout`（链式 17000 / 标准 4500）
  - `candidateEnd = Date.now() + candidateBudget`；主探针用 `Math.min(primaryTimeout, candidateBudget - fallbackTimeout)`；备探针用 `Math.min(fallbackTimeout, candidateEnd - Date.now())`
  - `roundBudget = chained ? 17000 : 3500`；`width` 保持链式 4 / 标准 8；`deadlineAt` 仍按波次 × `roundBudget` 计算。
- 权衡记录：220 节点在链式 4 并发下，若每波真实耗时约 6 s，完整一轮约需数分钟；这是覆盖真实 6 s 链路与 220 全量扫描的固有成本。修复后先按真机实测评估是否进一步调整并发/分页/进度提示，注意历史上 12 路并发 2-hop 争用 0/48，**不要盲目回到高并发**。

### 5.4 `ManualProbeProgress.ets`（:36–142）——失败结果被当“已完成”缓存 24 小时

- 现状：
  - 常量：首选项键 `PROGRESS_KEY`（:5，仅键名，不含凭据）、`MAX_AGE_MS = 24h`（:6）、`SAVE_GAP_MS = 4000`（:7）。
  - `attach` 校验（:50–55）：`!Number.isSafeInteger(row.delay) || (row.delay !== -1 && row.delay <= 0)` 才判非法——**明确接受 `-1`**。
  - `record`（:96–116）：无论 `delay` 是成功值还是 `-1`，都 `scan.rows.push({id, delay})` 并持久化；当 `rows.length === total` 时删除该 source 记录。
  - `resume`（:79–93）：把 `scan.rows` 中匹配 `identities` 的行全部加入 `done`，`createManualProbeScan` 用 `targets.filter(name => !done.has(key))` 得到 `remaining`，并把 `done` 标为 `'cached'`。
  - 结果：一次全失败（全部 `-1`）扫描后，所有节点被记为“已测”，下次批量测速直接跳过全部节点；重启 App 后 24 小时内仍然如此；只有达到 `total` 时才会删除记录（若中途取消，已失败项也会残留并跳过）。`source` 只是池指纹（不区分网络/时间），所以切网后也会复用旧失败。
  - 注意：`attach` 对 `rows.length >= scan.total` 的记录直接 `continue`，且 `resume` 容忍 `total` 变化并裁剪 rows。修改后要确认旧的含 `-1` 的存档会失效。
- 拟改：
  - `record`：只持久化正数结果，例如开头加 `if (!(delay > 0) || !Number.isSafeInteger(delay)) { return; }`（在所有调用方都生效；调用方仍会 `recordMeasuredDelay(-1)` 更新内存）、`scan.total`/`rows` 不变。
  - `attach` 校验：改为要求正数 `row.delay > 0`（删除 `row.delay !== -1` 例外）；包含 `-1` 行的旧存档整条判非法并丢弃，使节点下次重新测量。
  - `summary` 文案（`已测 n/total` + `仅本次运行保留`）与 `resume` 其余逻辑保持不变。
  - 回归测试同步见第 6 节。

### 5.5 手动“自动选优” `runAutoSelectInternal`（:8345–8632）及 `probeAndPromoteReplacementChains`（:5676–5717）

- 现状：
  - `fastBootRaceConfig(false, true)` 给出 `probeTimeoutMs = 1200`（:650、:690）；
  - `proofDeadline = new HandoffProofDeadline(operationStartedAt, wallBudget, wallBudget)`（:8356），`wallBudget` 默认 `MANUAL_TOTAL_BUDGET_MS = 7500`（:8351）；
  - `routeReserve = MANUAL_ROUTE_PROOF_RESERVE_MS = 2500`（:8478），`end = comparisonStartedAt + (wallBudget - routeReserve)`（:8479）→ 手动链式实际比较窗口只有约 5 s；
  - `fastPath = !initial || (!chainedBoot && !networkTransitionPending)`（:8485）对手动链式为 `true` → 走 `fastScreen`（:8513–8514），窗口被 `Date.now() + (chained ? 2200 : 1200)` 截断，`fastScreen` 内部 `probeTimeoutMs = chained ? 2400 : 1200`（:8276–8294）；
  - `confirmFastShortlist`（:8297–8323）还要求每个名字 ≥2 个有效样本，且在剩余窗口内最多 2 轮；对 6 s 链根本来不及；
  - 最终 `selectVerifiedRoute(..., proofDeadline, reserveIncumbent = !initial)`（:8578–8579）需要一次完整 writeRoute（PUT + 读回 + 6 s 级 web 证明 + 读回），失败时在 `approved` 状态下还要回滚旧节点，而 `rollbackReserve = Math.min(2000, remaining * 0.4)`（:7713）与同一 deadline 共享；
  - `probeAndPromoteReplacementChains`（:5696–5699）用 `compareProbeWindow(targets, 8, MANUAL_PROBE_TIMEOUT_MS(1200), 0, '', probeDelay(..., remaining), current)`，链式预算仅 1200 ms → 补位/晋升永远失败。
- 拟改：
  - `totalBudgetMs` 默认值：`initial ? STARTUP_TOTAL_BUDGET_MS : (chained ? MANUAL_CHAINED_TOTAL_BUDGET_MS(25000) : MANUAL_TOTAL_BUDGET_MS)`；
  - `routeReserve = initial ? STARTUP_ROUTE_PROOF_RESERVE_MS(8500) : (chained ? MANUAL_CHAINED_ROUTE_PROOF_RESERVE_MS(8500) : MANUAL_ROUTE_PROOF_RESERVE_MS(2500))`；
  - `fallbackReserve = initial ? STARTUP_FALLBACK_RESERVE_MS(500) : (chained ? STARTUP_FALLBACK_RESERVE_MS(500) : AUTO_SELECT_FALLBACK_RESERVE_MS(1500))`；
  - `fastPath = !chained && (!initial || !this.snapshot.networkTransitionPending)`（链式手动改为全量并行比较 `compareProbeWindow`，不走 `fastScreen`/`confirmFastShortlist`；标准手动/非切换启动保持现有快速路径）；
  - `comparisonDeadline = fastPath ? 0 : Date.now() + phaseBudget`（替代原 `parallelHandoffRace || chainedBoot ? ... : 0`）；
  - `compareProbeWindow` 的 `grace`：`initial || chained ? Math.max(graceAfterFirstMs, PIPELINED_BG_VERIFY_HEADSTART_MS(350)) : graceAfterFirstMs`；
  - `fillAttributionAsync` 调用（:8604）传 2400：链式改为 `STARTUP_PROBE_TIMEOUT_MS`；
  - `probeAndPromoteReplacementChains`：`compareProbeWindow(targets, 4, STARTUP_PROBE_TIMEOUT_MS, PIPELINED_BG_VERIFY_HEADSTART_MS, '', (name, remaining) => this.probeDelay(name, PRIMARY_PROBE_URL, Math.min(STARTUP_PROBE_TIMEOUT_MS, remaining), false), current, Date.now() + STARTUP_PROBE_TIMEOUT_MS)`；记录逻辑不变。
  - 备注：链式手动 `selectVerifiedRoute(..., reserveIncumbent=true)` 的 `proofDeadline` 是 `25000` 总预算；若比较阶段耗到接近 16.5 s，`remaining` 约 8.5 s，`rollbackReserve = min(2000, remaining*0.4)` 后 `attemptBudget` 约 6.5 s，小于 8500 ms 探测 + 写路由开销，需要真机确认时间余量；可考虑给链式手动更大的总预算，或失败时用独立回滚 deadline（勿把回滚和首次探测绑死在同一个即将耗尽的 deadline 上）。

### 5.6 静默筛查 `probeSilentCandidates`（:5050–5098）——每次后台筛查都记假死亡

- 现状：`deadlineAt = Date.now() + SILENT_SCREEN_PROBE_TIMEOUT_MS(3000)`（:5063），而 `probeTimeoutMs = SILENT_SCREEN_PROBE_TIMEOUT_MS(3000)`（:5066）；`maxConcurrency = appForeground ? (chainProbes ? 4 : 8) : 1`（:5065）。**deadlineAt 与单个 probe 超时相等**，即使某个 2.8 s 的探测本来能赶上也会被整体 deadline 先截断；链式 2-hop 需 5.5–6.1 s → 每轮全部 `-1`，并调用 `recordMeasuredDelay(-1)`、`stickyHealth.recordScreenProbe(-1)`，把健康节点记成失败，触发误判死亡/隔离/补池抖动。
- 拟改：
  - `const timeoutMs = chainProbes ? STARTUP_PROBE_TIMEOUT_MS : SILENT_SCREEN_PROBE_TIMEOUT_MS;`
  - `width = this.appForeground ? (chainProbes ? 4 : 8) : 1;`
  - `deadlineAt: Date.now() + Math.ceil(targets.length / width) * timeoutMs + 1000;`
  - `probeTimeoutMs: timeoutMs`。
  - 仍跳过 `STICKY_PROBE_OFFLINE`，不把控制器离线当节点失败。
  - 注意：测试 `tools/test-handoff-probe-cancellation.cjs` 用 `chainProbes=false`、7 个候选，`deadlineAt` 会从 3000 变为 `ceil(7/8)*3000+1000=4000`，需核对/更新测试时序。

### 5.7 冷启动与切网 handoff（`startCore` :6674–7102、`tryPipelinedRememberedBoot` :7309–7451、`tryHandoffPlan` :7458–7608、`verifyAndSelectInitialExit` :7231–7297、`selectVerifiedRoute` :7690–7750、`probeWebRoute` :7635–7659）

- 现状与问题：
  1. `startCore` 在 :6989 设置 `this.bootVerificationDeadlineAt = verifyStartedAt + STARTUP_TOTAL_BUDGET_MS(10000)`，然后调用 `tryPipelinedRememberedBoot`（:7008）。若其内部 `tryHandoffPlan` 失败（如 8.5 s 超时），回到 `verifyAndSelectInitialExit`（:7013）时只剩约 1.5 s。
  2. `verifyAndSelectInitialExit`（:7231–7297）直接 `runAutoSelectInternal(true, ..., STARTUP_TOTAL_BUDGET_MS, ...)`，`runAutoSelectInternal` 里 `wallBudget = min(totalBudgetMs, max(0, bootVerificationDeadlineAt - now))`（:8354–8356），于是实际比较/证明窗口被上一尝试耗尽。
  3. 10 s 总预算中 `STARTUP_ROUTE_PROOF_RESERVE_MS = 1500`，`end = comparisonStartedAt + (wallBudget - 1500)`（:8479）；最后 `selectVerifiedRoute` 用同一个 `proofDeadline`（:8356 创建、:8578 传入），而 web 出口证明本身 6.1 s（外加 PUT/读回）；结构上不可能完成。
  4. `tryHandoffPlan`（:7480–7608）：`handoffProbeWindow = crossBearer ? 8500 : 2200`，`handoffWallLimit = crossBearer ? 8500 : 3200`（:7481–7483）；`deadline = new HandoffProofDeadline(started, handoffProbeWindow, handoffWallLimit)`；`primaryProof = selectVerifiedRoute(..., handoffWallLimit, deadline)`（:7539–7540）。失败后若 reserve 有 winner（:7552–7564），第二次 `selectVerifiedRoute(plan.targetGroup, selected, generation, epoch, netId)` **没有传 timeout 和 deadline**：默认 `probeTimeoutMs = 8500`，但 `selectVerifiedRoute` 自己创建 `new HandoffProofDeadline(now, remainingBoot, remainingBoot)`（:7699–7702），`remainingBoot = bootVerificationDeadlineAt > 0 ? max(0, bootVerificationDeadlineAt - now) : 7500`——在 `startCore` 路径下此时只剩约 1.5 s，会直接饿死 reserve winner 的出口证明。`plan.exhaustedHandoff`（:7557）只让后续 race 跳过已消耗的 `spent.names`，但同一次 `runAutoSelectInternal` 的 `end` 依然基于 `comparisonStartedAt = min(operationStartedAt, spent.startedAt)`（:8476–8477）和旧 `wallBudget`，窗口已被耗尽。
  5. 重试：`verifyAndSelectInitialExit` 在 :7274–7292 里 `attempt++`，`sleep(250)`，再设置 `bootVerificationDeadlineAt = Date.now() + COLD_BOOT_VERIFY_RETRY_BUDGET_MS(12000)` 并重跑；真机日志中重试 `verify=19296ms`、`probeWall=18991ms`，最终仍失败。`12000` 对“8.5 s 探测 + 500 ms 备用 + 6 s 出口证明”也不够。
  6. `probeWebRoute`（:7635–7659）：`response === null` 直接 `-1`，非 2xx 直接 `-1`，`catch` 直接 `-1`，**没有任何日志**（状态码/耗时/超时值都看不到），因此 handoff `primary=5326ms` 失败原因不可见。
  7. 手动点选 `select()`（约 :3939–3985）：链式下 `preflightDelay = await this.probeDelay(selectedNode)`（:3943）/ `this.probeDelay(node)`（:3973）使用默认 `PROBE_TIMEOUT_MS = 3500` → 慢链上手动选节点会被 `节点暂不可用，未切换` 拒绝；随后 `selectVerifiedRoute(...)`（:3949–3950、:3983–3984）不传 timeout/deadline，使用默认 timeout 8500 但默认 deadline 7500（:7699–7702）。
- 拟改：
  - 常量见 5.1（启动总预算 18000、重试预算 18000、启动出口证明预留 8500）。
  - `verifyAndSelectInitialExit`：在 `if (!current()) { return false; }` 后保存 `const previousDeadline = this.bootVerificationDeadlineAt;`，设置 `this.bootVerificationDeadlineAt = Date.now() + STARTUP_TOTAL_BUDGET_MS;`，把剩余主体包进 `try { ... } finally { if (previousDeadline === 0) { this.bootVerificationDeadlineAt = 0; } }`。这样从 `startCore` 进入（`previousDeadline` 非 0，由 startCore 自己在 :7017 清零）、从 `runNetworkEvaluationCore`（:10228）/ `scheduleHandoffRetry`（:10303）/ `keepVerifiedChainAfterDeadTap`（:4142）进入（`previousDeadline` 为 0）都能获得完整新预算，且不会留下过期 deadline 污染后续 `selectVerifiedRoute` 的默认 `remainingBoot`；重试分支仍用 `Date.now() + COLD_BOOT_VERIFY_RETRY_BUDGET_MS(18000)` 覆盖。
  - `tryHandoffPlan` 的 reserve winner 证明（:7564）：新建独立 deadline，例如
    ```
    const recoveryBudget: number = STARTUP_PROBE_TIMEOUT_MS + 1500;
    const recoveryDeadline: HandoffProofDeadline = new HandoffProofDeadline(Date.now(), recoveryBudget, recoveryBudget);
    const verified: number = await this.selectVerifiedRoute(plan.targetGroup, selected, generation, epoch, netId, STARTUP_PROBE_TIMEOUT_MS, recoveryDeadline);
    ```
    并复核 `deadline.expired` / `recordChainProbe(primary, -1)` 逻辑（`:7568`）。
  - `selectVerifiedRoute` 默认 `remainingBoot`（:7699–7700）与默认 `probeTimeoutMs = 8500` 不匹配：建议当 `bootVerificationDeadlineAt === 0` 时默认值提高（如 `10000` 或 `STARTUP_PROBE_TIMEOUT_MS + 1500`），并让手动 `select()` 的链式预检使用 `STARTUP_PROBE_TIMEOUT_MS`、`selectVerifiedRoute` 调用传显式 chained-aware timeout/deadline。
  - `probeWebRoute` 增加仅数字日志（绝不打印节点名、URL、密钥或原始 error 文本）：
    - `response === null` → `this.logWarn('web route proof timeout elapsed=' + elapsed + 'ms limit=' + timeoutMs + 'ms')`
    - 非 2xx → `this.logWarn('web route proof status=' + code + ' elapsed=' + elapsed + 'ms limit=' + timeoutMs + 'ms')`
    - `catch` → `this.logWarn('web route proof error elapsed=' + elapsed + 'ms limit=' + timeoutMs + 'ms')`
    - 成功路径保持返回 `Math.max(1, elapsed)` 不变（现有测试依赖）。
  - 关于 `tryPipelinedRememberedBoot` 同 bearer 快速路径（:7309–7451 内使用 `PIPELINED_REMEMBERED_PROBE_TIMEOUT_MS = 2200`、`PIPELINED_SLOT0_MAX_WALL_MS = 3200`）：实测 6 s 链上该路径会失败后落入完整 race（多花 2.2 s 但安全）。它被 `test-muse-parallel-remembered.cjs`（断言 `writes [['A', 2200]]`）、`test-handoff-proof-race.cjs`、`ProxyAsyncCoreLoad.test` 等大量测试和注释钉住，**第一轮不改**；修完主路径后再评估是否给链式单独放宽（若改需同步大批测试）。
  - 注意 `tryPipelinedRememberedBoot` 的跨 bearer 判定依赖 `rememberedVerifiedNetworkKey` 与 `NetworkWatcher.queryCurrentEnvironment().networkKey`；改动 deadline 时不改变该语义（跨 bearer 不进串行快捷路径，保持防直连/防旧 bearer 串行）。

### 5.8 Sticky 健康策略、`stickySwitch`、`patrolLatency`（`StickyHealthController.ets`、`ProxyManager.ets:9026–9264`）

现状：

- `StickyHealthController.ets`：
  - `FAILOVER_MAX_WALL_MS = 10000`（:154）
  - `DEFAULT_MOBILE_STICKY_POLICY`（:373–423）：`probeMinBudgetMs: 5500`（:415）、`probeMaxBudgetMs: 6000`（:416）、`verifyProbeBudgetMs: 5000`（:417）、`promoteProbeBudgetMs: 5500`（:418）、`initialProbeBudgetMs: 4000`（:419）。
  - `checkRouteDualUrl`（:1546–1551）把预算夹在 `[probeMinBudgetMs, probeMaxBudgetMs]` = 5500–6000；`verifyCandidate`（:1575–1586 起）最多 3 次顺序探测，每次 `verifyProbeBudgetMs = 5000`；`tickActiveHealth`（:2688、:2740）用 `checkRouteDualUrl`，失败累计后 `performFailover`（:3039，预算判断 `BudgetSpent` 用 `FAILOVER_MAX_WALL_MS = 10000`）；`evaluateProactiveOrPromote`（:3152、:3235 `promoteProbeBudgetMs`、:3245 `verifyCandidate`）。
  - 结果：健康 2-hop 节点单次 `/delay` 6.1 s > 6000 ms → 活动健康检查超时 → 误判需要 failover；候选验证/晋升探测 5–5.5 s 也必然失败；10 s failover 总墙钟对每个候选 3×5 s 的顺序验证远远不够。
- `stickySwitch`（`ProxyManager.ets:9179–9264`）：
  - `proofDeadline = new HandoffProofDeadline(Date.now(), 7500, 7500)`（:9200）
  - `shadowEnd = Date.now() + 5000`（:9201）
  - `probePair = (name, url, remaining) => this.probeDelay(name, url, Math.min(2400, remaining), false)`（:9202–9203）
  - 非紧急：`confirmFreshUpgrade(previous, nodeName, [PRIMARY, FALLBACK], ...)`（:9206–9208，`shadowEnd` 内多次采样，每次 ≤2400 ms）
  - 紧急：fresh probe ≤2400 ms，fallback ≤ 剩余（:9233–9238）
  - `selectVerifiedRoute(group, nodeName, ..., 2400, proofDeadline)`（:9243）
  - 结果：2-hop 上任何升级/紧急切换/补位（`probeAndPromoteReplacementChains` 的 `stickySwitch`）都无法在 2.4 s 或 5 s 阴影窗口内成功；且 `approved` 状态失败后回滚与尝试共用 7500 ms deadline，回滚也可能来不及，触发 `selectVerifiedRoute` 内 `this.fail('代理出口验证失败，请重试')`（:7742）。
- `patrolLatency`（`ProxyManager.ets:9125–9177`）：
  - `targets` = 活跃节点 + 最多 `PATROL_BATCH_SIZE(4)` 个候选 = 至多 5 个；并发 `appForeground ? 3 : 2`；`compareProbeWindow(targets, 3, policy.probeMaxBudgetMs(6000), MANUAL_GRACE_AFTER_FIRST_MS(0), active, (name, remaining) => probe(name, PRIMARY_PROBE_URL, remaining), current)`；`compareBy` 默认 0 → 无早停；5 个目标 / 3 并发 = 2 波，6000 ms 总窗口切掉第二波。
  - `stickyTick` 的 `pendingReloadRecovery`（`ProxyManager.ets:9045–9058`）：`deadline = new HandoffProofDeadline(Date.now(), 7500, 7500)`，`selectVerifiedRoute(..., 3500, deadline)` → 链式下 3.5 s 探测/证明必失败。
- 拟改：
  - `StickyHealthController.ets`：`FAILOVER_MAX_WALL_MS = 30000`；`probeMinBudgetMs = 8500`、`probeMaxBudgetMs = 8500`、`verifyProbeBudgetMs = 8500`、`promoteProbeBudgetMs = 8500`；`initialProbeBudgetMs` 若仅用于旧 `selectInitialBestFast` 可保持；`performFailover` 里 `FAILOVER_MAX_CANDIDATES = 8` 与 3×8500 ms 的顺序验证叠加会更久，需要真机确认是否限制候选/缩短验证次数。单元测试钉住值需同步更新（见第 6 节）。
  - `stickySwitch`（ProxyManager.ets）：链式 `probeBudget = STARTUP_PROBE_TIMEOUT_MS(8500)`，标准保持 `2400` 或 `PROBE_TIMEOUT_MS`（建议 `this.mode === ProxyMode.CHAINED ? STARTUP_PROBE_TIMEOUT_MS : 2400` 以免改变标准行为）；
    - `shadowEnd = Date.now() + probeBudget * 2`
    - `probePair` 使用 `Math.min(probeBudget, remaining)`
    - 紧急分支同理
    - `proofDeadline = new HandoffProofDeadline(Date.now(), probeBudget * 2 + 1000, probeBudget * 2 + 1000)`
    - `selectVerifiedRoute(..., probeBudget, proofDeadline)`
    - 复核 `selectVerifiedRoute` 中 `rollbackReserve = Math.min(2000, remaining * 0.4)`：对链式切换，失败回滚同样需要约 6 s 证明，建议链式时把 rollback 预算提高到覆盖一次完整证明（同时保证 `attemptBudget` ≥ 8500），或给回滚独立 deadline；注意不要破坏 `reserveIncumbent` 的既有测试。
  - `patrolLatency`：
    - `const concurrency = this.appForeground ? 3 : 2;`
    - `const patrolBudget = policy.probeMaxBudgetMs * Math.max(1, Math.ceil(targets.length / concurrency)) + 500;`
    - 传给 `compareProbeWindow`，并把 `probe(name, remaining)` 的 `remaining` 夹到 `policy.probeMaxBudgetMs`（`probe` 回调里 `Math.min(policy.probeMaxBudgetMs, remaining)`），避免超过 `performProbeDelay` 的 10 s `readTimeout` 上限。
    - `compareBy` 可考虑传 `Date.now() + patrolBudget` 以启用 350 ms 早停，但会改变现有循环/测试时序，第一轮先只扩大窗口。
  - `stickyTick` 的 `pendingReloadRecovery`：链式 `deadline` 预算与 `selectVerifiedRoute` 超时提到 `STARTUP_PROBE_TIMEOUT_MS + 1000` / `STARTUP_PROBE_TIMEOUT_MS`。

### 5.9 热重载 `hotReloadConfig`（:9639–9823）

- 现状：`const proofDeadline = new HandoffProofDeadline(startedAt, 7500, 7500);`（:9675），但后续 `applyKernelConfig`、`fetchGroupMembersDetailed`、成员变化时对 `targets.slice(0, STARTUP_WAVE_SIZE)` 并发探测（每个 8500 ms，:9714–9716），以及 `writeRoute(..., STARTUP_PROBE_TIMEOUT_MS(8500), proofDeadline)`（:9725–9726）；回滚路径（:9752–9812）在多轮 `applyKernelConfig` + `sleep(attempt*250)` + `writeRoute(..., 8500, proofDeadline)` 中**继续用同一个 7500 ms deadline**，链式上必然过期，最终 `pendingReloadRecovery = true`、阻断入口。
- 拟改：
  - 链式 `proofDeadline` 提高到足以覆盖 PUT + 成员读取 + 探测 + 6 s 出口证明 + 余量（例如链式 18000、非链式 10000–12000）；
  - 回滚阶段使用独立的新 `HandoffProofDeadline`（每次回滚尝试或整个回滚循环重新计时），不要把首次热重载的 deadline 延续到回滚；
  - `probeConcurrently` 的 8500 本身正确；确认 `hotReloadConfig` 相关测试（`tools/test-hot-reload*.cjs` / cycle 测试）的时序假设。
- `hotReloadSupported` 能力探测、`ensureHotReloadCapability` 不在本次根因。

### 5.10 链路归因 `measureHop`（:2888–2893）与 `fillAttributionAsync`（:8643–8668）

- 现状：`measureHop` 对 `activeNode`/`frontNode` 用 `PROBE_TIMEOUT_MS = 3500`；链式 activeNode 是 2-hop 链名（需 6 s），链路检测/归因会误报失败。`fillAttributionAsync` 调用处（:8604）传 `2400`，而 `frontName` 在无 transit 信息时等于 chainName（`updateActiveSnapshot` :9473–9498：`front = resolveTransitNameForChain(nodeName); frontName = front || nodeName`），同样是 2-hop 6 s 探测。
- 拟改：`measureHop` 中 `chained ? STARTUP_PROBE_TIMEOUT_MS : PROBE_TIMEOUT_MS`；`fillAttributionAsync` 调用处链式预算改为 `STARTUP_PROBE_TIMEOUT_MS`（标准保持 2400）。该归因是 `publish(RUNNING)` 后的可选遥测，不阻塞闸门。

### 5.11 智能筛查管线 `ScreeningPipeline.ets:29–35`

- `entry/src/main/ets/proxy/filter/ScreeningPipeline.ets`：`export const PROBE_TIMEOUT_MS = 6000;`（注释称由 4000 提到 6000 以匹配旧经验 2-hop 拨号 + TLS）。本机实测 5.5–6.1 s 且并发下余量极小，Network 阶段（:252–264）按 `this.concurrency` 分批，链式可能整批卡在临界值。
- 建议：审计 `DEFAULT_CONCURRENCY` 与 `AppCoordinator.startSmartScreening`（`AppCoordinator.ets:5672` 起，:5736–5739 把 `proxyManager.probeDelay(name, url, timeoutMs, false, pendingProbes)` 传入 pipeline）的链式预算；将管线探测超时提高到 8500（或支持 chained 参数），并同步检查 `tools/test-cycle25-chain-save-smartfilter-dropdowns.cjs`、`tools/test-live-smart-screening.cjs` 与筛选相关 ets 单测的固定值。

### 5.12 `performProbeDelay` 与 `control()` 的读取超时上限（确认项）

- `performProbeDelay`（:6147–6211）：`readTimeoutMs = Math.min(10000, timeout + PROBE_READ_TIMEOUT_PAD_MS(600))`；`timeout = 8500` → `9100`，未触及 10000 上限。`control()`（:10472–10561）同样在 `readTimeout` 上取 `min(10000, ...)` 并对 `deadline` 取剩余。若未来把任何单探针超时提高到 >9400 ms，必须同步放宽 10000 上限，否则 `probeTimeoutMs` 与实际 socket 读超时不一致（客户端先读超时，控制器继续跑 URLTest）。
- `ProxyProbeScheduler`（`ProxyProbeScheduler.ets`）：单飞 key 含 `probeKey(node,url,epoch,priority,timeoutMs)`，timeout 以 250 ms 分桶；不同优先级的同节点探测共享单飞；`runRound` 在已有 `priority <= 新 priority` 的活动 round 时返回 busy-deferred。`createManualProbeScan` 对 busy-deferred 解析为 `-1`，会再次污染 `ManualProbeProgress`（5.4 修复后不会持久化，但本轮也会记一次内存失败）。检查新增的大预算探测与后台探测的优先级冲突（MANUAL_BATCH=1、RESERVE=0、ACTIVE=2、AUTO_SELECT=3）。

### 5.13 `ConfigBuilder.ets:1173`（已决定不改）

- `ConfigBuilder.ets` 第 1173 行 `L.push('unified-delay: true');`。关闭 `unified-delay` 只能省去第二次 HEAD（约 0.3–0.8 s），但会改变 `/delay` 上报数值的语义（从“第二次 HEAD 耗时”变为首次完整耗时），影响所有依赖上报值做比较/UI 的逻辑及历史测试；根因是 App 侧预算不足，**不修改配置**。

### 5.14 其它审计注意点（修复时必须一起检查）

- `selectVerifiedRoute`（:7690–7750）的 `approved` 回滚（:7730–7744）：尝试失败后 `if (approved && proofDeadline.remainingMs() > 0)` 用**同一** `proofDeadline` 写回旧节点；链式慢证明 + 小预算时容易把回滚也判超时，进而 `this.fail('代理出口验证失败，请重试')` 并阻断入口。任何调整预算/预留的地方都要同时考虑“首次尝试 + 回滚”两段各一次完整 web 证明（约 2×6.1 s + PUT/读回）。
- `AppCoordinator.batchPingVisibleNodes`（:4384–4516）依赖 `ManualProbeProgress` 的 `resume/record/finish` 文案与计数；修改 5.4 后需更新文案断言（见第 6 节）。
- `ProxyDiagnostics.ALLOWED_EVENTS` 白名单限制；`probeWebRoute` 新增日志使用 `logInfo/logWarn` 即可，不需要新增诊断事件；若要新增事件必须同步 `ProxyDiagnostics.ets` 白名单。
- 测试与代码中的旧注释（如 `ProxyGatePolicy.test.ets`、`StickyHealthControllerTest`）已经与当前常量不同程度脱节，更新常量后必须全仓搜索所有固定值引用。

---

## 6. 测试与验证基线

### 6.1 当前基线（本轮未改代码前）

以下 Node 回归在审计前全部通过（改动后必须重新运行）：

- `node tools/test-handoff-proof-race.cjs`
- `node tools/test-muse-cellular-probe-window.cjs`
- `node tools/test-muse-parallel-remembered.cjs`
- `node tools/test-cycle21-autoselect-latency.cjs`
- `node tools/test-autoselect-scheduler.cjs`
- `node tools/test-handoff-probe-cancellation.cjs`
- `node tools/test-handoff-controller-deadline.cjs`
- `node tools/test-handoff-comparison-cancellation.cjs`
- `node tools/test-muse-turbo-handoff.cjs`
- `node tools/test-live-smart-screening.cjs`
- `node tools/test-manual-probe-coverage.cjs`

另有全量 `tools/test-*.cjs`；历史交接记录 93/93 通过（以实际重跑为准）。注意 Node 测试夹具用假 `Date`/`setTimeout`、`http.createHttp` mock 等，**测试中的毫秒数只是夹具时间，不是真机延迟**。

### 6.2 修复后必须更新的测试（预计）

- `tools/test-muse-cellular-probe-window.cjs`：
  - 第 16 行 `STARTUP_TOTAL_BUDGET_MS === 10000` → `18000`；
  - 第 18 行 `COLD_BOOT_VERIFY_RETRY_BUDGET_MS === 12000` → `18000`；
  - 第 20 行正则 `const STARTUP_PROBE_TIMEOUT_MS: number = 8500;` 保持满足；
  - 保留源码 token：`this.bootVerificationDeadlineAt = Date.now() + COLD_BOOT_VERIFY_RETRY_BUDGET_MS;`、`boot.firstWaveSize, COLD_BOOT_VERIFY_RETRY_BUDGET_MS, rememberedRaceNode);`、`while (!verified && current() && shouldRetryColdBootVerification`、`const STARTUP_FALLBACK_RESERVE_MS: number = 500;`、`crossBearer ? STARTUP_PROBE_TIMEOUT_MS`、`crossBearer ? STARTUP_PROBE_TIMEOUT_MS : PIPELINED_SLOT0_MAX_WALL_MS`、`started + handoffProbeWindow`、`never falls back to direct traffic, never to plain 1-hop`；
  - 新增对 `STARTUP_ROUTE_PROOF_RESERVE_MS`、`MANUAL_CHAINED_*`、`fastBootRaceConfig` 链式手动超时的断言（或放新测试文件）。
- `tools/test-muse-parallel-remembered.cjs`：
  - 第 171 行 `budgets[1] === 12000` → `18000`；
  - 第 172 行 `retryDeadline - Date.now() > 11900` → `> 17900`；
  - 其余 `[['A', 2200]]`、跨 bearer 不串行、stale generation 断言不变。
- `tools/test-manual-probe-coverage.cjs`：
  - “cold restart”用例：第一个子集探测 `['HK 180' 成功 57, 'SG 179' 失败 -1]`，改后只有正数 57 被持久化 → 重启后 `manualProbeResumeText()` 应为 `已测 1/4`（不再是 `已测 2/4`），`remaining` 应包含另外 3 个（包含之前的失败项），需按实际 `measure` 调用顺序更新断言（预计 `[subset[3], subset[2], subset[1]]` 或与 `counts`/调用次数一致，实际以跑测为准）；
  - “background”用例（172 个目标，最后一个返回 -1）：改后 `beforeProgress` 应为 `已测 219/220`（原本 `''` 因为失败也计数但 total 172? 测试原文用的是 172 目标/220 总数，需对照测试代码与 `resume` 逻辑），重启后 `resumedPlan.remaining.length === 1`（仅剩失败那一个，而不是整批 220）；按实际测试夹具修正；
  - “partial”等用例只断言写入次数/调用数时，注意 `record` 不再写入 `-1`，`writes` 次数可能从 2 变为 1 等，逐条核对；
  - 保留 UI 源码字符串断言：`batchTesting ? '停止测速' : (resume ? '继续测速，' + this.batchResumeText : '测速')`、`canBatchTest: !this.autoSelecting`。
- `tools/test-handoff-proof-race.cjs`：
  - 逐条核对时间断言：如 `recoverAtAlternate` 用例的 `f.at() === 5130`、`writes ['A','B']`、`reads ['A','B','B']`、`f.probes.length === 5`（新 `verifyAndSelectInitialExit` 重置 deadline 与 handoff 恢复证明后预计保持，但需实跑确认）；
  - `full` 全故障用例第 313 行 `f.at() <= 10000` 可能仍通过（预计约 8250）；若因 deadline 重置/恢复预算导致时序变化，按“新的有界总预算/共享墙钟”语义更新断言并保留有界性检查；
  - 同 bearer 槽位 0、reserve 早停、background、nativeDelays 等大量断言应保持；`probeDelay` mock 第 126 行 `remaining > 0 && remaining <= 8500` 约束所有探针（确认新常量不突破 8500）。
- `tools/test-cycle21-autoselect-latency.cjs`：
  - 首个用例 `probeWebRoute` mock 与 `budgets[0] >= 7500 && budgets[0] <= 8500` 保持；
  - 手动链式路径从 `fastScreen` 改为 `compareProbeWindow` 后，核对 `probeDelay` 调用、`probeWebRoute` 次数、`writes` 及 `LATE`/`after` 时序；夹具中 `probeDelay` 立即 resolve 时 `compareProbeWindow` 仍会按全部 names 完成，可能触发 grace timer 但正常清理；
  - “a late replacement or warmup probe cannot replace newer measurements”等挂在 `probeSilentCandidates`/`probeAndPromoteReplacementChains` 的用例，注意 deadlineAt/超时变化后假定时器是否仍清理（不残留 timer）。
- `tools/test-handoff-probe-cancellation.cjs`：`probeSilentCandidates(..., chainProbes=false, ...)` 的 `deadlineAt` 从 3000 → 4000，核对请求取消/收束计时。
- `tools/test-muse-turbo-handoff.cjs`、`tools/test-handoff-controller-deadline.cjs`、`tools/test-handoff-comparison-cancellation.cjs`：
  - 源码正则断言涉及 `tryPipelinedRememberedBoot`、`tryHandoffPlan`、`waitForNetworkProbe`；改动 `tryHandoffPlan` 时不要破坏这些 token，或同步更新正则；
  - `test-handoff-controller-deadline.cjs` 有 `readTimeout` 上限（10000）和 6000 ms 墙钟限制断言，确认 8500 预算下 `performProbeDelay` 的 9100 读超时逻辑与 `control()` 行为。
- 新增回归建议 `tools/test-muse-slow-chain-probes.cjs`（或并入现有）：用假定时器模拟 5.5–6.1 s 的链式 `/delay` 成功，覆盖：
  1. `pingNode` 链式主 URL 6 s 成功、不再走 3.5 s 超时；
  2. `createManualProbeScan` 链式主/备与 round 预算足以成功；
  3. `ManualProbeProgress` 不持久化也不恢复 `-1`（失败后重启会重测）；
  4. `probeSilentCandidates` 链式 `timeout=8500`、`deadlineAt = waves*timeout + 1000`；
  5. 手动链式 `runAutoSelectInternal` 全量 race + 6 s 出口证明在 25 s 内成功；
  6. 冷启动 `verifyAndSelectInitialExit` 重置 deadline 后 6 s 探测 + 6 s 证明在 18 s 内成功，重试预算 18000；
  7. `tryHandoffPlan` reserve winner 获得独立恢复证明 deadline；
  8. `stickySwitch` / `patrolLatency` / `hotReloadConfig` 链式预算断言。

### 6.3 ets 单元测试固定值（两份副本都要改）

`entry/src/test/` 与 `entry/src/ohosTest/ets/test/` 下内容基本重复；Node 测试不会执行它们，但改动常量后需同步以免后续运行/构建时失败：

- `StickyHealthControllerTest.test.ets`：
  - ~596 `expect(FAILOVER_MAX_WALL_MS).assertEqual(10000)` → `30000`（按最终常量）；
  - ~628–629 `probeMinBudgetMs` 5500 → 8500、`promoteProbeBudgetMs` 5500 → 8500；
  - ~632 等相关比较断言按新值核对。
- `MultiSubSmartChainTest.test.ets` ~1356–1360：`probeMinBudgetMs >= 5500`、`promoteProbeBudgetMs >= 5500`、`probeMin - initial` 等，8500 仍满足（若 `probeMaxBudgetMs >= 6000` 也满足）；按实际断言核对。
- `ProxyGatePolicy.test.ets`（`entry/src/test` 与 `ohosTest` 副本）：
  - ~790–791 `STARTUP_TOTAL_BUDGET_MS` 10000/`<= 10000` → 18000/`<= 18000`（或改为对 18000 的精确断言）；
  - ~1079–1082 `COLD_BOOT_VERIFY_RETRY_BUDGET_MS` 12000、`BACKOFF + RETRY <= 12500` → 18000、`<= 18250`；`RETRY > STARTUP` 若两者都是 18000 则该断言需改成 `>=` 或调整策略（**注意**：当前设计两者都是 18000，原断言 `>` 会失败，需要显式决策：例如保持重试预算 18000 且把断言改为 `>=`，或把重试设为 18500 等；交接时未定，实施时首选 18000 并更新断言）；
  - ~762–841 `fastBootRaceConfig` 既有断言已与当前代码（6/10 vs 实际 8/8、chained 4）部分脱节，实施时顺带核对并只修正与本次常量改动相关的部分，避免无谓扩大范围。
- `NotificationPhaseATest` 等对 `PROBE_TIMEOUT_MS = 6000` 的断言已过时（当前 `ProxyConstants.ets` 为 3500）；若修改 `PROBE_TIMEOUT_MS` 或清理，单独评估。
- 记忆：`ohosTest` 中新增/修改的测试必须在对应测试列表注册后才会编译（`entry/src/ohosTest/ets/test/List.test.ets`），本轮没有新增 ets 测试计划。

### 6.4 构建与提交

```powershell
$env:DEVECO_SDK_HOME = 'C:\Users\jxy\AppData\Local\Huawei\DevEcoSdkOverlay'
& 'D:\DevEco Studio\tools\hvigor\bin\hvigorw.bat' assembleHap -p product=default -p buildMode=debug --no-daemon
```

- `BUILD SUCCESSFUL` 后核对 `entry/build/default/outputs/default/entry-default-signed.hap`；不得提交安装包/日志/证书/私钥/签名密码/`build-profile.json5` 本地签名配置/`artifacts*`。
- 按 AGENTS.md：每个可独立审查的完整改动单元 → 检查（`git diff --check`、Node 回归、编译）→ 只暂存明确文件（禁止 `git add -A`）→ 独立 commit（结尾按系统要求附 Co-Authored-By 署名行）→ `git push origin main` → `git ls-remote origin refs/heads/main` 与本地 `HEAD` 一致后记录结果。禁止强推/覆盖远端历史。

---

## 7. 真机恢复后的复验步骤

1. 手机接回后 `hdc list targets` 确认在线；重新建立 controller/mixed 的 `hdc fport`（端口可能变化，先查 mihomo 实际监听）；按需设置 `hdc shell power-shell timeout -o 2147483647`。
2. 安装新构建的签名 HAP；开启 hilog 抓取（应用域 `0x4D55`、mihomo `0x3200`、Chromium `0x4510`），清理/保存旧 `proxy_diagnostics_*.jsonl`。
3. **场景 1（蜂窝冷启动）**：确认 Wi-Fi 关闭 + 移动数据开启；冷启动 Muse；记录内核/配置/验证/闸门打开时间。修复目标：不再进入 40 s fail-closed；期望验证在 18 s 总预算内完成（实测约 12–14 s 级，以真机为准），且日志中出现新的 `web route proof timeout/status/error` 细分信息（若仍失败）。
4. **场景 2（Wi-Fi 直连 → 关 Wi-Fi 切蜂窝）**：Wi-Fi 下等页面完整加载；`hdc` 关闭 Wi-Fi；记录 cut epoch → enable/handoff → 闸门打开耗时。修复目标：handoff primary 或 reserve 证明在数秒级完成（约 6–7 s + 控制开销），不再出现 8.5 s + 19.3 s 的双重失败。
5. 节点级验证：
   - 节点列表单节点测速（应成功返回 mihomo 上报 ~800 ms 级 delay，而不只是“测速超时”）；
   - 批量测速若干节点（记录 4 并发下每个节点实际墙钟与整体耗时；220 全量预计耗时较长，先小批量验证再评估）；
   - 手动“自动选优”（链式）：应走完整 compare race + 出口证明成功；
   - 链路检测/归因（`measureHop`/`fillAttributionAsync`）不再误报；
   - sticky 健康/切换/补位在 600 s 级巡航中不再误杀健康节点；
   - 断网/切换场景下确认失败节点未被 `ManualProbeProgress` 缓存跳过（修复 5.4 后重开 App 应重新测量失败节点）。
6. 复验结束恢复设备状态：重新打开 Wi-Fi（此前断前已恢复 Wi-Fi）、按需恢复 `power-shell timeout`/关闭 fport；证据留在 `artifacts/proxy-netdebug/`（不提交）。

---

## 8. 证据文件索引（全部本地未跟踪）

- `artifacts/proxy-netdebug/proxy_diagnostics_cellular.jsonl`（183 行，蜂窝冷启动阶段）
- `artifacts/proxy-netdebug/proxy_diagnostics_handoff.jsonl`（50 行，Wi-Fi→蜂窝 handoff 阶段）
- `artifacts/proxy-netdebug/proxy_diagnostics_before.jsonl`（49 行，之前阶段）
- hilog 抓取：`hilog_cellular_boot.txt`、`hilog_wifi_off_handoff.txt`、`hilog_after_wifi_enable.txt`、`hilog_wifi_back.txt`、`hilog_buffer_now*.txt`、`hilog_now3.txt`、`hilog_buffer_now2.txt`、`mihomo_logs.txt`、`mihomo_logs2.txt`、`muse_tail.txt`、`t0_cellular_boot.txt`、`t1_cellular_launch.txt`、`t2_cellular_launched.txt`、`t3_cellular_after.txt`、`t_after_handoff.txt`、`t_wifi_off_card.txt`
- 截图/布局：`muse_cellular.jpeg`、`muse_after_handoff.jpeg`、`muse_now.jpeg`、`muse_wifi.jpeg`、`muse_layout.json`、`layout_text.txt`、`_domains.txt`
- 调试脚本：`ws_logs.py`、`probe_conc.py`
  - `probe_conc.py` 曾因“取第一个 ≥40 成员的组”误选到 663 成员备用组；再次并发测试时必须明确选择 `自动容灾优选`（约 60 成员）。
- **`artifacts/proxy-netdebug/mihomo_active.yaml` 含 controller 密钥/代理凭据等敏感信息：禁止 `cat` 到对话、禁止复制、禁止提交。**

---

## 9. 恢复第一步（Checklist）

1. 读本文件，并核对 `git status`、`git log -1`、`git ls-remote origin refs/heads/main` 与设备在线状态；保持 `AGENTS.md`、`artifacts*`、`HANDOFF-SWARM-PAUSE-2026-12-17.md`、`tools/benchmark-node-filter.cjs` 不被暂存。
2. 按第 5 节顺序实施：先 `ProxyManager.ets` 常量与各路径预算（5.1–5.3、5.5–5.10），再 `ManualProbeProgress.ets`（5.4），再 `StickyHealthController.ets`（5.8），最后处理 `hotReloadConfig` / `stickyTick` / 手动 `select()` / `ScreeningPipeline`（5.9、5.11、5.14）。
3. 更新第 6.2 节 Node 测试并新增慢链成功回归；运行全部相关 `node tools/test-*.cjs`（先跑列出的 11 个，再跑全量）。
4. 更新第 6.3 节 ets 单测固定值；执行 `hvigorw.bat assembleHap` 编译验证。
5. 按 AGENTS.md 分单元/或一个完整审计修复单元定向暂存、commit、push，并用 `git ls-remote origin refs/heads/main` 核对远端 SHA；推送失败立即如实报告排查，不强推。
6. 用户在手机接回后按第 7 节复验两个场景和节点测速，并把真机证据写入 `artifacts/proxy-netdebug/` 后再汇报结论（明确区分源码审计、自动化测试与真机实测；未测项不得宣称通过）。

---

## 10. 交接状态一句话

**根因已定位（App 侧探测/证明/健康检查预算系统性低于真实 2-hop 蜂窝链路 5.5–6.1 s 墙钟，加上失败 `-1` 被 24 小时缓存跳过），修复方案与逐文件行号已列出，但代码尚未修改、测试尚未更新、修复效果尚未真机验证；手机已断开，等待恢复后实施与复验。**
