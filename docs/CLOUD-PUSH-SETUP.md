# Muse 云端通知配置

当前链路是：**云端 Muse 完成事件/任务 → Huawei Push Kit → 手机 → Muse ArkWeb 点击路由**。手机负责接收和处理点击；云端不部署小主机、Linux 常驻接收器、SDK 订阅进程或 outbox 才能完成直接推送。

完整发送器和自检命令见 [`cloud/push/DIRECT-PUSH.md`](../cloud/push/DIRECT-PUSH.md)。本文件只记录当前直接 Push Kit 路径；旧 SDK/API 服务资料放在文末的 LEGACY 章节。

## 设备端准备

1. 在 AppGallery Connect 的 `Arkweb` 项目中选择与 `AppScope/app.json5` 包名 `com.muse.arkweb` 对应的 HarmonyOS 应用，并在“增长 > 推送服务”开通 Push Kit。华为当前 Push Kit 开发准备说明指出，从 HarmonyOS NEXT Developer Beta2 起，Push Kit 接入无需配置 Client ID 或公钥指纹；本应用直接调用系统 `@kit.PushKit`，所以这条推送链路不依赖 `agconnect-services.json`。如果后续接入其他 AGConnect SDK，应按该 SDK 文档把配置文件放在指定的应用资源目录，并按要求保护配置。
2. 工程 `module.json5` 中的 `client_id` 如供其他 AGC 能力使用，应填写 AGC 下载配置内应用级 `client.client_id`，不要混用 OAuth 2.0 凭据区单独列出的 Client ID。已按用户提供、且包名和 APP ID 匹配的配置更新此字段；该值不是云端 Push API 的服务账号。
3. 在手机通用设置中选择接收通知的账号，开启云端推送并复制设备配置。Muse 和 ArkWeb 三合一各使用自己的配置文件；关闭再开启云端推送或 Token 刷新后，要重新复制。
4. 设备配置包含 Push Token、应用/服务标识、推送绑定通道和本机账号不透明 ID。原始 Token 由客户端加密保存，复制只在用户主动操作后发生；不要把配置内容粘贴到聊天、源码、普通日志或命令行历史。

## 云端发送端准备

1. 在华为开发者联盟 API Console 为目标项目创建 Push Kit 服务账号密钥并下载 JSON。确认 JSON 中 `project_id` 对应 AGC 项目；将该服务账号 JSON 作为云端私密文件保存（例如私密 secret `HUAWEI_SERVICE_ACCOUNT_JSON`）。它与应用配置里的 Client ID、OAuth Client Secret 不是一回事；不要放进 ArkWeb 客户端、仓库或公开环境变量。
2. 云端任务安装 `cloud/push/requirements-direct.txt`，显式调用 `send_direct.py`。`--check` 只构建并校验请求；`--send` 才向 Huawei Push Kit 发起请求。
3. 主聊和指定会话分别使用 `--target main` 或 `--target thread --session <ID>`。脚本拒绝完整 URL、查询参数和不符合规则的会话 ID；消息由 `clickAction.data` 携带账号、服务、会话、严格 HTTPS URL、主聊标志和单调 nonce。
4. 脚本返回 `checked_offline` 只代表本地请求可构建，`accepted_by_huawei` 只代表 Huawei 受理；系统卡片展示、真机点击和正确会话落点仍要在真实手机验证。`delivery_unconfirmed` 时不自动重发，避免首次请求已受理却产生重复通知。

## 点击路由和产品行为

直接 Push 的点击数据使用以下字段：`muse.action=cloud-chat`、`muse.profileId`、`muse.serviceId`、`muse.sessionId`、`muse.url`、`muse.mainConversation` 和 `muse.nonce`。EntryAbility 的 `onCreate` 与 `onNewWant` 使用同一套校验，拒绝错误服务、账号、会话、URL、nonce 和跨账号切换；冷启动与热启动都进入现有通知路由。

Muse 可在通用设置中同时保留本地通知和云端 Push 开关；云端已确认的提醒会抑制同一账号的本地重复提醒。三合一应用只保留云端 Push。发送脚本目前由云端任务显式调用，尚未接入每个 Muse 回复完成事件的全局自动触发器。

## 安全边界和验收状态

不要提交真实 `agconnect-services.json`、Huawei 服务账号 JSON、Push Token、设备配置、JWT、HMAC 或任何私钥。客户端只保存加密后的 Token；服务账号只存在于云端私密配置。

- **已实现并可离线验证：** 直发 payload、设备/服务账号格式校验、Token 和绑定通道校验、消息大小限制、失败不重发保护、冷/热点击路由及相关单元测试。
- **尚未证明：** 真实 AGC 应用配置、真实设备 Token、Huawei 在线受理、手机系统卡片展示、真机点击到正确会话、所有回复完成事件自动触发、投递/展示回执。

## LEGACY：旧 SDK/API 服务兼容说明

以下内容只为迁移或维护旧部署保留，不是当前直接 Push Kit 路径的前置条件，也不要求部署小主机。旧方案的 **HMAC 共享密钥**、通知服务器 URL、`DEVICE_TOKEN`、Muse SDK `LinkSession`、Linux/Raspberry Pi 常驻 receiver、FunctionGraph bounded receiver、PostgreSQL outbox、`/v1/muse-events` 和本地优先租约服务。若继续维护旧服务，请以 `cloud/push/README.md` 中带 `LEGACY` 标题的章节为准，并与直接 Push 配置分开验收。

旧配置不能作为当前直推已上线的证据；旧服务测试通过也不能替代真实 Huawei Push Kit 和真机收发验证。

## 官方参考

- [Huawei Push Kit](https://developer.huawei.com/consumer/cn/sdk/push-kit)
- [场景化消息请求结构](https://developer.huawei.com/consumer/cn/doc/doccenter-references/api/push-scenariozed-api-request-struct.md)
- [发送通知消息](https://developer.huawei.com/consumer/cn/doc/doccenter-capabilities/push-send-alert.md)
- [Push Service API](https://developer.huawei.com/consumer/cn/doc/doccenter-references/api/push-pushservice.md)
- [开通推送服务与接入准备](https://developer.huawei.com/consumer/cn/doc/harmonyos-guides/push-config-setting)
- [基于服务账号生成鉴权令牌](https://developer.huawei.com/consumer/cn/doc/harmonyos-guides/push-jwt-token)
- [配置 Client ID](https://developer.huawei.com/consumer/cn/doc/harmonyos-guides/account-client-id)
- [TimelyNotify 示例仓库](https://github.com/wallleap/timelynotify)
