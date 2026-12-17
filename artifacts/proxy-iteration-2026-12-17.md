# 代理全链路优化记录

## 2026-12-17 阶段 1：取消过期代理探测

- 状态：本地构建与定向回归通过，真机网络测试及 Git 提交/推送待完成。
- 目标：用户手选节点时，停止批量测速、智能筛查和直连预热持有的控制器探测请求，减少旧请求占用本地 HTTP 并发。
- 根因证据：`AppCoordinator.selectNode()` 原先直接调用 `ProxyManager.selectNode()`；智能筛查持有协作取消令牌，但 `probeDelay()` 未传入待取消请求集合；NetworkKit `HttpRequest.destroy()` 在取消时通过代理管理器现有钩子销毁请求。
- 改动：为智能筛查跟踪其拥有的探测取消回调；筛查取消、网络/订阅变化、筛查设置变化、页面释放时取消这些请求；手选前停止批测/筛查/预热。
- Huawei 文档依据：应用应在默认网络变化后重建失效连接；HTTP 请求完成后调用 `destroy()` 释放资源。来源为鸿蒙官方 `application-network-reconnection`、`net-connection-manager`、`js-apis-http` 文档，已于本次任务检索并阅读。
- 验证：`hvigor assembleHap` 构建成功（2026-12-17）；`node tools/test-manual-probe-coverage.cjs` 通过；`node tools/test-chain-sweep.cjs` 通过，包含 220 节点测速和链式候选扫描回归。构建出现既存的系统能力兼容性警告，未阻断构建。
- 实测数据：暂无真机点击至切换完成耗时、蜂窝/Wi-Fi 切换恢复时长、帧时延或功耗数据。
- 风险/边界：控制器路由写入与出口证明不进入筛查取消集合，网络切换 fail-closed 屏障保持不变。
- 后续：查明并启用已有的设备日志持久化任务；安装并启动 Muse；采集手动切换阶段耗时与日志；分别执行 Wi-Fi/蜂窝切换与断连恢复测试。确认设备侧行为后，将本阶段代码与本记录单独提交推送并核对远端 SHA。
