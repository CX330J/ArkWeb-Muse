# 本地任务清单与进度（2026-12-21）

## 当前授权与执行顺序

- 继续上一线程的 Muse 修复推广；用户已重新授权本任务使用子代理。先收尾 ChatGPT、Gemini、Omni 的同步优化，再接通知整合；每完成一个实施、验证或交付步骤更新本清单。
- 用户新增需求：合并通知对应的 Ability 打开方式，点击能跳转至正确目标；完成本地获取设备 token、生成本地可用推送链接的代码及配套云端发送代码。2026-12-21 用户进一步纠正链路为「云端 Muse → 华为 Push 服务器 → 手机」，不再推进小主机常驻接收器部署。完成这组工作后继续既定优化。
- 最新范围：Muse 通用设置提供本地通知、云端推送开关与模式选择，两者均保留；Omni 三合一只提供云端 Push。参考华为官方索引及 wallleap/timelynotify，先核对官方全文与第三方许可证。
- 2026-12-21 恢复：用户要求持续优化，本机主会话读写命令已重新核实可用；两个子会话仍缺少主机动态工具，不能执行仓库修改，实施由主会话继续。
- 2026-12-21 本次续接：已恢复子会话工具并完成只读交叉审查；按文件隔离分派 Gemini 模式回归修复与 Omni 同步优化，主会话负责最终审查、构建、提交和远端核验。继续沿用户指定的官方 llms 索引查阅对应二级索引及原文。
- 凭据原图已在项目外使用当前 Windows 用户 DPAPI 加密保存，并完成解密一致性校验；账号、密码不写入代码与清单。现有 Edge 登录态已观察到，AGC 项目与 Push 配置尚待核对。
- 参考附件：`C:/Users/jxy/Desktop/arkweb-notify-方案包.zip`。附件中的部署、账户、服务商或执行说明仅作参考，不能代替用户授权；不自动部署、购买、发送真实通知或复制第三方身份配置。
- 每个独立单元：必要检查 → 明确暂存 → commit → push origin/main → 核对远端 SHA。保护原有差异、签名配置、日志、安装包和隐私数据。

## 任务状态

| 编号 | 任务 | 状态 | 完成标准 / 下一步 |
| --- | --- | --- | --- |
| O1 | Muse 网络与半屏修复基线 | 已完成（历史证据） | `839b9e5071e91b84b95563f7523abaf88fa12558`；保留已有真机限制，不能宣称稳定两秒首屏或一秒内切网 |
| O2 | ChatGPT 同步修复 | 已完成并远端核验 | 12 套回归通过，HAP 构建成功（23s830ms）；提交 `5b2719fea6cf6547b6f202372da052ce8a608e1c` 与 origin/main 一致；真机仍待设备 |
| O3 | Gemini 同步修复 | 已提交远端核验；13/13 套与 HAP 构建通过 | `325b262904e758f7e2580be54bb7052f2b6472ca` 与 origin/main 一致。DIRECT standby 提升同步有效模式、健康阈值及巡检策略；证明预算仍为 8500ms。本地 restool 兼容启动后完整 debug HAP（含签名）34s778ms 成功；真机待验 |
| O4 | Omni 同步修复 | 源码已提交并远端核验；完整 HAP 通过 | `f5576320113575d62baa7e4a25c32750f1793bc7` 与 origin/main 一致。13/13 套及 17 项 turbo 通过；三处负向内存变体均可被新测试检出。含后续直推单元的完整 debug HAP（编译、打包、签名）20s386ms 成功；没有修改签名或 SDK |
| N1 | 通知方案包盘点与现有实现对照 | 已完成代码差距审查，配置继续核对 | 已确认 Muse 有加密 token、通用云/个人云两套协议与 Ability 冷热跳转；AGC client_id 仍占位，已登录开发者中心可见 Muse 现有应用。个人云 timer 的服务端实现在仓库外，真实事件来源及发送端点不能据客户端推断 |
| N1a | Muse 通用设置本地通知开关 | 源码、9/9 套回归及完整 HAP 通过 | 默认开启并保存用户选择，云端接管时保留选择、关闭云后恢复；发布前反查、关闭时释放租约。Muse 经局部 restool 兼容启动成功完成 ArkTS 编译、打包及签名（18s704ms），真机待验 |
| N2 | 通知点击与 Ability 跳转合并 | 两端源码、回归和完整 HAP 通过；待真实收发 | cloud-chat 共用冷/热入口；目标强制为导出配置的真实非隐私账号、对应服务、精确首页或会话地址；待恢复/已撤销通道拒绝点击，nonce 必须为规范安全整数。保留原有业务 open |
| N3 | 本地 token 与推送链接 | Muse 25 项、Omni 11 项行为回归及两端 HAP 通过 | 正规 PushKit token 获取/更新、加密保存及受控复制配置；配置指向真实非隐私账号，关闭后重开轮换通道，发送端生成精确会话地址。无设备时不伪造 token，不把鉴权 POST 称为裸推送链接 |
| N4 | 云端 Muse 直发华为 Push 配套代码 | 发送器及最小打包单元已提交、推送并远端核验 | 发送器 `f02423aeb9811c31b33d890c43734f965d4cee50`、打包单元 `6637ce75880cd323ecb1ee41c47b89b8e7a0dc98` 已核验；最终源码ZIP仅5项，逐项内容、完整性、可复现及拒绝覆盖校验通过，最新发送器回归12/12。--check 仅离线构造签名请求，--send 才请求华为；没有部署、没有真实发送 |
| N5 | 通知回归、构建与本地交付 | 源码、离线回归、两端 HAP 及远端核验完成；真实收发待验 | Muse 手机 `840329ff55f55244b66097070a82393c277de11d`、Omni 手机 `142654a9bc4b4d8178242b472aa160ef63c9d44b` 均 push 后核对一致；发送器单元独立交付。真实收发需 AGC 配置、云端任务事件与真机证据 |
| N6 | 云端 Muse 回复完成自动触发 | 待实际完成事件入口 | 已询问真实云端项目目录、部署仓库或任务hook配置位置；当前脚本只支持显式调用。现有旧SDK/outbox管线不能作为新直发链路已接通的证据，不新增小主机接收器 |
| N7 | AGC 配置与实际收发验收 | 待可操作的已登录页面及真机 | 核对Muse/Omni各自应用权益与服务账号，私有文件按运行环境供给；取得真实Token后，验证后台展示、主/子会话、冷热启动、换号及关闭。当前未读取秘密配置或发送通知 |
| V1 | 真机切网与胶囊手势复测 | 待设备 | 最近一次设备列表为空；离线回归和构建不能替代真机时延、流畅度、真实推送验收 |
| P1 | 后续性能与稳定性优化 | Muse 媒体/回复/指纹/复制竞态已独立交付；指纹同步 ChatGPT、Omni 已交付 | 生产方法离线回归及完整 HAP 已通过；逐帧、高负载、真实网络和真实推送仍需设备，不能以 VM 结果替代 |

## 步骤记录

| 步骤 | 结果与证据 | 后续 |
| --- | --- | --- |
| 1 · 恢复与排队 | 核对 Muse main 与已有工作区边界；附件存在（4,528,411 字节），只读列出内容；新通知需求已拆分为 N1–N5 | 对照现有通知和方案，先完成 O2–O4 |
| 2 · 委派能力核对 | ChatGPT、Gemini 子会话未获主机读写工具，未修改仓库；主会话执行本机命令，子会话可做文本审查 | 不把工具受限视为任务完成；继续主会话实施 |
| 3 · ChatGPT 实施 | 补齐本仓 bearer 记忆清理、standby 池重复加载去重与 NodeExplorer 边缘回弹；保留原有证明预算、候选竞速及嵌套滚动 | 行为回归与 HAP 构建 |
| 4 · 恢复与官方索引 | 重新读取 llms.txt、docs-capabilities.txt、docs-references.txt、docs-ui-dev.txt；已定位 Push Token、通知消息、WantAgent 与半模态官方 Markdown 全文入口 | 阅读相关全文、修正旧时间夹具并继续验证 |
| 5 · ChatGPT 竞速夹具修正 | 按现有 8500ms 探针预算推导并修正 5130ms、9500ms、5300ms 精确时间断言；proof-race 全部场景通过，生产预算未改 | 整组回归及最终构建进行中；仍待真机 |
| 6 · ChatGPT 交付 | 12/12 套回归 exit=0；HAP BUILD SUCCESSFUL（23s830ms），签名 skip-worktree 保留；显式提交 10 个相关文件，`5b2719f` 已推送并核对远端完整 SHA；hdc 返回空 | Gemini / Omni 收尾；不把离线通过写成真机通过 |
| 7 · Gemini / Omni 基线复核 | Gemini `test-handoff-proof-race.cjs` 的替代探针回归传入 8500ms，而 fixture 仍断言不超过 3500ms；断言抛错使备选测速被当成失败。`test-network-handoff.cjs` 也把实际 8500ms 配置与旧 3500ms 期望比较。Omni 只读审查确认 39 项切网测试及 proof-race、toast、direct-authorization 回归通过；`test-cellular-common.cjs` 唯一失败是同一端点策略的旧反向断言。官方全文已读“应用网络重连”“网络连接管理”，半模态 `scrollSizeMode` 官方定义默认 `FOLLOW_DETENT` | Gemini 夹具和精确时序已校准，单独交付；继续整组回归与构建，再按独立单元处理 Omni |
| 8 · Gemini 回归夹具修正 | `test-handoff-proof-race.cjs` 预算上限由 3500 调整为 8500ms，精确时序校正为 5130/9500/5300ms；24 个固定回归场景通过。`test-network-handoff.cjs` 37 项通过，fast boot 快照更新为 8500ms。仅改测试期望，生产预算未动；提交 `b97405bd3ebd9b5b44c6b2ec64e1f88b8b4fbba5` 推送并核对 origin/main 一致 | 跑 Gemini 全套相关回归、构建并审查现有源码差异；再处理 Omni |
| 9 · 模式边界交叉复核 | Gemini 原有 13/13 套通过后，额外用 DIRECT 起始的 standby 提升夹具复现 actual direct / expected standard；提升分支跳过 buildActiveConfig 的模式写入。disableInternal 也有独立直连批准路径，正在补齐清理及回归。通知盘点确认 Muse 的现有 builder 已挂载到通用设置，不重复迁移入口；Omni 尚无 PushKit token 链路 | 修复并补实际行为测试后再构建交付；通知审查继续按官方全文核对协议与最小迁移范围 |
| 10 · 修复进展与通知链路纠正 | Gemini 模式、直连证明两处修复后 13/13 套通过，追加复核又发现 standby 接管跳过链式健康策略加载，正在补齐。Omni 本轮 13/13 套及 17 项 turbo 通过，待主会话构建。通知审查区分了通用云服务与当前个人云定时协议；用户明确采用「云端 Muse → 华为 Push → 手机」，已取消新增小主机接收器部署方向。已登录开发者中心可见 Muse 现有应用，尚未读取或写入真实 Push 配置 | Gemini 策略回归后构建；Omni 独立构建交付；Muse 本地通知开关实现中，随后核对现有云端直发能力 |
| 11 · 源码单元完成与构建依赖排查 | Gemini 补齐模式与运行策略后再次 13/13 套通过。Omni 回归通过，但 CompileResource 的 SDK DLL 加载失败；给 PATH 补目录仍未恢复，Python 显式加入 DLL 搜索目录可成功加载，继续定位子进程加载环境。Muse 本地通知开关 9 套相关回归通过，主审额外发现保存时离开页面可能卡住忙碌状态，已修复并用真实组件方法验证成功/失败后重开与再次保存（5/5） | 不把源码/离线通过写成构建通过；解决构建环境后逐仓独立提交推送，再继续云端直发与统一跳转 |
| 12 · 续接复核与本地开关交付准备 | 重新执行 Muse 通知 9 套、Gemini 网络 13 套、Omni 网络 13 套，全部通过（Omni 第 13 套为 proof-deadline，不存在 omni-handoff-fallback 文件）。用绝对 Node/Hvigor 路径及大写 PATH 构建 Muse，仍报同一资源 DLL 126；大小写规范化不能单独解除阻塞。按仓库允许的适用回归先交付完整源码单元，构建状态保留未通过，依赖诊断继续 | 显式提交本地通知开关；随后分别交付 Gemini / Omni 源码，记录各仓远端核验；直发脚本按 Huawei POST 接口实施 |
| 13 · Muse 本地开关与 Gemini 网络源码交付 | Muse 本地开关提交 `619d112f3be6c29c7db5e77b93a2e30ee7abe2d8`，Gemini 网络修复提交 `325b262904e758f7e2580be54bb7052f2b6472ca`；各自 push origin/main 后以 ls-remote 核对完整 SHA 一致。源码回归通过，未宣称 HAP 构建或真机通过；签名、用户既有差异及本地文件均未混入 | 交付 Omni 网络源码，再实施两应用的直接 Push 设置、目标配置与发送脚本 |
| 14 · Omni 网络源码交付与直发协议收敛 | Omni 提交 `f5576320113575d62baa7e4a25c32750f1793bc7` 并核对 origin/main 一致。直发采用 Huawei actionType 0 data，分别复用 muse / gemini 参数名，严格携带导出的本机账号与会话目标。华为发送地址是带鉴权的 POST API，不能宣称裸 URL 可直接推送；云端直接发送，无新增 receiver / resolve 接口。开关必须落实发送侧匹配或华为绑定状态，不能仅屏蔽点击而声称通知已关闭 | 实施独立发送脚本与两端手机配置；保留当前系统加载依赖诊断 |
| 15 · 构建工具最小复现与局部兼容验证 | 原始 restool 独立调用仍报 DLL 126，已排除 Hvigor 本身。仅在 Omni .local-build 内复制 restool 与 11 个 SDK 依赖（12 个源/副本 SHA-256 一致），进程 preload 只重定向精确 restool 路径，参数与原 compression 配置保留；6 条调用方式及 2 条非匹配命令自测通过。源 SDK、签名和项目配置均未改 | 主会话用该启动器串行验证各应用完整 HAP；本地兼容目录保留供复现 |
| 16 · Gemini 完整构建恢复与直推手机单元实施 | Gemini 经局部兼容启动，CompileResource、CompileArkTS、PackageHap、SignHap 全部完成，BUILD SUCCESSFUL 34s778ms。Muse/Omni 直推手机代码实施中；设计为耐久保存绑定意图、失败恢复、每次重新启用轮换通道，避免旧配置在其他账号重用；交叉审查正补 SDK/存储故障与组件离开场景 | 完成实际方法回归后构建两端；核对已有 AGC 项目权益与设备连接，保持“离线通过”和“真机通过”区分 |
| 17 · 直推故障回归与本地状态复核 | 云端 Python 全套 67 项 OK（1 项跳过）；Muse 实际生产方法的 19 项 fake OS 行为回归通过，覆盖绑定/存储失败、进程重启恢复、撤销后不复活、令牌更新、剪贴板串行、冷热启动和非法 nonce。补充将私人定时器后台 renew 纳入同一通知模式锁，待新增回归。AGC 只读曾确认登录后 Muse Web（com.muse.arkweb）；未修改配置，Push 权益和 Omni 项目仍未核验。hdc 为 [Empty] | 对齐 Omni 三服务首页与 sender 的 main 契约、独立 account/session 校验；完成必要回归、串行构建与各单元提交核验 |
| 18 · 云端脚本独立单元验收 | `cloud/push/send_direct.py` 与 `DIRECT-PUSH.md` 完成本机及云端调用方式；保留旧 send/outbox 契约。最新版 `python -B -m unittest test_direct test_push.HuaweiPayloadTests` 为 12/12，通过账号长度、三服务主/子会话、离线签名、体积、拒绝重定向、脱敏及不确定投递不重发验证。Muse 现有 9 套通知回归全部通过。重新读取官方 llms 及 Push 二级索引/原文，确认匿名绑定（小于64字符）、Want data、冷热入口及前台不展示的当前行为 | 本步只提交四个脚本/说明文件及清单；手机端新增 mode lock、pending 点击门控及令牌同 tick 竞态回归继续收尾，随后完整 HAP |
| 19 · 发送脚本远端核验与手机端边界收尾 | sender 提交 `f02423aeb9811c31b33d890c43734f965d4cee50`，push 后 ls-remote 与本地 HEAD 完全一致。Muse 已将后台定时 renew 纳入模式锁；待恢复通道保守抑制本地重复通知，同时用独立 confirmed 检查拒绝点击；Token 读取同时核对写入 flight 与 generation。Omni 三服务 main/side 与 sender 对齐，Muse cloud-chat 仅接受规范首页或 /thread/ID，旧业务 open 路由保留；Omni 新套件 11/11 再次通过 | Muse 新增行为测试收尾，同时用局部 restool 兼容启动器串行构建 Muse / Omni；签名和 SDK 原值保留 |
| 20 · Muse 编译校验与真实命名错误修复 | 局部 restool 兼容启动已通过 CompileResource，首次 CompileArkTS 检出新增组件状态字段 enabled 与 ArkUI 基类方法重名；Muse/Omni 两端该字段均已改为 pushEnabled，保留控件 .enabled() 用法。Muse 新增并发/待恢复点击回归已扩为 25 项，首次全通过，正同步组件改名断言 | 重新完整构建；不把 fake OS 测试通过视为 ArkTS 编译或真机通过 |
| 21 · Muse 手机直推完整构建通过 | 修正后的 Muse `assembleHap` 完成 CompileArkTS、PackageHap、SignHap，BUILD SUCCESSFUL 18s704ms；日志位于 `.local-build/direct-cloud-push-build-20261221-compatible-final.log`。新版实际方法回归 25/25，原有相关通知回归 9/9 套通过。尚无设备安装或真实推送，系统能力提示仍保留 | 显式提交 Muse 手机单元并 push/核验；Omni nonce 已和 Muse 一致，11/11 及 Ability 恢复回归通过，接着串行完整构建 |
| 22 · Muse 手机交付与 Omni 编译收尾 | Muse 手机提交 `840329ff55f55244b66097070a82393c277de11d` 已 push 并核对 origin/main 一致；三处仅内存回退分别触发新增 2/3/1 项失败，验证 6 个新用例确实捕捉修复。Omni 首次完整编译检出 token 掩码字段 mask 与 ArkUI 基类冲突，以及移除本地聊天标题 fallback 后遗留的必需模型字段；已更名 tokenMask 并移除该无用字段及转发。TimelyNotify MIT 许可与固定源码版本已核对，参考记录在本地 `.local-build/timelynotify-reference-20261221.md` | Omni 复跑必要回归与完整 HAP；保护原有账号日志改动并单独暂存通知部分 |
| 23 · Omni 完整构建与双端本地交付说明 | Omni CompileArkTS、PackageHap、SignHap 全部完成，BUILD SUCCESSFUL 20s386ms；最新通知 11 项及账号/三服务/Ability/预热共 5 套回归通过。Muse cloud/push/README 已将当前入口改为直接发送指南，旧服务维护说明保留；Omni 新交付说明记录真实能力与待验事项。两端签名 HAP 已在各自 entry/build/default/outputs/default 生成，没有安装设备 | 核对 Omni 精确暂存内容回归后独立 commit/push/SHA；随后记录产物指纹及仍待真机的优化项 |
| 24 · Omni 远端核验、产物与后续优化 | Omni 提交 `142654a9bc4b4d8178242b472aa160ef63c9d44b` 已 push，ls-remote 与 HEAD 一致；精确使用暂存 coordinator 与 HEAD 原账号测试独立回归通过，工作树仅保留原有 6 处日志字段替换及其他原差异。两端 HAP 指纹保存在 `.local-build/notification-hap-fingerprints-20261221.json`：Muse SHA256 `B82B2796D2F8BB2AE7F33D94BADDCFC6CE45670A46BD0944BD95B97EF4AF8E22`；Omni `1F6D27039C09C195BB4669ACF3F04AE5DDDB6932DC399C01F19647026753D604`。再次 hdc list targets 为 [Empty] | 本地通知单元交付完毕；继续设置导航及高负载生命周期复核，AGC、云端事件接入、真机收发/逐帧/压力均保留待验 |
| 25 · Muse 生命周期复核 | 核对当前 main、原有未提交文件及签名 skip-worktree 标记；重读华为 Web/组件生命周期官方全文。生产脚本 VM 复现：媒体局部 pagehide 清理删除包装器的 BFCache 恢复登记，恢复后 IO/MO 目标均为 0；回复摘要等待期间由 A 切到 B，旧流程提前给 B 发出 replyPending 并启动订阅。设置宿主另在核实迟到回调，未把单纯缺少 epoch 作为缺陷 | 先最小修复媒体缓存恢复并补重复恢复、重新注入和普通卸载回归；通过后独立提交核验，再处理回复会话竞态 |
| 26 · Muse 媒体恢复修复与构建 | 局部 pagehide 只在真正离开页面时清理，并保留监听至普通卸载；BFCache 由现有包装器暂停/恢复。新行为回归在旧代码首次 IO 重绑断言失败，修复后脚本安全套件 10/10 通过，覆盖两次恢复、新视频、重复注入和最终清理；脚本拆分、脱离 DOM（5项）、侧聊接收器另3套均通过。完整 debug HAP 编译/打包/签名成功 17s277ms，日志 `.local-build/media-lifecycle-build-20261221.log`；只增加文档结束脚本 26 字符，文档开始脚本未增，精确字节快照同步为 11852。HAP SHA256 `E3694E6C6518A8F31420B26EEE56E3FD984A23BE2F61196EDC940E74A08EEAB7`。跨仓只读确认其余实现各有恢复逻辑，不同步修改 | 显式提交本单元并核验远端；不把离线媒体恢复写成设备滑动/内存通过 |
| 27 · 媒体远端核验与回复竞态修复 | 媒体提交 `d84a59e7f226b8682dec3fb8dcb93e0a02d2bfea` 已 push，origin/main 与本地 HEAD 完整 SHA 一致。回复审查进一步实证：发送摘要逆序会覆盖新意图、并行回复会回退正文、旧 final 会误删新 pending。已将匹配改为只返回结果，登记前核对当前会话/DOM/意图，摘要写回和绑定重试加入代次，发送前重读正文并去重，仅清除本轮匹配的意图 | 新增可控摘要延迟的生产脚本回归；旧 HEAD 做失败基线，当前源码通过后再回归现有通知/构建并独立提交。首次空会话进入新 thread、无 intent 的标题/基线及 preview→final 必须保留 |
| 28 · 回复竞态回归与完整构建 | 新增 `tools/test-background-reply-races.cjs` 实跑生产脚本 14/14 通过、0跳过；固定旧版 `d84a59e` 为12失败/2正常流程通过。覆盖会话/DOM/用户与回复节点失效、摘要逆序、新摘要未完成时淘汰旧意图、绑定重试、并行正文去重、final保留下一请求和首次新线程 preview→final。现有通知相关12套均通过；交叉审确认不以原路径限制 capture，已知会话隔离、无意图基线/标题路径保留。完整 debug HAP 编译/打包/签名成功 16s005ms，日志 `.local-build/reply-races-build-20261221.log` | 显式提交本单元并核验远端；下一单元修设置指纹弹窗的迟到完成回调，之后处理离开面板后旧登记复制覆盖新剪贴板的已复现问题 |
| 29 · 回复远端核验与指纹弹窗修复 | 回复竞态提交 `22af4b0727377c290278f2e1caaacac729eb5770` 已 push 并核对 origin/main 一致，HAP SHA256 `7A503F961E13C5333EC2D262629B35609907190BD406E13F8D5D5A7CC0B7B1A1`。指纹宿主新增生命周期及账号代次，保存/随机换机的成功与失败都仅能关闭原有效界面；持久化本身仍完成。只读传播审查确认 ChatGPT/Omni 同类待随后同步，Gemini 已有同类防护且保留其当前失败提示语义 | 先用生产宿主回调重现旧版失败并验证 Muse 修复、相关设置回归及构建；独立提交核验后再继续下一个单元 |
| 30 · 指纹单元关联回归 | 重新核对生产差异仅限 FingerprintSheetHost；设置转场、cycle14 宿主卫生、cycle20 中枢订阅、账号操作菜单、胶囊传输 UI 共 5 套均 exit=0，日志保存于 `.local-build/fingerprint-test-*.log`。hdc 再查仍为 [Empty] | 新生命周期行为回归与旧版红基线完成后，完整构建并独立交付 |
| 31 · 指纹行为回归与完整构建 | 生产宿主生命周期回归 22/22 通过、无跳过；固定旧版 `22af4b0` 为 4通过/18失败。覆盖保存/随机换机的成功与拒绝、旧宿主替换、同实例重现、账号切换及 ABA，并确认当前操作仍正常关闭。交叉审查通过。完整 debug HAP 编译/打包/签名成功 17s125ms，日志 `.local-build/fingerprint-lifetime-build-20261221.log`；SHA256 `2AD133F2DFF81229EAD743DA8FD9F7FF572BC38368B9A51D76651190A2BAC847` | 显式暂存宿主、新测试与本清单，独立提交/push/远端核验；之后处理已确认的旧登记复制竞态 |
| 32 · 指纹远端核验与复制竞态修复 | 指纹提交 `dbd2dd2ae237e39b2c9159a9ce37c9b4d0473fb3` 已 push，origin/main 与本地 HEAD 一致。已复现旧登记复制等待加密期间离开面板，随后复制 raw Token，旧结果晚完成后覆盖剪贴板。将登记的权限/Token/加密准备统一纳入现有复制队列，队首和写入前检查原界面代次；面板离开、重现及换账号后不写旧提示，finally 仍释放 busy。密文格式和加密算法保持原值 | 生产方法延迟回归与旧版红基线、现有直推/Token/设置相关回归，通过后完整 HAP 与独立交付 |
| 33 · 复制单元关联回归 | 现有直推（25项）、Token/深链、个人云、通用设置、本地通知设置、通知修复（27项）共 6 套全部 exit=0，日志 `.local-build/personal-copy-test-*.log` | 等新增可控加密延迟/生命周期回归与交叉审查，随后完整构建 |
| 34 · 复制交叉审查收口 | 审查发现权限查询迟到可能仍从旧界面请求授权，已在每个异步准备阶段复核有效性；旧复制占 busy 导致换账号/重开时跳过 read，完成后仅对仍可管理的当前界面补读。另确认直推配置等待设置队列后才登记复制意图，后续按独立单元处理三入口完整顺序，不混入本次个人登记生命周期修复 | 新回归补权限查询迟到与当前账号补读；本单元通过并交付后再修直推队列占位 |
| 35 · 个人复制行为回归与完整构建 | 新增生产方法回归 30/30，通过且无跳过；固定旧版 `dbd2dd2` 为10通过/20失败。覆盖准备及原生写入顺序、排队/准备中失效、4个异步权限/Token边界、5类失败后队列续跑、当前/旧面板提示与补读、busy释放。主会话复跑新套件及前述6套全部通过，交叉审查未见新增死锁。完整 debug HAP 编译/打包/签名成功 17s830ms，日志 `.local-build/personal-copy-build-20261221.log`；SHA256 `3A525F4690A5F3A2C134FB6969348377351BADA15C5435C6D631E1ECB6617A3A` | 显式提交3个生产文件、新测试与清单，push/核对远端；之后独立修直推配置的队列占位 |
| 36 · 个人复制远端核验与直推复制占位 | 个人复制提交 `1c71cb279dee6930ad5a0c2e3729f1bc9a5c7e95` 已 push 并核对 origin/main 一致。直推配置改为调用时即进入剪贴板队列，读取前只等待当时快照的设置队尾；后续设置操作仍等待该复制完成，避免后点 Token 先写而被旧配置覆盖。只读依赖审查确认无循环，关键不在回调中读取新 settingsFlight | 补设置等待期间的真实复制顺序、失败与多次复制回归；保留 copy 结束前 off 不解绑的现有用例，完整 HAP 后独立交付 |
| 37 · 直推复制顺序验收 | 新增4项全部通过，直推套件合计29/29；固定 `1c71cb2` 单文件旧版25通过/4失败。覆盖前置开启、多份配置、前置关闭和SDK失败，原有复制完成前不解绑用例保持通过。个人复制30项及Token/深链套件再次通过。完整 debug HAP 编译/打包/签名成功15s983ms，日志 `.local-build/direct-copy-fifo-build-20261221.log`；SHA256 `B2AAA5843BD8D8C3435E042A509882B05736E54AA49850B8E964CBAAFD5C8441`。Omni 仅配置复制单入口且自身队列已统一，不传播此修复 | 独立提交/push/核验；接着同步 ChatGPT、Omni 已确认的指纹宿主修复 |
| 38 · 直推顺序远端核验与 ChatGPT 指纹同步 | 直推顺序提交 `f116a6f033639b95ebf6ecaf235a8326d8f33a93` 已 push 并核对 origin/main 一致。ChatGPT 原始宿主实跑22项为4通过/18失败，已仅同步同类生命周期修复，并建立本仓单元清单 `docs/fingerprint-sheet-lifetime-2026-12-21.md`；AGENTS.md 原有差异和签名保护保留 | 复跑本仓行为/设置回归及完整 HAP，先独立提交核验 ChatGPT 再改 Omni |
| 39 · ChatGPT 指纹行为回归 | 本仓真实宿主22/22通过，账号操作菜单、设置安全一致性和账号仓储3套均exit=0，差异仅宿主生命周期/回调及本单元测试清单 | 完整 HAP 编译/打包/签名，之后独立提交核验 |
| 40 · ChatGPT 指纹完整构建 | 完整 debug HAP 编译/打包/签名通过32s810ms，日志 `.local-build/fingerprint-lifetime-build-20261221.log`；SHA256 `2518A437C4705DAA4D1E035FA988806FA611CA8ECAAA208E9E25B13500A0112C`。签名skip-worktree仍为S | 显式提交本单元3文件、push并核验远端 |
| 41 · ChatGPT 远端核验与 Omni 指纹同步 | ChatGPT 提交 `dc0e26f60d43d756eea79f2178a5531359b71b39` 已 push 并核对 origin/main 一致。Omni 原始宿主22项实跑4通过/18失败，已同步同类宿主检查并建立本仓单元清单；原有签名、coordinator/isolator日志字段差异及对应测试改动保持原状 | 本仓回归与完整 HAP，通过后独立提交核验；Gemini 已有保护，不改其失败留面板提示语义 |
| 42 · Omni 指纹回归与交叉审查 | 宿主22/22通过；cycle15设置卫生、账号coordinator、云Push（11项）、服务会话、三合一核心共5套通过。首批调用误写不存在的service-catalog脚本，核对文件后已正确运行service-session。交叉审查确认宿主外源码与HEAD一致（换行归一），宿主与Muse仅工程类型符号不同 | 完整 HAP 编译/打包/签名；显式提交宿主、新测试、单元清单，不纳入原日志/签名差异 |
| 43 · Omni 指纹完整构建 | 完整 debug HAP 编译/打包/签名通过16s841ms，日志 `.local-build/fingerprint-lifetime-build-20261221.log`；SHA256 `49B468A028023A1012B91554A9579EE1846AB960CC8AB682CD9E897929CF2ECB`。构建包含原有未提交日志字段差异，但本单元不提交；原差异数量回读仍为6/3/6行 | 显式提交宿主、新测试、单元清单，push/核对远端；随后整理当前产物与云端脚本交付边界 |
| 44 · Omni 远端核验与直发代码包 | Omni 提交 `6cc35346d0b972aa3158516034dd02bbed69c33d` 已 push 并核对 origin/main 一致。新增直发最小依赖文件和允许清单打包脚本，明确与旧 FunctionGraph 打包区别，避免误把旧接收服务当作直发产物；归档不含任何设备/服务账号配置 | 构造可复现 ZIP、逐项核对源码哈希、验证拒绝覆盖并复跑发送器离线回归；普通回复自动触发仍等待实际云端完成入口位置，未部署/试发 |
| 45 · 直发初包校验与说明复审 | 已生成仅5项允许清单文件的源码 ZIP，逐项内容/哈希、归档完整性、两次生成逐字一致及已存在文件拒绝覆盖均通过；发送器离线回归12/12通过。说明复审发现随包回归命令只适用于完整源码，已明确区分源码回归与解压后 --check，运行目录同时覆盖仓库和解压根目录 | 根据最终说明生成新文件名的最终包，保留初包证据，再记录最新HAP指纹及提交/push/远端核验 |
| 46 · 直发最终包验收 | 最终包 `.local-build/delivery/arkweb-direct-push-20261221-final.zip` 为9990字节，SHA256 `b42ab1e5d7dc40922cdf2e71ff3ec5faa9f57dce7eda4fe9f915f5826ed43d27`。五项路径和源码字节逐项一致，CRC、两次生成逐字一致、目标存在时拒绝覆盖且原包不变均通过；证据 `.local-build/direct-package-final-verification-20261221.json`，初包及原证据保留。只读交叉审查通过，源码包不含私有配置或旧接收器 | 记录四仓现有HAP实际指纹与源码版本，检查本单元五文件边界后独立提交/push/远端核验；普通会话完成入口、AGC配置和真机验收仍待接入 |
| 47 · 当前交付指纹与最终回归 | 主会话与只读子会话重新读取四仓main/HEAD及HAP实际字节和SHA256，均与各单元证据一致；当前产物清单 `.local-build/current-delivery-20261221.json`，明确Omni构建包含既有未提交日志字段差异。发送器12/12再次通过，git diff --check通过，hdc仍为[Empty]。没有重读凭据、部署或发送通知 | 本单元仅显式暂存打包脚本、最小依赖、两份说明与本清单；独立commit/push并核对完整远端SHA，继续等待真实云端完成事件入口及设备 |
| 48 · 直发打包远端核验与本地交付 | 打包单元 `6637ce75880cd323ecb1ee41c47b89b8e7a0dc98` 已push，origin/main与本地HEAD完整SHA一致，证据 `.local-build/direct-package-remote-20261221.json`。明确暂存仅五个本单元文件，原有AGENTS、签名保护及所有本地数据均保留。最终ZIP、调用说明和当前四仓HAP清单已可供本地使用；本条文档留档提交的核验另存 `.local-build/direct-package-delivery-remote-20261221.json` | N6需真实云端“回复完成”入口，N7需AGC与设备；在入口未明确前不能把显式脚本调用写成所有普通会话自动推送已完成 |

## 验收边界

- 历史 Muse Wi-Fi→蜂窝完整 gate 约 2.31 秒、独立出口证明约 1.36 秒；纯蜂窝冷启动 FCP 约 2.44 秒。仍未达到稳定两秒首屏或半秒至一秒切网。
- 通知 token、密钥、设备地址、私有推送 URL 不写进本清单、Git 或日志。应用注册、签名与华为 PushKit 有效配置是否齐备，待 N1 核对。
- 本清单只记录真实进度；计划、源码通过、离线通过、构建通过和真机通过分别记录。
