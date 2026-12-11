# 三端顺序稳定性轮测

`tools/arkweb-stress.cjs` 按清单顺序运行 Muse、ChatGPT、Gemini。默认每个应用执行 30 分钟交互负载，持续保存进程状态、内存、主应用进程提交缓冲区的帧间隔、系统窗口卡顿计数及本轮新增故障记录。单应用安装检查或启动失败后，程序记录失败并继续下一个应用。

## 运行

先在目标设备安装三个本次构建，确认登录和网络状态。程序使用已经安装的应用，不自动安装、不清除应用数据、不发送聊天消息。运行期间由程序独占设备交互。

在 `F:/xiangmu/ArkWeb-Muse` 执行：

```powershell
node tools/test-arkweb-stress.cjs
node tools/arkweb-stress.cjs --device 127.0.0.1:5555 --minutes 30 --apps muse,chatgpt,gemini --rounds 1 --reference-minutes 0 --trace-every 5 --output C:/Users/jxy/.codex/task-evidence/arkweb-stability-20261211/stress-acceptance
```

`--device` 必填。`--apps` 的输入顺序就是执行顺序。`--rounds` 为正整数。`--trace-every 5` 表示每五轮采一次短时帧跟踪；每一轮都会检查主进程和内存。测试预算从应用冷启动观察完成后计算，初始化与采集收尾另行占时。循环启动前检查剩余时间；已经开始的设备命令允许完成，实际超时量记录在 `overshootSeconds`。

`--reference-minutes 1` 可增加同一安装版本的短时参考运行。它不代表优化前的旧构建。旧参数 `--baseline-minutes` 作为输入别名保留，输出统一记为 `reference`。默认关闭参考阶段，三端负载预算合计 90 分钟。

## 交互和判定

- 每轮双向滚动页面。每三轮通过胶囊进入代理网络面板；脚本读取“控制悬浮条”无障碍标签，第一次点击展开后重新定位，再次点击打开控制中枢。找不到节点时记录场景缺口。
- 每四轮返回桌面，再启动同一应用，记录前后台切换。
- 每个阶段主动执行一次冷启动并记录 `intentional-cold-start`，此操作不计入意外重启。运行中主应用 PID 丢失或变化记为异常，保存截图并尝试恢复。
- `completed` 表示负载达到预算、已采到帧数据且胶囊面板场景通过；`completed-with-gaps` 表示预算完成但采集或场景存在缺口；`completed-with-failures` 表示预算完成且记录到异常；`failed` 表示阶段无法启动或继续。

不把“到达预算”直接等同于通知、代理链路或网页业务完整验收。通知点击原侧聊、真实回复到达及 ARM64 代理专项由相应验收流程单独验证。

## 数据口径

| 字段 | 含义 |
| --- | --- |
| `medianAppBufferFps` | 短时滚动区间内主应用 PID 的 `NativeWindowFlushBuffer` 提交频率中位数 |
| `p95FrameIntervalMs`、`p99FrameIntervalMs` | 上述缓冲区提交事件的帧间隔分位数 |
| `over33MsRate` | 上述帧间隔超过 33.34 ms 的比例 |
| `hitches` | RenderService 对目标窗口提供的累计卡顿计数；不支持时为 `null` |
| `peakRssKb` | 测试期间主应用进程的 RSS 峰值 |
| `unexpectedRestarts` | 观察到主进程退出或 PID 变化的采样轮数 |
| `renderExits` | 当前为 `null`，尚无可靠的应用到渲染进程归属采集 |

缓冲区提交频率不是显示刷新率，也不是网页渲染进程 FPS。脚本不合并主进程和渲染进程事件；帧跟踪按主应用 PID、运动时间区间及事件名称过滤。缺少帧、内存或渲染退出指标时保留 `null`，不输出零或宣称没有异常。系统窗口计数与缓冲区间隔分别保留，不互相代替。

`build.versionCode` 来自设备的包信息；Git 提交、差异哈希和 `localHapSha256` 标识本地材料。后者不证明设备安装包与本地 HAP 字节完全一致，`installedHapBytesVerified` 固定为 `false`。无本地签名包时仍可测试已安装应用，同时记录该材料缺口。

## 输出和续跑

输出目录包含 `checkpoint.json`、`events.jsonl`、`summary.csv` 和 `report.html`；异常时增加截图和筛选后的故障头信息。每轮更新报告，启动失败也会生成报告。结构化记录不写会话正文、URL、Cookie 或凭据。截图包含当时可见页面，只存放在指定本地目录。

按 Ctrl+C 时程序在当前命令和采样轮收尾后保存 `interrupted` 状态，退出码为 130。续跑沿用全部参数，使用同一目录：

```powershell
node tools/arkweb-stress.cjs --device 127.0.0.1:5555 --minutes 30 --apps muse,chatgpt,gemini --rounds 1 --reference-minutes 0 --trace-every 5 --resume C:/Users/jxy/.codex/task-evidence/arkweb-stability-20261211/stress-acceptance
```

续跑继续累计负载时间及采样序号，已完成的阶段不重跑。设备、应用顺序、轮数、时长、采样频率或清单内容改变时拒绝续跑。未完成阶段发现设备版本或本地 HAP 改变时记录 `BUILD_CHANGED` 并结束该阶段。新版检查点为 schema 2；旧版检查点应另建输出目录。

存在采集失败或进程异常时最终退出码为 1；无这些失败时为 0。指标与场景缺口会保留在 `status`，验收应同时阅读状态、事件和数值。

## 本地回归

`node tools/test-arkweb-stress.cjs` 使用虚拟设备应答与虚拟时钟，不访问 HDC 设备。覆盖主进程和时间区间过滤、重复帧、指标缺失、胶囊重新定位、参数检查、应用失败后继续、PID 异常恢复、Windows 相对文件传输、阶段预算、完成阶段跳过、Ctrl+C 状态续跑及报告转义。设备长时间轮测由主控在安装和业务冒烟验收后启动。
