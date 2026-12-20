# ArkWeb-Muse 本地通知与云推送

## 当前主流程：云端 Muse → Huawei Push Kit → 手机

当前生产方向是：云端 Muse 任务显式调用 [`send_direct.py`](send_direct.py)，由 Huawei Push Kit 将消息送到手机，手机端的 Muse ArkWeb 处理点击并打开对应账号与会话。此路径不需要小主机、Linux 常驻接收器、Muse SDK 订阅、Webhook、FunctionGraph receiver 或 PostgreSQL outbox。

完整的设备配置、离线检查和发送命令见 [DIRECT-PUSH.md](DIRECT-PUSH.md)。云端只安装 `requirements-direct.txt`；`package.py`、`sdk_receiver.py` 和旧服务入口只属于下方 LEGACY 兼容方案。

### 当前产品行为

- Muse 在手机通用设置中保留本地通知和云端推送选择；云端推送开启时，已确认的云端提醒会抑制同一账号的本地重复提醒，关闭后恢复本地选择。
- 三合一应用只保留云端 Push；Muse 可同时保留本地和云端能力。
- 直接消息使用 Huawei payload 的 `muse.action=cloud-chat`、`muse.profileId`、`muse.serviceId`、`muse.sessionId`、`muse.url`、`muse.mainConversation` 和 `muse.nonce` 字段。冷启动和热启动都经过同一套账号、服务、会话和 URL 校验。
- 发送脚本由云端任务显式调用，当前尚未接入所有 Muse 回复完成事件的全局自动触发器；不能把离线单元测试写成自动通知已上线。

### 当前直推最小配置

1. 手机端在通用设置开启云端推送并复制设备配置；关闭后重新开启或 Token 刷新后，需要重新复制配置。
2. 云端任务私密保存设备配置 JSON 和同一 AGC 项目的 Huawei Push 服务账号 JSON。两者都放在仓库之外，不写入日志、命令参数或 Git。
3. 用 `python -B cloud/push/send_direct.py --check ...` 做本地构建检查，再由云端任务按需使用 `--send` 发送；具体参数和返回状态见 [DIRECT-PUSH.md](DIRECT-PUSH.md)。

### 验证边界

- **已实现并可离线验证：** Huawei payload 构建、设备配置和服务账号格式校验、Token/绑定通道校验、冷/热 Ability 点击路由、消息大小限制、失败不重发保护及相关单元回归。
- **尚未证明：** 真实 AGC `client_id` 配置、真实手机 Token、Huawei 在线受理、系统卡片展示、真机点击落到正确会话、每个回复完成事件的自动触发和投递/展示回执。
- **LEGACY 仅供兼容：** SDK receiver、小主机/Linux 进程、FunctionGraph bounded receiver、PostgreSQL outbox、签名 `/v1/muse-events` 和本地优先租约服务。

## LEGACY 兼容方案说明

以下章节保留旧 SDK/API 服务的维护资料，便于迁移和历史部署排查。它们不是当前直接 Push Kit 路径的一部分，也不需要为当前手机通知部署小主机。所有部署命令、环境变量和验收结果都只适用于 LEGACY 服务。
## LEGACY 兼容：SDK receiver / FunctionGraph / outbox

| 部分 | 入口 | 用途 |
| --- | --- | --- |
| HTTPS API | `index.handler` | 设备绑定、回执、会话登记、通知点击查询 |
| 投递恢复 | `index.worker_handler` | 定时扫描 outbox，重试失败任务、清理过期数据 |
| SDK 接收器 | `python sdk_receiver.py` | 常驻订阅主聊和已登记侧聊，写入完成事件 |
| SDK 函数联调 | `sdk_receiver.handler` | 私有、有限时长的订阅调用 |
| 配置与试发 | `index.console_handler` | 初始化、自检、导入配对、生成绑定码和真机试发 |

各入口使用同一 PostgreSQL 和数据加密密钥。接收器采用官方 `LinkSession(register_device=False)` 只读连接，不替换原 Gadget 的控制注册，不执行设备命令。

持续订阅需要进程持续运行。接收器适合放在华为云现有 Linux 主机或容器中，以进程管理器监督运行；API 和推送投递继续使用 FunctionGraph。30 秒请求函数调用结束后便停止收消息。`sdk_receiver.handler` 可验证函数运行期间的连接，定时重新调用之间的空隙没有官方完整补发保证。

## LEGACY Muse 配对与 SDK 接收器

`mgst_…` 是官网 SDK 令牌。用户连接还需要官方 Gadget 配对生成的 `pairing.json`，其中有设备 `access_token`、`refresh_token` 和 `node_id`。配对完成后，云端连接无需蓝牙。

1. 在有蓝牙 LE 的 Linux 主机上按 [官方安装说明](https://github.com/facebookincubator/muse-gadget-sdk/tree/9375b45988fd8ddf3cf4eaae10ed5a9f402599a8/linux) 安装并配置本人 SDK 令牌。
2. 在 Muse 官方手机 App 的设备设置中启用社区设备，添加 Gadget 并完成配对。
3. 按 [官方无蓝牙运行指南](https://github.com/facebookincubator/muse-gadget-sdk/blob/9375b45988fd8ddf3cf4eaae10ed5a9f402599a8/linux/docs/raspberry-pi-2-headless.md) 保留配对状态，通过云端加密配置导入。配对内容不写进聊天、日志或源码。

本实现固定官方 SDK 版本 `9375b45988fd8ddf3cf4eaae10ed5a9f402599a8`。它支持主聊和已知 `session_id` 的侧聊。客户端登记实际访问过的会话地址，接收器每 10 秒更新订阅。其他设备新建、从未登记的侧聊需要官方会话列表或账号事件接口才能自动发现。跨重连按真实消息 ID 去重；`seq` 每次订阅重新开始，不作为持久游标。

## LEGACY 环境配置

| 变量 | 内容 |
| --- | --- |
| `HUAWEI_PUSH_SERVICE_ACCOUNT_JSON` | 当前鸿蒙应用授权的 Push 服务账号 JSON：`project_id`、`key_id`、`sub_account`、RSA `private_key` |
| `MUSE_PUSH_DATABASE_URL` | PostgreSQL DSN，使用 TLS 和既有网络接入 |
| `MUSE_PUSH_DATA_KEY` | 32 字节随机密钥的 URL-safe Base64 编码，各入口相同 |
| `MUSE_PUSH_SDK` | `enabled` 开启 SDK 来源 |
| `MUSE_PUSH_PILOT_ACCOUNT` | 本人账号内部代号，配对与手机绑定必须一致 |
| `MUSE_PUSH_SDK_PAIRING_JSON` | 已配对的 `pairing.json`，供私有导入 |
| `MUSE_PUSH_SDK_TOKEN` | 与配对对应的 SDK 令牌 |
| `MUSE_PUSH_SDK_ACCOUNT` | 可选，接收器账号，默认使用 `MUSE_PUSH_PILOT_ACCOUNT` |
| `MUSE_PUSH_CONSOLE_PILOT` | 私有配置函数设为 `enabled` |
| `MUSE_PUSH_TEST_TOKEN` | 可选，私有控制台直接试发的真机 Token |
| `HUAWEI_PUSH_APPROVED_CATEGORY` | 华为批准的通知类别；普通联调未配置时采用 `MARKETING` |
| `MUSE_PUSH_SDK_RUN_SECONDS` | 有限时长 SDK 函数运行秒数，默认 240，须预留连接关闭时间 |

设备 Token、配对和会话地址在数据库加密保存。SDK 刷新凭据采用版本检查写回，避免旧接收器覆盖新配对；每账号只允许一个有效接收器租约。不要在访问日志记录请求体、Authorization 或配对环境变量。

## LEGACY 部署与开通

在仓库根目录构建 Python 3.10 Linux x86_64 ZIP：

```powershell
python cloud/push/package.py cloud/push/dist/ArkWeb-Muse-FunctionGraph.zip
```

程序打包固定版本官方 SDK、许可和 Linux 依赖，不复制本机配对或签名。可用 `--sdk-source` 指向该版本官方 Git checkout。

1. 更新私有配置函数，入口 `index.console_handler`。运行 `{"command":"checkRuntime"}` 确认 `protocolVersion:2`、`sdkAvailable:true` 和固定 SDK 版本。设置上表环境变量，运行 `{"command":"checkSetup"}` 检查直接试发所需服务账号和真机 Token，不发送通知。
2. 运行 `{"command":"initializeStorage"}`，可重复执行建表，覆盖原有与新增表。
3. 配好已配对凭据后，运行 `{"command":"importSdkPairing"}`。返回配置状态和版本。刷新后使用数据库中的新凭据，勿反复重新导入旧文件。
4. 在现有 Linux 主机上部署同份代码与官方 SDK，配置相同环境，以进程管理器运行 `python sdk_receiver.py`。配置退出重启，以 SIGTERM 正常停止。仓库提供 `Dockerfile.receiver`，可在 `cloud/push` 目录构建容器，将加密配置作为环境注入；镜像上下文明确排除配对文件。先用 FunctionGraph 联调时，入口设为私有 `sdk_receiver.handler`，默认 240 秒窗口配置至少 330 秒超时，建议 360 秒；不足 110 秒的剩余执行预算会明确返回 `timeout_too_short`。
5. 为 `index.handler` 提供 HTTPS/APIG 路由，保留方法、完整 `/v1/…` 路径、请求体和 Authorization。API 用一次性绑定码和安装凭据鉴权，设备登记不要求华为帐号 App 登录。
6. 配置 `index.worker_handler` 定时触发。SDK 接收器每秒投递队列，定时函数用于故障恢复；恢复时延受触发间隔影响。
7. 在 `entry/src/main/resources/rawfile/remote_push.json` 填 HTTPS 服务地址。个人联调可保留空 `authorizationUrl` 和 `consoleTrial:false`。重新构建安装 ARM64 包，确认 `module.json5` 的 `client_id` 对应已开通 Push Kit 的同一鸿蒙应用与签名。
8. 运行 `{"command":"issueSdkPairing"}`，在「控制中枢 → 多开账号 → 通用设置 → 后台推送」粘贴十分钟有效的绑定码，开通通知并点击测试卡片。
9. 运行 `{"command":"checkService"}`，确认 `database:ready`、`sdkConfigured:true`、`sdkReady:true`。App「刷新状态」读取同样状态。直接试发 Token 完成测试后可清除；应用内登记的 Token 独立保存在数据库。

`testPush` 使用华为测试模式，`testNormalPush` 发送普通系统卡片。这两条直接试发验证系统送达和唤起应用；应用内测试及真实回复才验证带投递 ID 的账号和会话查询。

## LEGACY 本地优先与接管

手机每 30 秒探测实际网页接收器，消息 WebSocket 已建立且渲染器响应时续期 90 秒本地租约。系统挂起、网络断开或进程清理后停止续期，云端自动接管，不依赖退出回调必达。心跳不用于绕过系统保活。

完成事件先进入持久队列。普通回复至少等待 3 秒，让本地回执先到；有效本地租约最多给每条回复保留 90 秒处理窗口，避免无限延迟。

有真实会话和回复 ID 时，本地展示前申请 15 秒逐条预占。云投递已开始则拒绝本地展示；本地预占成功则云投递等待。展示成功后确认处理并取消对应云任务；展示失败释放，进程死亡则预占到期。前台完成事件只确认处理。云推送已开通时，无稳定 ID 的 DOM/title/旧通知回退交给云端；未开通时继续原本的本地通知。

已开通云推送时，预占 API 的不确定失败交给云端恢复，避免绕过互斥。系统通知发送是外部操作，网络分区和调用超时仍需真机测试，不能用数据库测试声称绝对一次展示。

## LEGACY 接口

| 路径 | 内容 |
| --- | --- |
| `POST /v1/push-pairings/claim` | `{code,installationId}` 领取一次性安装凭据 |
| `GET/PUT/DELETE /v1/push-bindings/{installationId}` | 查询、更新 Token/设置、撤销 |
| `POST …/{installationId}/test` | 绑定测试卡片 |
| `GET …/{installationId}/sdk` | SDK 状态，不含凭据 |
| `POST …/{installationId}/conversations` | `{conversationId,url}` 登记精确会话地址 |
| `POST …/{installationId}/presence` | `{leaseId,ttlSeconds:90或0,handled?:{conversationId,replyId}}` |
| `POST …/{installationId}/local-claims` | `{leaseId,conversationId,replyId,ttlSeconds:15或0}`；返回预占和剩余秒数 |
| `POST /v1/push-links/{deliveryId}/open` | 查询该安装实例获准打开的会话，测试卡片同时激活绑定 |

设备接口除领取绑定码外均使用 Bearer 安装凭据。卡片携带 `musearkweb://push/{deliveryId}`，App 查询后由已有 ArkWeb 导航打开；离线点击保留任务并重试，再次点击可立即重试。

原有签名 `/v1/authorized-pairings` 和 `/v1/muse-events` 保留给独立授权事件源，由 `MUSE_PUSH_ACCOUNT_EVENTS` 与 `MUSE_PUSH_EVENT_SIGNING_KEY` 启用。SDK 直接进入同一 outbox，不要求 Muse 提供一个尚不存在的 webhook。

## LEGACY 验证

```powershell
python -m unittest discover -s cloud/push -p 'test_*.py'
node tools/test-cloud-presence.cjs
node tools/test-notification-content.cjs
node tools/test-notification-fixes.cjs
hvigorw.bat assembleHap --no-daemon
```

测试覆盖租约到期、预占、SDK 到 outbox、失败恢复、账号隔离与跳转。离线集成用 LinkSession 兼容对象，不能替代真实 Muse 配对和华为送达证据。

真机依次验收：前台完成、Home 后本地通知、锁屏、划掉最近任务、进程回收后云推送、点击冷启动到对应会话、离线点击后联网、换号、关闭推送、重复事件。记录卡片时间、账号和网页地址。「强行停止」单独测。未知侧聊自动发现和断线完整回补不在公开 SDK 已证明的能力中。

[华为 Push Kit](https://developer.huawei.com/consumer/cn/sdk/push-kit) · [通知消息参数](https://developer.huawei.com/consumer/cn/doc/doccenter-references/api/push-scenariozed-api-request-param) · [SDK 会话列表请求](https://github.com/facebookincubator/muse-gadget-sdk/issues/336)
