# HarmonyOS real-device audit suite

Reusable, non-destructive audit/telemetry scripts for the three ArkWeb apps
(`com.muse.arkweb`, `com.bowen.chatgpt`, `com.arkweb.gemini`).

## Safety

- For authorized runs, select the USB phone explicitly with `--target <id>` rather than relying on the configured default.
- `127.0.0.1:5555` (the emulator) is rejected before any HDC command runs.
- `withStayAwake()` sets `power-shell setmode 602` + `power-shell wakeup` and always restores
  `power-shell setmode 600` in `finally`.
- Missing screen unlock is recorded as `{ status: "blocked_screen_locked", errorCode: 10106102 }`;
  the suite never bypasses the lock screen.
- No app data is cleared, no app is uninstalled, no chat message is sent, no logout/reset is performed,
  and no Wi-Fi/cellular rule is modified.
- Destructive native controls are listed as `SKIPPED_DESTRUCTIVE` and never tapped.

## Privacy

- Raw ArkUI layouts are parsed in memory. Web subtrees are reduced to bounds/counts only.
- Only whitelisted native chrome labels are serialized; dynamic labels are canonicalized so
  subscription names, SSIDs, landing hostnames and account names cannot leak.
- Transition screenshots are analyzed for luma/variance/blank-frame detection and deleted by default.
  Use `--keep-frames` only with an explicit privacy review.
- All JSON/Markdown payloads pass a deny-list sanitizer (URL, IPv4/IPv6, email, bearer/token,
  hostname, phone, long-hex secret) before write.

## Offline checks (no device, build or installation)

See [Muse 离线审计与放行清单](MUSE-OFFLINE-AUDIT.md) for metric definitions, official sources,
offline test results, and the separate page-side rAF replay. From the worktree root:

```powershell
node tools/device-audit/run_all_audits.cjs --dry-run
node --test --test-concurrency=1 tools/device-audit/test-audit.cjs tools/device-audit/test-settings.cjs tools/device-audit/test-muse-raf.cjs
node tools/test-arkweb-stress.cjs
```

All three numbered modules and `tools/arkweb-stress.cjs` also honor `--dry-run` before live setup.
This invokes the same suite preflight, not a validation of a particular device or workload.

## Live collection (requires separate authorization)

Use an explicitly selected phone and a new, private directory outside Git for each run.
The numbered modules run independently or serially via the orchestrator. Only module 02
accepts `--active-seconds` directly. Never run multiple UI drivers concurrently.

```powershell
node tools/device-audit/run_all_audits.cjs --target <phone-id> --output <external-dir>
node tools/device-audit/01_muse_settings_audit.cjs --target <phone-id> --output <external-dir>
node tools/device-audit/02_three_app_scroll_stress.cjs --target <phone-id> --output <external-dir> --active-seconds 30
node tools/device-audit/03_three_app_ui_sweep.cjs --target <phone-id> --output <external-dir>
```

## Output

Use `--aggregate-only` with the orchestrator and a single existing run directory to rebuild reports
without contacting a device. This writes the summary files; missing modules count as gaps.

- `audit_bundle.json` — aggregated structured result
- `audit_summary.md` — human-readable evidence summary
- `01_muse_settings.json`, `02_scroll_stress.json`, `03_ui_sweep.json` — per-module results

Nothing is written into the Git repository.

## Metric semantics

- `medianFps`, `p95FrameMs`, `p99FrameMs`, `maxFrameMs`, `longFrameCountOver50ms` come from
  main-app-process `NativeWindowFlushBuffer` submissions captured with `hitrace` during scripted
  scroll. They are **not** display FPS and **not** renderer FPS.
- `droppedFrames` is `"unavailable"`: the device does not expose a reliable app-buffer-to-vsync
  drop mapping.
- `sampleFrameMetrics()` additionally records RenderService per-window hitch counters and the
  system display refresh distribution, labelled separately.
- Unmeasured values in this suite are `"unavailable"`. The separate serial stress runner also uses
  `null` in its existing checkpoint schema. Neither is zero. A short trace has no full-second median.
