# HarmonyOS real-device audit suite

Reusable, non-destructive audit/telemetry scripts for the three ArkWeb apps
(`com.muse.arkweb`, `com.bowen.chatgpt`, `com.arkweb.gemini`).

## Safety

- Target defaults to the USB phone `4VF0225729025337`; `--target <id>` overrides it.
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

## Run

```powershell
# Offline validation: syntax + exports + sanitizer + safety guards, no device touched
node tools/device-audit/run_all_audits.cjs --dry-run

# Live collection on the connected phone
node tools/device-audit/run_all_audits.cjs --target 4VF0225729025337

# Rebuild audit_bundle.json + audit_summary.md from existing module JSONs
node tools/device-audit/run_all_audits.cjs --target 4VF0225729025337 --aggregate-only
```

Individual modules (each wraps itself in stay-awake when run directly):

```powershell
node tools/device-audit/01_muse_settings_audit.cjs --target 4VF0225729025337
node tools/device-audit/02_three_app_scroll_stress.cjs --target 4VF0225729025337 --active-seconds 30
node tools/device-audit/03_three_app_ui_sweep.cjs --target 4VF0225729025337
```

## Output

All runtime output is written only under:

`C:\Users\jxy\.gemini\antigravity\brain\6277c6ca-2a1e-4be6-8bc3-664eb3d4f2e9\scratch\device-audit-output\`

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
- Any field the device does not expose is the string `"unavailable"`; no numbers are fabricated.
