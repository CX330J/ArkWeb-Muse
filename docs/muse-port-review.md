# Muse 原工作树：测试修复与移植交付报告

Muse `fb5f496` 最近 30 条，89 条文件记录，57 个路径。目标 origin/main：ChatGPT `a1f2a2f` · Gemini `765e815` · Omni `098aba4`。

**从 `980cc43` 接续，原五组已复跑通过。** 本地 `2c52c23` 另修复链式备用探测无法发出及最终读回截止检查，不在产品快照中。仅在 `codex/muse-06-port-matrix` 本地提交；未改其他工作树，未构建、安装、运行模拟器或推送。三仓待主模型审核。[执行规格](muse-port-spec.md) · [逐条提交清单](muse-port-index.md) · [只读复核工具](../tools/muse_port_matrix.py)。

## 官方文档依据

通过 HarmonyOS 开发者知识库检索，以下为官方文档 ID（前缀 `alliance/document/cn/`），列出对测试有约束的部分。**毫秒数、是否必须通过代理、候选排序和一次性消费策略均来自项目实现，不是系统承诺。**

|文档|可据此检验的边界|
|---|---|
|`harmonyos-guides/application-network-reconnection`、`harmonyos-guides/network-information-query-connection-management`、`harmonyos-references/js-apis-net-connection`|切换可能同时涉及丢失和能力变化。先订阅回调再注册；区分默认网号、能力变化和已验证状态，不能把一次回调直接当成出口成功。|
|`harmonyos-guides/uiability-lifecycle`、`harmonyos-guides/arkts-appstorage`、`harmonyos-references/ts-state-management`|前后台有独立回调；`setOrCreate` 接受与属性匹配的值，包括数字。页面回调重叠和时长清零需按本应用自己的状态机测试。|
|`harmonyos-references/js-apis-http`、`harmonyos-guides/http-request`|HTTP 请求有缓存和超时选项，`destroy()` 终止请求并释放资源。验证每条失败、取消和成功分支的释放及是否影响无关请求。|
|`harmonyos-references/arkts-apis-webview-proxycontroller`、`harmonyos-references/arkts-apis-webview-proxyconfig`|`applyProxyOverride` 有完成回调；`clearImplicitRules()` 会清除本地地址隐式绕过。入口安装与应用层批准具体出口应分开验证。|

## 现状缺陷 → 改动方案 → 轻量对比

下列名称对应 `tools/test-<名称>.cjs`，用 `node` 直接执行。运行环境 Node v26.15.1，沿用仓内 TypeScript 转译器和 OS、HTTP、原生及假时钟替身。仅靠退出码会漏报悬空 Promise，复跑也检查了 PASS 数量和结尾。

|本地提交 / 测试|基线和继续排查发现|调整后的合同与结果|
|---|---|---|
|`a680f42` `wave9-c1-audit-fixes`|备用启动夹具缺 `getActiveLoadedNodes`，补齐后又命中旧 4000 ms 断言|分别覆盖标准/链式池、3 个挂起阶段 × 4 类接管；启动等待 1600 ms 不缩短原停止 10000 ms。7 项通过。|
|`377f581` `network-handoff`|仍找 80 ms 新 Wi-Fi 定时器和 500 ms 证明重试；单个 resolver 覆盖并发探测，曾退出 0 但没跑完；原子改名、能力探测和手选测速阶段混淆|新 Wi-Fi 50 ms、未知 SSID 首次复读 80 ms、按所属代次重试 200 ms；分别结算在用及候选，防止未完成静默退出。区分 405 预检与提交、手选后 650 ms 刷新、29/30 ms 增益和冷却边界。40 项通过。|
|`f4df55f` `ability-lifecycle`|存储替身只接受两个字符串键，拒绝后台时长数字写入|只为 `muse_background_duration_ms` 接受数值 0；混合 Ability/页面和纯页面两轮切换均只消费一次，销毁竞态仍覆盖。27 项通过。|
|`6d4291b` `handoff-proof-race`|假定 180 ms 内不测备用、成功不记样本，且沿用 250/2200/3200 ms 旧预算|记录本次成功证明耗时，不把候选测速当成证明。跨承载 25/1100/1800 ms，同网前台 75/1500/1900 ms，隐藏页同网 1000 ms 启动备用。覆盖余量 399/401 ms、迟到成功、HTTP 缓存/复用/非代理、双读回和独立请求释放。28 条 PASS 输出，另含隐藏页计量场景。|
|`88d7da5` `wave8-b1-edge-fixes`|切网后期望提示表为空，实际保留两个正延迟；蜂窝验证仍断言 2200 ms|清除孤立旧提示，暖值不计存活，失败值保留 0，新样本不授权出口。验证 500 ms 覆盖、同代共享等待、旧代迟到成功不能覆盖新代失败。10 项通过。|

### 边界补测和关联路径

逐组用独立 Node 子进程拦截 `fs.readFileSync`，仅在内存将 1600 改回 4000、50 改回 80、移除时长清零、25 改回 250、把暖节点也计为存活。五组均按预期触发 `AssertionError` 且退出 1。另移除在用节点探测的完成回调，命中 `unsettled handoff test`。未落盘任何变体。

```powershell
$focus = 'wave9-c1-audit-fixes','network-handoff','ability-lifecycle','handoff-proof-race','wave8-b1-edge-fixes'
$related = 'wave7-a1-cache-progress','wave7-a1-deadline-mihomo-policy','wave7-a1-network-watcher',
  'wave7-a1-web-egress-gate','wave7-a2-core','wave7-a3-background-duration','wave7-a3-handoff-recovery',
  'wave8-b2-ui-sub','wave9-c2-gate-ime-fixes','cycle24-handoff-preserve-and-budget',
  'handoff-boot-supersession','handoff-probe-cancellation','handoff-comparison-cancellation',
  'handoff-controller-deadline','handoff-queued-connect','muse-f04-zerocut','muse-async-yaml-write',
  'muse-handoff-recovery-speed'
foreach ($case in ($focus + $related)) {
  node "tools/test-$case.cjs"
  if ($LASTEXITCODE -ne 0) { throw $case }
}
python -B tools/muse_port_matrix.py
```

`a99002b` 的矩阵核对 279 条提交、902 个文件变动记录、333 个路径。另抽查五个测试提交、`04372cf`、`e95bdb1`、`3c80344` 的父/子 blob；检查三仓 `e95bdb1` 对应区间及非法参数拒绝，核对目标脚本各 10 个路径存在。没有运行三仓脚本。矩阵是文件证据及审查优先级，不代表对全部提交作过功能等价证明。

## 自审与接续

**100 次模型响应检查点已触及。** 截至本次写入，记录中有 100 个不同的 `response_id`、99 次已返回的工具调用，仍为 1 个 `turn_id`；最大单次输入 182416 tokens，未触及 250K。若继续，请回到原工作树 `D:\castor-logs\codex-castor\worktrees\muse-06-port-matrix` 的 `codex/muse-06-port-matrix`，从 `git status -sb` 和 `git log --oneline fb5f496..HEAD` 核对实际状态，再由主模型审核，不推送。`7d4216b` 已含完整测试、矩阵、规格与初版报告，本次仅补计数。

|维度|发现与处置|
|---|---|
|① 非单一真相|`tools/test-network-handoff.cjs:100` 的夹具由多个脚本按源码边界提取。会长：下一次调整夹具时先将共享部分显式导出，再逐一回归调用者；本轮保留原边界。|
|② 死码或旧说明|`handoff-proof-2026-12-16.md:16` 为历史 250 ms 说明。不长：只作历史对照，下次更新运行手册时明确新预算。|
|③ 重复、命名与常量|`tools/test-handoff-proof-race.cjs:169` 起刻意保留独立数值预期。不长：预算变化时联合评审，不从被测源码直接导入预期值。|
|④ 越界夹带|无。仅测试、分析工具与交付文档，未写入 SDK、签名、构建产物或外仓。|
|⑤ 静默失败|`tools/test-network-handoff.cjs:95` 原有未完成异步用例可静默退出。会长：本轮已加退出检查及遗漏回调负测；其他套件仍须核对终止标记。|
|⑥ 不表意局部名|`tools/test-handoff-proof-race.cjs:33` 的既有夹具在多处用短名。不长：后续独立整理时按角色命名，本轮不扩展重命名范围。|

会话元数据在交付报告写入前的检查点：1 个 `task_started`、1 个不同 `turn_id`，97 个不同 `response_id`，96 个已配对工具调用；当时最大单次输入 177342 tokens。模型记录为 `gpt-6.3-astra`，未见回退事件，路由层强制禁回退开关未独立验证。模型响应和工具往返超过 20，不等于 20 多轮用户对话。设备、原生执行、真实网络耗时和三仓实际移植均不在本次验收范围。
