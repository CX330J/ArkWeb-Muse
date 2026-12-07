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

## Roadmap

- **Phase 0** (this commit): clean API 26 baseline, native core bundled, locked contracts, build verified.
- **Phase 1** (4 parallel workers): core services, profile/fingerprint engine, proxy management chain, web host isolation.
- **Phase 2**: full UI (account switcher, proxy panel, fingerprint detail editor), end-to-end polish.
