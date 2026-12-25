/*
 * run_all_audits.cjs — master orchestrator for the HarmonyOS real-device
 * ArkWeb audit suite.
 *
 * Usage:
 *   node tools/device-audit/run_all_audits.cjs --dry-run
 *   node tools/device-audit/run_all_audits.cjs --target 4VF0225729025337
 *
 * --dry-run validates syntax, module exports, the privacy sanitizer and the
 * target/output safety guards without touching any device.
 *
 * Live output goes ONLY to:
 *   C:\Users\jxy\.gemini\antigravity\brain\6277c6ca-2a1e-4be6-8bc3-664eb3d4f2e9\scratch\device-audit-output\
 */
'use strict';

const fs = require('node:fs');
const path = require('node:path');
const { spawnSync } = require('node:child_process');
const lib = require('./audit_lib.cjs');

const MODULE_DEFINITIONS = [
  { key: 'museSettings', file: '01_muse_settings_audit.cjs', output: '01_muse_settings.json', title: 'Muse multi-level settings & drawer transitions' },
  { key: 'scrollStress', file: '02_three_app_scroll_stress.cjs', output: '02_scroll_stress.json', title: 'Three-app scroll stress' },
  { key: 'uiSweep', file: '03_three_app_ui_sweep.cjs', output: '03_ui_sweep.json', title: 'Three-app native chrome sweep' }
];

function checkResult(name, fn) {
  try {
    const detail = fn();
    return { name: name, status: 'PASS', detail: detail === undefined ? null : detail };
  } catch (error) {
    return {
      name: name,
      status: 'FAIL',
      code: error && error.code ? error.code : 'CHECK_FAILED',
      message: lib.sanitizeText(error && error.message ? error.message : 'unknown')
    };
  }
}

function dryRun(args) {
  const startedAt = new Date().toISOString();
  const checks = [];
  const moduleDir = __dirname;

  for (const definition of MODULE_DEFINITIONS) {
    const file = path.join(moduleDir, definition.file);
    checks.push(checkResult('syntax:' + definition.file, () => {
      if (!fs.existsSync(file)) throw new lib.AuditError('MODULE_MISSING', definition.file + ' is missing');
      const syntax = spawnSync(process.execPath, ['--check', file], { windowsHide: true, encoding: 'utf8' });
      if (syntax.status !== 0) {
        throw new lib.AuditError('SYNTAX_ERROR', (syntax.stderr || syntax.stdout || 'syntax check failed').split(/\r?\n/)[0]);
      }
      return 'node --check ok';
    }));
  }

  checks.push(checkResult('syntax:audit_lib.cjs', () => {
    const file = path.join(moduleDir, 'audit_lib.cjs');
    const syntax = spawnSync(process.execPath, ['--check', file], { windowsHide: true, encoding: 'utf8' });
    if (syntax.status !== 0) {
      throw new lib.AuditError('SYNTAX_ERROR', (syntax.stderr || syntax.stdout || 'syntax check failed').split(/\r?\n/)[0]);
    }
    return 'node --check ok';
  }));

  checks.push(checkResult('exports:audit_lib', () => {
    const required = [
      'assertSafeTarget', 'withStayAwake', 'sampleMemory', 'sampleFrameMetrics', 'snapshotFaultlogs',
      'sanitizeText', 'sanitizeDeep', 'findPrivacyViolations', 'createHdc', 'summarizeLayout',
      'captureVisualTransition', 'parseFrameTraceFile', 'detectLayoutOverlap', 'countBoundsJumps'
    ];
    const missing = required.filter(name => typeof lib[name] !== 'function');
    if (missing.length > 0) throw new lib.AuditError('EXPORT_MISSING', 'Missing exports: ' + missing.join(','));
    return required.length + ' helpers present';
  }));

  for (const definition of MODULE_DEFINITIONS) {
    checks.push(checkResult('exports:' + definition.file, () => {
      const loaded = require('./' + definition.file);
      if (!loaded || typeof loaded.run !== 'function') {
        throw new lib.AuditError('EXPORT_MISSING', definition.file + ' must export run()');
      }
      return 'run() present';
    }));
  }

  checks.push(checkResult('privacy:sanitizer', () => {
    const dirty = [
      'https://example.com/private?token=' + 'demo123',
      '203.0.113.7:8080',
      'user@example.com',
      'vless://' + 'demo123',
      'Bearer abcdefghijklmnopqrstuvwxyz'
    ].join(' ');
    const clean = lib.sanitizeText(dirty);
    const violations = lib.findPrivacyViolations(clean);
    if (violations.length > 0) throw new lib.AuditError('PRIVACY_SANITIZER_FAILED', violations.join(','));
    if (!clean.includes('<url>') || !clean.includes('<ip>') || !clean.includes('<email>')) {
      throw new lib.AuditError('PRIVACY_SANITIZER_INCOMPLETE', 'Expected redaction markers missing');
    }
    if (lib.safeLabel('代理网络') !== '代理网络') {
      throw new lib.AuditError('SAFE_LABEL_FAILED', 'Whitelisted native label was rejected');
    }
    if (lib.safeLabel('用户聊天内容') !== null) {
      throw new lib.AuditError('SAFE_LABEL_FAILED', 'Non-whitelisted label was accepted');
    }
    const deep = lib.sanitizeDeep({ text: 'private', url: 'https://example.com', nested: { token: 'abc', keep: '代理网络' } });
    if (deep.text !== '<redacted>' || deep.url !== '<redacted>' || deep.nested.token !== '<redacted>' || deep.nested.keep !== '代理网络') {
      throw new lib.AuditError('PRIVACY_SANITIZER_FAILED', 'Forbidden-key redaction is incomplete');
    }
    return 'url/ip/email/token redaction + whitelist gates verified';
  }));

  checks.push(checkResult('safety:forbidden-emulator-target', () => {
    let rejected = false;
    try {
      lib.assertSafeTarget('127.0.0.1:5555');
    } catch (error) {
      rejected = error && error.code === 'FORBIDDEN_TARGET';
    }
    if (!rejected) throw new lib.AuditError('TARGET_GUARD_FAILED', '127.0.0.1:5555 was not rejected');
    return '127.0.0.1:5555 rejected';
  }));

  checks.push(checkResult('safety:default-target', () => {
    const target = lib.assertSafeTarget(lib.DEFAULT_TARGET);
    if (target !== lib.DEFAULT_TARGET) throw new lib.AuditError('TARGET_GUARD_FAILED', 'Default target rejected');
    return 'default target accepted';
  }));

  checks.push(checkResult('safety:requested-target', () => {
    lib.resolveTarget(args);
    return 'requested target accepted';
  }));

  checks.push(checkResult('safety:output-outside-repo', () => {
    lib.assertExternalOutput(lib.option(args, 'output', lib.OUTPUT_ROOT));
    return 'external output path validated without writing';
  }));

  checks.push(checkResult('offline:raf-probe', () => {
    const raf = require('./muse-raf.cjs');
    new (require('node:vm').Script)(raf.probeExpression());
    if (raf.summarizeRaf(null).p95Ms !== lib.UNAVAILABLE) throw new lib.AuditError('RAF_MISSING_DATA');
    return 'expression compiled only; runtime unavailable';
  }));

  checks.push(checkResult('offline:stress-summary', () => {
    const summary = require('../arkweb-stress.cjs').summarize([]);
    if (summary.longFrameCountOver50ms !== null || summary.peakRssKb !== null) throw new lib.AuditError('EMPTY_STRESS_METRIC');
    return 'empty trace and RSS remain unavailable';
  }));

  checks.push(checkResult('safety:destructive-policy', () => {
    const expected = ['退出登录', '删除账号', '清空数据', '重置'];
    const missing = expected.filter(label => !lib.DESTRUCTIVE_LABELS.includes(label));
    if (missing.length > 0) throw new lib.AuditError('DESTRUCTIVE_POLICY_MISSING', missing.join(','));
    return expected.length + ' destructive labels classified';
  }));

  const report = {
    mode: 'dry-run',
    startedAt: startedAt,
    finishedAt: new Date().toISOString(),
    deviceTouched: false,
    runtime: {
      coldTotalMs: lib.UNAVAILABLE, hotTotalMs: lib.UNAVAILABLE, settingsBackChain: lib.UNAVAILABLE,
      mixedConversation: lib.UNAVAILABLE, rafP95Ms: lib.UNAVAILABLE, rafP99Ms: lib.UNAVAILABLE,
      rafMaxMs: lib.UNAVAILABLE, rafLongOver50Ms: lib.UNAVAILABLE, bufferFrames: lib.UNAVAILABLE,
      droppedFrames: lib.UNAVAILABLE, rssKb: lib.UNAVAILABLE
    },
    checks: checks,
    passed: checks.every(check => check.status === 'PASS'),
    passedCount: checks.filter(check => check.status === 'PASS').length,
    totalChecks: checks.length
  };
  console.log(JSON.stringify(report, null, 2));
  if (!report.passed) process.exitCode = 1;
  return report;
}

function moduleIsBlocked(moduleResult) {
  return Boolean(moduleResult && /^blocked(?:-|_screen_locked)/.test(lib.finalStatus(moduleResult)));
}

function overallStatus(modules) {
  return lib.combinedStatus(MODULE_DEFINITIONS.map(({ key }) => ({ status: lib.finalStatus(modules[key] || {}) })));
}

function summaryRowForApp(app) {
  const memory = app.memoryKb || {};
  const frames = app.frameMetrics || {};
  return '| ' + [
    app.app || app.appId || '?',
    String(app.pidStart !== undefined ? app.pidStart : '—') + '→' + String(app.pidEnd !== undefined ? app.pidEnd : '—'),
    app.processSurvived === true ? 'yes' : (app.processSurvived === false ? 'no' : '—'),
    String(memory.rssStart !== undefined ? memory.rssStart : '—'),
    String(memory.rssPeak !== undefined ? memory.rssPeak : '—'),
    String(memory.rssEnd !== undefined ? memory.rssEnd : '—'),
    String(frames.medianFps !== undefined ? frames.medianFps : '—'),
    String(frames.p95FrameMs !== undefined ? frames.p95FrameMs : '—'),
    String(frames.p99FrameMs !== undefined ? frames.p99FrameMs : '—'),
    String(frames.maxFrameMs !== undefined ? frames.maxFrameMs : '—'),
    String(frames.longFrameCountOver50ms !== undefined ? frames.longFrameCountOver50ms : '—'),
    lib.faultCount(app)
  ].join(' | ') + ' |';
}

function buildSummaryMarkdown(bundle) {
  const lines = [];
  lines.push('# ArkWeb real-device audit — summary');
  lines.push('');
  lines.push('- Generated: ' + bundle.generatedAt);
  lines.push('- Target: `' + bundle.target + '`');
  lines.push('- Overall status: **' + bundle.status + '**');
  if (bundle.device) {
    const os = bundle.device.os || {};
    lines.push('- Device: ' + [os.osName, os.osMajor, os.osMinor, os.osPatch].filter(value => value !== undefined && value !== 'unavailable').join(' ') +
      ' · ' + bundle.device.arch + ' · ' + (bundle.device.screen ? bundle.device.screen.width + 'x' + bundle.device.screen.height : 'screen unavailable'));
    if (bundle.device.lockState) {
      lines.push('- Lock state before run: ' + String(bundle.device.lockState.locked) + ' (' + bundle.device.lockState.evidence + ')');
    }
  }
  if (bundle.power) {
    lines.push('- Power management: setmode602=' + bundle.power.setmode602 + ', wakeup=' + bundle.power.wakeup + ', restored600=' + bundle.power.restored600);
  }
  lines.push('');

  if (bundle.status === 'blocked_screen_locked') {
    lines.push('## Blocked: screen locked');
    lines.push('');
    lines.push('`aa start` returned `Error Code: 10106102` — the device screen is locked. The suite recorded the structured block and did not bypass the lock, did not clear data and did not interact with the lock screen. Unlock the phone, keep it on the home screen, then rerun:');
    lines.push('');
    lines.push('```');
    lines.push('node tools/device-audit/run_all_audits.cjs --target <authorized-device>');
    lines.push('```');
    lines.push('');
  }

  const muse = bundle.modules.museSettings;
  lines.push('## 1. Muse settings & drawer transitions');
  lines.push('');
  if (muse) {
    if (muse.status === 'blocked_screen_locked') {
      lines.push('- Status: blocked_screen_locked (errorCode ' + muse.errorCode + ')');
    } else {
      const summary = muse.summary || {};
      lines.push('- Status: ' + muse.status + '; transitions: ' + String(summary.transitions !== undefined ? summary.transitions : '—'));
      lines.push('- Settings levels reached: web=' + ((muse.settings && muse.settings.webTrack && muse.settings.webTrack.levelsReached) || 0) +
        ', native=' + ((muse.settings && muse.settings.nativeTrack && muse.settings.nativeTrack.levelsReached) || 0));
      lines.push('- Back-chain checks passed: ' + String(summary.backChainPasses !== undefined ? summary.backChainPasses : '—') + '/' + String(summary.backChainChecks !== undefined ? summary.backChainChecks : '—'));
      lines.push('- Overlap detected: ' + String(summary.transitionsWithOverlap !== undefined ? summary.transitionsWithOverlap : '—') +
        '; overlap unavailable (web surface): ' + String(summary.transitionsOverlapUnavailable !== undefined ? summary.transitionsOverlapUnavailable : '—'));
      lines.push('- Visual coverage: ' + (summary.analyzedFrames ?? '—') + '/' + (summary.expectedFrames ?? '—') +
        '; missing frames: ' + (summary.missingFrames ?? '—') + '; missing transitions: ' + (summary.visualChecksMissing ?? '—'));
      lines.push('- Blank/white flash frames: ' + String(summary.missingFrames === 0 ? summary.blankOrWhiteFlashFramesTotal : lib.UNAVAILABLE) +
        '; bounds jumps: ' + String(summary.boundsJumpTotal !== undefined ? summary.boundsJumpTotal : '—'));
      lines.push('- Controls exercised: ' + String(summary.controlsExercised !== undefined ? summary.controlsExercised : '—') +
        '; state changed: ' + String(summary.controlsStateChanged !== undefined ? summary.controlsStateChanged : '—'));
      if (muse.proxyStatus) {
        lines.push('- Proxy status contradiction (`已连接`/`运行中` + `未选择链式出口`): ' + muse.proxyStatus.contradictoryConnectedWithoutChain +
          '; stuck transitional: ' + muse.proxyStatus.stuckTransitionalLabelPresent);
      }
    }
  } else {
    lines.push('- Not run.');
  }
  lines.push('');

  const stress = bundle.modules.scrollStress;
  lines.push('## 2. Three-app scroll stress');
  lines.push('');
  if (stress && Array.isArray(stress.apps) && stress.apps.length > 0) {
    lines.push('| App | PID start→end | Survived | RSS start (kB) | RSS peak | RSS end | median buffer FPS | p95 ms | p99 ms | max ms | long >50 ms | new faults |');
    lines.push('| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |');
    for (const app of stress.apps) lines.push(summaryRowForApp(app));
    lines.push('');
    for (const app of stress.apps) lines.push('- ' + app.app + ': ' + app.status + '; page=' + (app.pageState || lib.UNAVAILABLE));
    for (const app of stress.apps) lines.push('- ' + app.app + ': native collection=' + (app.nativeCollectionValid ?? lib.UNAVAILABLE) +
      '; business load=' + (app.businessLoadValid ?? lib.UNAVAILABLE) + '; stress valid=' + (app.stressValid ?? lib.UNAVAILABLE));
    lines.push('', 'Mixed structure and travel require separate layout evidence. rAF requires the page probe.', '');
    lines.push('| App | Initial mode | TotalTime ms | Home return mode | TotalTime ms | Same-PID hot return | RSS samples | RSS change kB |');
    lines.push('| --- | --- | --- | --- | --- | --- | --- | --- |');
    for (const app of stress.apps) {
      const back = app.backgroundForeground;
      const values = [app.app, app.launch?.mode, app.launch?.totalTimeMs, back?.relaunch?.mode,
        back?.relaunch?.totalTimeMs, back?.roundTrips, app.memoryKb?.rssSamples, app.memoryKb?.rssDelta];
      lines.push('| ' + values.map(value => value ?? lib.UNAVAILABLE).join(' | ') + ' |');
    }
    lines.push('', 'aa -W TotalTime: Cold ends at first draw, Hot at foreground; neither measures Web readiness. RSS peak is sampled, not VmHWM.', '');
    const gatedApps = stress.apps.filter(app => app.pageState === 'proxy-gate');
    if (gatedApps.length > 0) {
      lines.push('Proxy gate blocked web-conversation stress for: ' + gatedApps.map(app => app.app).join(', ') + '. Those rows record memory/process state only; no scroll metrics were fabricated.');
      lines.push('');
    }
    const tailOnly = stress.apps.filter(app => app.frameMetrics && typeof app.frameMetrics.durationMs === 'number' &&
      typeof app.activeScrollMs === 'number' && app.frameMetrics.durationMs < app.activeScrollMs * 0.5);
    if (tailOnly.length > 0) {
      lines.push('Hitrace ring buffer retained only the tail of the active scroll window for: ' +
        tailOnly.map(app => app.app).join(', ') + '. Those frame statistics describe the captured tail window, not the full active duration.');
      lines.push('');
    }
    lines.push('Frame values are main-app-process NativeWindowFlushBuffer submission intervals during scripted scroll, not display or renderer FPS. `droppedFrames` is unavailable on this device.');
  } else {
    lines.push('- Not run' + (stress && stress.status ? ' (status: ' + stress.status + ')' : '') + '.');
  }
  lines.push('');

  const sweep = bundle.modules.uiSweep;
  lines.push('## 3. Three-app native chrome sweep');
  lines.push('');
  if (sweep && Array.isArray(sweep.apps) && sweep.apps.length > 0) {
    lines.push('| App | Status | Tabs visited | Controls settled | Destructive listed/present | New faults |');
    lines.push('| --- | --- | --- | --- | --- | --- |');
    for (const app of sweep.apps) {
      const settled = (app.controls || []).filter(control => control.status === 'settled').length;
      const expectedDestructive = ((app.destructiveButtons && app.destructiveButtons.expected) || []).length;
      const presentDestructive = ((app.destructiveButtons && app.destructiveButtons.found) || []).length;
      lines.push('| ' + [app.app, app.status, ((app.hub && app.hub.tabsVisited) || []).length, settled,
        expectedDestructive + '/' + presentDestructive, lib.faultCount(app)].join(' | ') + ' |');
    }
    lines.push('');
    lines.push('Destructive controls are recorded as SKIPPED_DESTRUCTIVE and were never tapped.');
  } else {
    lines.push('- Not run' + (sweep && sweep.status ? ' (status: ' + sweep.status + ')' : '') + '.');
  }
  lines.push('');

  lines.push('## Privacy');
  lines.push('');
  const privacy = bundle.privacyAudit || {};
  lines.push('- Web subtree text serialized: ' + (privacy.webSubtreeTextSerialized ? 'YES — review required' : 'no'));
  lines.push('- Native labels: whitelisted only: ' + (privacy.nativeLabelsWhitelistedOnly === false ? 'NO' : 'yes'));
  lines.push('- Diagnostic entry text serialized: ' + (privacy.diagnosticTextSerialized ? 'YES — review required' : 'no'));
  lines.push('- Raw traces retained: ' + (privacy.rawTracesRetained ? 'yes' : 'no'));
  lines.push('- Screenshots retained: ' + (privacy.screenshotsRetained ? 'yes — review required' : 'no'));
  lines.push('- Privacy pattern violations found: ' + ((privacy.violations || []).length === 0 ? 'none' : (privacy.violations || []).join(', ')));
  lines.push('');
  lines.push('## Limitations');
  lines.push('');
  for (const limitation of bundle.limitations || []) {
    lines.push('- ' + limitation);
  }
  lines.push('');
  return lines.join('\n');
}

function privacyFor(modules, outputDir) {
  const records = Object.values(modules).map(item => item.privacy || {});
  const any = key => records.some(record => record[key] === true);
  const privacy = {
    sanitizer: 'device-audit-v2', nativeLabelsWhitelistedOnly: !records.some(record => record.nativeLabelsWhitelistedOnly === false),
    webSubtreeTextSerialized: any('webSubtreeTextSerialized') || any('webTextRecorded'),
    diagnosticTextSerialized: any('diagnosticTextSerialized'), rawLayoutsRetained: any('rawLayoutsRetained'),
    screenshotsRetained: any('screenshotsRetained'), rawTracesRetained: any('rawTracesRetained'), violations: []
  };
  const inspect = directory => {
    if (!fs.existsSync(directory)) return;
    for (const entry of fs.readdirSync(directory, { withFileTypes: true })) {
      if (entry.isSymbolicLink()) throw new lib.AuditError('UNVERIFIED_ARTIFACT_LINK');
      if (entry.isDirectory()) {
        inspect(path.join(directory, entry.name));
      } else if (/\.(?:png|jpe?g)$/i.test(entry.name)) privacy.screenshotsRetained = true;
      else if (/\.trace$/i.test(entry.name)) privacy.rawTracesRetained = true;
      else if (/^(?:muse-audit-|arkweb-stress-layout-|layout|dumpLayout).*\.json$/i.test(entry.name)) privacy.rawLayoutsRetained = true;
    }
  };
  inspect(outputDir);
  if (privacy.screenshotsRetained || privacy.rawTracesRetained || privacy.rawLayoutsRetained) privacy.violations.push('retained-artifacts');
  if (privacy.webSubtreeTextSerialized || privacy.diagnosticTextSerialized || !privacy.nativeLabelsWhitelistedOnly) privacy.violations.push('unverified-text');
  if (records.some(record => record.violations?.length)) privacy.violations.push('module-privacy');
  return privacy;
}

function publishBundle(bundle, outputDir, event) {
  bundle.generatedAt = new Date().toISOString();
  bundle.privacyAudit = privacyFor(bundle.modules, outputDir);
  const sanitized = lib.sanitizeDeep(bundle);
  const privacy = sanitized.privacyAudit;
  privacy.violations = [...new Set([...privacy.violations, ...lib.findPrivacyViolations(JSON.stringify(bundle)),
    ...lib.findPrivacyViolations(buildSummaryMarkdown(sanitized))])];
  privacy.clean = privacy.violations.length === 0;
  sanitized.status = lib.finalStatus(sanitized);
  const markdown = lib.sanitizeText(buildSummaryMarkdown(sanitized));
  lib.writeJsonAtomic(path.join(outputDir, 'audit_bundle.json'), sanitized);
  lib.writeTextAtomic(path.join(outputDir, 'audit_summary.md'), markdown);
  console.log(JSON.stringify({ event, status: sanitized.status, privacyViolations: privacy.violations }));
  return sanitized;
}

function timestamp(value) {
  const time = Date.parse(value);
  if (!Number.isFinite(time) || new Date(time).toISOString() !== value) throw new lib.AuditError('INVALID_RUN_TIME');
  return time;
}

function reviewModule(definition, item) {
  const completed = item.status === 'completed';
  const invalid = () => { throw new lib.AuditError('MODULE_CONTENT_MISMATCH'); };
  if (completed && !item.privacy) invalid();
  const privacy = item.privacy;
  if (completed) {
    const verified = definition.key === 'museSettings' ? privacy.webSubtreeTextSerialized === false &&
      privacy.nativeLabelsWhitelistedOnly === true && privacy.rawLayoutsRetained === false && privacy.screenshotsRetained === false :
      privacy.webTextRecorded === false && (definition.key === 'scrollStress' ? privacy.rawTracesRetained === false && privacy.screenshotsTaken === false :
        privacy.diagnosticTextSerialized === false && privacy.destructiveActionsTaken === 0);
    if (!verified) privacy.violations = [...new Set([...(privacy.violations || []), 'unverified-privacy'])];
  }
  if (definition.key === 'museSettings') {
    if ((completed || item.app || item.bundle) && (item.app !== 'muse' || item.bundle !== lib.APPS.muse.bundle)) invalid();
    const settings = require('./01_muse_settings_audit.cjs');
    item.summary = settings.summarizeResult(item);
    if (completed) {
      item.gaps = [...new Set([...(item.gaps || []), ...settings.settingsGaps(item)])];
      if (!lib.validLaunch(item.launch, lib.APPS.muse)) item.gaps.push('launch');
    }
  } else {
    if ((completed || item.apps?.length) && (!Array.isArray(item.apps) || item.apps.length !== lib.APP_ORDER.length ||
        lib.APP_ORDER.some((app, index) => item.apps[index]?.app !== app || item.apps[index]?.bundle !== lib.APPS[app].bundle))) invalid();
    for (const record of item.apps || []) {
      if (record.status !== 'completed') continue;
      if (definition.key === 'scrollStress') {
        const evidence = require('./02_three_app_scroll_stress.cjs').stressEvidence(record, item.activeSecondsPerApp);
        if (!evidence.stressValid || Object.keys(evidence).some(key => record[key] !== true)) record.status = 'completed-with-gaps';
        Object.assign(record, evidence);
      } else {
        record.status = require('./03_three_app_ui_sweep.cjs').sweepStatus(record);
      }
      if (record.status === 'completed' && !lib.validLaunch(record.launch, lib.APPS[record.app])) record.status = 'completed-with-gaps';
      record.status = lib.finalStatus(record);
    }
    if (item.summary) item.summary.appsCompleted = (item.apps || []).filter(record => record.status === 'completed').length;
  }
  item.status = lib.finalStatus(item);
}

async function aggregateOnly(args) {
  const outputDir = lib.resolveOutputRoot(args);
  const bundleFile = path.join(outputDir, 'audit_bundle.json');
  if (!fs.existsSync(bundleFile) || !fs.lstatSync(bundleFile).isFile()) throw new lib.AuditError('RUN_MANIFEST_REQUIRED');
  const existing = JSON.parse(fs.readFileSync(bundleFile, 'utf8'));
  if (existing.schemaVersion !== 2 || !existing.runId || !existing.power || !existing.device ||
      existing.target !== lib.runtimeAlias(lib.resolveTarget(args), existing.runId) || existing.device.target !== existing.target) {
    throw new lib.AuditError('RUN_IDENTITY_MISMATCH');
  }
  let previousEnd = timestamp(existing.startedAt);
  const end = timestamp(existing.finishedAt);
  if (end < previousEnd || end > Date.now() || end - previousEnd > 86400000) throw new lib.AuditError('INVALID_RUN_TIME');
  const bundle = { schemaVersion: 2, runId: existing.runId, target: existing.target, startedAt: existing.startedAt,
    finishedAt: existing.finishedAt, power: existing.power, device: existing.device, errorCode: existing.errorCode, modules: {}, limitations: RUN_LIMITATIONS };
  for (const definition of MODULE_DEFINITIONS) {
    const file = path.join(outputDir, definition.output);
    if (!fs.existsSync(file) || !fs.lstatSync(file).isFile()) throw new lib.AuditError('MODULE_REQUIRED');
    const item = JSON.parse(fs.readFileSync(file, 'utf8'));
    const id = definition.output.slice(0, -5);
    const original = existing.modules?.[definition.key];
    if (item.module !== id || item.runId !== bundle.runId || item.target !== bundle.target || !original ||
        original.module !== id || original.runId !== item.runId || original.target !== item.target ||
        original.startedAt !== item.startedAt || original.finishedAt !== item.finishedAt) throw new lib.AuditError('MODULE_IDENTITY_MISMATCH');
    const start = timestamp(item.startedAt);
    const finish = timestamp(item.finishedAt);
    if (start < previousEnd || finish < start || finish > end) throw new lib.AuditError('MODULE_TIME_MISMATCH');
    previousEnd = finish;
    reviewModule(definition, item);
    bundle.modules[definition.key] = item;
  }
  bundle.status = existing.errorCode ? 'failed' : overallStatus(bundle.modules);
  return publishBundle(bundle, outputDir, 'audit-aggregated');
}

const RUN_LIMITATIONS = [
  'Native geometry does not establish Web DOM overlap or renderer FPS.',
  'Unavailable evidence is not a pass. Inspect screenshot and trace retention before sharing.'
];

async function liveRun(args) {
  const target = lib.resolveTarget(args);
  const outputDir = lib.resolveOutputRoot(args);
  const hdc = lib.createHdc(target);
  const keepFrames = lib.hasFlag(args, 'keep-frames');
  const log = message => console.error(message);
  const runId = require('node:crypto').randomUUID();
  const bundle = {
    schemaVersion: 2, runId, target: lib.runtimeAlias(target, runId), status: 'running', device: null, power: null,
    modules: {}, limitations: RUN_LIMITATIONS, startedAt: new Date().toISOString()
  };
  const power = { setmode602: false, wakeup: false, restored600: false, errors: [] };
  const moduleContext = { target: target, hdc: hdc, outputDir: outputDir, keepFrames: keepFrames, log: log };
  let fatal = null;

  try {
    const wrapped = await lib.withStayAwake(target, async () => {
      bundle.device = await lib.getDeviceInfo(hdc);
      bundle.device.target = bundle.target;
      bundle.device.lockState = await lib.detectLockState(hdc);
      for (const definition of MODULE_DEFINITIONS) {
        const startedAt = new Date().toISOString();
        let moduleResult;
        try {
          log('[run_all] starting ' + definition.file);
          moduleResult = await require('./' + definition.file).run(moduleContext);
          if (moduleResult.module !== definition.output.slice(0, -5) || moduleResult.target !== target) {
            throw new lib.AuditError('MODULE_IDENTITY_MISMATCH');
          }
        } catch (error) {
          moduleResult = {
            module: definition.key,
            status: 'failed',
            errorCode: error && error.code ? error.code : 'UNEXPECTED_ERROR',
            apps: [],
            transitions: []
          };
        }
        Object.assign(moduleResult, { module: definition.output.slice(0, -5), target: bundle.target, runId, startedAt, finishedAt: new Date().toISOString() });
        reviewModule(definition, moduleResult);
        bundle.modules[definition.key] = moduleResult;
        lib.writeJsonAtomic(path.join(outputDir, definition.output), lib.sanitizeDeep(moduleResult));
        if (moduleIsBlocked(moduleResult)) {
          // Record skipped placeholders for the remaining modules.
          const remainingIndex = MODULE_DEFINITIONS.indexOf(definition);
          for (const rest of MODULE_DEFINITIONS.slice(remainingIndex + 1)) {
            const skipped = {
              module: rest.output.slice(0, -5), runId, target: bundle.target,
              startedAt: new Date().toISOString(), finishedAt: new Date().toISOString(),
              status: 'skipped',
              reason: moduleResult.status,
              apps: [],
              transitions: []
            };
            bundle.modules[rest.key] = skipped;
            lib.writeJsonAtomic(path.join(outputDir, rest.output), skipped);
          }
          break;
        }
      }
      return true;
    }, { hdc: hdc, power: power });
    bundle.power = wrapped.power;
  } catch (error) {
    fatal = error;
    bundle.power = power;
    bundle.errorCode = error && error.code ? error.code : 'UNEXPECTED_ERROR';
  }

  bundle.status = fatal ? 'failed' : overallStatus(bundle.modules);
  bundle.finishedAt = new Date().toISOString();
  return publishBundle(bundle, outputDir, 'audit-complete');
}

async function main(args) {
  if (lib.hasFlag(args, 'dry-run')) {
    return dryRun(args);
  }
  if (lib.hasFlag(args, 'aggregate-only')) {
    return aggregateOnly(args);
  }
  return liveRun(args);
}

module.exports = { dryRun, aggregateOnly, liveRun, buildSummaryMarkdown, overallStatus, MODULE_DEFINITIONS };

if (require.main === module) {
  main(process.argv.slice(2)).then(result => { process.exitCode = lib.exitCodeFor(result); }).catch(error => {
    console.error(error && error.code ? error.code : (error && error.message ? error.message : 'UNEXPECTED_ERROR'));
    process.exitCode = 1;
  });
}
