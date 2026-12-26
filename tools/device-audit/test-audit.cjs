'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');
const { test } = require('node:test');
const lib = require('./audit_lib.cjs');
const scroll = require('./02_three_app_scroll_stress.cjs');
const runner = require('./run_all_audits.cjs');
const { bundle, ability } = lib.APPS.muse;
const parse = text => lib.parseLaunch(text, bundle, ability);

test('every CLI prioritizes dry-run without executables on PATH, device contact or output creation', () => {
  const scripts = [...runner.MODULE_DEFINITIONS.map(item => item.file), 'run_all_audits.cjs', '../arkweb-stress.cjs'];
  const output = path.join(os.tmpdir(), 'audit-not-created-' + process.pid);
  const env = Object.fromEntries(Object.entries(process.env).filter(([key]) => key.toLowerCase() !== 'path'));
  env.PATH = '';
  for (const script of scripts) {
    const run = spawnSync(process.execPath, [path.resolve(__dirname, script), '--dry-run', '--output', output],
      { windowsHide: true, encoding: 'utf8', env });
    assert.equal(run.status, 0, run.stderr);
    const report = JSON.parse(run.stdout);
    assert.equal(report.passed, true);
    assert.equal(report.deviceTouched, false);
    assert.equal(report.runtime.rafP99Ms, lib.UNAVAILABLE);
    assert.ok(Object.values(report.runtime).every(value => value === lib.UNAVAILABLE));
    assert.equal(fs.existsSync(output), false);
    assert.ok(!run.stdout.includes(lib.DEFAULT_TARGET));
  }
});

test('worktree, nested non-existing and case-aliased outputs are refused before creation', () => {
  assert.equal(lib.REPO_ROOT, path.resolve(__dirname, '../..'));
  const roots = [lib.REPO_ROOT, path.join(__dirname, 'nested', 'not-created')];
  if (process.platform === 'win32') roots.push(lib.REPO_ROOT.toUpperCase());
  for (const root of roots) {
    assert.throws(() => lib.resolveOutputRoot(['--output', root]), { code: 'OUTPUT_INSIDE_REPO' });
  }
});

test('partial frame transfer cleans this run only and does not report zero flashes', async () => {
  const temp = fs.mkdtempSync(path.join(os.tmpdir(), 'audit-test-'));
  const prior = path.join(temp, 'frame-000.jpeg');
  const commands = [];
  const hdc = {
    tryShell: async command => { commands.push(command); return { ok: true }; },
    receive: async (remote, local) => {
      fs.writeFileSync(local, 'partial fixture');
      throw Error('interrupted');
    }
  };
  try {
    fs.writeFileSync(prior, 'previous fixture');
    const result = await lib.captureVisualTransition(hdc, { tmpDir: temp, tapAtMs: Date.now(), sampleTimesMs: [0] });
    assert.equal(result.blankOrWhiteFlashFrames, lib.UNAVAILABLE);
    assert.deepEqual(fs.readdirSync(temp), ['frame-000.jpeg']);
    assert.equal(fs.readFileSync(prior, 'utf8'), 'previous fixture');
    assert.equal(commands[1], 'rm -f ' + commands[0].split(' ').at(-1));
  } finally {
    fs.unlinkSync(prior);
    fs.rmdirSync(temp);
  }
});

test('failed remote dump is cleaned, bad image analysis stays unavailable', async () => {
  const commands = [];
  const hdc = { tryShell: async command => { commands.push(command); return { ok: command.startsWith('rm -f ') }; } };
  assert.equal((await lib.safeDumpLayout(hdc, bundle)).root, null);
  assert.equal(commands[1], 'rm -f ' + commands[0].split(' ').at(-1));
  for (const frames of [[], [{ error: 'invalid-image' }]]) {
    assert.equal(lib.evaluateTransitionFrames([{ atMs: 123 }], { available: true, frames }).blankOrWhiteFlashFrames, lib.UNAVAILABLE);
  }
});

test('aa -W records the reported mode and TotalTime, never WaitTime or host sleep', async () => {
  for (const mode of ['Cold', 'Hot']) {
    const hdc = { shell: async command => {
      assert.equal(command, `aa start -b ${bundle} -a ${ability} -W`);
      return `StartMode: ${mode}\r\nBundleName: ${bundle}\r\nAbilityName: ${ability}\r\nTotalTime: 0 ms\r\nWaitTime: 327`;
    } };
    const receipt = await lib.startApp(hdc, bundle, ability);
    assert.equal(receipt.timingValid, true);
    assert.equal(receipt.mode, mode);
    assert.equal(receipt.totalTimeMs, 0);
    assert.equal(receipt.waitTimeMs, 327);
  }
  assert.equal(parse('start ability successfully.\nWaitTime: 50').totalTimeMs, lib.UNAVAILABLE);
  assert.equal(parse('StartMode: Cold\nTotalTime: -4').totalTimeMs, lib.UNAVAILABLE);
});

test('command acknowledgement cannot replace launch identity or timing', () => {
  for (const mode of ['Cold', 'Hot']) {
    const fields = [`StartMode: ${mode}`, `BundleName: ${bundle}`, `AbilityName: ${ability}`, 'TotalTime: 57'];
    for (const omitted of fields) {
      const partial = fields.filter(field => field !== omitted).join('\n');
      for (const prefix of ['', 'start ability successfully.\n']) {
        const reply = parse(prefix + partial);
        assert.equal(reply.ok, false);
        assert.equal(reply.timingValid, false);
        assert.equal(reply.totalTimeMs, lib.UNAVAILABLE);
        assert.equal(reply.mode, lib.UNAVAILABLE);
        if (prefix) assert.equal(reply.commandOk, true);
      }
    }
  }
});

test('replayed launches require consistent acknowledgement, identity, status and timing', () => {
  const receipt = parse(`StartMode: Hot\nBundleName: ${bundle}\nAbilityName: ${ability}\nTotalTime: 57`);
  assert.ok(lib.validLaunch(receipt, lib.APPS.muse));
  for (const change of [{ commandOk: false }, { commandOk: undefined }, { status: 'launch_failed' }, { errorCode: 10106102 },
    { bundle: 'other' }, { ability: '' }, { totalTimeMs: -1 }, { waitTimeMs: -1 }, { waitTimeMs: '12' }]) {
    assert.equal(lib.validLaunch({ ...receipt, ...change }, lib.APPS.muse), false);
  }
});

test('ambiguous, locked, rejected and unrelated launch replies never pass', () => {
  for (const reply of ['', 'unknown option -W', 'error: failed', 'StartMode: Cold\nStartMode: Hot',
    'StartMode: Hot\nBundleName: other', 'StartMode: Cold\nAbilityName: Other', 'StartMode: Hot\n[Fail]']) {
    assert.equal(parse(reply).ok, false);
  }
  assert.equal(parse('Error Code: 10106102').status, 'blocked_screen_locked');
});

test('RSS uses exact kB fields, rejects ambiguous PIDs and never substitutes PSS', async () => {
  for (const text of ['NotVmRSS: 47 kB', 'VmRSS: 42 MB', 'VmRSS: 22 kBytes', 'VmRSS: 1\nkB', 'VmHWM: 99 kB']) {
    assert.equal(lib.parseProcStatus(text).rssKb, null);
  }
  assert.equal(lib.parseProcStatus('Name: test\r\nVmRSS:\t0 kB\r\n').rssKb, 0);
  assert.equal(await lib.pidFor({ tryShell: async () => ({ ok: true, text: '10 20' }) }, bundle), '');
  assert.equal((await lib.sampleMemory({}, '0')).rssKb, lib.UNAVAILABLE);
  const hdc = { tryShell: async command => ({ ok: command.startsWith('hidumper'), text: 'Total 77 0 0 0 0 0 0 0 0 0' }) };
  const sample = await lib.sampleMemory(hdc, 42);
  assert.equal(sample.pssTotalKb, 77);
  assert.equal(sample.rssKb, lib.UNAVAILABLE);
});

test('RSS peak and signed change stay scoped to the initial PID', () => {
  const samples = [100, 170, 90].map(rssKb => ({ pid: 42, rssKb }));
  const valid = scroll.summarizeMemory(samples);
  assert.equal(valid.rssDelta, -10);
  assert.equal(valid.rssPeak, 170);
  const changed = scroll.summarizeMemory([...samples, { pid: 43, rssKb: 300 }]);
  assert.equal(changed.rssPeak, 170);
  assert.equal(changed.rssDelta, lib.UNAVAILABLE);
  assert.equal(changed.rssEnd, lib.UNAVAILABLE);
});

test('fault snapshots require comparable readable lists, exact bundle and opaque filenames', async () => {
  const name = `jscrash-${bundle}-12345-202612250001.log`;
  const read = text => lib.snapshotFaultlogs({ tryShell: async () => ({ ok: text !== null, text: text || '' }) });
  const before = await read(name.replace(bundle, bundle + '.other'));
  const after = await read(name);
  assert.equal(before.entries.length, 0);
  assert.equal(lib.newFaultlogs(before, after, bundle).length, 1);
  assert.equal(lib.newFaultlogs(after, after, bundle).length, 0);
  assert.ok(!JSON.stringify(after).includes('12345-20261225'));
  for (const missing of [await read(null), await read(''), await read('unexpected'), await read('broken.log'), { ...after, source: 'different' }]) {
    assert.equal(lib.newFaultlogs(missing, after, bundle), null);
    const record = { status: 'completed', bundle, faults: { before, after: missing }, newFaultlogs: [] };
    assert.equal(lib.faultCount(record), lib.UNAVAILABLE);
    assert.equal(lib.exitCodeFor(record), 2);
  }
  assert.equal(lib.exitCodeFor({ status: 'completed', bundle, faults: { before, after } }), 1);
});

function visiblePage() {
  return {
    attributes: { bounds: '[0,0][1200,2600]' },
    children: [{ attributes: { type: 'Web', scrollable: 'true', bounds: '[100,200][1100,2200]' }, children: [
      { attributes: { text: '代理设置', bounds: '[100,300][800,400]' } },
      { attributes: { text: 'private fixture', bounds: '[100,500][700,600]' } }
    ] }]
  };
}

test('only one visible, bounded, populated scrollable Web surface is eligible', () => {
  const root = visiblePage();
  assert.deepEqual(lib.scrollSurface(root), { state: 'scrollable-web', centerX: 600, top: 200, height: 2000 });
  const web = root.children[0];
  root.children.push(web);
  assert.equal(lib.scrollSurface(root).state, 'web-surface-unconfirmed');
  root.children.pop();
  web.attributes.bounds = '[0,0][1200,2800]';
  assert.equal(lib.scrollSurface(root).state, 'web-bounds-invalid');
  web.attributes.visible = false;
  assert.equal(lib.scrollSurface(root).state, 'web-surface-unconfirmed');
  assert.equal(lib.scrollSurface(null).state, 'layout-unavailable');
});

test('short traces never turn a partial bucket count into FPS; empty seconds stay in median', () => {
  const short = lib.summarizeIntervals([0, 16, 32, NaN, null, 32]);
  assert.equal(short.frames, 3);
  assert.equal(short.medianFps, lib.UNAVAILABLE);
  assert.equal(short.overallFps, 62.5);
  assert.equal(lib.summarizeIntervals([0, 100, 3100]).medianFps, 0);
  assert.equal(lib.summarizeIntervals([5.3, 55.3000000001, 105.301]).longFrameCountOver50ms, 1);
});

test('integer microsecond buckets exclude endpoints, impostor suffixes and sub-ms rates', () => {
  const event = stamp => ` worker ${stamp}: tracing_mark_write: B|42|H:NativeWindowFlushBuffer`;
  const lines = ['1000000.000001', '1000001.000000', '1000001.000001'].map(event);
  for (const suffix of ['.other', '-end', ':x', '|2', '()', ' extra', '/x', '#7']) {
    assert.equal(lib.bufferTimestamp(event('1000000.001') + suffix, '42'), null);
  }
  assert.equal(lib.bufferTimestampUs(event('1000000.000001') + ' ', '42'), 1000000000001);
  assert.equal(lib.parseFrameTraceText(lines.slice(0, 2).join('\n'), 42).medianFps, lib.UNAVAILABLE);
  const stats = lib.parseFrameTraceText(lines.join('\n'), 42);
  assert.deepEqual([stats.durationMs, stats.fullBucketCount, stats.medianFps, stats.overallFps], [1000, 1, 2, 2]);
  assert.equal(lib.summarizeIntervals([0, 0.999]).overallFps, lib.UNAVAILABLE);
  assert.equal(lib.summarizeIntervals([0, 1]).overallFps, 1000);
});

function conversation(position = 0, session = 'private-session', mixed = true) {
  const root = visiblePage();
  const web = root.children[0];
  Object.assign(web.attributes, { role: 'log', conversationId: session, clientHeight: 2000, scrollHeight: 12000, scrollTop: position });
  const tags = [...Array(20).fill('Text'), ...Array(10).fill('ListItem'), ...Array(4).fill('Image')];
  if (mixed) tags.push('Video');
  web.children.push(...tags.map((type, index) => ({ attributes: { type, messageRole: index < 20 ? 'assistant' : undefined } })));
  return root;
}

function mockScroll(context, pages, pids) {
  let clock = 0;
  const commands = [];
  const stub = (name, method) => context.mock.method(lib, name, method);
  context.mock.method(Date, 'now', () => clock);
  stub('wait', async delay => { clock += delay; });
  let launches = 0;
  stub('startApp', async () => parse(`StartMode: ${++launches === 1 ? 'Cold' : 'Hot'}\nBundleName: ${bundle}\nAbilityName: ${ability}\nTotalTime: 123`));
  stub('getDisplaySize', async () => ({ width: 1200, height: 2600 }));
  stub('waitForPid', async () => '42');
  stub('pidFor', async () => pids.shift() ?? '42');
  stub('snapshotFaultlogs', async () => ({ supported: true, source: 'fixture', totalEntries: 0, entries: [] }));
  stub('sampleMemory', async (hdc, pid) => ({ pid, rssKb: pid === '42' ? 91 : 170 }));
  stub('sampleFrameMetrics', async () => ({ hitchCounts: lib.UNAVAILABLE }));
  stub('safeDumpLayout', async () => ({ root: pages.length > 1 ? pages.shift() : pages[0] }));
  const hdc = {
    tryShell: async command => { commands.push(command); return { ok: command.startsWith('rm -f '), text: '' }; },
    shell: async command => { commands.push(command); }
  };
  return { commands, hdc, activeSeconds: 5 };
}

for (const reason of ['代理不可用', '正在加载网页…', 'opaque', 'missing']) {
  test('no gestures, trace or successful status on ' + reason, async context => {
    const root = visiblePage();
    if (reason === 'opaque') root.children[0].children = [];
    else root.children.push({ attributes: { text: reason, bounds: '[0,0][500,100]' } });
    const fake = mockScroll(context, [reason === 'missing' ? null : root], []);
    const record = await scroll.runOneApp(lib.APPS.muse, fake);
    assert.deepEqual(fake.commands, []);
    assert.equal(record.stressValid, false);
    assert.equal(record.rafMetrics, lib.UNAVAILABLE);
    assert.equal(record.status, reason === '代理不可用' ? 'blocked_proxy_gate' : 'blocked_page_unverified');
    assert.equal(runner.overallStatus({ scrollStress: record }), record.status);
  });
}

test('login and recovery controls never qualify as conversation load', async context => {
  const page = conversation();
  page.children[0].children[0].attributes.text = '登录';
  page.children[0].children[1].attributes.text = '忘记密码';
  const fake = mockScroll(context, [page], []);
  const result = await scroll.runOneApp(lib.APPS.muse, fake);
  assert.equal(result.pageState, 'authentication-page');
  assert.equal(result.stressValid, false);
  assert.deepEqual(fake.commands, []);
});

test('a second log or a log outside its Web viewport is not a conversation target', () => {
  const page = conversation();
  const web = page.children[0];
  const log = { attributes: { ...web.attributes, type: 'List', bounds: '[0,200][1000,2200]' }, children: web.children };
  delete web.attributes.role;
  web.children = [log];
  assert.equal(lib.conversationSurface(page).surface.state, 'conversation-unverified');
  log.attributes.bounds = web.attributes.bounds;
  assert.equal(lib.conversationSurface(page).surface.state, 'scrollable-web');
  web.children.push({ attributes: { role: 'log', bounds: '[200,300][800,400]' } });
  assert.equal(lib.conversationSurface(page).surface.state, 'conversation-unverified');
});

for (const scenario of ['valid', 'stationary', 'partial-travel', 'no-media', 'same-pid-new-chat', 'missing-id', 'no-trace',
  'faults-denied', 'short-window', 'missing-p99', 'home-range', 'home-media', 'home-identity', 'home-locked']) {
  test('native collection and mixed-load evidence are independent: ' + scenario, async context => {
    const positions = Array.from({ length: 50 }, (_, index) => scenario === 'stationary' ? 0 :
      index % 2 ? (scenario === 'partial-travel' ? 3000 : 10000) : 0);
    const pages = positions.map((position, index) => conversation(position, scenario === 'missing-id' ? '' :
      scenario === 'same-pid-new-chat' && index > 3 ? 'other' : 'private-session', scenario !== 'no-media'));
    const fake = mockScroll(context, pages, []);
    if (scenario === 'home-range' || scenario === 'home-media') {
      context.mock.method(lib, 'inputKey', async () => {
        const page = conversation(0, 'private-session', scenario !== 'home-media');
        if (scenario === 'home-range') page.children[0].attributes.scrollHeight += 100;
        lib.safeDumpLayout.mock.mockImplementation(async () => ({ root: page }));
      });
    }
    if (scenario === 'home-identity' || scenario === 'home-locked') lib.startApp.mock.mockImplementationOnce(async () =>
      parse(scenario === 'home-identity' ? 'start ability successfully.\nStartMode: Hot\nTotalTime: 12' : 'Error Code: 10106102'), 1);
    if (scenario === 'faults-denied') lib.snapshotFaultlogs.mock.mockImplementation(async () => ({ supported: false }));
    fake.outputDir = fs.mkdtempSync(path.join(os.tmpdir(), 'scroll-test-'));
    fake.hdc.tryShell = async command => ({ ok: scenario !== 'no-trace' || command.startsWith('rm -f '),
      text: command.startsWith('rm -f ') ? '' : command.includes('trace_finish') ? 'Trace Closed.' : 'OpenRecording done' });
    fake.hdc.receive = async () => {};
    context.mock.method(lib, 'parseFrameTraceFile', () => ({ available: true, frames: 301, medianFps: 60,
      durationMs: scenario === 'short-window' ? 1500 : 5000, p95FrameMs: 18, p99FrameMs: scenario === 'missing-p99' ? undefined : 24,
      maxFrameMs: 51, longFrameCountOver50ms: 1 }));
    try {
      const result = await scroll.runOneApp(lib.APPS.muse, fake);
      assert.equal(result.nativeCollectionValid, !['no-trace', 'missing-id', 'same-pid-new-chat', 'short-window', 'missing-p99'].includes(scenario));
      assert.equal(result.businessLoadValid, ['valid', 'no-trace', 'faults-denied', 'short-window', 'missing-p99', 'home-identity', 'home-locked'].includes(scenario));
      if (scenario === 'home-locked') assert.equal(lib.exitCodeFor(result), 3);
      assert.equal(result.stressValid, scenario === 'valid');
      assert.equal(result.status === 'completed', scenario === 'valid');
      assert.ok(!JSON.stringify(result).includes('private-session'));
      if (scenario === 'same-pid-new-chat') assert.equal(result.scrollActions.flings, 4);
    } finally {
      if (fs.existsSync(path.join(fake.outputDir, '.traces'))) fs.rmdirSync(path.join(fake.outputDir, '.traces'));
      fs.rmdirSync(fake.outputDir);
    }
  });
}

test('PID change stops gestures, never issues Home and never merges restarted RSS', async context => {
  const fake = mockScroll(context, [conversation()], ['43', '43', '43']);
  const record = await scroll.runOneApp(lib.APPS.muse, fake);
  const flings = fake.commands.filter(command => command.includes('fling'));
  assert.equal(flings.length, record.scrollActions.flings);
  assert.ok(flings.length >= 18);
  assert.equal(flings[0], 'uitest uiInput fling 600 1680 600 720 5000 140');
  assert.equal(fake.commands.some(command => /Home|trace_finish/.test(command)), false);
  assert.equal(record.status, 'completed-with-failures');
  assert.equal(record.processSurvived, false);
  assert.equal(record.memoryKb.rssPeak, 91);
  assert.equal(record.memoryKb.rssEnd, lib.UNAVAILABLE);
  assert.ok(!JSON.stringify(record).includes('private fixture'));
});

test('nonzero shell exits, cleanup failures and missing modules cannot silently pass', async () => {
  const failure = stdout => lib.createHdc('fixture', { execute: async () => {
    throw Object.assign(Error('fake failure'), { code: 1, stdout });
  } });
  assert.equal((await failure('').tryShell('fixture')).ok, false);
  assert.equal((await lib.startApp(failure('Error Code: 10106102'), bundle, ability)).status, 'blocked_screen_locked');
  await assert.rejects(lib.safeDumpLayout(failure(''), bundle), { code: 'REMOTE_LAYOUT_CLEANUP_FAILED' });
  assert.equal(runner.overallStatus({}), 'completed-with-gaps');
  assert.equal(runner.overallStatus({ museSettings: { status: 'ambiguous_launch' } }), 'completed-with-failures');
  assert.equal(runner.overallStatus({ scrollStress: { status: 'missing' } }), 'completed-with-gaps');
});

test('throwing or ambiguous cleanup is fatal; a failed layout stops later apps and closes the open trace', async context => {
  for (const tryShell of [async () => { throw Error('offline'); }, async () => ({ ok: true, text: 'rm: denied' })]) {
    await assert.rejects(lib.safeDumpLayout({ tryShell }, bundle), { code: 'REMOTE_LAYOUT_CLEANUP_FAILED' });
    await assert.rejects(lib.captureSnapshot({ tryShell }, 'fixture.jpeg', 'unused'), { code: 'REMOTE_FRAME_CLEANUP_FAILED' });
  }
  const fake = mockScroll(context, [conversation()], []);
  fake.outputDir = os.tmpdir();
  fake.hdc.tryShell = async command => {
    fake.commands.push(command);
    return { ok: true, text: command.includes('trace_begin') ? 'OpenRecording done' : command.includes('trace_finish') ? 'Trace Closed.' : '' };
  };
  lib.safeDumpLayout.mock.mockImplementationOnce(async () => { throw new lib.AuditError('REMOTE_LAYOUT_CLEANUP_FAILED'); }, 1);
  const result = await scroll.run(fake);
  assert.deepEqual(result.apps.map(app => app.status), ['blocked-cleanup', 'skipped', 'skipped']);
  assert.equal(lib.exitCodeFor(result), 3);
  assert.equal(lib.startApp.mock.callCount(), 1);
  assert.match(fake.commands.at(-2), /trace_finish/);
  assert.match(fake.commands.at(-1), /^rm -f .*\.trace$/);
  lib.safeDumpLayout.mock.mockImplementation(async () => { throw new lib.AuditError('REMOTE_LAYOUT_CLEANUP_FAILED'); });
  const sweep = await require('./03_three_app_ui_sweep.cjs').run(fake);
  assert.deepEqual(sweep.apps.map(app => app.status), ['blocked-cleanup', 'skipped', 'skipped']);
  assert.equal(lib.startApp.mock.callCount(), 2);
});

for (const [label, response] of [['exit', { ok: false, text: 'Trace Closed.' }], ['empty', { ok: true, text: '' }],
  ['error', { ok: true, text: 'close failed\nTrace Closed.' }], ['wrong file', { ok: true, text: 'trace read done, output: other.trace\nTrace Closed.' }]]) {
  test('unconfirmed trace stop blocks before transfer or Home: ' + label, async context => {
    const fake = mockScroll(context, [conversation()], []);
    fake.hdc.tryShell = async command => {
      fake.commands.push(command);
      if (command.includes('trace_finish')) return response;
      return { ok: true, text: command.includes('trace_begin') ? 'OpenRecording done' : '' };
    };
    await assert.rejects(scroll.runOneApp(lib.APPS.muse, fake), { code: 'TRACE_SESSION_CLEANUP_FAILED' });
    assert.match(fake.commands.at(-1), /^rm -f .*\.trace$/);
    assert.ok(!fake.commands.some(command => command.includes('Home')));
  });
}

test('exit codes distinguish complete, gaps, failures and nested safety blocks', async () => {
  const success = { status: 'completed' };
  for (const [status, code] of [['completed', 0], ['completed-with-gaps', 2], ['partial', 2], ['failed', 1],
    ['completed-with-failures', 1], ['blocked_screen_locked', 3], ['blocked_page_unverified', 3], ['interrupted', 130]]) {
    assert.equal(lib.exitCodeFor({ status }), code);
  }
  assert.equal(lib.exitCodeFor({ ...success, apps: [{ ...success, errorCode: 'REMOTE_LAYOUT_CLEANUP_FAILED' }] }), 3);
  assert.equal(lib.exitCodeFor({ ...success, privacyAudit: { clean: false } }), 3);
  assert.equal(lib.exitCodeFor({ ...success, results: [{ ...success, failures: ['fixture'] }] }), 1);
  for (const throws of [true, false]) {
    const hdc = { tryShell: async command => {
      if (throws && command.endsWith('600')) throw Error('fixture');
      return { ok: !command.endsWith('600') };
    } };
    const wrapped = await lib.withStayAwake('fixture', async () => success, { hdc });
    assert.equal(wrapped.power.restored600, false);
    assert.equal(lib.finalStatus({ ...success, power: wrapped.power }), 'blocked-power');
    assert.equal(lib.exitCodeFor({ status: 'failed', power: wrapped.power }), 3);
  }
});

function moduleFixture(key) {
  const snapshot = { source: 'fixture', totalEntries: 0, supported: true, entries: [] };
  const controls = Object.values(lib.MUSE_DRAWERS).map(({ id }) => ({ id, stateChanged: true, status: 'settled' }));
  const launch = (app, mode) => lib.parseLaunch(`BundleName: ${app.bundle}\nAbilityName: ${app.ability}\nStartMode: ${mode}\nTotalTime: 110`, app.bundle, app.ability);
  const common = app => ({ app: app.id, bundle: app.bundle, status: 'completed', launch: launch(app, 'Cold'),
    faults: { before: snapshot, after: snapshot }, newFaultlogs: [] });
  if (key === 'museSettings') {
    const returns = ['settings-web-back-3', 'settings-web-back-2', 'settings-web-back-1', 'native-settings-back'];
    const ids = ['settings-web-level-1', 'settings-web-level-2', 'settings-web-level-3', ...returns.slice(0, 3),
      'native-settings-open', ...controls.flatMap(({ id }) => [`control-${id}-expand`, `control-${id}-collapse`]), 'native-settings-back', 'hub-close'];
    return { ...common(lib.APPS.muse), controls, settings: { webTrack: { levelsReached: 3, verifiedReturns: 3 },
      nativeTrack: { levelsReached: 2, hubClosed: true }, backChain: returns.map(transitionId => ({ transitionId, returnedToPreviousLevel: true })) },
      transitions: ids.map(id => ({ id, status: 'settled', visualFrameCount: 4, blankOrWhiteFlashFrames: 0,
        visualFrameSamples: lib.FRAME_TIMES.map((atMs, index) => ({ atMs, index, meanLuma: 110, lumaStd: 25,
          nearWhiteRatio: 0.2, nearBlackRatio: 0.1 })) })) };
  }
  const tabsVisited = ['多开账号', '代理网络', '高级代理'];
  return { activeSecondsPerApp: 30, apps: Object.values(lib.APPS).map(app => key === 'scrollStress' ? {
    ...common(app), stressValid: true, nativeCollectionValid: true, businessLoadValid: true, activeScrollMs: 30000,
    scrollActions: { flings: 36 }, pageState: 'scrollable-web', pidStart: '42', pidEnd: '42', processSurvived: true,
    businessEvidence: { sameSession: true, mixedContent: true, upDisplacement: true, downDisplacement: true, topReached: true, bottomReached: true },
    backgroundForeground: { roundTrips: 1, processSurvivedBackground: true, pidBefore: '42', pidAfter: '42', pidWhileBackground: '42', relaunch: launch(app, 'Hot') },
    memoryKb: { pid: 42, rssSamples: 3, rssStart: 123, rssEnd: 120, rssPeak: 130, rssDelta: -3 },
    frameMetrics: { medianFps: 60, frames: 1800, durationMs: 29990, p95FrameMs: 17, p99FrameMs: 18, maxFrameMs: 21, longFrameCountOver50ms: 0 }
  } : {
    ...common(app), controls, hub: { hubOpened: true, closed: true, tabsVisited, tabResults: tabsVisited.map(label => ({ label, status: 'verified' })) },
    diagnostics: { zeroPii: true, entriesVisible: 1, sanitizedCopyLinePresent: true, piiPatternsDetected: [] },
    accounts: { complete: true, operationGroups: [{ id: 'create', matched: '新建账号' }, { id: 'incognito', matched: '无痕浏览' },
      { id: 'general-settings', matched: '通用设置' }] }, nodeList: { expanded: true, toolbarComplete: true },
    advanced: { smartFilterOpened: true, segmentsPresent: ['链式代理', '智能筛选'] }
  }) };
}

test('offline orchestrator binds run, device, times and module identity; replay recomputes privacy and power', async context => {
  const output = fs.mkdtempSync(path.join(os.tmpdir(), 'audit-aggregate-'));
  const args = ['--target', 'private-fixture-device', '--output', output];
  const file = name => path.join(output, name);
  const read = name => JSON.parse(fs.readFileSync(file(name), 'utf8'));
  const write = (name, data) => fs.writeFileSync(file(name), JSON.stringify(data));
  const manifest = 'audit_bundle.json';
  const first = runner.MODULE_DEFINITIONS[0].output;
  let restore = true;
  context.mock.method(lib, 'createHdc', target => ({ target, tryShell: async command => {
    assert.match(command, /^power-shell /);
    return { ok: restore || !command.endsWith('600') };
  } }));
  context.mock.method(lib, 'getDeviceInfo', async hdc => ({ target: hdc.target }));
  context.mock.method(lib, 'detectLockState', async () => ({ locked: false }));
  for (const definition of runner.MODULE_DEFINITIONS) {
    const module = require('./' + definition.file);
    context.mock.method(module, 'run', async options => ({ module: module.id, target: options.target, status: 'completed',
      privacy: { screenshotsRetained: false, screenshotsTaken: false, rawTracesRetained: false, webSubtreeTextSerialized: false, rawLayoutsRetained: false,
        nativeLabelsWhitelistedOnly: true, webTextRecorded: false, diagnosticTextSerialized: false, destructiveActionsTaken: 0 },
      ...moduleFixture(definition.key) }));
  }
  try {
    await assert.rejects(runner.aggregateOnly(args), { code: 'RUN_MANIFEST_REQUIRED' });
    const baseline = await runner.liveRun(args);
    assert.equal(baseline.status, 'completed', JSON.stringify(baseline.privacyAudit));
    const replay = await runner.aggregateOnly(args);
    assert.equal(replay.status, 'completed');
    for (const name of fs.readdirSync(output)) assert.ok(!fs.readFileSync(file(name), 'utf8').includes(args[1]));
    const original = read(first);
    const saved = fs.readFileSync(file(manifest), 'utf8');
    const savedMarkdown = fs.readFileSync(file('audit_summary.md'), 'utf8');
    fs.unlinkSync(file(first));
    await assert.rejects(runner.aggregateOnly(args), { code: 'MODULE_REQUIRED' });
    assert.equal(fs.readFileSync(file(manifest), 'utf8'), saved);
    for (const diff of [{ runId: 'stale' }, { target: 'wrong-device' }, { module: '03_ui_sweep' }, { finishedAt: '2020-01-01T00:00:00.000Z' }, { runId: null }]) {
      write(first, { ...original, ...diff });
      await assert.rejects(runner.aggregateOnly(args), { code: 'MODULE_IDENTITY_MISMATCH' });
      assert.equal(fs.readFileSync(file(manifest), 'utf8'), saved);
      assert.equal(fs.readFileSync(file('audit_summary.md'), 'utf8'), savedMarkdown);
    }
    write(first, original);
    await assert.rejects(runner.aggregateOnly(['--target', 'wrong-device', '--output', output]), { code: 'RUN_IDENTITY_MISMATCH' });
    const stale = read(manifest);
    stale.modules.museSettings.startedAt = '2020-01-01T00:00:00.000Z';
    write(first, stale.modules.museSettings);
    write(manifest, stale);
    await assert.rejects(runner.aggregateOnly(args), { code: 'MODULE_TIME_MISMATCH' });
    fs.writeFileSync(file(manifest), saved);
    write(first, original);
    for (const [index, mutate, expected = 2] of [
      [0, item => { item.transitions[0].visualFrameSamples = [{}, {}, {}, {}]; }],
      [0, item => { item.transitions[0].visualFrameSamples.forEach((sample, index) => { sample.atMs = index; }); }],
      [0, item => { Object.assign(item.transitions[0].visualFrameSamples[1], { meanLuma: 0, lumaStd: 0, nearWhiteRatio: 0, nearBlackRatio: 0 }); }],
      [0, item => { item.settings.backChain[1].returnedToPreviousLevel = false; }],
      [0, item => { item.transitions.pop(); }],
      [0, item => { item.launch.commandOk = false; }],
      [1, item => { delete item.apps[0].businessEvidence.topReached; }],
      [1, item => { item.apps[1].backgroundForeground.relaunch.status = 'launch_failed'; }],
      [1, item => { item.apps[0].backgroundForeground.relaunch.bundle = 'other'; }],
      [1, item => { item.apps[2].faults.before.supported = false; }],
      [1, item => { item.apps[1].memoryKb = {}; }],
      [1, item => { item.privacy = {}; }, 3],
      [2, item => { item.apps[0].accounts.operationGroups.pop(); }],
      [2, item => { item.apps[0].launch.errorCode = 10106102; }],
      [2, item => { item.apps[0].diagnostics.entriesVisible = 0; }],
      [2, item => { item.apps[0].diagnostics.zeroPii = false; }, 1],
      [2, item => { item.privacy.destructiveActionsTaken = 1; }, 3],
      [2, item => { item.apps[2].controls[0].stateChanged = false; }],
      [2, item => { item.apps[1].errorCode = 'REMOTE_FRAME_CLEANUP_FAILED'; }, 3]
    ]) {
      const name = runner.MODULE_DEFINITIONS[index].output;
      const pristine = read(name);
      const changed = structuredClone(pristine);
      mutate(changed);
      write(name, changed);
      const report = await runner.aggregateOnly(args);
      assert.equal(lib.exitCodeFor(report), expected, String(mutate));
      assert.equal(read(manifest).status, report.status);
      assert.ok(fs.readFileSync(file('audit_summary.md'), 'utf8').includes(`Overall status: **${report.status}**`));
      write(name, pristine);
    }
    assert.equal((await runner.aggregateOnly(args)).status, 'completed');
    write(manifest, { ...read(manifest), errorCode: 'HDC_TIMEOUT' });
    for (let attempt = 0; attempt < 2; attempt++) assert.equal(lib.exitCodeFor(await runner.aggregateOnly(args)), 1);
    fs.writeFileSync(file(manifest), saved);
    write(first, { ...original, privacy: { screenshotsRetained: true } });
    const retained = await runner.aggregateOnly(args);
    assert.equal(retained.status, 'blocked-privacy');
    assert.equal(retained.privacyAudit.screenshotsRetained, true);
    assert.equal(retained.privacyAudit.clean, false);
    write(first, original);
    fs.mkdirSync(file('.frames'));
    fs.writeFileSync(file('.frames/test.jpeg'), 'fixture');
    assert.equal((await runner.aggregateOnly(args)).privacyAudit.screenshotsRetained, true);
    fs.unlinkSync(file('.frames/test.jpeg'));
    fs.rmdirSync(file('.frames'));
    fs.mkdirSync(file('unexpected'));
    fs.writeFileSync(file('unexpected/layout.json'), '{}');
    assert.equal((await runner.aggregateOnly(args)).status, 'blocked-privacy');
    fs.unlinkSync(file('unexpected/layout.json'));
    fs.rmdirSync(file('unexpected'));
    restore = false;
    const failed = await runner.liveRun(args);
    assert.notEqual(failed.target, baseline.target);
    assert.equal(failed.status, 'blocked-power');
    assert.equal((await runner.aggregateOnly(args)).status, 'blocked-power');
    assert.match(fs.readFileSync(file('audit_summary.md'), 'utf8'), /Overall status: \*\*blocked-power/);
    const cli = spawnSync(process.execPath, [require.resolve('./run_all_audits.cjs'), '--aggregate-only', ...args],
      { encoding: 'utf8', windowsHide: true, env: { PATH: '' } });
    assert.equal(cli.status, 3, cli.stderr);
  } finally {
    for (const name of [...runner.MODULE_DEFINITIONS.map(item => item.output), manifest, 'audit_summary.md']) fs.rmSync(file(name), { force: true });
    fs.rmdirSync(output);
  }
});
