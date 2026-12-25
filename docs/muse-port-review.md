# Muse 原工作树：测试修复与移植交付报告

Muse `fb5f496` 最近 30 条，89 条文件记录，57 个路径。目标 origin/main：ChatGPT `a1f2a2f` · Gemini `765e815` · Omni `a1b821c`。

**一审修订：279 条父树复算通过，慢链 18/18，Muse 回归 42/42，等待 Codex-C 二审和复测。** 本轮从 `03be27d` 接续，原工作树 `D:\castor-logs\codex-castor\worktrees\muse-06-port-matrix`、分支 `codex/muse-06-port-matrix`，只做本地提交。[执行规格](muse-port-spec.md) · [逐条提交清单](muse-port-index.md) · [只读复核工具](../tools/muse_port_matrix.py)。

相对产品基线 `fb5f496`，`git diff --name-only fb5f496...HEAD` 共 **20 个路径**：3 份文档、2 份 ArkTS、1 个 Python 工具、14 个 Node 测试。`980cc43..e31eeff` 的 5 个提交、15 个路径只对应旧的中间区间。本轮相对 `03be27d` 改动 3 份文档、矩阵工具和 `ProxyManager.ets` 注释；索引只更新快照行，14 个 Node 测试保持原样。产品快照不含 `2c52c23` 的备用探测准入及终读截止修复，也不含 `1f0c9a9` 的未发包候选重入修复。

## 官方文档依据

通过 HarmonyOS 开发者知识库检索，以下为官方文档 ID（前缀 `alliance/document/cn/`），列出对测试有约束的部分。**毫秒数、是否必须通过代理、候选排序和一次性消费策略均来自项目实现，不是系统承诺。**

|文档|可据此检验的边界|
|---|---|
|`harmonyos-guides/application-network-reconnection`、`harmonyos-guides/network-information-query-connection-management`、`harmonyos-references/js-apis-net-connection`|切换可能同时涉及丢失和能力变化。先订阅回调再注册；区分默认网号、能力变化和已验证状态，不能把一次回调直接当成出口成功。|
|`harmonyos-guides/uiability-lifecycle`、`harmonyos-guides/arkts-appstorage`、`harmonyos-references/ts-state-management`|前后台有独立回调；`setOrCreate` 接受与属性匹配的值，包括数字。页面回调重叠和时长清零需按本应用自己的状态机测试。|
|`harmonyos-references/js-apis-http` 的 `HttpRequestOptions`、`harmonyos-guides/http-request` 的“设置读取超时时间”|`readTimeout` 是从请求开始到结束的 HTTP 请求总时限，含 DNS 解析、建连和传输；`connectTimeout` 另限建连，不能与总时限相加。`destroy()` 终止请求并释放资源，需验证各分支释放时不影响无关请求。|
|`harmonyos-references/arkts-apis-webview-proxycontroller`、`harmonyos-references/arkts-apis-webview-proxyconfig`|`applyProxyOverride` 有完成回调；`clearImplicitRules()` 会清除本地地址隐式绕过。入口安装与应用层批准具体出口应分开验证。|

接续复核：`harmonyos-guides/net-connection-manager` 以默认网号有效、含 `NET_CAPABILITY_VALIDATED` 且不含 `NET_CAPABILITY_CHECKING_CONNECTIVITY` 判断可上网。`NetworkWatcher.ets:469` 和 `test-wave7-a1-network-watcher.cjs:127` 覆盖两个标志同时存在时不通过。ArkWeb 加载前要等 `ProxyController` 变更回调，回调本身不证明具体出口可用。

`js-apis-http` 与本机官方 SDK `@ohos.net.http.d.ts:439` 一致：`reuseConnections?` 从 26.0.0 起提供，默认复用。`:2523` 的 `connectionExtraInfo?` 从 API 24 起可选，`:2598/2606/2614` 分别为复用、代理和缓存标志。`1f0c9a9` 的 `ProxyManager.ets:8446` 显式禁缓存和复用；`:8467` 在详情存在时拒绝复用、非代理或命中缓存的回复，详情整体缺失时仍可能按状态码通过。不要把缺失信息或 HTTP 替身成功当作真实出口证据。请求对象的 `destroy()` 与底层连接是否复用是两项不同检查。

Git 官方手册 `git-rev-list --parents`、`git-ls-tree -r -z` 和 `git-diff-tree -c` 分别用于核对父序、递归读取对象和判定合并差异。合并只列相对每个父版本都发生变化的路径，不能据此判断是否有冲突。

## 一审修订方案与验证对比

|审查点|`03be27d` 的证据边界|修订与本轮实测|
|---|---|---|
|P1 全历史|279 条来自 Git 原始差异及提交集合、数量等自洽检查；只有最近 30 条独立重算父树。|`2994509` 在默认和 `--recent` 检查中均独立核对有序父列表，再从 280 个版本的 Git 树复算 **279/279** 条。902 条文件记录、333 个路径与旧清单一致；另用 `git diff-tree --stdin -r -c --raw --no-renames --no-abbrev --always -z` 交叉核对，新增 115、删除 32、修改 745、双父修改 10。`--recent` 的输出范围仍为 30 条、89 条文件记录、57 个路径。|
|P2 HTTP 时限|把整个 HTTP 请求误写为仅读取套接字。|`cba78ef` 订正 `ProxyManager.ets` 中 `PROBE_READ_TIMEOUT_PAD_MS`、`performProbeDelay`、`probeWebRouteAttempt`、`control` 四处共 6 行注释。与 `03be27d` 比较，两份 ArkTS 去注释的 TypeScript 转译输出一致，未动请求参数、时钟或截止判断。|
|P2 可复现性|原报告只有 10 组参数、14 组错配的结果，没有留存原脚本。|`68139cf` 增加 `python -B tools/muse_port_matrix.py --self-test`，等价重建并通过 10/10、14/14，另对旧合并 `498d101` 通过 6/6。不是找回或逐字重放原脚本。|
|回归与反测|一审报告慢链 18 项、回归 42 组、4 项源码回退。|原 18 项保持通过；本轮新增 3 个逻辑边界断言（脚本输出 20 条 PASS 行），再跑包含慢链的 42/42 组，逐组检查退出码、行数和末条。四个内存变体各只替换一次，均退出 1，分别命中 `test-muse-slow-chain-probes.cjs:250`、`:254`、`:275` 和新增迟到边界断言；没有改写源文件。|

### 可复现负测

- **10 组命令行**：空串、6 位、41 位、大写、非十六进制、前导空格、尾随换行、孤立 `--ranges`、选左开边界、在 `--recent` 选本地 T0。每例须退出 2、标准输出为空、错误原因匹配；另验同一提交的 7 位与 40 位正例。
- **14 组内存错配**：索引 1、规格和报告快照 2、漏派与重复派发 2、两表 T0 配对 2、`$focus` 顺序 1、重复定义与删减公共清单 2、公共和专属用例重复 1、三仓各缺一个专属入口 3。只改字符串或树副本，逐例要求命中对应拒绝原因，再用原件检查。
- **6 组旧合并错配**：倒置父提交顺序、漏文件、重复文件、错误操作类型、倒置父 blob 序、用父 blob 替换子 blob。与 14 组分开计数。`--index`、`--json` 和 `--commit` 是导出，不会触发完整复算。

## 前期修复与轻量测试对比

**42/42 组 Muse Node 脚本跑到最后一条预期输出。** 其中原五组在 `fb5f496` 为 5/5 失败，在 `980cc43` 和接续补丁后均为 5/5 通过；原报告的 18 组两次均通过。以 `git show` 取原测试，在 Node 内存编译，并把原 `test-network-handoff.cjs` 也交给引用该夹具的脚本。生产源在比较起点与 `fb5f496` 一致。另扩测最近提交涉及的 12 组，初跑 5 过、7 败，复用原夹具仍能复现 7 败；再测 7 组相邻路径，初跑 5 过、2 败。未把这 9 处都归为断言漂移。

|本地提交|现状缺陷|改动方案和轻量结果|
|---|---|---|
|`e74b61d`|`pool-recovery` 和 `muse-cellular-cache-fastpath` 要求跨网值不可见，和最新节点展示策略冲突。|分别验证空闲切换和持久化重启：82 仍显示，存活 0，47 的新样本清掉暖标记且存活变为 1，出口仍未授权。两组均 4/4；内存去掉暖值隔离后，存活数反测报 1 ≠ 0。|
|`2c52c23`|**产品路径缺陷**：`tryHandoffPlan` 跨网 25 ms 后启动，软截止 1100 ms，只余 1075 ms。原 `performProbeDelay` 对全部链式请求要求 1500 ms，直接报预算不足，控制器请求数为 0。原五组中用替身替换 `probeDelay` 的用例无法发现。读回恰逢截止时，定时器未先执行也可能被接受。|`ProxyProbeScheduler.ets` 给只读切网备用请求独立键；`ProxyManager.ets` 仅放行不写缓存且预算有限、至少 800 ms 的该类短探测，普通链式仍须 1500 ms。`writeRoute` 最后一次读回后重新检查剩余时间。`muse-slow-chain-probes` 15 项通过：799/800、1499/1500 两侧、独立取消、真实调度器发出一个 1075 ms 请求；在 1100 ms 接管后，证明 699 成功、700/701 失败。分别在内存撤销分流、撤销终读检查，均退出 1，分别命中零请求和 700 ms 误放行。|
|`54abd57`|旧夹具仍断言 3500/3200 ms、500 ms、固定“显示全部节点”，并把 `fail()` 清理锁定在方法首句。|检查 1900/1901 ms 健康边界、24/25 ms 备用启动、独立证明和失败清理顺序；将清空筛选与空订阅分开。5 组完整通过。|
|`70e93a2`|手动批测缺少 `proxySnapshot` 与预算不足常量，使用旧 6000 ms 门槛，错误地把同网超时等同于未测。|单节点 6000、批测主备各 5000 ms；同网仅续测 27/202，换网不得沿用旧进度。220/220 全量、八种失效、独立取消和三轮后台内存压力替身通过。|
|`e31eeff`|旧矩阵只有 279 条历史视图，用 Omni 本地 `f227ece` 比对，遗漏其远端 149 条进展。|四个 `origin/main` 已用 `ls-remote` 核对，目标对象只读。产品最近 30 条按 `git log -30` 顺序，11 P0、9 P1、1 P2、2 T、6 M、1 X。逐项重算父树差异：52 条生产、36 条测试、1 条规则。三仓生产路径均有承接文件；30 个目标测试入口存在，**未执行目标脚本**。|

### 两次内存反测：一次只撤销一项修复

用两个独立 Node 子进程运行 `tools/test-muse-slow-chain-probes.cjs`，只拦截各自的 `fs.readFileSync`，各命中一次 `ProxyManager.ets`，不写回源码。下表是上次结果及从 `e31eeff` 再次复现的同一对照；失败必须匹配指定断言，不能把任意非零退出算作命中。这里的“内存”指源码变体只存在于进程中，不是设备内存占用测试。

|撤销项|相同输入与实测失败|保留修复时的结果|
|---|---|---|
|① 将 `tryHandoffPlan` 的 `HANDOFF_RESERVE` 换回 `RESERVE`，保留终读检查|跨承载 25 ms 启动，余量 1075 ms 低于普通链式门槛 1500 ms。`:244` 报 `the reserve must actually reach the controller`，实际 `[]`，期望 `[1075]`，退出 1。|HTTP 替身收到一次 1075 ms 请求；普通链式同预算仍返回 `-3` 且零请求。|
|② 只去掉 `writeRoute` 最后一次读回后的 `remainingMs() <= 0` 拒绝条件，保留分流|1100 ms 接管，硬截止 1800 ms。`:248` 报 `recovery latency: 700`，实际 `true`，期望 `false`，退出 1。|699 ms 成功，700、701 ms 均拒绝；`858cd74` 让恢复证明共享原始绝对截止，跨承载 1700 ms 进入恢复、101 ms 迟到到 1801 ms，以及同网 1800 ms 进入恢复、101 ms 迟到到 1901 ms，均拒绝且不写入 101 ms 样本。|

表中行号对应 `e31eeff`。退出两个变体后直接运行原脚本，退出 0；原 18 项加 3 个新增逻辑边界均通过，脚本输出 20 条 PASS，末条为 `a remembered-route proof beyond the ceiling remains fail-closed`。`1f0c9a9` 再次反测，分别在 `:250` 和 `:254` 命中相同断言并退出 1；本轮新增的回退变体还命中未发包集合断言和迟到恢复断言。假钟只断言绝对截止、授权结果、样本记账与候选重入资格。

### 预算不足不等于探测失败

|依据与缺陷|改动方案|轻量测试对比|
|---|---|---|
|`ProxyManager.ets` 的预算不足返回值 `-3` 表示没有发包。隐藏页同网在 1000 ms 调用备用，1500 ms 软截止只剩 500 ms。原逻辑在调用前就记入 `sampled`，下一轮据此排除未测节点。|`3d684a4` 在 reserve probe 自身 Promise 结算处独立移除明确的 `-3`，不再依赖 `ProxyRankingPolicy.ets:77` 在恰到期时丢弃的 rows；保留已发出但未及时完成的项，未降低 800/1500 ms 门槛或延长截止。|旧版首轮零控制器请求却排除主备两项，下一轮发出两个备用 URL 请求；新增 exact-expiry 负测验证首轮 1900 ms 结束、零请求、无样本且只排除主项，未发包候选仍可进入下一轮。|
|定时回调晚到可能跨越准入线；同网与跨承载的余量不同。|真实调度器接 HTTP 替身，延后 25 ms 定时任务的实际执行时刻，另测同网前台，并让 Promise 在窗口端点结算。|跨承载在 300/301 ms 启动分别剩 800/799 ms：前者请求失败并标快速失败，后者零请求、不标失败。前台同网发出 1425 ms 请求，1500 ms 接管；恢复 399 ms 只写 399，400/401 ms 均拒绝且不写样本。exact-expiry 隐藏同网备用返回 `-3` 时 rows 为空，但候选不被错误耗尽；另验非有限值、负预算。|
|旧矩阵允许空 `--commit` 回落全量，且漏检 T0 配对、运行清单和目标入口漂移。|`4403364` 限定 7–40 位小写十六进制前缀；`5a376be` 由历史 T0 路径反查两份文档和运行顺序，读取目标树核对每仓 6+4 项。|10 组异常参数退出 2，7/40 位有效前缀定位相同提交。14 个内存错配均被拒绝，恢复后两种矩阵通过。索引 279 行与生成值逐字一致，最近 30 行顺序与产品 `rev-list` 一致。|

单独撤销快速失败判断、已测集合移除逻辑，各自命中 `test-muse-slow-chain-probes.cjs:274` 和 `:275`，均退出 1；四个内存回退分别命中 reserve 预算请求、恢复时限、未发包候选和迟到恢复的预期断言。最终 42 组检查退出码、输出行数并复核末条，其中原五组及慢链组另核对精确终止标记。没有把脚本输出行数当作断言总数。

### 复核与派发

`ddd7c22` 后重跑时，Omni 本地跟踪引用从 `098aba4` 前进到 `a1b821c`，旧矩阵按预期报 `Omni origin/main moved`。对比两个固定树的 38 个变更路径，历史视图有 63 条提交涉及 14 个变动目标路径；最近视图只涉及 `9842291` 的 Web 宿主、`04372cf` 的 Ability、`46a9b69` 与 `87c2174` 的节点列表。两个视图的分类均未变化。复核新落点后同步仓内快照，未改外仓、未放宽引用检查。旧快照的历史取证结果不代表本轮联网核验。

`python -B tools/muse_port_matrix.py --recent` 按产品树比较；不带参数保留 274 条历史产品提交及原五条测试的合并视图。`6810dfc` 在两个视图中的最终 blob 仅两项不同，正是本地修改过的 `test-handoff-proof-race.cjs`、`test-wave8-b1-edge-fixes.cjs`。`e95bdb1 --ranges` 的 ChatGPT/Gemini/Omni 分别为 707/715/710 个区间，逆序应用至目标行序列后均与产品最终版一致。五类错误参数、漏派、重复派发、快照行漂移、索引变动、目标引用漂移均被拒绝。自动检查验证清单和对象，不证明各函数行为等价。

按[派发单](muse-port-spec.md) A → B → C → D 实施：ChatGPT 先查重复暂停与停止屏障；Gemini 保留现有原生首次截止和默认网络验证；Omni 以 `a1b821c` 为准，先解决旧工作区和未提交修改，再区分通用暂停与带键暂停。三仓 C 项均要防止独立证明成功后仍把候选测速写回。每仓另审 `2c52c23` 与 `1f0c9a9`。隐藏页同网仍可能不发首轮备用请求；是否提前启动属策略决策，不在此次修复内。

## 原五组修复记录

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
$extra = 'pool-recovery','ime-viewport-recovery','muse-cellular-cache-fastpath','proxy-config-hygiene',
  'muse-parallel-remembered','muse-slow-chain-probes','muse-turbo-handoff','standby-reuse-fingerprint',
  'coordinator-state-contract','manual-probe-coverage','proxy-control-availability','wave7-a4-coordinator-ui-wiring',
  'autoselect-scheduler','iter2-proxy-fixes','redteam-r01-r09','hop-route-ownership','chain-durable',
  'controller-ready-deadline','network-direct-authorization'
$last = 'Wave C1: 7 regression tests passed','Network handoff: 40 behavior tests passed.',
  'PASS 27 ability teardown and initialization race checks',
  'PASS returning to the foreground expedites a pending background comparison once','RESULT passed=10 failed=0'
$suites = $focus + $related + $extra
if ($suites.Count -ne 42 -or @($suites | Sort-Object -Unique).Count -ne 42) { throw 'suite list drift' }
foreach ($case in $suites) {
  $lines = @(node "tools/test-$case.cjs")
  if ($LASTEXITCODE -ne 0 -or !$lines.Count -or @($lines -match '^FAIL|failed=[1-9]').Count) { throw $case }
  if ($case -in $focus -and $lines[-1] -ne $last[$focus.IndexOf($case)]) { throw "unfinished: $case" }
  if ($case -eq 'muse-slow-chain-probes' -and ($lines.Count -ne 18 -or @($lines -notmatch '^PASS ').Count -or
      $lines[-1] -ne 'PASS a remembered-route proof beyond the ceiling remains fail-closed')) { throw $case }
  "$case ($($lines.Count) lines): $($lines[-1])"
}
python -B tools/muse_port_matrix.py
if ($LASTEXITCODE) { throw 'history audit' }
python -B tools/muse_port_matrix.py --recent
if ($LASTEXITCODE) { throw 'recent audit' }
python -B tools/muse_port_matrix.py --self-test
if ($LASTEXITCODE) { throw 'negative checks' }
```

`a99002b` 的原始清单为 279 条提交、902 个文件变动记录、333 个路径，当时只抽查五个测试提交、`04372cf`、`e95bdb1`、`3c80344` 的父/子 blob。`2994509` 后的完整检查重算全部路径和父子对象 ID，不重新散列文件内容或验证文件模式。三仓各 10 个目标入口只核对存在性，没有运行目标脚本。矩阵不证明功能等价。

## 自审与接续

原会话 `980cc43` 检查点：100 个不同 `response_id`，99 次工具返回，1 个 `turn_id`，最大单次输入 182416 tokens。上次接续到 `e31eeff` 并留下本报告草稿，记录为 100 个不同 `response_id`、100 次工具返回、1 个 `turn_id`，最大单次输入 186336 tokens。两次均触及 100 响应检查点，未触及 250K 单次输入；不是 100 次用户对话。

|维度|发现与处置|
|---|---|
|① 非单一真相|`tools/test-network-handoff.cjs:100` 的夹具由多个脚本按源码边界提取。会长：下一次调整夹具时先将共享部分显式导出，再逐一回归调用者；本轮保留原边界。|
|② 死码或旧说明|`handoff-proof-2026-12-16.md:16` 为历史 250 ms 说明。不长：只作历史对照，下次更新运行手册时明确新预算。|
|③ 重复、命名与常量|`tools/test-handoff-proof-race.cjs:169` 起刻意保留独立数值预期。不长：预算变化时联合评审，不从被测源码直接导入预期值。|
|④ 越界夹带|无无关改动。`2c52c23` 修改 `entry/src/main/ets/proxy/core/ProxyManager.ets` 与 `entry/src/main/ets/proxy/core/ProxyProbeScheduler.ets`，`1f0c9a9` 只追加前者及配套测试，两步须主模型独立审查。未写入 SDK、签名、构建产物或外仓。|
|⑤ 静默失败|`tools/test-network-handoff.cjs:95` 原有未完成异步用例可静默退出。会长：本轮已加退出检查及遗漏回调负测；其他套件仍须核对终止标记。|
|⑥ 不表意局部名|`tools/test-handoff-proof-race.cjs:33` 的既有夹具在多处用短名。不长：后续独立整理时按角色命名，本轮不扩展重命名范围。|

### 剩余风险与二审交接

Codex-C 在原工作树用 `git status -sb`、`git log --oneline 03be27d..HEAD`、`git diff --stat fb5f496...HEAD` 复核修订和整分支范围，再运行上面的轻量检查。未推送。此次复验仅用四仓固定的本地远端跟踪引用，不能断言实时远端未变。Omni 本地 HEAD 与其跟踪引用不同，矩阵仍读取固定树；不在旧工作区移植。

`03be27d` 定稿前检查点：77 个不同 `response_id`、89 次工具返回、1 个 `turn_id`，最大单次输入 130707 tokens。本轮修订中途独立检查点为 52 个不同 `response_id`、53 次工具返回、1 个 `turn_id`，最大单次输入 98965 tokens。记录仅见 `gpt-6.3-astra`，未见回退事件；无法独立验证路由层禁回退配置。

本次二审修复后重跑 `python -B tools/muse_port_matrix.py`、`--recent` 和 `--self-test`，三者均在 `verify_snapshots` 停止：ChatGPT 当前本地 `refs/remotes/origin/main=638d44955b5e64d297aa8d391b736faa4be2ee1f`，而本报告固定证据为 `a1f2a2f13a3d423e0045095f8b959312b6a35e0e`。未刷新固定目标、未修改外仓、未放宽快照门控；因此本轮矩阵复算状态是“受外部引用漂移阻断”，不是通过。

**未验证范围：** 两份 ArkTS 文件本次 TypeScript 转译语法诊断数为 0，不等于通过 ArkTS 编译。没有执行 Hvigor、HAP 打包、原生编译、安装、真机或模拟器测试；未测真实代理出口、切网耗时、页面表现、功耗及设备内存。ChatGPT、Gemini、Omni 只读核对 Git 对象和入口，没有执行目标脚本、移植、合并或推送。
