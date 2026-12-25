/* Serial HarmonyOS workload. Structured reports retain operational metrics, never chat text.
 * --keep-failure-screenshots opts into potentially private captures outside Git only.
 * node tools/arkweb-stress.cjs --device 127.0.0.1:5555 --minutes 30 --output <directory>
 * --apps muse,chatgpt,gemini --rounds 1 --reference-minutes 0 --resume <directory>
 * --trace-every 5 captures one short interaction trace every five cycles.
 */
const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');
const readline = require('node:readline');
const audit = require('./device-audit/audit_lib.cjs');
const { spawnSync, execFile } = require('node:child_process');
const { promisify } = require('node:util');
const execute = promisify(execFile);
const wait = ms => new Promise(resolve => setTimeout(resolve, ms));
const option = (args, name, fallback) => args.includes('--' + name) ? args[args.indexOf('--' + name) + 1] : fallback;
const { percentile, numericValues } = audit;
const escapeHtml = value => String(value).replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[c]);
const peak = values => values.length ? values.reduce((highest, value) => Math.max(highest, value)) : null;
const knownCode = code => typeof code === 'string' && /^(COMMAND_ERROR|HDC_COMMAND_FAILED|APP_NOT_INSTALLED|BUILD_CHANGED|LAUNCH_REJECTED|SCREEN_LOCKED|LAUNCH_PROCESS_MISSING|PROCESS_RECOVERY_FAILED|REQUIRED_CLEANUP_FAILED|EACCES|EBUSY|ENOENT|EPERM|ENOSPC|ETIMEDOUT)$/.test(code);
const errorCode = error => knownCode(error?.code) ? error.code : 'COMMAND_ERROR';
const frameSource = 'main app process NativeWindowFlushBuffer submissions during scripted motion; not display FPS';
const rendererAttribution = 'unavailable; no reliable app-to-renderer process mapping configured';
const { runtimeAlias } = audit;
const faultAlias = value => 'fault-' + crypto.createHash('sha256').update(String(value)).digest('hex').slice(0, 16);

function structuredFault(app, fault, header) {
  const source = String(header || '');
  const number = pattern => {
    const match = source.match(pattern);
    return match && Number.isSafeInteger(Number(match[1])) ? Number(match[1]) : null;
  };
  return {
    app: app.id,
    bundle: app.bundle,
    fault: faultAlias(fault),
    category: fault.match(/^(cppcrash|jscrash|appfreeze|sysfreeze|processfreeze|fdsan|hisysevent)-/)?.[1] || 'unknown',
    timestampPresent: /^Timestamp:\s*\S+/m.test(source),
    versionCode: number(/^VersionCode:[ \t]*(\d+)[ \t]*$/m),
    pid: number(/^Pid:[ \t]*(\d+)[ \t]*$/m),
    foreground: (source.match(/^Foreground:[ \t]*(true|false)[ \t]*$/mi)?.[1] || '').toLowerCase() || null,
    processLifetimeMs: number(/^Process life time:[ \t]*(\d+)[ \t]*ms[ \t]*$/m),
    reasonPresent: /^Reason:\s*\S+/m.test(source),
    modulePresent: /^Module name:\s*\S+/m.test(source)
  };
}

// Windows indexers and report readers can briefly hold an open handle
// across the atomic rename. Retain the previous checkpoint on every error.
async function publishCheckpoint(file, state, rename = fs.renameSync, sleep = wait) {
  const temp = file + '.tmp';
  const serialized = JSON.stringify(state, null, 2);
  const delays = [15, 40, 90, 180];
  for (let attempt = 0; ; attempt++) {
    try {
      fs.writeFileSync(temp, serialized);
      rename(temp, file);
      return;
    } catch (error) {
      if (attempt >= delays.length || !['EPERM', 'EBUSY', 'EACCES'].includes(error.code)) throw error;
      await sleep(delays[attempt]);
    }
  }
}

function configuration(args) {
  const config = {
    device: option(args, 'device', ''), minutes: Number(option(args, 'minutes', '30')),
    referenceMinutes: Number(option(args, 'reference-minutes', option(args, 'baseline-minutes', '0'))),
    rounds: Number(option(args, 'rounds', '1')), traceEvery: Number(option(args, 'trace-every', '5')),
    apps: option(args, 'apps', 'muse,chatgpt,gemini').split(',')
  };
  if (!config.device) throw Error('--device is required; choose the target explicitly');
  if (![config.minutes, config.referenceMinutes, config.rounds, config.traceEvery].every(Number.isFinite) ||
      config.minutes <= 0 || config.referenceMinutes < 0 || !Number.isInteger(config.rounds) || config.rounds < 1 ||
      !Number.isInteger(config.traceEvery) || config.traceEvery < 1) throw Error('Invalid test budget');
  if (!config.apps.length || new Set(config.apps).size !== config.apps.length || config.apps.some(id => !/^[a-z0-9-]+$/.test(id))) throw Error('Invalid or repeated application');
  return config;
}

function safeCheckpoint(state, config, apps) {
  const record = value => value !== null && typeof value === 'object' && !Array.isArray(value);
  const shape = rules => value => record(value) && Object.keys(value).every(key => Object.hasOwn(rules, key) && rules[key](value[key]));
  const list = check => value => Array.isArray(value) && value.every(check);
  const matches = pattern => value => typeof value === 'string' && pattern.test(value);
  const optional = check => value => value === null || check(value);
  const flag = value => typeof value === 'boolean';
  const metric = optional(Number.isFinite);
  const timestamp = matches(/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$/);
  const pid = matches(/^(?:[1-9]\d{0,9})?$/);
  const digest = matches(/^[a-f0-9]{64}$/);
  const status = matches(/^(running|interrupted|blocked_screen_locked|blocked-cleanup|completed|completed-with-gaps|completed-with-failures|failed)$/);
  const phase = matches(/^(reference|acceptance)$/);
  const page = matches(/^(layout-unavailable|proxy-gate|native-overlay|web-surface-unconfirmed|authentication-page|scrollability-unconfirmed|web-bounds-invalid|scrollable-web)$/);
  const fault = matches(/^fault-[0-9a-f]{16}$/);
  const failure = value => typeof value === 'string' && (fault(value) || knownCode(value.replace(/^cycle-\d+-/, '')) ||
    ['unexpected-process-exit-or-restart', 'unexpected-process-change-during-cycle'].includes(value));
  const build = shape({ commit: matches(/^(?:[a-f0-9]{40}|[a-f0-9]{64})?$/), localDiffHash: digest,
    localHapSha256: optional(digest), installedHapBytesVerified: flag, versionCode: Number.isSafeInteger });
  const frames = shape({ source: value => value === frameSource, pid, frames: Number.isSafeInteger, available: flag,
    durationMs: metric, fps: metric, frameIntervalP50Ms: metric, frameIntervalP95Ms: metric, frameIntervalP99Ms: metric,
    longestIntervalMs: metric, over33Ms: metric, over66Ms: metric, intervalsMs: list(Number.isFinite) });
  const summary = shape({ ...Object.fromEntries(Object.keys(summarize([])).map(key => [key, metric])),
    rendererAttribution: value => value === rendererAttribution });
  const result = entry => {
    const app = apps.find(candidate => candidate.id === entry?.app);
    if (!app || entry.bundle !== app.bundle) return false;
    const screenshot = value => typeof value === 'string' && value.startsWith(app.id + '-') &&
      /^(reference|acceptance)-(failure|\d+(-(fault|process|error))?)-[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}\.png$/.test(value.slice(app.id.length + 1));
    const launchFields = shape({ ok: flag, commandOk: flag, timingValid: flag, status: value => value === 'launched',
      bundle: value => value === app.bundle, ability: value => value === app.ability, mode: matches(/^(Cold|Hot)$/),
      totalTimeMs: metric, waitTimeMs: value => value === 'unavailable' || metric(value) });
    const launch = receipt => launchFields(receipt) && audit.validLaunch(receipt, app);
    const sample = shape({ cycle: Number.isSafeInteger, at: timestamp, pid, renderExits: metric, unexpectedRestart: flag,
      screenshot, rssKb: metric, pageState: page, motionRange: shape({ start: metric, end: metric }), frames: optional(frames),
      capsuleProxyScenario: flag, relaunch: launch, backgroundForegroundScenario: flag, faultsObserved: flag,
      observedEndPid: pid, error: knownCode, hitches: optional(value => record(value) && Object.entries(value).every(([key, count]) =>
        /^\d{1,4}(?:\.\d{1,4})?$/.test(key) && Number.isSafeInteger(count))) });
    return shape({ app: value => value === app.id, bundle: value => value === app.bundle, round: Number.isSafeInteger,
      phase, build, samples: list(sample), failures: list(failure), elapsedMs: Number.isFinite, budgetMs: Number.isFinite,
      complete: flag, status, launches: list(launch), summary, screenshot })(entry);
  };
  const event = shape({ at: timestamp, app: value => value === 'environment' || config.apps.includes(value),
    type: matches(/^(scenario-unavailable|scenario-complete|metric-unavailable|phase-start|local-artifact-unavailable|intentional-cold-start|unexpected-process-change|artifact-unavailable|new-fault|cycle-failed|phase-interrupted|phase-failed|phase-complete)$/),
    scenario: matches(/^(capsule-selector|capsule-second-tap|capsule-proxy-panel|web-scroll|background-foreground)$/),
    metric: matches(/^(cpu|system|refresh-rate|faultlog-list|window-list|rss|trace-start|app-buffer-frames|window-hitches|fault-header)$/),
    reason: page, code: knownCode, fault, phase, status, round: Number.isSafeInteger, minutes: Number.isFinite,
    cycle: Number.isSafeInteger, failures: Number.isSafeInteger });
  return shape({ schema: Number.isInteger, runId: value => typeof value === 'string', startedAt: timestamp,
    finishedAt: optional(timestamp), interrupted: flag, status, apps: list(value => config.apps.includes(value)),
    device: value => value === state.device, minutes: Number.isFinite, referenceMinutes: Number.isFinite,
    rounds: Number.isSafeInteger, traceEvery: Number.isSafeInteger, manifestHash: value => typeof value === 'string',
    environment: shape({ cpu: optional(matches(/^(aarch64|arm64|x86_64|armv7l)$/)),
      system: optional(matches(/^(?:Open)?HarmonyOS[- ]\d+(?:\.\d+){1,4}$/)),
      refreshRate: optional(list(matches(/^Refresh Rate:\d{1,3}$/))) }),
    results: list(result), events: list(event), cleanup: shape({ failures: value => Array.isArray(value) && !value.length, complete: flag }) })(state);
}

function validateResume(state, config, manifestHash, apps = []) {
  if (state.schema !== 3) throw Error('Unsupported checkpoint schema; use a new output directory');
  for (const key of ['device', 'minutes', 'referenceMinutes', 'rounds', 'traceEvery']) {
    const expected = key === 'device' ? runtimeAlias(config.device, state.runId) : config[key];
    if (state[key] !== expected) throw Error('Resume parameter changed: ' + key);
  }
  if (JSON.stringify(state.apps) !== JSON.stringify(config.apps) || state.manifestHash !== manifestHash) throw Error('Resume workload changed');
  if (state.cleanup?.failures?.length) throw Error('Unresolved cleanup; do not resume');
  if (!safeCheckpoint(state, config, apps)) throw Error('Unsafe checkpoint content');
}

async function parseFrameTrace(filename, pid, range = {}) {
  // One app process only. Never combine app and renderer submissions into display FPS.
  const stamps = [];
  const targetPid = String(pid);
  if (!/^[1-9]\d*$/.test(targetPid)) throw Error('Invalid frame process id');
  const lines = readline.createInterface({ input: fs.createReadStream(filename), crlfDelay: Infinity });
  for await (const line of lines) {
    const stamp = audit.bufferTimestampUs(line, targetPid);
    if (stamp === null) continue;
    if (Number.isFinite(range.start) && stamp < Math.round(range.start * 1000000)) continue;
    if (Number.isFinite(range.end) && stamp > Math.round(range.end * 1000000)) continue;
    stamps.push(stamp);
  }
  const { unique, intervals, durationUs, rate } = audit.frameSeries(stamps);
  return {
    source: frameSource,
    pid: targetPid, frames: unique.length, available: rate !== null, durationMs: durationUs / 1000,
    fps: rate,
    frameIntervalP50Ms: percentile(intervals, 0.5), frameIntervalP95Ms: percentile(intervals, 0.95),
    frameIntervalP99Ms: percentile(intervals, 0.99), longestIntervalMs: peak(intervals),
    over33Ms: intervals.length ? intervals.filter(value => value > 33.34).length : null,
    over66Ms: intervals.length ? intervals.filter(value => value > 66.67).length : null, intervalsMs: intervals
  };
}

function summarize(samples) {
  const intervals = samples.flatMap(sample => sample.frames?.intervalsMs || []).filter(value => Number.isFinite(value) && value > 0);
  const fps = numericValues(samples.map(sample => sample.frames?.fps));
  const rss = numericValues(samples.map(sample => sample.rssKb));
  const hotTimes = numericValues(samples.filter(sample => sample.backgroundForegroundScenario === true &&
    sample.relaunch?.timingValid === true && sample.relaunch.mode === 'Hot').map(sample => sample.relaunch.totalTimeMs));
  const renderCounts = numericValues(samples.map(sample => sample.renderExits));
  return {
    samples: samples.length, frameSamples: intervals.length, frameTraceSamples: samples.filter(sample => sample.frames?.available).length,
    medianAppBufferFps: percentile(fps, 0.5), p95FrameIntervalMs: percentile(intervals, 0.95),
    p99FrameIntervalMs: percentile(intervals, 0.99), longestFrameIntervalMs: peak(intervals),
    longFrameCountOver50ms: intervals.length ? intervals.filter(value => value > 50).length : null,
    over33MsRate: intervals.length ? intervals.filter(value => value > 33.34).length / intervals.length : null,
    rssSamples: rss.length, peakRssKb: peak(rss),
    hotSamples: hotTimes.length, medianHotTotalMs: percentile(hotTimes, 0.5),
    capsuleProxyAttempts: samples.filter(sample => typeof sample.capsuleProxyScenario === 'boolean').length,
    capsuleProxyPasses: samples.filter(sample => sample.capsuleProxyScenario === true).length,
    backgroundRoundTrips: samples.filter(sample => sample.backgroundForegroundScenario === true).length,
    unexpectedRestarts: samples.filter(sample => sample.unexpectedRestart === true).length,
    renderExits: samples.length && renderCounts.length === samples.length ? renderCounts.reduce((sum, value) => sum + value, 0) : null,
    rendererAttribution
  };
}

function boundsCenter(node) {
  const bounds = String(node?.bounds || '').match(/-?\d+/g)?.map(Number);
  if (!bounds || bounds.length !== 4 || bounds[2] <= bounds[0] || bounds[3] <= bounds[1] || bounds[2] < 0 || bounds[3] < 0) return null;
  return [Math.max(0, Math.round((bounds[0] + bounds[2]) / 2)), Math.max(0, Math.round((bounds[1] + bounds[3]) / 2))];
}
const nodeLabel = node => [node.description, node.text, node.accessibilityText].filter(Boolean).join(' ');
function findCapsule(nodes) {
  const usable = nodes.filter(node => audit.isVisible(node) && boundsCenter(node));
  return usable.find(node => /控制悬浮条/.test(nodeLabel(node))) ||
    usable.find(node => /当前账号徽标|打开控制中枢|打开控制中心/.test(nodeLabel(node))) ||
    // Some simulator accessibility trees expose only the visible account
    // glyph (for example M2) and omit the parent row description. The glyph
    // is still the same hit target, so use it as a final bounded fallback
    // instead of marking the proxy scenario unavailable.
    usable.find(node => /^[A-Z][0-9]+$/.test(String(node.text || '').trim()));
}

function writeReports(output, state) {
  const reportStatus = stressStatus(state);
  const rows = state.results.map(result => ({ app: result.app, phase: result.phase, round: result.round, status: result.status,
    elapsedSeconds: Math.round(result.elapsedMs / 1000), overshootSeconds: Math.max(0, Math.round((result.elapsedMs - result.budgetMs) / 1000)),
    failures: result.failures.length,
    medianColdTotalMs: percentile(numericValues((result.launches || []).filter(item => item.timingValid === true && item.mode === 'Cold').map(item => item.totalTimeMs)), 0.5),
    ...(result.summary || summarize(result.samples)) }));
  const columns = [...new Set(rows.flatMap(row => Object.keys(row)))];
  const csvCell = value => {
    const text = String(value ?? '');
    return /[",\r\n]/.test(text) ? '"' + text.replace(/"/g, '""') + '"' : text;
  };
  fs.writeFileSync(path.join(output, 'summary.csv'), columns.join(',') + '\n' + rows.map(row => columns.map(key => csvCell(row[key])).join(',')).join('\n'));
  const displayColumns = ['app', 'phase', 'round', 'status', 'elapsedSeconds', 'failures', 'samples', 'medianColdTotalMs', 'medianHotTotalMs', 'frameSamples', 'medianAppBufferFps', 'p95FrameIntervalMs', 'p99FrameIntervalMs', 'longestFrameIntervalMs', 'longFrameCountOver50ms', 'over33MsRate', 'peakRssKb', 'unexpectedRestarts', 'renderExits'];
  const table = '<div class=table-wrap><table><thead><tr>' + displayColumns.map(key => '<th>' + escapeHtml(key) + '</th>').join('') + '</tr></thead><tbody>' + rows.map(row => '<tr>' + displayColumns.map(key => '<td>' + escapeHtml(row[key] ?? 'unavailable') + '</td>').join('') + '</tr>').join('') + '</tbody></table></div>';
  // Hierarchy: completion and failures first; numerical evidence second; metric scope third.
  // Uses a restrained system font, neutral surfaces and a readable 68ch text measure.
  fs.writeFileSync(path.join(output, 'report.html'), '<!doctype html><html lang=en><meta charset=utf-8><meta name=viewport content="width=device-width,initial-scale=1"><title>ArkWeb stability</title><style>body{font:16px/1.5 system-ui;margin:0;padding:24px;color:#18212b;background:#f5f6f7}main{max-width:1440px;margin:auto}p{max-width:68ch}h1{font-size:28px;margin:0 0 16px}.table-wrap{overflow:auto;background:white;border-radius:8px}table{border-collapse:collapse;white-space:nowrap;font-size:14px}td,th{padding:12px 16px;border-bottom:1px solid #d7dce1;text-align:left}th{font-weight:600}</style><main><h1>ArkWeb stability</h1><p>Status: ' + escapeHtml(reportStatus) + '. Failed or unavailable scenarios remain recorded in checkpoint.json and events.jsonl.</p>' + table + '<p>reference is an optional short run of the same installed build, not a historical performance baseline. Frame intervals count main app buffer submissions during scripted motion, not display or renderer FPS. Missing metrics are unavailable. Renderer exits require reliable per-app attribution and are unavailable in this runner. Intentional cold starts are recorded separately from unexpected process changes. A local HAP checksum identifies the local artifact; it does not prove that exact bytes are installed.</p></main></html>');
  return rows;
}

function phaseEvidenceComplete(result, app, traceEvery) {
  if (!result.launches?.length || !result.launches.every(receipt => audit.validLaunch(receipt, app) && receipt.mode === 'Cold') ||
      result.samples.length < 4 || !(result.elapsedMs >= result.budgetMs)) return false;
  return result.samples.every((sample, index) => {
    const cycle = index + 1;
    if (sample.cycle !== cycle || sample.error || sample.unexpectedRestart || sample.pageState !== 'scrollable-web' ||
        !/^[1-9]\d*$/.test(sample.pid) || sample.pid !== sample.observedEndPid || sample.faultsObserved !== true ||
        !Number.isSafeInteger(sample.rssKb) || sample.rssKb < 0) return false;
    if ((cycle - 1) % traceEvery === 0 && (sample.frames?.available !== true || sample.frames.pid !== sample.pid ||
        !Number.isFinite(sample.frames.fps) || sample.frames.fps <= 0 || !sample.frames.intervalsMs?.length)) return false;
    if (cycle % 3 === 0 && sample.capsuleProxyScenario !== true) return false;
    return cycle % 4 !== 0 || (sample.backgroundForegroundScenario === true && audit.validLaunch(sample.relaunch, app) && sample.relaunch.mode === 'Hot');
  });
}

function stressStatus(state) {
  if (state.cleanup?.failures?.length) return 'blocked-cleanup';
  if (state.results.some(result => result.status === 'blocked_screen_locked')) return 'blocked_screen_locked';
  if (state.interrupted || state.results.some(result => result.status === 'interrupted')) return 'interrupted';
  if (!state.finishedAt) return 'running';
  if (state.cleanup?.complete !== true) return 'blocked-cleanup';
  return audit.combinedStatus(state.results.map(result => ({ status: audit.finalStatus(result) })));
}

async function main(args, dependencies = {}) {
  if (args.includes('--dry-run')) return require('./device-audit/run_all_audits.cjs').dryRun(args);
  const config = configuration(args);
  const now = dependencies.now || Date.now;
  const pause = dependencies.wait || wait;
  const executeCommand = dependencies.execute || execute;
  const signal = dependencies.signal || { aborted: false };
  const manifestFile = path.resolve(option(args, 'manifest', path.join(__dirname, 'arkweb-test-apps.json')));
  const manifest = JSON.parse(fs.readFileSync(manifestFile, 'utf8'));
  const apps = config.apps.map(id => manifest.apps.find(app => app.id === id));
  if (apps.some(app => !app || !/^[A-Za-z0-9_.]+$/.test(app.bundle) || !/^[A-Za-z0-9_.]+$/.test(app.ability))) throw Error('Unknown application');
  const manifestHash = crypto.createHash('sha256').update(JSON.stringify(apps)).digest('hex');
  const resume = option(args, 'resume', '');
  const output = path.resolve(resume || option(args, 'output', path.join(require('node:os').tmpdir(), 'arkweb-stress', new Date().toISOString().replace(/[:.]/g, '-'))));
  audit.assertExternalOutput(output);
  const checkpoint = path.join(output, 'checkpoint.json');
  if (resume && !fs.existsSync(checkpoint)) throw Error('Resume checkpoint does not exist');
  if (!resume && fs.existsSync(checkpoint)) throw Error('Output already contains a checkpoint; use --resume or a new directory');
  const runId = crypto.randomUUID();
  const state = resume ? JSON.parse(fs.readFileSync(checkpoint, 'utf8')) : {
    schema: 3, runId, startedAt: new Date(now()).toISOString(), ...config, device: runtimeAlias(config.device, runId),
    manifestHash, environment: {}, results: [], events: [], cleanup: { failures: [], complete: false }
  };
  validateResume(state, config, manifestHash, apps);
  if (!Array.isArray(state.cleanup?.failures) || state.cleanup.failures.length) throw Error('Unresolved cleanup; do not resume');
  if (!Array.isArray(state.results) || !Array.isArray(state.events) || !state.environment) throw Error('Incomplete checkpoint');
  if (!resume) fs.mkdirSync(output, { recursive: true });
  state.interrupted = false;
  for (const result of state.results) {
    const app = apps.find(candidate => candidate.id === result.app);
    if (!app || app.bundle !== result.bundle) throw Error('Resume application mismatch');
    if (result.status === 'completed' && !phaseEvidenceComplete(result, app, config.traceEvery)) result.status = 'completed-with-gaps';
    result.summary = summarize(result.samples);
  }
  state.cleanup.complete = false;
  state.finishedAt = null;
  const event = (app, type, details = {}) => {
    const entry = { at: new Date(now()).toISOString(), app: app?.id || 'environment', type, ...details };
    state.events.push(entry);
    fs.appendFileSync(path.join(output, 'events.jsonl'), JSON.stringify(entry) + '\n');
  };
  const save = async () => {
    state.status = stressStatus(state);
    await publishCheckpoint(checkpoint, state);
    writeReports(output, state);
  };
  let activeResult;
  const cleanupFailure = (label, error) => {
    const failure = { label, code: errorCode(error) };
    state.cleanup.failures.push(failure);
    activeResult.failures.push('REQUIRED_CLEANUP_FAILED:' + label);
    activeResult.status = 'blocked-cleanup';
    event(null, 'required-cleanup-failed', failure);
    return failure;
  };
  const requiredCleanup = async (label, command) => {
    try {
      const response = await shell(command);
      if (!/^(?:OK)?$/i.test(response.trim())) throw Error('Unexpected cleanup response');
      return true;
    }
    catch (error) { cleanupFailure(label, error); return false; }
  };
  const hdc = async (command, options = {}) => {
    if (state.cleanup.failures.length && !command[1]?.startsWith('rm -f ')) {
      throw Object.assign(Error(), { code: 'REQUIRED_CLEANUP_FAILED' });
    }
    const result = await executeCommand('hdc', ['-t', config.device, ...command], { windowsHide: true, timeout: 30000, maxBuffer: 12 * 1024 * 1024, encoding: 'utf8', ...options });
    if (/\[Fail\]|error: failed|Error opening file|inaccessible or not found|command not found|Permission denied|No such file or directory/i.test(result.stdout + '\n' + (result.stderr || '')) ||
        (command[1]?.startsWith('rm -f ') && result.stderr?.trim())) {
      throw Object.assign(Error('HDC command failed'), { code: 'HDC_COMMAND_FAILED' });
    }
    return result.stdout;
  };
  const shell = command => hdc(['shell', command]);
  // HDC reparses Windows path backslashes. Relative filenames plus cwd avoid it.
  const receive = async (remote, filename) => {
    if (path.basename(filename) !== filename || !/^[a-zA-Z0-9_.-]+$/.test(filename)) throw Error('Unsafe artifact filename');
    const local = path.join(output, filename);
    if (fs.existsSync(local)) throw Error('Refusing to overwrite artifact');
    try {
      await hdc(['file', 'recv', remote, filename], { cwd: output });
      if (!fs.statSync(local).size) throw Error('Empty artifact');
      return local;
    } catch (error) {
      try { fs.rmSync(local, { force: true }); } catch (failure) { cleanupFailure('local-transfer-cleanup', failure); }
      throw error;
    }
  };
  const input = (...values) => shell('uitest uiInput ' + values.join(' '));
  const pidFor = async bundle => {
    const pid = (await shell('pidof ' + bundle)).trim();
    return /^[1-9]\d*$/.test(pid) ? pid : '';
  };
  const launch = async app => {
    const receipt = await audit.startApp({ shell }, app.bundle, app.ability);
    if (receipt.status === 'blocked_screen_locked') throw Object.assign(Error(), { code: 'SCREEN_LOCKED' });
    if (!audit.validLaunch(receipt, app)) throw Object.assign(Error('Ability launch rejected'), { code: 'LAUNCH_REJECTED' });
    return receipt;
  };
  const artifacts = async (app, suffix) => {
    if (state.cleanup.failures.length || !args.includes('--keep-failure-screenshots')) return undefined;
    const filename = app.id + '-' + suffix + '-' + crypto.randomUUID() + '.png';
    const remote = '/data/local/tmp/' + filename;
    try {
      await shell('uitest screenCap -p ' + remote);
      await receive(remote, filename);
      return filename;
    } finally {
      if (!await requiredCleanup('screenshot-cleanup', 'rm -f ' + remote)) throw Object.assign(Error('Required screenshot cleanup failed'), { code: 'REQUIRED_CLEANUP_FAILED' });
    }
  };
  const layoutRoot = async bundle => {
    const remote = '/data/local/tmp/arkweb-stress-layout-' + crypto.randomUUID() + '.json';
    try {
      await shell('uitest dumpLayout -b ' + bundle + ' -p ' + remote);
      return JSON.parse(await shell('cat ' + remote));
    } finally {
      if (!await requiredCleanup('layout-cleanup', 'rm -f ' + remote)) throw Object.assign(Error('Required layout cleanup failed'), { code: 'REQUIRED_CLEANUP_FAILED' });
    }
  };
  const layoutNodes = async bundle => audit.findNodes(await layoutRoot(bundle), entry => !entry.inWeb).map(entry => entry.attributes);
  const clickNode = async node => {
    const center = boundsCenter(node);
    if (!center) return false;
    await input('click', ...center);
    return true;
  };
  const capsuleCycle = async app => {
    let nodes = await layoutNodes(app.bundle);
    let capsule = findCapsule(nodes);
    if (!capsule || !await clickNode(capsule)) { event(app, 'scenario-unavailable', { scenario: 'capsule-selector' }); return false; }
    await pause(600);
    nodes = await layoutNodes(app.bundle);
    let proxy = nodes.find(node => node.text === '代理网络');
    if (!proxy) {
      // Expanded capsule changes position and width; rediscover it before tap two.
      capsule = findCapsule(nodes);
      if (!capsule || !await clickNode(capsule)) { event(app, 'scenario-unavailable', { scenario: 'capsule-second-tap' }); return false; }
      await pause(700);
      nodes = await layoutNodes(app.bundle);
      proxy = nodes.find(node => node.text === '代理网络');
    }
    let success = false;
    const panelVisible = entries => entries.some(node => /代理开关|代理状态|网络切换|节点列表/.test(nodeLabel(node)));
    if (proxy && !panelVisible(nodes) && await clickNode(proxy)) {
      await pause(400);
      const panel = await layoutNodes(app.bundle);
      success = panelVisible(panel);
    }
    if (proxy) {
      await input('keyEvent', 'Back');
      await pause(400);
      success &&= audit.scrollSurface(await layoutRoot(app.bundle)).state === 'scrollable-web';
    }
    event(app, success ? 'scenario-complete' : 'scenario-unavailable', { scenario: 'capsule-proxy-panel' });
    return success;
  };
  const optional = async (label, command) => {
    try { return await shell(command); } catch (error) { event(null, 'metric-unavailable', { metric: label, code: errorCode(error) }); return ''; }
  };
  state.environment.cpu = (await optional('cpu', 'uname -m')).trim().match(/^(?:aarch64|arm64|x86_64|armv7l)$/)?.[0] || null;
  state.environment.system = (await optional('system', 'param get const.ohos.fullname')).trim().match(/^(?:Open)?HarmonyOS[- ]\d+(?:\.\d+){1,4}$/)?.[0] || null;
  state.environment.refreshRate = (await optional('refresh-rate', 'hidumper -s RenderService -a fpsCount')).match(/Refresh Rate:\d{1,3}\b/g) || null;
  const faultList = async () => {
    const text = await optional('faultlog-list', 'ls /data/log/faultlog/faultlogger && echo ARKWEB_LIST_OK');
    const names = text.trim().split(/\s+/);
    if (names.pop() !== 'ARKWEB_LIST_OK' || names.some(name => !/^[A-Za-z0-9_.-]+\.log$/.test(name))) return null;
    return names;
  };
  const baseline = await faultList();
  const originalFaults = baseline && new Set(baseline);
  await save();
  for (let round = 1; round <= config.rounds; round++) for (const app of apps) {
    const repo = path.resolve(path.dirname(manifestFile), app.repo);
    const git = (...command) => spawnSync('git', command, { cwd: repo, windowsHide: true, encoding: 'utf8' }).stdout?.trim() || '';
    const localHap = path.join(repo, 'entry/build/default/outputs/default/entry-default-signed.hap');
    const localBuild = { commit: git('rev-parse', 'HEAD'), localDiffHash: crypto.createHash('sha256').update(git('diff', 'HEAD')).digest('hex'),
      localHapSha256: fs.existsSync(localHap) ? crypto.createHash('sha256').update(fs.readFileSync(localHap)).digest('hex') : null,
      installedHapBytesVerified: false };
    for (const [phase, budget] of [['reference', config.referenceMinutes], ['acceptance', config.minutes]]) {
      if (signal.aborted) { state.interrupted = true; state.finishedAt = null; await save(); return state; }
      if (budget === 0) continue;
      let result = state.results.find(item => item.app === app.id && item.round === round && item.phase === phase);
      if (result?.complete) continue;
      const newResult = !result;
      if (!result) {
        result = { app: app.id, bundle: app.bundle, round, phase, build: localBuild, samples: [], failures: [], elapsedMs: 0, budgetMs: budget * 60000, complete: false, status: 'running' };
        state.results.push(result);
      }
      activeResult = result;
      event(app, 'phase-start', { round, phase, minutes: budget });
      console.log(JSON.stringify({ event: 'phase-start', app: app.id, phase, round, minutes: budget }));
      let sessionStart = null;
      const alreadyElapsed = result.elapsedMs;
      try {
        const packageInfo = await shell('bm dump -n ' + app.bundle);
        const versionCode = Number([...packageInfo.matchAll(/"versionCode"\s*:\s*(\d+)/g)].map(match => match[1]).find(value => Number(value) > 0)) || null;
        if (!versionCode) throw Object.assign(Error('Application not installed'), { code: 'APP_NOT_INSTALLED' });
        if (!newResult && (result.build.versionCode !== versionCode || result.build.localHapSha256 !== localBuild.localHapSha256)) throw Object.assign(Error('Installed or local build changed'), { code: 'BUILD_CHANGED' });
        result.build.versionCode = versionCode;
        if (!localBuild.localHapSha256) event(app, 'local-artifact-unavailable');
        event(app, 'intentional-cold-start');
        await shell('aa force-stop ' + app.bundle);
        const started = await launch(app);
        (result.launches ??= []).push(started);
        await pause(6000);
        let previousPid = await pidFor(app.bundle);
        if (!previousPid) throw Object.assign(Error('Launch process missing'), { code: 'LAUNCH_PROCESS_MISSING' });
        const windows = await optional('window-list', 'hidumper -s WindowManagerService -a -a');
        const windowLine = windows.split(/\r?\n/).find(line => line.trim().split(/\s+/)[2] === previousPid);
        const windowName = windowLine?.trim().split(/\s+/)[0] || app.window;
        sessionStart = now();
        let cycle = result.samples.length;
        while (!signal.aborted && alreadyElapsed + now() - sessionStart < result.budgetMs) {
          const remaining = result.budgetMs - alreadyElapsed - now() + sessionStart;
          if (remaining < 5000 && cycle > 0) { await pause(remaining); break; }
          const sample = { cycle: ++cycle, at: new Date(now()).toISOString(), pid: '', renderExits: null };
          try {
            sample.pid = await pidFor(app.bundle);
            if (!sample.pid || sample.pid !== previousPid) {
              if (previousPid) {
                sample.unexpectedRestart = true;
                result.failures.push('unexpected-process-exit-or-restart');
                event(app, 'unexpected-process-change');
              }
              try { sample.screenshot = await artifacts(app, phase + '-' + cycle); } catch (error) { event(app, 'artifact-unavailable', { code: errorCode(error) }); }
              await launch(app);
              await pause(4000);
              sample.pid = await pidFor(app.bundle);
              if (!sample.pid) throw Object.assign(Error('Process recovery failed'), { code: 'PROCESS_RECOVERY_FAILED' });
            }
            const memory = await optional('rss', 'cat /proc/' + sample.pid + '/status');
            sample.rssKb = audit.parseProcStatus(memory).rssKb;
            const surface = audit.scrollSurface(await layoutRoot(app.bundle));
            sample.pageState = surface.state;
            if (surface.state !== 'scrollable-web') {
              event(app, 'scenario-unavailable', { scenario: 'web-scroll', reason: surface.state, cycle });
            } else {
              const useTrace = cycle % config.traceEvery === 1 || config.traceEvery === 1;
              let tracing = false;
              try {
                if (useTrace) {
                  const begin = await shell('hitrace --trace_begin -b 8192 graphic ace app');
                  tracing = /OpenRecording done/.test(begin);
                  if (!tracing) event(app, 'metric-unavailable', { metric: 'trace-start', cycle });
                }
                const center = Math.round(surface.centerX);
                const low = Math.round(surface.top + surface.height * .7);
                const high = Math.round(surface.top + surface.height * .3);
                await input('swipe', center, low, center, high, 900);
                await input('swipe', center, high, center, low, 900);
                // Each cycle owns a fresh hitrace recording, so the trace file
                // already bounds the motion sample. HarmonyOS simulator images
                // deny /proc/uptime to application shells; relying on it made
                // every otherwise-valid cycle fail with HDC_COMMAND_FAILED.
                sample.motionRange = { start: null, end: null };
              } finally {
                if (tracing) {
                  const name = app.id + '-' + phase + '-' + cycle + '-' + crypto.randomUUID() + '.trace';
                  const remote = '/data/local/tmp/' + name;
                  let trace;
                  try {
                    try {
                      const response = await shell('hitrace --trace_finish -o ' + remote);
                      if (!audit.traceClosed(response, remote)) throw Error('Unconfirmed trace stop');
                    }
                    catch (error) { cleanupFailure('trace-session-cleanup', error); throw error; }
                    trace = await receive(remote, name);
                    sample.frames = await parseFrameTrace(trace, sample.pid);
                  } finally {
                    const cleaned = await requiredCleanup('trace-cleanup', 'rm -f ' + remote);
                    if (trace && !args.includes('--keep-traces')) {
                      try { fs.unlinkSync(trace); } catch (error) { cleanupFailure('local-trace-cleanup', error); }
                    }
                    if (!cleaned || state.cleanup.failures.length) throw Object.assign(Error(), { code: 'REQUIRED_CLEANUP_FAILED' });
                  }
                  if (!sample.frames.available) event(app, 'metric-unavailable', { metric: 'app-buffer-frames', cycle });
                }
              }
            }
            if (surface.state === 'scrollable-web' && cycle % 3 === 0) sample.capsuleProxyScenario = await capsuleCycle(app);
            if (surface.state === 'scrollable-web' && cycle % 4 === 0) {
              await input('keyEvent', 'Home'); await pause(2000);
              sample.relaunch = await launch(app);
              await pause(1500);
              sample.backgroundForegroundScenario = sample.relaunch.mode === 'Hot' && await pidFor(app.bundle) === sample.pid;
              event(app, sample.backgroundForegroundScenario ? 'scenario-complete' : 'scenario-unavailable', { scenario: 'background-foreground' });
            }
            const hitch = windowName && /^[A-Za-z0-9_.-]+$/.test(windowName)
              ? await optional('window-hitches', 'hidumper -s RenderService -a "' + windowName + ' hitchs"') : '';
            const hitchCounts = [...hitch.matchAll(/more than (\d{1,4}(?:\.\d{1,4})?) ms[ \t]+(\d{1,10})\b/g)];
            sample.hitches = hitchCounts.length ? Object.fromEntries(hitchCounts.map(match => [match[1], Number(match[2])])) : null;
            const currentFaults = await faultList();
            sample.faultsObserved = Boolean(originalFaults && currentFaults);
            const faults = sample.faultsObserved ? currentFaults.filter(name => name.split('-')[1] === app.bundle && !originalFaults.has(name)) : [];
            for (const fault of faults) if (!result.failures.includes(faultAlias(fault))) {
              const faultCode = faultAlias(fault);
              result.failures.push(faultCode); event(app, 'new-fault', { fault: faultCode });
              try { sample.screenshot = await artifacts(app, phase + '-' + cycle + '-fault'); } catch (error) { event(app, 'artifact-unavailable', { code: errorCode(error) }); }
              const raw = await optional('fault-header', 'head -40 /data/log/faultlog/faultlogger/' + fault);
              fs.appendFileSync(path.join(output, 'faults.txt'), JSON.stringify(structuredFault(app, fault, raw)) + '\n');
            }
            const finalPid = await pidFor(app.bundle);
            sample.observedEndPid = finalPid;
            if (finalPid !== sample.pid) {
              sample.unexpectedRestart = true; result.failures.push('unexpected-process-change-during-cycle'); event(app, 'unexpected-process-change');
              try { sample.screenshot = await artifacts(app, phase + '-' + cycle + '-process'); } catch (error) { event(app, 'artifact-unavailable', { code: errorCode(error) }); }
            }
          } catch (error) {
            if (error?.code === 'SCREEN_LOCKED') throw error;
            sample.error = errorCode(error); result.failures.push('cycle-' + cycle + '-' + sample.error);
            event(app, 'cycle-failed', { cycle, code: sample.error });
            try { sample.screenshot = await artifacts(app, phase + '-' + cycle + '-error'); } catch (artifactError) { event(app, 'artifact-unavailable', { code: errorCode(artifactError) }); }
          }
          previousPid = sample.observedEndPid ?? sample.pid; result.samples.push(sample);
          result.elapsedMs = alreadyElapsed + now() - sessionStart; result.summary = summarize(result.samples); await save();
          console.log(JSON.stringify({ event: 'cycle', app: app.id, phase, cycle, elapsedSeconds: Math.round(result.elapsedMs / 1000), failures: result.failures.length }));
          if (state.cleanup.failures.length) break;
          await pause(Math.min(5000, Math.max(0, result.budgetMs - result.elapsedMs)));
        }
        result.elapsedMs = alreadyElapsed + now() - sessionStart;
        if (!state.cleanup.failures.length && signal.aborted && result.elapsedMs < result.budgetMs) {
          result.status = 'interrupted'; result.complete = false; result.summary = summarize(result.samples);
          state.finishedAt = null; event(app, 'phase-interrupted', { round, phase }); await save(); return state;
        }
        result.status = state.cleanup.failures.length ? 'blocked-cleanup' : result.failures.length ? 'completed-with-failures' :
          phaseEvidenceComplete(result, app, config.traceEvery) ? 'completed' : 'completed-with-gaps';
      } catch (error) {
        if (error?.code === 'SCREEN_LOCKED') {
          result.status = 'blocked_screen_locked';
          result.complete = false;
          state.finishedAt = null;
          await save();
          return state;
        }
        const code = errorCode(error); result.failures.push(code); result.status = state.cleanup.failures.length ? 'blocked-cleanup' : 'failed';
        if (sessionStart !== null) result.elapsedMs = alreadyElapsed + now() - sessionStart;
        event(app, 'phase-failed', { round, phase, code });
        console.log(JSON.stringify({ event: 'phase-failed', app: app.id, round, phase, code }));
        try { result.screenshot = await artifacts(app, phase + '-failure'); } catch (artifactError) { event(app, 'artifact-unavailable', { code: errorCode(artifactError) }); }
      }
      if (state.cleanup.failures.length) result.status = 'blocked-cleanup';
      result.complete = state.cleanup.failures.length === 0; result.summary = summarize(result.samples);
      event(app, 'phase-complete', { round, phase, status: result.status, failures: result.failures.length }); await save();
      if (state.cleanup.failures.length) { state.finishedAt = null; await save(); return state; }
    }
  }
  state.cleanup.complete = state.cleanup.failures.length === 0;
  state.finishedAt = state.cleanup.complete ? new Date(now()).toISOString() : null;
  await save();
  const rows = writeReports(output, state);
  console.log(JSON.stringify({ event: 'complete', status: state.status, failures: rows.reduce((sum, row) => sum + row.failures, 0) }));
  return state;
}

module.exports = { publishCheckpoint, parseFrameTrace, summarize, configuration, validateResume, boundsCenter, findCapsule, writeReports, structuredFault, runtimeAlias, main };
if (require.main === module) {
  const controller = new AbortController();
  const interrupt = () => controller.abort();
  process.on('SIGINT', interrupt); process.on('SIGTERM', interrupt);
  main(process.argv.slice(2), { signal: controller.signal }).then(state => {
    process.exitCode = controller.signal.aborted && !state.cleanup?.failures?.length ? 130 : audit.exitCodeFor(state);
  }).catch(error => { console.error(errorCode(error)); process.exitCode = 1; }).finally(() => {
    process.off('SIGINT', interrupt); process.off('SIGTERM', interrupt);
  });
}
