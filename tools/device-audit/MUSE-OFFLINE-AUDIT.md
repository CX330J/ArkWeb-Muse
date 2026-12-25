# Muse 压力与设置审计｜2026-12-25

基线 `fb5f496`，分支 `codex/muse-08-emulator-stress`。本轮只验证采集逻辑与离线回放。未启动或新建模拟器，未构建、安装 HAP，未连接设备，未采集用户页面。模拟器与真机数据均为 **unavailable**，待主模型确认资源充足并明确放行。下文所有数字样例都来自测试夹具。

## 官方依据与改动

| 官方依据 | 基线缺陷 | 当前判断 |
| --- | --- | --- |
| [aa 工具](https://developer.huawei.com/consumer/cn/doc/harmonyos-guides/aa-tool) | 串行压测把固定等待 6 秒计入进程观测时间，Home 后发出启动命令就计成功。 | API 20 起，显式 `aa start -b … -a … -W` 按回执 `StartMode` 分组。`TotalTime` 冷启动到首次绘制，热启动到前台，单位 ms。`WaitTime` 单列；都不代表网页可操作。缺模式、错包、重复字段或 PID 不连续不算有效热启动。 |
| [UITest 使用指导](https://developer.huawei.com/consumer/cn/doc/harmonyos-guides/uitest-guidelines) | 无布局也能判为对话；稳定但未跳转的页面可通过；把“后台推送”当作三级页面。 | 在目标控件树确认可见性、边界和原生/Web 归属；跳转后重新取树，按页面证据验证返回。滚动需唯一且有内容、具可滚动标记的 Web 区域。命令已发出不代表到达顶底。 |
| [HiDumper](https://developer.huawei.com/consumer/cn/doc/harmonyos-guides/hidumper) | 模糊匹配 RSS，重启后混算峰值。 | `02` 仅取起始主 PID 的 `/proc/<pid>/status` 中完整 `VmRSS` 行，单位 kB。记录首值、采样峰值、末值、有效样本数和末减首；`hidumper --mem <pid>` 的 PSS、`VmHWM` 均不能填补 RSS。串行脚本的 `peakRssKb` 是阶段样本峰值，必须同时查看重启记录。 |
| [HiTrace](https://developer.huawei.com/consumer/cn/doc/harmonyos-guides/hitrace) 与 [Profiler ArkWeb 分析](https://developer.huawei.com/consumer/cn/doc/harmonyos-guides/ide-profiler-arkweb) | 不足一秒的提交数被当作 FPS；长序列展开调用可能溢出。 | 两套解析器按主 PID 和 `NativeWindowFlushBuffer` 起始事件取样。仅完整秒桶参与中位数，短窗口另看 `overallFps`。`02` 中提交首末跨度不足滚动时间一半时标注窗口缺口。可能是环形缓冲区覆盖或有效事件不足，不能外推全程。 |
| [ArkWeb 抛滑丢帧](https://developer.huawei.com/consumer/cn/doc/harmonyos-guides/hiappevent-watcher-web-fling-jank-events) 与 [Web 调试](https://developer.huawei.com/consumer/cn/doc/harmonyos-guides/web-debugging-with-devtools) | 原来只有原生提交间隔，没有页面 rAF 样本。 | `muse-raf.cjs` 单独测程序滚动中的 rAF 回调间隔。项目长帧口径严格 `>50 ms`；官方 API 23 起的抛滑事件依据图形缓冲区交换、门槛 `≥50 ms`，两者不能互换。实际丢帧另看系统事件或 Profiler 的 RosenWeb / PresentFence。 |

## 离线复现

在工作树根目录使用 Node（本次为 v26.15.1），不需要 SDK、HDC、Python、设备或安装依赖：

```powershell
node tools/device-audit/run_all_audits.cjs --dry-run
node --test --test-concurrency=1 tools/device-audit/test-audit.cjs tools/device-audit/test-settings.cjs tools/device-audit/test-muse-raf.cjs
node tools/test-arkweb-stress.cjs
node tools/device-audit/muse-raf.cjs --print-probe | node --check -
```

`--dry-run` 不创建输出目录。测试仅使用内存模型、临时夹具和模拟命令回执；五个 CLI 在空 `PATH` 下分别验证离线路径。不要把 `--aggregate-only` 当作预检，它会重写指定目录中的汇总报告。

| 检查 | 基线 | 修改后 |
| --- | --- | --- |
| 总入口预检 | 14/14 | 16/16，`deviceTouched=false`，11 个运行时字段均为 `unavailable` |
| 串行压测回归 | 7/7 | 8/8，含跨周期续跑、错误回执、非目标事件过滤和大数组 |
| 新增 Node 测试 | 无对应套件 | 36/36：基础与滚动 16、设置与巡检 8、rAF 与回放 12 |
| 合成边界 | 空回执误报成功；`NotVmRSS: 47 kB` 被识别；三个时间戳 0/16/32 ms 报中位 3 FPS | 拒绝空回执和错误字段；短轨迹中位数不可用，平均提交率 62.5/s；150003 个有效间隔不会触发 `RangeError` |
| rAF 定标夹具 | 无 | 100 个间隔：P95 49、P99 60、Max 130 ms，严格超 50 ms 共 3 个；时长不足，状态为 `partial` |

## 放行后的采样协议（本轮未执行）

1. **固定条件。** 记录安装版本来源、设备类型、系统版本、刷新率、分辨率、网络与代理状态、温度及负载。每轮用新的仓库外目录；串行执行，避免多个 UITest 驱动竞争。`device-audit` 保留既有真机目标限制，不为模拟器解除保护。三应用入口会运行三款应用，只有 Muse 获授权时不要启动三应用入口。
2. **启动。** 仅在授权允许停止测试应用时，使用串行入口的 `--apps muse`，明确目标、时长、轮数和外部目录。该入口每阶段先停止应用；`02` 初次启动不强停，首个回执可能是 Hot。建议同一构建至少 5 轮，冷、热分别报有效数及中位数；记录锁屏、启动失败、冷重建和 PID 变化。不要用等待时间补样。
3. **设置。** `01` 的 Web 轨迹为主页→设置→二级→三级→逐级返回；若只暴露一个 Web 表面或没有唯一可点击菜单，记缺口。原生轨迹按 `AccountTabView.ets`、`CapsuleBackupPanel.ets`、`CloudPushPanel.ets`：多开账号→通用设置→返回；本地诊断日志是抽屉，后台推送是操作卡，不计第三层。网络切换、自动切换和节点列表只操作展开控件，核对相反状态并恢复。几何摘要和约 120/340/700/1300 ms 的稀疏截图只作筛查；实测还需独立逐帧检查旧内容重叠、白闪、字体、布局和触控响应。无图像分析或采样失败时不能报零次白闪。
4. **真实滑动与内存。** 先人工确认已加载同一条非敏感长对话，含长文、图片、动图或视频、长列表。`02` 默认每应用 30 秒，交替短滑和长滑，每约 3 秒检查进程、采样内存并复核页面；记录手势次数、采集跨度、进程和故障。代理遮罩、登录页、控件树不透明或无有效滚动区均不能作为有效长对话证据。人工记录动图播放、真实触摸、换会话和顶底到达；原生统计不替代这些项目。
5. **页面 rAF。** `MyAbilityStage.ets` 当前明确关闭 Web 调试，保持不变。仅在另行授权且已有调试能力的测试环境，使用 `node tools/device-audit/muse-raf.cjs --print-probe` 输出的表达式，在目标 Muse 页执行并等待 Promise。将返回的 JSON 字符串内容（不是带引号的控制台展示）存至仓库外；用 `node tools/device-audit/muse-raf.cjs --replay <sample.json>` 在本地复算。没有合规页面入口则保持 `unavailable`。不向生产应用注入脚本，不自动关联不同运行的样本。

探针对单一 `[role=log]` 的滚动容器上下往返，退出时尝试还原位置。仅返回结构计数、顶底次数和运动间隔，不读取正文、资源地址或账号。30 秒窗口、至少 20 个消息节点及 6 屏内容、文本块、图片、视频、至少 10 个列表项、顶底各至少两次及至少 100 个间隔是本项目复现条件，不是平台达标线。仅动图而无视频、虚拟列表或未完成遍历可能为 `partial`；元素计数不证明媒体播放。隐藏、超时、无位移或页面脱离时不出有效分位数。P95/P99 取升序第 `ceil(p × n)` 项；`partial`、无效文件或不可用回放退出非零。

## 隐私与交接

初检包含忽略项和未跟踪项，均为 0；没有需删除的遗留截图或脚本。输出目录必须在 Git 工作树外。临时帧与 trace 按本次唯一文件名清理。串行脚本默认不截失败图，`--keep-failure-screenshots`、`--keep-frames`、`--keep-traces` 仅限单独隐私授权。不要提交原始回执、截图、布局、日志、HAP、签名或带设备标识的报告。

**运行时结论：** 冷/热启动、设置往返与画面、混排滚动、rAF 长帧/P95/P99/Max、原生提交、实际丢帧及 RSS 全部 `unavailable`。离线测试通过不代表上述性能验收通过。
