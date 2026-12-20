# Muse 云端通知配置

当前链路是：**云端 Muse 完成事件/任务 → Huawei Push Kit → 手机 → Muse ArkWeb 点击路由**。手机负责接收和处理点击；云端不部署小主机、Linux 常驻接收器、SDK 订阅进程或 outbox 才能完成直接推送。

完整发送器和自检命令见 [`cloud/push/DIRECT-PUSH.md`](../cloud/push/DIRECT-PUSH.md)。本文件只记录当前直接 Push Kit 路径；旧 SDK/API 服务资料放在文末的 LEGACY 章节。

## 设备端准备

1. 在 AppGallery Connect 为 `AppScope/app.json5` 对应的 ArkWeb 应用启用 Push Kit，确认签名证书指纹与安装包一致。下载对应应用的 `agconnect-services.json`，按项目私有配置约定放在 `entry/agconnect-services.json`（该文件必须保持 Git 忽略），并将同一应用的 `client_id` 配置到 `entry/src/main/module.json5` 的 `module.metadata[name="client_id"].value`。当前仓库中的 `YOUR_AGC_CLIENT_ID` 仍是占位值，不能据此宣称真实推送已接通。
2. 在手机通用设置中选择接收通知的账号，开启云端推送并复制设备配置。Muse 和 ArkWeb 三合一各使用自己的配置文件；关闭再开启云端推送或 Token 刷新后，要重新复制。
3. 设备配置包含 Push Token、应用/服务标识、推送绑定通道和本机账号不透明 ID。原始 Token 由客户端加密保存，复制只在用户主动操作后发生；不要把配置内容粘贴到聊天、源码、普通日志或命令行历史。

## 云端发送端准备

1. 在 Huawei Push Kit/AGC 创建与客户端同一应用对应的服务账号，将服务账号 JSON 作为云端私密文件保存（例如私密 secret `HUAWEI_SERVICE_ACCOUNT_JSON`）。不要放进 ArkWeb 客户端、仓库或公开环境变量。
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
- [TimelyNotify 示例仓库](https://github.com/wallleap/timelynotify)