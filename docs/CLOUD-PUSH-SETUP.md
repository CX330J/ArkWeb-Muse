# Muse 云端通知配置

此功能接收 Huawei Push Kit 通知，并把点击路由到 Muse 主聊或指定会话。部署前需要用户自行准备以下配置；仓库不包含 AGC 配置、服务账号文件或密钥。

## 必须提供

1. **AGC 应用配置**：在 AppGallery Connect 为 `AppScope/app.json5` 所列包名的 ArkWeb 应用启用 Push Kit，确保注册的签名证书指纹与安装包一致。下载对应应用的 `agconnect-services.json`，放到项目的 `entry/agconnect-services.json`。将其中的 `client_id` 手动填入 `entry/src/main/module.json5` 的 `module.metadata[name="client_id"].value`（当前值为 `YOUR_AGC_CLIENT_ID`）；本工程不通过 AGC 插件自动读取 JSON。这两个值必须来自同一个 AGC 应用。真实配置文件已加入 Git 忽略规则，不要强制提交。
2. **Huawei Push 服务账号 JSON**：在 AGC 创建并授权 Push Kit 服务账号，将下载的 JSON 只配置到通知服务器的加密 secret，例如 Worker 的 `HUAWEI_SERVICE_ACCOUNT_JSON` 或 FunctionGraph 的加密环境变量。不要放进 ArkWeb 客户端或仓库。
3. **HMAC 共享密钥**：生成高熵随机值，在 Muse 发送端与通知服务器分别以安全 secret 保存，必须完全一致。服务器用它验证 `x-notify-timestamp` 与 `x-notify-signature`；不要写入代码、普通配置文件或日志。

## 可选配置

- **通知服务器 URL**：若启用 Muse 到通知服务器的主动通知接口，用户提供部署后的 HTTPS `/v1/notify` 地址。服务端部署地址尚未提供时可以留空。
- **设备 Push Token**：由客户端在首帧后调用 `pushService.getToken()` 获取并在本机加密保存；设置中的“复制 Push Token”仅用于安全配置服务器 secret。token 更新后客户端会刷新本机保存值。
- **登记设备 Token**：单设备方案需将复制值设置为服务器 `DEVICE_TOKEN` secret。客户端不会自动把原始 token 外发；发生 token 更新后需重新复制并更新该 secret。当前设置的“云端通知”卡片在两种推送模式下都可见，显示状态和后四位，提供复制及刷新按钮。
- **推送类别**：未取得 AGC 自分类权益时按服务器当前策略使用 `MARKETING` 并优先以测试消息联调；正式类别由 AGC 批准后再在服务器配置。

## 通知点击路由

- 主聊：`musearkweb://main`（兼容 `musearkweb://main/`）。
- 会话：`musearkweb://thread/<会话ID>`。按方案包 ID 规则完整匹配 `[A-Za-z0-9_-][A-Za-z0-9._~-]{0,127}`，总长 1–128 位；其他字符、控制字符、编码字符、查询参数、片段及额外路径都会被拒绝。使用当前登录账号打开；该通用路由不携带账号身份，不会猜测或切换其他账号。

EntryAbility 的 `onCreate` 和 `onNewWant` 都使用相同校验。设备端仍需用真实 AGC 应用配置构建并分别验证冷启动、热启动的横幅点击。

## 安全处理

客户端 Push Token 使用项目 HUKS vault 加密后写入 Preferences。服务账号 JSON 与 HMAC 密钥只保存在服务器的加密 secret 中。不要把真实 `agconnect-services.json`、服务账号 JSON、Push Token 或 HMAC 密钥提交到 Git、写入日志或发到聊天中。

本客户端不需要通知服务器 URL 或 HMAC 密钥，也不实现通用通知接口的客户端发信。可选的 URL/HMAC 由用户配置在 Muse 发送端及服务器；若后续增加本机输入界面，应沿用 HUKS 加密 Preferences，禁止硬编码。点击复制会把原始 token 写入系统剪贴板，仅在用户主动点击后执行。
