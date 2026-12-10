# ArkWeb-Muse

A HarmonyOS 7 (API 26.0.0) application that hosts the Muse web app inside a
hardened, multi-account ArkWeb browser shell — with per-account **Mobile US
Browser fingerprint isolation**, a bundled **mihomo proxy core** (standard and
chained modes), and OpenWrt-inspired node screening.

- **Bundle**: `com.muse.arkweb` (vendor `muse`), version `1.0.0`
- **SDK**: HarmonyOS 26.0.0, Stage model, `arm64-v8a` only
- **App clones**: `multiAppMode: appClone`, max 5

## Layered architecture

```
entry/src/main/ets/
├── contracts/          # Phase 0 LOCKED shared contracts (strict ArkTS)
│   ├── CoreContracts.ets       # ILogger, ISecureVault, IPreferencesStore, OperationResult<T>
│   ├── ProfileContracts.ets    # Mobile-US fingerprints, profiles, vaults, isolation pipeline
│   ├── ProxyContracts.ets      # mihomo runtime, nodes, chains, screening, snapshots
│   └── WebContracts.ets        # web host load state, nav commands, download UI state
├── application/        # AbilityStage (web engine warmup)
├── entryability/       # EntryAbility (UIAbility shell)
└── pages/              # ArkUI pages (Phase 2 builds the real host UI here)
```

### Contracts discipline (Phase 1 parallel workers)

The four files under `ets/contracts/` are the **frozen cross-module API
surface**. Rules:

1. Strict ArkTS only: no `any`, no `unknown`, no index signatures, no
   inline object-literal types, no `as` casts.
2. After the Phase 0 commit, contracts are **additive-only** (new optional
   members); renaming/removing a member requires explicit team sync.
3. Phase 1 workers each own a separate directory and depend only on
   `contracts/` — this guarantees zero merge conflicts.

### Fingerprint requirement

Every Muse account profile is **strictly a Mobile US Browser**: `isMobile`
is always `true`, US timezones from the closed `UsTimezoneId` set, per-account
device presets (models, Chrome versions, GPUs, screen specs, noise seeds).
Every field is directly editable in the Fingerprint Detail UI (Phase 2).

## Native mihomo core

- `entry/libs/arm64-v8a/libmihomo_core.so` — prebuilt Go c-shared mihomo
  kernel (dlopen'd at runtime; app starts fine without it).
- `entry/src/main/cpp/` — NAPI bridge compiled by hvigor into
  `libmihomo.so`. Sets `SAFE_PATHS`/`HOME` **before** `dlopen` (the kernel
  reads them during Go package init), binds all symbols via `dlsym`, and
  runs `MihomoInit`/`MihomoStart` on an async worker pool with cancellation
  and re-entrancy guards.
- `entry/src/main/cpp/types/libmihomo/` — strict type declarations wired via
  `entry/oh-package.json5` (`"libmihomo.so": "file:./src/main/cpp/types/libmihomo"`).
- `tools/mihomo/` — kernel build toolchain (`build-ohos.ps1` uses the Huawei
  ohos Go toolchain, `GOOS=openharmony`) and the c-shared entrypoint.

## Build

```powershell
# from the repo root
%DEVECO_HOME%\tools\ohpm\bin\ohpm.bat install
%DEVECO_HOME%\tools\hvigor\bin\hvigorw.bat assembleHap --no-daemon
```

Output: `entry/build/default/outputs/default/entry-default-unsigned.hap`
(containing `libs/arm64-v8a/libmihomo.so` + `libs/arm64-v8a/libmihomo_core.so`).

The project ships with `signingConfigs: []` — unsigned HAP only. Never commit
certificates, signing material, or real proxy credentials/subscription URLs
(all are gitignored).

## GitHub Release 更新内容规范（手机端阅读优先）

应用内置的 **GitHub 更新提示卡片**（位于右侧胶囊 → 控制中心顶部版本胶囊）会直接拉取 `https://api.github.com/repos/CX330J/ArkWeb-Muse/releases/latest` 的 `tag_name`、`name` 与 `body`（按纯文本展示并做摘要截断，最大预览约 600 字）。为确保在手机小屏卡片内排版清爽、一目了然，每次发布 GitHub Release 必须遵守以下规范：

### 1. 版本号与资产命名
- **Tag 格式**：严格使用标准语义化版本 `vX.Y.Z`（如 `v1.0.1`、`v1.1.0`），不得附带中文或多余后缀，确保与 `AppScope/app.json5` 的 `versionName` 正确比对。
- **Release 标题**：简明一行，格式为 `ArkWeb-Muse vX.Y.Z — <核心亮点（≤12字）>`。
- **安装包资产**：必须附带 `.hap` 文件，命名规范为 `ArkWeb-Muse-vX.Y.Z-unsigned.hap`（客户端会自动识别 `.hap` 资产链接）。

### 2. 更新内容（Release Body）排版红线
- **总字数控制**：建议 **120–350 字**（硬上限 **≤500 字**），避免手机卡片内出现长滚动或被截断。
- **纯文本友好**：
  - **禁止**使用 Markdown 表格、HTML 标签、图片外链、长代码块、原始 Commit SHA 或内部文件名/函数名；
  - **禁止**使用多级标题（`###` / `####`）或嵌套列表；仅使用简洁分组标题与单层短横线 `- ` 列表；
  - 每条更新说明 **≤28 个汉字**，单行尽量不折行，先说用户可感知的效果，不写内部重构术语；
  - 每次发版最多保留 **3–6 条**最核心改动（同类别合并表述）。
- **固定分组顺序**（无内容则省略该组）：
  1. `【新增】` — 新功能或新能力
  2. `【修复】` — 解决的崩溃、异常或交互问题
  3. `【优化】` — 体验、性能、界面与稳定性提升

### 3. 标准发版模板（直接复用）

```text
【新增】
- 控制中心新增 GitHub 版本更新提示与更新日志查看
- 代理池可用节点低于 10 个时自动静默低流量筛查补池

【修复】
- 修复智能筛选按钮无响应与快速切换代理卡死问题
- 修复切换账号偶发崩溃与退出模式未记忆问题

【优化】
- 统一胶囊与控制中心全局字号规范，区分普通与链式模式界面
- 解除节点列表 60 候选池限制，全部节点均可自由测速与切换
```

## 网络切换与页面保留

ArkWeb 的 HTTP(S) 请求经过应用内的本地回环代理。切网时，入口立即关闭旧连接。切换后新建的连接最多在本机等待 12 秒，出口获准后才开始解析和转发。已经显示内容的聊天页保留原文档，未完成首屏绘制的页面可以在新出口重新加载。

直连 socket 和 DNS 通过 NetConnection NDK 绑定到已批准的网络 ID。链式模式把请求交给已验证的本地代理。出口验证失败时关闭等待中的连接。

`node tools/test-network-handoff.cjs` 验证网络事件、策略队列和主文档错误归属。`tools/native-gate-test/` 的回环集成测试覆盖旧隧道关闭、新连接等待、验证后转发和失败取消。

## Roadmap

- **Phase 0** (this commit): clean API 26 baseline, native core bundled, locked contracts, build verified.
- **Phase 1** (4 parallel workers): core services, profile/fingerprint engine, proxy management chain, web host isolation.
- **Phase 2**: full UI (account switcher, proxy panel, fingerprint detail editor), end-to-end polish.
