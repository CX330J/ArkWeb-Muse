# Wave 9：DocumentStart 通知脚本审计

任务分支：`codex/muse-w9-notif-script-trim`。修改前基线：`60619c7c4d636154ec4049852f00796fd73aaf82`。

## 结果与计量范围

仅从生产注入中移除已经退休的 side receiver 恒真过滤器和空函数定义，减少 **202 UTF-8 字节**。没有把通知逻辑迁移到 DocumentEnd。工作树未包含题述 `wave9_audit.md`，但其两个 ArkMuse 数字均已从当前基线的真实依赖重新生成并复现。

按 `Buffer.byteLength(script, 'utf8')` 计量生成后的 JavaScript，不使用 ETS 文件大小或 JS 字符数。`MuseWebHost.documentStartScriptsForLoad()` 会剔除 `ICON_BOOST_JS`，随后附加下载桥；图标脚本由 `dispatchIconBoostAfterPaint()` 单独派发。

| 注入内容 | 修改前（字节） | 修改后（字节） |
| --- | ---: | ---: |
| 通知桥 `WEB_NOTIFICATION_BRIDGE_JS` | 55,901 | 55,699 |
| DocumentStart 固定增强脚本，按题述 audit 口径（排除 icon） | 67,144 | 66,942 |
| Host 另附的下载桥（未修改） | 1,998 | 1,998 |
| Host 固定 DocumentStart 合计（含下载桥） | 69,142 | 68,940 |
| DocumentEnd 增强脚本 | 13,236 | 13,236 |
| 绘制后派发的 icon 脚本 | 31,455 | 31,455 |

上表不含按账号生成的 fingerprint 和可选 storage restore。`buildDefaultEnhancementScripts()` 本身仍返回包含 icon 的数组，其总量为 98,599 → 98,397 字节；不能直接把这个返回数组当作 Host 的 DocumentStart 注入量。

`tools/test-docstart-script-split.cjs` 现在通过已有 ETS/native-kit fixture 加载实际生产模块和全部真实常量，输出准确的 UTF-8 数值。旧测试用空对象替代通知模块，拼接出了 `undefined`，并且把 icon 算入 Start，不能反映 audit 的真实载荷。

## 55.9 KB 的来源及 ArkOne 对照

通知桥实际定义在 `web/WebEnhancementScripts.ets`，其拼接来源包括：

| 输入片段 | 修改前 UTF-8 字节 |
| --- | ---: |
| `WEB_NOTIFICATION_CONTENT_HELPERS`：身份、路由、会话标题和正文提取 | 10,214 |
| `WEB_UNREAD_REPLY_HELPERS`：后台可见性基线和已读/未读关联 | 2,961 |
| `WEB_BACKGROUND_REPLY_OBSERVER`：可信发送捕获、跨文档关联和后台 DOM fallback | 12,011 |
| `WEB_SIDE_REPLY_RECEIVER`：恒真 `accept()` 和两个空回调 | 142 |

其余部分包含 Notification shim、标题 fallback、WebSocket/JSON.parse 观察、流式前缀缓存、payload 处理和文档生命周期包装。

`WebNotificationReceivers.ets` 在基线只有五行、225 源码字节；真正的 TURBOPACK 工厂/订阅接管已在 `53dbcc0` 退休。本次删除其生产导入、142 字节兼容桩和 60 字节恒假提前返回分支，并移除无生产消费者的 ETS 文件。生成脚本的逐字比较确认，除这两个片段外，其余字节完全相同。

对 `D:/castor-logs/build-wt-omni` 的当前源码调用 `omniStartScripts('muse', [])`，得到 **12,054 字节**：`MUSE_START` 7,502 字节加 `WEB_OVERLAY_STATE_JS` 4,552 字节。`omniEndScripts('muse')` 为 **35,418 字节**（媒体暂停与 icon）。`MuseScripts.ets` 和这条 Muse 注入链没有本仓库的 Notification/WebSocket/fetch 通知桥，因此其较小体积不证明通知功能等价；Start 差额为 55,090 字节，也不是整个 55,901 字节桥可直接删除的依据。

## 保留、删除与延后判定

| 分类 | 代码及依据 | 本次处理 |
| --- | --- | --- |
| MUST KEEP at DocumentStart | `MuseNotification` 替换页面 Notification API，页面可在解析期间保存构造器引用或申请通知 | 原位保留 |
| MUST KEEP at DocumentStart | `installWebSocketObserver()`、JSON.parse 完成事件观察和有界 delta 缓存；必须覆盖页面首个连接、早期帧及已缓存的 parser/constructor 引用 | 原位保留 |
| MUST KEEP at DocumentStart | fetch/XHR 身份响应观察；只被动读取已有 identity 请求，延后会漏掉启动期响应并丢失通知 Agent 名称 | 原位保留 |
| MUST KEEP at DocumentStart | 可信发送事件捕获、pending turn 关联、可见性状态和上述同步路径使用的正文/路由 helper | 原位保留 |
| SAFE TO REMOVE | `sideReceiver.accept()` 永远返回 true；其提前返回条件永不成立；两个安装的回调均为空 | 从生产注入移除，共 202 字节 |
| SAFE TO MOVE TO DocumentEnd（既有） | perf probe、offscreen media pauser 已是 post-parse DocumentEnd 片段 | 保持现有位置 |
| 未证明可安全迁移 | 标题/回复 DOM fallback 虽大多在 DOMContentLoaded 启动，却与早期协议帧、发送捕获、`titleProtocolReply`、`delivered*`、原生主动探测共享闭包与时间基线；简单拆走会改变事件顺序或引入探测空窗 | 本次不迁移 |

没有把字符串名字当作死码依据：`cloudReceipt` 在 `AppCoordinator.handleWebNotification()` 中用于完成 turn、标记已读和确认回复；`replyPending` 也有实际本地消费者。`__musePushReceiverReady` 由原生侧读取。没有发现这 55.9 KB 内可额外移除的无消费者 SDK-token/cloud-push 初始化。

`__museArmSideReceiver` 和 `__museDisposeSideReceivers` 的已有可选调用守卫继续保留，以兼容页面可能提供的实现。离线 `tools/diagnose-side-receiver.cjs` 曾依赖已删除文件，现在在工具内部保留同样的探针兼容桩；生成的诊断 JS 与基线逐字一致，生产模块不再引用它。

## 验证与边界

- `node tools/test-docstart-script-split.cjs`：通过，输出 55,699 / 66,942 / 13,236 字节。
- 通知内容 27 例、审核通知 6 例、后台回复竞争 14 例、可信发送捕获、侧聊 20 轮、通知设置、路由、发布/去重和宿主 teardown 专项：通过。
- 所有 `tools/test-*.cjs` 除 `test-arkweb-stress.cjs` 外逐项执行两轮：均为 **148 个文件，131 通过，17 失败**。排除项含 HDC 压测 mock，按本任务设备测试排除范围跳过。没有调用 `hdc`。
- 17 个失败均用基线 `60619c7` 的两个被改/删除生产源文件做只读源码回放复现：测试文件未改变，其余生产源与基线相同；通过内存读入覆盖和模块解析 hook 恢复旧源，不切换工作树、不修改项目配置。结果仍为 17/17 失败。
- `$env:DEVECO_SDK_HOME='D:\DevEco Studio\sdk'; & 'D:\DevEco Studio\tools\hvigor\bin\hvigorw.bat' assembleHap --no-daemon`：最终生产源码构建成功。未编辑 `build-profile.json5`，未暂存构建产物或日志。
- 离线诊断工具：临时输出与基线生成脚本逐字相同，解析事件元数据仍可记录；临时文件已移除。
- `git diff --check`：通过。本任务只本地提交，不推送任何分支。

既有失败文件：

```text
test-ability-lifecycle.cjs
test-background-transfer-lifetime.cjs
test-capsule-transfer-ui.cjs
test-coordinator-state-contract.cjs
test-cycle15-muse-audit-fixes.cjs
test-cycle25-chain-save-smartfilter-dropdowns.cjs
test-iter2-appcoordinator-fixes.cjs
test-manual-probe-coverage.cjs
test-muse-download-picker.cjs
test-muse-memory-trim-wave4.cjs
test-muse-p1-1-allowlist-guards.cjs
test-nav-mutation-probe-cache.cjs
test-network-handoff-toast.cjs
test-notification-read.cjs
test-scan-mutex-convergence.cjs
test-ui-jank-regressions.cjs
test-wave3-muse-supercache-statusbar.cjs
```

前台完成帧、后台预览、解码后的事件、审核通知、发送竞态和生命周期由 Node VM fixture 验证；没有真机/模拟器通知交付或性能测量结论。

## 本次差异质量复核

① 非单一真相：预算测试重复的常量/空模块替身已改为真实模块加载，无新增未解决项。

② 死码/死字段/死注释：退休生产兼容桩已清除；离线诊断依赖已闭合，无悬空生产导入。

③ DRY/命名/magic：无新增生产常量；字节断言是明确的回归预算，无新增未解决项。

④ 越界/夹带：无。生产差异仅移除恒真过滤器与空回调；诊断工具保持原输出，未调整无关失败测试。

⑤ 兜底 catch/静默吞错：无新增；已有通知容错逻辑未改变。

⑥ 无意义单字母局部名：无新增领域变量；沿用诊断工具与现有 fixture 的局部约定。
