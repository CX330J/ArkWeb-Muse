const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { publishCheckpoint, parseFrameTrace, summarize, configuration, validateResume, boundsCenter, findCapsule, writeReports, structuredFault, runtimeAlias, main } = require('./arkweb-stress.cjs');
const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'arkweb-stress-test-'));
let tests = 0;
async function test(name, run) { await run(); tests++; console.log('PASS ' + name); }
function traceLine(stamp, pid, name = 'H:NativeWindowFlushBuffer') {
  return ' render-12 ( ' + pid + ') [000] .... ' + stamp.toFixed(6) + ': tracing_mark_write: B|' + pid + '|' + name;
}
(async () => {
  await test('fault records keep verified identity and numeric fields without raw free text or device identifiers', () => {
    const record = structuredFault({ id: 'muse', bundle: 'com.example.muse' }, 'fault-name-with-private-id',
      'Timestamp: 2026-12-25T12:00:00Z\nVersionCode: 12\nModule name: private.module\nReason: private reason\nPid: 44\nForeground: true\nProcess life time: 99 ms');
    assert.deepEqual(record, {
      app: 'muse', bundle: 'com.example.muse', category: 'unknown', fault: 'fault-235801d9875d0c8a', timestampPresent: true,
      versionCode: 12, pid: 44, foreground: 'true', processLifetimeMs: 99, reasonPresent: true, modulePresent: true
    });
    assert.equal(JSON.stringify(record).includes('private.module'), false);
    assert.equal(JSON.stringify(record).includes('private reason'), false);
    const alias = () => runtimeAlias('fake-device', require('node:crypto').randomUUID());
    assert.notEqual(alias(), alias());
  });
  await test('trace selects one main process and motion range without counting VSync or renderers', async () => {
    const file = path.join(directory, 'trace.txt');
    fs.writeFileSync(file, [traceLine(1, '42'), traceLine(2, '42'), traceLine(2, '42'), traceLine(2.016, '42'), traceLine(2.066, '42'),
      traceLine(2.008, '142'), traceLine(2.03, '777'), traceLine(2.04, '42', 'H:OnVSync'), traceLine(4, '42'),
      traceLine(2.03, '42', 'H:NativeWindowFlushBufferOther'), traceLine(2.01, '42', 'H:other H:NativeWindowFlushBuffer'),
      traceLine(2.05, '42') + '.extra', traceLine(2.06, '42') + '-fake'].join('\n'));
    const result = await parseFrameTrace(file, '42', { start: 2, end: 3 });
    assert.equal(result.frames, 3);
    assert.deepEqual(result.intervalsMs, [16, 50]);
    assert.ok(Math.abs(result.fps - 30.30303) < .001);
    assert.equal(result.over33Ms, 1);
    assert.equal(result.over66Ms, 0);
    assert.match(result.source, /not display FPS/);
    fs.writeFileSync(file, [traceLine(1, '42'), traceLine(1.000999, '42')].join('\n'));
    const short = await parseFrameTrace(file, '42');
    assert.equal(short.fps, null);
    assert.equal(short.available, false);
    await assert.rejects(parseFrameTrace(file, ''), /Invalid frame/);
  });
  await test('large captures retain long-frame counts without spreading arrays onto the stack', () => {
    const intervalsMs = Array(150000).fill(16);
    intervalsMs.push(null, 0, NaN, 50, 51, 90);
    const summary = summarize([{ frames: { available: true, intervalsMs } }]);
    assert.equal(summary.frameSamples, 150003);
    assert.equal(summary.longestFrameIntervalMs, 90);
    assert.equal(summary.longFrameCountOver50ms, 2);
    assert.equal(summary.p99FrameIntervalMs, 16);
    assert.equal(summarize([]).longFrameCountOver50ms, null);
  });
  await test('missing frame, RSS and renderer measurements remain unavailable', async () => {
    const file = path.join(directory, 'empty.trace'); fs.writeFileSync(file, '');
    const frames = await parseFrameTrace(file, '42');
    assert.equal(frames.available, false); assert.equal(frames.fps, null); assert.equal(frames.over33Ms, null);
    const summary = summarize([{ frames, rssKb: null, renderExits: null }]);
    assert.equal(summary.medianAppBufferFps, null); assert.equal(summary.peakRssKb, null); assert.equal(summary.renderExits, null);
    assert.equal(summarize([]).renderExits, null);
    const complete = summarize([{ frames: { fps: 60, intervalsMs: [16, 50], available: true }, rssKb: 100, renderExits: 0, unexpectedRestart: true },
      { frames: { fps: 30, intervalsMs: [66], available: true }, rssKb: 120, renderExits: 1 }]);
    assert.equal(complete.unexpectedRestarts, 1); assert.equal(complete.renderExits, 1); assert.equal(complete.peakRssKb, 120);
    assert.equal(complete.over33MsRate, 2 / 3);
  });
  await test('capsule selector uses current accessiblity labels and ignores offscreen or disabled nodes', () => {
    const collapsed = { description: '控制悬浮条，当前 M2，直连，点击展开', bounds: '[1120,1400][1240,1530]' };
    const expanded = { text: '控制悬浮条已展开，当前 M2，再次点击打开控制中枢', bounds: '[720,1400][1240,1530]' };
    assert.equal(findCapsule([{ text: 'Muse', bounds: '[0,0][0,0]' }, collapsed]), collapsed);
    assert.equal(findCapsule([expanded]), expanded);
    const simulatorGlyph = { text: 'M2', bounds: '[1154,1467][1245,1558]' };
    assert.equal(findCapsule([simulatorGlyph]), simulatorGlyph);
    assert.equal(findCapsule([{ ...collapsed, visible: 'false' }]), undefined);
    assert.equal(findCapsule([{ ...collapsed, visible: false }]), undefined);
    assert.equal(findCapsule([{ ...collapsed, enabled: 'false' }]), undefined);
    assert.deepEqual(boundsCenter(expanded), [980, 1465]);
    assert.equal(boundsCenter({ bounds: '[0,0][0,0]' }), null);
  });
  await test('configuration rejects invalid budgets and resume preserves the exact workload', () => {
    const config = configuration(['--device', 'test', '--apps', 'gemini,muse', '--reference-minutes', '1']);
    assert.deepEqual(config.apps, ['gemini', 'muse']); assert.equal(config.referenceMinutes, 1);
    assert.equal(configuration(['--device', 'test']).referenceMinutes, 0);
    for (const args of [[], ['--device', 'test', '--minutes', 'Infinity'], ['--device', 'test', '--rounds', '1.5'],
      ['--device', 'test', '--trace-every', '0'], ['--device', 'test', '--apps', 'muse,muse']]) assert.throws(() => configuration(args));
    const runId = require('node:crypto').randomUUID();
    const state = { schema: 3, runId, ...config, device: runtimeAlias(config.device, runId), manifestHash: 'hash' }; validateResume(state, config, 'hash');
    assert.throws(() => validateResume(state, { ...config, device: 'other' }, 'hash'), /device/);
    assert.throws(() => validateResume(state, { ...config, traceEvery: 2 }, 'hash'), /Resume parameter/);
    assert.throws(() => validateResume(state, { ...config, apps: ['muse', 'gemini'] }, 'hash'), /workload changed/);
    assert.throws(() => validateResume({ ...state, schema: 1 }, config, 'hash'), /schema/);
  });
  await test('brief sharing locks retry without losing the prior checkpoint, persistent errors surface', async () => {
    const file = path.join(directory, 'sharing.json');
    const read = () => JSON.parse(fs.readFileSync(file, 'utf8')).cycle;
    await publishCheckpoint(file, {cycle: 1});
    const waits = [];
    const pause = async ms => { assert.equal(read(), 1); waits.push(ms); };
    const fail = code => Object.assign(Error('synthetic file error'), {code});
    let n = 0;
    await publishCheckpoint(file, {cycle: 2}, (temp, target) => {
      assert.equal(read(), 1);
      if (++n < 4) throw fail(['EPERM','EBUSY','EACCES'][n-1]);
      fs.renameSync(temp, target);
    }, pause);
    assert.equal(read(), 2);
    assert.deepEqual(waits,[15,40,90]);
    for (const reason of ['EPERM','ENOSPC']) {
      let attempts = 0, delay = 0;
      await assert.rejects(publishCheckpoint(file, {cycle: 3}, () => {
        attempts++; throw fail(reason);
      }, async ms => { delay += ms; }), {code:reason});
      assert.equal(attempts, reason === 'EPERM' ? 5 : 1);
      assert.equal(delay, reason === 'EPERM' ? 325 : 0);
      assert.equal(read(), 2);
    }
    await publishCheckpoint(file, {cycle: 4});
    assert.equal(read(), 4);
  });
  await test('resume rejects private checkpoint fields before commands or publication', async () => {
    const folder = path.join(directory, 'unsafe-resume');
    const manifest = path.join(directory, 'private-fixture.json');
    const apps = [{ id: 'healthy', bundle: 'test.healthy', ability: 'EntryAbility', repo: '.' }];
    fs.mkdirSync(folder);
    fs.writeFileSync(manifest, JSON.stringify({ apps }));
    const args = ['--apps', 'healthy', '--device', 'private-device', '--manifest', manifest, '--resume', folder];
    const config = configuration(args);
    const crypto = require('node:crypto');
    const runId = crypto.randomUUID();
    const manifestHash = crypto.createHash('sha256').update(JSON.stringify(apps)).digest('hex');
    const state = { ...config, schema: 3, runId, device: runtimeAlias(config.device, runId), manifestHash,
      cleanup: { failures: [] }, environment: { system: 'HarmonyOS-6.0.0.123' }, results: [], events: [] };
    validateResume(state, config, manifestHash);
    let attempts = 0;
    const eventPayloads = [{ rawHeader: 'fixture' }, { accountName: 'fixture' }, { detail: 'test@example.org' },
      { fault: 'jscrash-test.healthy-private-marker.log' }, { source: 'private-device' }, { '203.0.113.7': 5 },
      { description: 'fixture' }, { reason: 'fixture' }, { commit: 'f'.repeat(40) }, { code: ['COMMAND_ERROR'] }];
    const result = { app: 'healthy', bundle: 'test.healthy', samples: [], failures: [] };
    for (const payload of [...eventPayloads.map(entry => ({ events: [entry] })),
      { environment: { notes: 'fixture' } }, { cleanup: { failures: [], path: 'fixture' } },
      { results: [{ ...result, failures: ['jscrash-test.healthy-private-marker.log'] }] },
      { results: [{ ...result, build: { commit: 'fixture' } }] },
      { results: [{ ...result, samples: [{ hitches: { fixture: 1 } }] }] },
      { results: [{ ...result, samples: [{ frames: { intervalsMs: [16, 'fixture'] } }] }] },
      { results: [{ ...result, samples: [{ screenshot: 'fixture.png' }] }] },
      { results: [{ ...result, launches: [{ ability: 'fixture' }] }] },
      { results: [{ ...result, samples: [{ relaunch: { bundle: 'fixture' } }] }] }]) {
      const text = JSON.stringify({ ...state, ...payload });
      const checkpoint = path.join(folder, 'checkpoint.json');
      fs.writeFileSync(checkpoint, text);
      await assert.rejects(main(args, { execute: async () => { attempts++; throw Error(); } }), /Unsafe checkpoint content/);
      assert.equal(fs.readFileSync(checkpoint, 'utf8'), text);
      assert.deepEqual(fs.readdirSync(folder), ['checkpoint.json']);
    }
    assert.equal(attempts, 0);
    const retainedState = { ...state, results: [{ ...result,
      screenshot: 'healthy-acceptance-failure-12345678-1234-1234-1234-123456789abc.png' }] };
    assert.doesNotThrow(() => validateResume(retainedState, config, manifestHash,
      [{ id: 'healthy', bundle: 'test.healthy', ability: 'EntryAbility' }]));
    assert.equal(attempts, 0);
    const missing = path.join(directory, 'missing-resume');
    await assert.rejects(main([...args.slice(0, -1), missing], { execute: async () => { attempts++; } }), /does not exist/);
    assert.equal(fs.existsSync(missing), false);
    assert.equal(attempts, 0);
  });
  await test('mocked serial run continues after missing app and launch failure, tracks recovery and relative HDC transfers', async () => {
    const output = path.join(directory, 'run');
    const manifest = path.join(directory, 'apps.json');
    fs.writeFileSync(manifest, JSON.stringify({ apps: [
      { id: 'missing', bundle: 'test.missing', ability: 'EntryAbility', repo: '.', window: 'a' },
      { id: 'healthy', bundle: 'test.healthy', ability: 'EntryAbility', repo: '.', window: 'b' },
      { id: 'rejected', bundle: 'test.rejected', ability: 'EntryAbility', repo: '.', window: 'c' }
    ] }));
    let clock = 1000000, pidReads = 0, layoutReads = 0; const calls = [];
    let activeOutput = output;
    let scenario = '';
    let lists = 0;
    const mock = async (program, args, options) => {
      calls.push({ program, args, options }); clock += 200;
      if (args[2] === 'file') {
        assert.equal(args[3], 'recv'); assert.equal(path.basename(args[5]), args[5]); assert.equal(options.cwd, activeOutput);
        fs.writeFileSync(path.join(options.cwd, args[5]), args[5].endsWith('.trace') ?
          [traceLine((clock - 1100) / 1000, '201'), traceLine((clock - 1084) / 1000, '201')].join('\n') : 'fixture');
        return { stdout: 'FileTransfer finish' };
      }
      const command = args[3];
      if (command.startsWith('ls ')) return { stdout: ++lists === 3 && scenario === 'missing-list' ? '' : 'ARKWEB_LIST_OK' };
      if (command.startsWith('bm dump')) return { stdout: command.includes('missing') ? 'error: bundle not found' : '{"versionCode":123}' };
      if (command.startsWith('aa start') && command.includes('rejected')) return { stdout: 'error: start ability rejected' };
      if (command.startsWith('aa start')) {
        assert.match(command, / -W$/);
        if (scenario === 'ack') return { stdout: 'start ability successfully.' };
        if (scenario === 'lock') return { stdout: 'Error Code: 10106102' };
        const hot = calls.at(-2)?.args[3] === 'uitest uiInput keyEvent Home';
        return { stdout: 'StartMode: ' + (hot ? 'Hot' : 'Cold') + '\nBundleName: test.healthy\nAbilityName: EntryAbility\nTotalTime: ' + (hot ? 88 : 453) + '\nWaitTime: 987' };
      }
      if (command.startsWith('pidof')) return { stdout: (++pidReads === 1 ? '200' : '201') };
      if (command === 'uname -m') return { stdout: 'x86_64' };
      if (command.startsWith('cat /proc/') && command.endsWith('/status')) return { stdout: 'VmRSS: 4242 kB' };
      if (command === 'cat /proc/uptime') return { stdout: clock / 1000 + ' 0' };
      if (command.startsWith('hitrace --trace_begin')) return { stdout: 'OpenRecording done' };
      if (command.startsWith('hitrace --trace_finish')) return { stdout: '2025/06/04 16:24:52 trace read done, output: ' + command.split(' ').at(-1) + '\n2025/06/04 16:24:52 Trace Closed.' };
      if (command.startsWith('cat /data/local/tmp/arkweb-stress-layout')) {
        if (calls.at(-3)?.args[3]?.endsWith('/status') || calls.at(-3)?.args[3]?.endsWith('keyEvent Back')) {
          return { stdout: JSON.stringify({ attributes: { bounds: '[0,0][1200,2600]' }, children: [{
            attributes: { type: 'Web', bounds: '[0,100][1200,2500]', scrollable: true },
            children: [200, 800].map(top => ({ attributes: { text: 'fixture', bounds: '[0,' + top + '][100,1000]' } }))
          }] }) };
        }
        layoutReads++;
        const nodes = layoutReads % 4 === 1 ? [{ description: '控制悬浮条，当前 M2，点击展开', bounds: '[1100,1400][1240,1530]' }] :
          layoutReads % 4 === 2 ? [{ description: '控制悬浮条已展开，再次点击打开控制中枢', bounds: '[720,1400][1240,1530]' }] :
          layoutReads % 4 === 3 && scenario !== 'stale-panel' ? [{ text: '代理网络', bounds: '[400,500][600,600]' }] :
          [{ text: '代理网络', bounds: '[400,500][600,600]' }, { text: '代理状态 直连', bounds: '[100,100][400,200]' }];
        return { stdout: JSON.stringify({ children: nodes.map(attributes => ({ attributes })) }) };
      }
      return { stdout: 'OK' };
    };
    const args = ['--device', 'fake', '--minutes', '1', '--apps', 'missing,healthy,rejected', '--manifest', manifest, '--output', output];
    const state = await main(args, { execute: mock, now: () => clock, wait: async ms => { clock += ms; } });
    assert.equal(state.results.length, 3);
    assert.equal(state.results[0].status, 'failed'); assert.equal(state.results[0].failures[0], 'APP_NOT_INSTALLED');
    assert.equal(state.results[1].status, 'completed-with-failures', JSON.stringify(state.results[1].failures)); assert.equal(state.results[1].summary.unexpectedRestarts, 1);
    assert.ok(state.results[1].elapsedMs >= 60000);
    assert.ok(state.results[1].elapsedMs < 75000);
    assert.equal(state.results[1].summary.renderExits, null);
    assert.equal(state.results[1].launches[0].totalTimeMs, 453);
    assert.equal(state.results[1].summary.medianHotTotalMs, 88);
    assert.equal(state.results[1].summary.peakRssKb, 4242);
    assert.ok(calls.some(call => call.args[3] === 'uitest uiInput swipe 600 1780 600 820 900'));
    assert.equal(state.results[2].status, 'failed'); assert.equal(state.results[2].failures[0], 'LAUNCH_REJECTED');
    assert.equal(state.events.filter(event => event.type === 'intentional-cold-start').length, 2);
    assert.ok(state.events.some(event => event.type === 'scenario-complete' && event.scenario === 'capsule-proxy-panel'));
    const clicks = calls.filter(call => call.args[3]?.startsWith('uitest uiInput click')).map(call => call.args[3]);
    assert.ok(clicks.includes('uitest uiInput click 1170 1465')); assert.ok(clicks.includes('uitest uiInput click 980 1465'));
    assert.ok(fs.existsSync(path.join(output, 'summary.csv'))); assert.ok(fs.existsSync(path.join(output, 'report.html')));
    assert.equal(state.results[0].screenshot, undefined);
    assert.equal(calls.some(call => call.args[3]?.includes('screenCap')), false);
    assert.equal(fs.readdirSync(output).some(name => /\.(trace|png)$/.test(name)), false);
    for (const call of calls.filter(call => /^(uitest dumpLayout|hitrace --trace_finish)/.test(call.args[3]))) {
      assert.ok(calls.some(cleanup => cleanup.args[3] === 'rm -f ' + call.args[3].split(' ').at(-1)));
    }
    const resumeArgs = [...args.filter((value, index) => args[index - 1] !== '--output' && value !== '--output'), '--resume', output];
    const resumed = await main(resumeArgs, { execute: mock, now: () => clock, wait: async ms => { clock += ms; } });
    assert.equal(resumed.results.length, 3);
    assert.equal(resumed.events.filter(event => event.type === 'intentional-cold-start').length, 2, 'completed phases must not rerun');
    await assert.rejects(main(args, { execute: mock }), /already contains a checkpoint/);
    const partial = JSON.parse(fs.readFileSync(path.join(output, 'checkpoint.json'), 'utf8'));
    const work = partial.results[1];
    work.complete = false; work.status = 'running'; work.elapsedMs = 30000;
    work.samples = work.samples.slice(0, 3); work.failures = []; partial.finishedAt = null;
    fs.writeFileSync(path.join(output, 'checkpoint.json'), JSON.stringify(partial));
    const signal = { aborted: false };
    const interrupted = await main(resumeArgs, { execute: mock, now: () => clock, signal,
      wait: async ms => { clock += ms; if (ms === 5000) signal.aborted = true; } });
    assert.equal(interrupted.results[1].complete, false); assert.equal(interrupted.results[1].status, 'interrupted');
    assert.equal(interrupted.finishedAt, null);
    assert.ok(interrupted.results[1].elapsedMs > 30000 && interrupted.results[1].elapsedMs < 60000);
    const finished = await main(resumeArgs, { execute: mock, now: () => clock, wait: async ms => { clock += ms; } });
    assert.equal(finished.results[1].complete, true);
    assert.ok(finished.results[1].elapsedMs >= 60000 && finished.results[1].elapsedMs < 75000);
    assert.equal(finished.results[1].samples.filter(sample => sample.cycle === 4).length, 1, 'resume must continue the sample sequence');
    for (const [kind, expected] of [['complete', 'completed'], ['missing-list', 'completed-with-gaps'], ['stale-panel', 'completed-with-gaps'],
      ['ack', 'completed-with-failures'], ['lock', 'blocked_screen_locked'], ['abort', 'interrupted']]) {
      activeOutput = path.join(directory, 'serial-' + kind);
      scenario = kind;
      lists = 0;
      layoutReads = 0;
      calls.length = 0;
      const options = ['--device', 'fake', '--minutes', '1', '--apps', 'healthy', '--manifest', manifest];
      const dependencies = { execute: mock, now: () => clock, wait: async delay => { clock += delay; }, signal: { aborted: kind === 'abort' } };
      const report = await main([...options, '--output', activeOutput], dependencies);
      assert.equal(report.status, expected, kind);
      assert.ok(fs.readFileSync(path.join(activeOutput, 'report.html'), 'utf8').includes('Status: ' + expected));
      if (['ack', 'lock', 'abort'].includes(kind)) assert.ok(!calls.some(call => call.args[3]?.startsWith('uitest')));
      if (kind === 'complete') {
        const file = path.join(activeOutput, 'checkpoint.json');
        for (const breakReceipt of [phase => { phase.launches[0].commandOk = false; }, phase => { phase.samples[3].relaunch.waitTimeMs = -1; }]) {
          const changed = structuredClone(report);
          breakReceipt(changed.results[0]);
          const text = JSON.stringify(changed);
          fs.writeFileSync(file, text);
          const before = calls.length;
          await assert.rejects(main([...options, '--resume', activeOutput], dependencies), /Unsafe checkpoint content/);
          assert.equal(calls.length, before);
          assert.equal(fs.readFileSync(file, 'utf8'), text);
        }
        for (const change of [sample => { sample.rssKb = null; }, sample => { sample.frames = null; }, sample => { sample.faultsObserved = false; }]) {
          const altered = structuredClone(report);
          change(altered.results[0].samples[0]);
          fs.writeFileSync(file, JSON.stringify(altered));
          assert.equal((await main([...options, '--resume', activeOutput], dependencies)).status, 'completed-with-gaps');
        }
      }
    }
  });
  for (const kind of ['layout', 'trace', 'trace-session', 'trace-ambiguous', 'screenshot', 'all', 'none']) {
    await test('required cleanup and private fault injection: ' + kind, async () => {
      const output = path.join(directory, 'fault-' + kind);
      const manifest = path.join(directory, 'apps.json');
      const args = ['--manifest', manifest, '--apps', 'healthy', '--minutes', '0.1', '--device', 'private-device', '--keep-failure-screenshots'];
      let clock = 0;
      let lists = 0;
      const afterBlock = [];
      let blocked = false;
      const execute = async (program, values, options) => {
        const command = values[3];
        if (blocked && !command.startsWith('rm -f ')) afterBlock.push(values[2]);
        if (kind === 'trace-session' && command.includes('trace_finish')) {
          blocked = true;
          throw Error('stop failed');
        }
        if (command.includes('trace_finish')) {
          blocked = kind === 'trace-ambiguous';
          return { stdout: blocked ? 'close failed' : 'Trace Closed.' };
        }
        if (values[2] === 'file') {
          fs.writeFileSync(path.join(options.cwd, values[5]), 'fixture');
        }
        if (command.startsWith('rm -f ')) {
          const type = command.endsWith('.json') ? 'layout' : command.endsWith('.trace') ? 'trace' : 'screenshot';
          if (kind === 'all' || kind === type) {
            blocked = true;
            return { stdout: 'rm: operation not permitted' };
          }
        }
        if (command.startsWith('ls ')) return { stdout: lists++ ? 'jscrash-test.healthy-private-marker.log\nARKWEB_LIST_OK' : 'ARKWEB_LIST_OK' };
        if (command.startsWith('head ')) return { stdout: 'Reason: private-marker\nModule name: private-marker\nPid: 321\nVersionCode: 2private-marker' };
        if (command.startsWith('bm dump')) return { stdout: '{"versionCode":1}' };
        if (command.startsWith('aa start')) return { stdout: 'BundleName: test.healthy\nAbilityName: EntryAbility\nStartMode: Cold\nTotalTime: 200' };
        if (command.startsWith('pidof')) return { stdout: '321' };
        if (command.startsWith('hitrace --trace_begin')) return { stdout: 'OpenRecording done' };
        if (command.startsWith('cat /data/local/tmp/')) return { stdout: JSON.stringify({ attributes: { bounds: '[0,0][600,900]' }, children: [{
          attributes: { type: 'Web', scrollable: true, bounds: '[0,0][600,900]' },
          children: [1, 2].map(index => ({ attributes: { text: 'private-marker', bounds: `[0,${index}][50,50]` } }))
        }] }) };
        return { stdout: 'OK' };
      };
      const state = await main([...args, '--output', output], { execute, now: () => clock, wait: async delay => { clock += delay; } });
      const phase = state.results[0];
      if (kind !== 'none') {
        assert.equal(phase.status, 'blocked-cleanup');
        assert.deepEqual(afterBlock, []);
        assert.equal(state.status, 'blocked-cleanup');
        assert.match(fs.readFileSync(path.join(output, 'report.html'), 'utf8'), /Status: blocked-cleanup/);
        assert.equal(phase.complete, false);
        assert.equal(state.finishedAt, null);
        const label = kind === 'all' ? 'layout' : kind === 'trace-ambiguous' ? 'trace-session' : kind;
        assert.equal(state.cleanup.failures[0].label, label + '-cleanup');
        assert.ok(phase.failures.some(value => value.startsWith('REQUIRED_CLEANUP_FAILED:')));
        await assert.rejects(main([...args, '--resume', output], { execute }), /Unresolved cleanup/);
      } else {
        assert.equal(state.cleanup.complete, true);
        const fault = JSON.parse(fs.readFileSync(path.join(output, 'faults.txt'), 'utf8'));
        assert.equal(fault.category, 'jscrash');
        assert.equal(fault.pid, 321);
        assert.equal(fault.versionCode, null);
      }
      for (const file of fs.readdirSync(output)) {
        assert.ok(!file.endsWith('.trace'));
        assert.doesNotMatch(fs.readFileSync(path.join(output, file), 'utf8'), /private-(device|marker)/);
      }
      await assert.rejects(main([...args.map(value => value === 'private-device' ? 'other-device' : value), '--resume', output], { execute }), /device/);
    });
  }
  await test('report displays metric bounds and escapes values', () => {
    const state = { results: [{ app: '<example>', phase: 'reference', round: 1, status: 'completed', elapsedMs: 1000, budgetMs: 1000, samples: [], failures: [] }] };
    writeReports(directory, state); const html = fs.readFileSync(path.join(directory, 'report.html'), 'utf8');
    assert.ok(html.includes('&lt;example&gt;')); assert.ok(html.includes('not a historical performance baseline'));
    assert.ok(html.includes('not display or renderer FPS')); assert.ok(html.includes('unavailable'));
  });
  console.log('ArkWeb stress: ' + tests + ' tests passed; no device commands executed.');
})().catch(error => { console.error(error.stack); process.exitCode = 1; }).finally(() => fs.rmSync(directory, { recursive: true, force: true }));
