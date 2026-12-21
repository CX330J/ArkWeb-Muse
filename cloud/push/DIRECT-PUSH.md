# 从 Muse 云端直接发送到 ArkWeb

`send_direct.py` 由需要发通知的 Muse 云端任务显式调用。它直接请求华为 Push Kit，华为向刚登记的手机发送系统卡片；点击后由 ArkWeb 在设备配置所选的账号里打开会话。不需要运行接收器、Webhook 或数据库。

这是当前生产方向。旧版 FunctionGraph、SDK receiver、Linux/小主机常驻进程、数据库 outbox 和本地优先租约服务仅作为 LEGACY 兼容方案保留，不是直接 Push Kit 部署的组成部分。脚本由云端任务显式调用；在真实 Muse 回复完成事件接入前，不能把普通回复描述为已自动触发推送。

当前 HarmonyOS NEXT Push Kit 设备端直接使用 `@kit.PushKit`。华为官方“开通推送服务与接入准备”说明：从 HarmonyOS NEXT Developer Beta2 起，Push Kit 接入无需配置 Client ID 或公钥指纹；仍须在 AGC 为对应项目开通 Push Kit。服务端使用的 API Console 服务账号密钥是另一份凭据，只能保存在云端。

脚本需要 Python 3.10+、`huawei.py` 和 `cryptography`（本项目约束为 `>=46.0.7,<50`）。在 Muse 云端应通过当前账号支持的私有凭据供给方式提供文件，并允许任务访问 `push-api.cloud.huawei.com`。脚本不会发起 OAuth 请求，也不会绕过运行环境的出站授权。此流程适用于显式调用脚本的任务；脚本本身未注册全局“回复完成”触发器。

## 复制到云端任务

在本仓根目录生成只含直发代码和使用说明的 ZIP：

```bash
python -B cloud/push/package_direct.py .local-build/arkweb-direct-push.zip
```

解压后保留 `cloud/push/` 目录，从解压根目录安装最小依赖，再使用下文命令：

```bash
python -m pip install -r cloud/push/requirements-direct.txt
```

打包脚本只读取五个明确列出的源码和说明文件，遇到已有目标文件会拒绝覆盖。代码包不含设备配置或华为服务账号；这两份私有文件在云端另行提供。项目原有 `package.py` 用于旧版 FunctionGraph 服务，不用于此直发代码包。

## 准备设备和服务账号

1. 在手机选择接收通知的账号，在通用设置开启云端推送并复制设备配置。Muse 和 ArkWeb 三合一各用自己的配置。
2. 将复制的 JSON 保存到工作区外、本机或允许私密写入的云端文件位置。用同一华为 Push Kit 项目的 AGC 服务账号 JSON 单独保存，勿粘贴到聊天、代码或命令参数。
3. 上传的是这两个**私有文件**。命令仅引用文件路径。在 Linux 上使文件只对执行用户可读，例如权限 `0600`。手机关闭再开启云端推送后，要重新复制设备配置；旧配置的通道已失效。普通 Token 刷新后也应更新云端的设备配置。

设备配置格式如下，值由手机生成：

```json
{
  "version": 1,
  "app": "muse",
  "token": "<设备 Push Token>",
  "pushProfileId": "arkweb.muse.direct.v1.<32 位小写十六进制>",
  "profileId": "<本机所选账号的不透明 ID>",
  "serviceId": "muse"
}
```

三合一的 `app` 是 `omni`，通道前缀是 `arkweb.omni.direct.v1.`，`serviceId` 是手机该账号对应的 `muse`、`chatgpt` 或 `gemini`。`pushProfileId` 是华为绑定通道，必须与应用匹配。`profileId` 是手机导出的本机账号，使用英文字母、数字、连字符或下划线；Muse 最多 128 字符，三合一最多 160 字符。缺失或错误的账号 ID 会在发送前被拒绝。服务账号 JSON 使用 AGC 导出的 `project_id`、`key_id`、`sub_account`、`private_key`。

## 自检和发送

命令从源码仓库根目录或 ZIP 解压根目录运行。以下路径是示例，指向代码目录外的私有文件。Windows 上可换为本机绝对路径。

```bash
# 只读取文件并在本地构建及签名请求，验证服务账号格式和华为消息体大小。
python -B cloud/push/send_direct.py --check --device-config ~/.config/arkweb/muse-device.json --service-account ~/.config/arkweb/muse-huawei.json --target main

# 实际发送一条华为测试通知，点击后打开指定会话。
python -B cloud/push/send_direct.py --send --testMessage --device-config ~/.config/arkweb/muse-device.json --service-account ~/.config/arkweb/muse-huawei.json --target thread --session EXAMPLE_SESSION_ID
```

`--target main` 打开对应服务首页；`--target thread` 只接受 `--session` 中的会话 ID，由脚本生成固定 HTTPS 域名的链接。Muse 是 `muse.ai/thread/…`，ChatGPT 是 `chatgpt.com/c/…`，Gemini 是 `gemini.google.com/app/…`。不接受完整 URL、查询参数或哈希内容。

发送正式通知时省略 `--testMessage`。如需自定义标题和正文，用 `--message-file <私有文件>` 或 `--message-stdin`，输入 UTF-8 JSON `{"title":"任务完成","body":"可以打开会话查看结果"}`。默认使用 `MARKETING` 分类；`--category` 可指定已获准使用的其他类别。默认缓存时间为 600 秒。沿用后台展示行为，验证通知横幅时先把 ArkWeb 切到后台。

`checked_offline` 只表示本地请求可构建；`accepted_by_huawei` 表示华为受理，是否展示和点击落点要在真机确认。出现 `delivery_unconfirmed` 时脚本不会自动重发，避免首次请求实际上已受理而导致重复通知。`invalid_device_token` 时先在手机刷新并重新复制配置。输出不含 Token、账号、正文、JWT 或会话链接。

请求结构参考华为官方的[场景化消息请求结构](https://developer.huawei.com/consumer/cn/doc/doccenter-references/api/push-scenariozed-api-request-struct.md)、[发送通知消息](https://developer.huawei.com/consumer/cn/doc/doccenter-capabilities/push-send-alert.md)和 [Push Service](https://developer.huawei.com/consumer/cn/doc/doccenter-references/api/push-pushservice.md)。华为通知外层 `profileId` 使用手机绑定的匿名通道；点击时的 `clickAction.data` 使用账号和会话的路由数据。点击参数同样可由冷启动和热启动取得，处理思路参考 [TimelyNotify](https://github.com/wallleap/timelynotify)。

以下自动回归在完整源码仓库运行，直发 ZIP 不包含测试文件。解压后的配置自检使用上面的 `--check`：

```bash
cd cloud/push
python -B -m unittest test_direct test_push.HuaweiPayloadTests
```
