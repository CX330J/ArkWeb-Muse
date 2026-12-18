# ArkWeb 四应用持续优化暂停交接

更新时间：2026-12-18（+08:00）  
状态：**按用户要求暂停**。本次暂停前已完成 Muse 代理扫描互斥单元的提交、构建、模拟器安装和证据留存；ChatGPT、Gemini、Omni 的隔离工作树仍保留，未合入主仓。

## 当前主仓与远端

| 仓库 | 主仓分支 / HEAD | 远端核验 | 工作区保护边界 |
|---|---|---|---|
| `F:/xiangmu/ArkWeb-Muse` | `main` / `6e28886957b01fee04a4820d2c5ca2d83c5834d3` | `origin/main` 同 SHA | `AGENTS.md`、交接/压力证据目录和 `tools/benchmark-node-filter.cjs` 保留本地未提交；不得用 `git add -A` |
| `F:/xiangmu/ArkWeb-ChatGPT` | `main` / `dbe434f1eafee2fac2d2758a4aa929c188b4b9ca` | `origin/main` 同 SHA（核验于本次暂停前） | 仅 `AGENTS.md` 为主仓既有未提交修改 |
| `F:/xiangmu/ArkWeb-Gemini` | `main` / `9336b783793e74292ddcc57281522c117fe38491` | `origin/main` 同 SHA（核验于本次暂停前） | `AGENTS.md`、`entry/build-profile.json5` 签名配置、`GeminiCoordinator.ets` 为既有未提交修改，均不得覆盖 |
| `F:/xiangmu/ArkWeb-Omni` | `main` / `f95add0a954f67436240b3f27cd9f77fd5f1ab52` | `origin/main` 同 SHA（核验于本次暂停前） | 主仓已有账户隔离源码、测试、`build-profile.json5` 和截图/转储文件，均不得清理或混入提交 |

## 本次已完成并已推送的 Muse 单元

提交 `6e28886957b01fee04a4820d2c5ca2d83c5834d3`（`fix(proxy): converge Muse background scan ownership`）包含：

- 自动选优、智能筛查、批量测速三入口在首个 `await` 前同步互斥；
- 筛查取消后保留 owner 和 draining 状态，直到在途 Promise 批次收束；generation/token 防止旧 `finally` 清理新状态；
- 页面隐藏、网络/订阅变化和手动选节点会取消筛查探测；手动选节点不等待筛查 Promise，并抑制旧筛查结束后的直连预热；
- `tools/test-scan-mutex-convergence.cjs` 覆盖互斥、取消收束、旧代次、页面隐藏和手动抢占；相关既有测试夹具同步更新。

验证证据：

- Muse 全量 Node 回归：`93/93` 通过；其中扫描互斥、实时筛查、手动探测、个人推送测试均通过。
- `git diff --check` 通过。
- ArkTS/HAP：`hvigorw.bat assembleHap -p product=default -p buildMode=debug --no-daemon`，`BUILD SUCCESSFUL`，约 31 秒；签名 HAP 已生成：`entry/build/default/outputs/default/entry-default-signed.hap`，SHA256 `DD95D5F7F5728C68F352E922AEA232588DDBE02186A25BCF1DBD562FE273B6F6`。
- 模拟器安装：`127.0.0.1:15642` 安装并启动 `com.muse.arkweb` 成功；界面证据保存在 `%TEMP%/arkweb-resume-20261217/muse-scan-installed.png` 和 `muse-scan-installed.json`。抓取时页面仍处于“正在加载网页…”状态，这只能证明安装后页面结构可抓取，不能作为真实网页加载通过证据。
- 模拟器基线（安装新 HAP 前、30.22 秒）：x86_64、60 Hz，Muse 前台 2 进程，CPU `292.85 ms/s`（约 `29.28%` 单核）、PSS `290165 kB`（约 `283.4 MiB`）、RSS `608160 kB`（约 `593.9 MiB`）。这是基线数据，不是优化收益结论；尚无同条件安装后复测。

## 未合入的隔离工作树

### ChatGPT 性能工作树

路径：`C:/Users/jxy/.cockpit_tools/instances/codex/c4ca4238a0b92382/worktrees/chatgpt-perf-resume/ArkWeb-ChatGPT`  
分支：`codex/chatgpt-perf-resume`，基于主仓 `dbe434f`。

保留 13 个性能文件（包括新增 `tools/test-web-click-latency.cjs`），涉及覆盖层命中测试、Web 脚本去重、节点列表可见窗口模型、稳定行身份、预聚焦和导航时序。已解决旧性能改动与 `dbe434f` 顶栏/主题修复在 `Index.ets` 的冲突，保留最新的可信页面校验、主题优先级、状态栏背景和同步 `methodList` 语义。

该工作树的定向 Node 回归通过：`test-web-click-latency`、`test-status-bar-theme`、`test-main-document-recovery`、`test-cycle18-web-state-pullrefresh`（11/11）、`test-sidebar-svg-overlay-perf`、`test-tap-scroll-power`、`test-web-overlay-navigation`；`git diff --check` 通过。尚未执行 hvigor 构建、模拟器安装或真实页面压力回归。

旧只读工作树仍在：`D:/castor-logs/codex-castor/worktrees/codex-chatgpt-web-perf-click`。恢复时以新整合工作树为准，先做编译，再根据差异定向暂存，不要同时合并旧树。

### Gemini 代理扫描工作树

路径：`D:/castor-logs/codex-castor/worktrees/codex-gemini-scan-mutex`  
分支：`codex/codex-gemini-scan-mutex`，基于主仓 `9336b78`。

保留 8 个改动文件，涉及 `GeminiCoordinator.ets`、`ProxyManager.ets`、`ProxyDiagnostics.ets` 和对应测试。改动覆盖三类扫描互斥、取消收束、HTTP 探测销毁、页面隐藏迟到结果保护、手动切换抢占，以及 tap→预探测→路由写入→group 读取→出口证明的诊断持久化。

代理报告称 9 个针对性 Node 脚本全部通过，`git diff --check` 通过；主会话尚未在该树重跑完整清单，也未构建。恢复时先核对主仓未提交的 `GeminiCoordinator.ets` 和签名配置，再按文件逐个移植，保留主仓已有修改。

### Omni 后台 WebDeck 工作树

路径：`D:/castor-logs/codex-castor/worktrees/codex-omni-deck-power-memory`  
分支：`codex/codex-omni-deck-power-memory`，基于主仓 `f95add0`。

保留 15 个文件（`MyAbilityStage`、WebDeck/DeckState、GeminiWebHost、Hub/节点列表 UI 及测试），目标是后台 WebView 槽位回收、生命周期暂停、命中测试和内存功耗降低；其中新增 `tools/test-omni-deck-memory-hit.cjs`。本次暂停前没有主会话构建或合入验证，视为**未验证**。主仓账户隔离改动和签名配置必须继续保持原样。

## 已知性能与验收限制

- 当前在线设备是 x86_64 模拟器 `127.0.0.1:15642`、API 26、60 Hz；USB 真机仍未确认在线。模拟器没有 ARM64 代理核心，因此真实代理出口、防直连、蜂窝/Wi-Fi 切换和实际高刷/功耗结论均不可宣称通过。
- 历史基线已经确认 Muse 前台 WebView/媒体合成存在约 477 ms/s 空转、Omni 后台隐藏 WebView 存在周期性唤醒；本次没有对这些问题做完成后的同条件对比，因此不能宣称已解决。
- 三应用全页面、全按钮、设置多级逐帧、通知落点、长文本/图片/视频压力、网络恢复和长期内存趋势仍未完成。屏幕抓取、rAF 或主进程 buffer 采样不能代替物理显示帧验收。
- 不要把 Node 模拟夹具、HAP 编译成功或单次安装成功扩展为真实网页、代理出口或流畅度通过。

## 恢复顺序

1. 先核对四仓 `git status`、分支、远端 SHA 和全部隔离 worktree；保护主仓既有未提交文件及签名配置。
2. 逐仓从隔离树定向移植：先 ChatGPT 性能整合树，再 Gemini 扫描互斥树，最后 Omni WebDeck；每个单元先 Node 回归，再串行 hvigor 构建，再安装模拟器复测。
3. Muse 先用已安装的 `6e28886` 做同条件 30 秒 CPU/PSS/RSS 复测，再进入设置链路、长负载滑动和网络/代理验收；保存真实证据后再判断是否有收益。
4. 任何单元通过后只暂存明确文件，独立 commit、push，并运行 `git ls-remote origin refs/heads/main` 核对；禁止强推、`git add -A`、删除隔离树或覆盖 `build-profile.json5`。
5. 继续目标计划中的三应用全流程和压力验收，分别记录已验证、未验证、失败和受阻证据。

## 暂停操作记录

用户于 2026-12-18 明确要求“写一个交接文档先暂停了”。本文件用于恢复时核对现场；暂停不表示三应用整体目标已验收通过。恢复工作前先重新读取本文件并核对当前文件、分支、设备和远端状态。
