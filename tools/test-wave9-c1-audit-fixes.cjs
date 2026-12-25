'use strict';
// Execute the real ArkTS modules with deterministic OS/native boundaries.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const harnessFile = path.join(__dirname, 'test-network-handoff.cjs');
const harnessSource = fs.readFileSync(harnessFile, 'utf8');
const boundary = harnessSource.indexOf('(async () => {');
assert.ok(boundary >= 0);
const harness = new Module(harnessFile, module);
harness.filename = harnessFile;
harness.paths = Module._nodeModulePaths(__dirname);
harness._compile(harnessSource.slice(0, boundary) +
  '\nmodule.exports = { root, managerFixture, ProxyMode, ProxyRuntimeState, NetworkWatcher, timers };', harnessFile);
const { root, managerFixture, ProxyMode, ProxyRuntimeState, NetworkWatcher, timers } = harness.exports;
const core = name => require(path.join(root, 'proxy/core/' + name + '.ets'));
const { HandoffProofDeadline } = core('HandoffProofDeadline');
const { ProxyProbeScheduler, ProbePriority } = core('ProxyProbeScheduler');
const { isRecoverableStartupFailure } = core('ProxyRecoveryPolicy');
const { MihomoCore } = core('MihomoCore');
const { ProxyManagerImpl } = core('ProxyManager');

function deferred() {
  let resolve;
  const promise = new Promise(yes => { resolve = yes; });
  return { promise, resolve };
}
async function flush() { for (let i = 0; i < 30; i++) await Promise.resolve(); }
function installClock() {
  const previousNow = Date.now, previousSet = global.setTimeout, previousClear = global.clearTimeout;
  const jobs = new Map();
  let now = 1000000, sequence = 0;
  Date.now = () => now;
  global.setTimeout = (callback, delay) => {
    const id = ++sequence;
    jobs.set(id, { at: now + Math.max(0, delay), callback });
    return id;
  };
  global.clearTimeout = id => jobs.delete(id);
  return {
    jobs, now: () => now,
    async complete(task) {
      let settled = false, value, failure;
      task.then(result => { value = result; settled = true; }, error => { failure = error; settled = true; });
      for (let step = 0; step < 2000 && !settled; step++) {
        await flush();
        if (settled) break;
        const next = [...jobs].sort((left, right) => left[1].at - right[1].at)[0];
        assert.ok(next, 'bounded task must have a timer');
        jobs.delete(next[0]);
        now = next[1].at;
        next[1].callback();
      }
      assert.ok(settled, 'operation exceeded the bounded timer count');
      if (failure) throw failure;
      return value;
    },
    restore() { Date.now = previousNow; global.setTimeout = previousSet; global.clearTimeout = previousClear; }
  };
}
let passed = 0;
async function test(name, body) {
  NetworkWatcher.stop();
  timers.clear();
  await body();
  passed++;
  console.log('PASS ' + name);
}

(async () => {
  await test('P2: cancelAll immediately admits a new round; stale finally preserves its owner', async () => {
    const scheduler = new ProxyProbeScheduler();
    const oldProbe = deferred();
    const nextProbe = deferred();
    const options = {
      generation: 1, networkEpoch: 1, priority: ProbePriority.AUTO_SELECT,
      deadlineAt: Date.now() + 15000, probeTimeoutMs: 3000, chained: true,
      url: 'https://fixture.invalid', current: () => true, probe: () => oldProbe.promise
    };
    const old = scheduler.runRound(['old'], options);
    scheduler.cancelAll();
    assert.equal(scheduler.activeRound, null);
    let calls = 0;
    const next = scheduler.runRound(['next'], { ...options, networkEpoch: 2,
      probe: () => { calls++; return nextProbe.promise; } });
    const owner = scheduler.activeRound;
    assert.equal(calls, 1, 'same-priority handoff must start before old promise microtasks settle');
    await old;
    await flush();
    assert.equal(scheduler.activeRound, owner, 'old finally must not clear the new round');
    oldProbe.resolve(1);
    nextProbe.resolve(25);
    assert.deepEqual((await next).map(row => row.name), ['next']);
  });

  await test('P2: finish records hard/reserve wall expiry without a live timer', () => {
    const previousNow = Date.now;
    let now = 1000;
    Date.now = () => now;
    try {
      for (const reserve of [false, true]) {
        now = 1000;
        const deadline = new HandoffProofDeadline(now, 500, 2000);
        if (reserve) deadline.markReserveReady();
        const cancel = () => assert.fail('finish must not invoke detached cancellation');
        deadline.attach(cancel);
        deadline.detach(cancel);
        now += reserve ? 500 : 2000;
        deadline.finish();
        assert.equal(deadline.isExpired(), true, 'boundary equality counts as expired');
        deadline.finish();
        assert.equal(deadline.isExpired(), true);
      }
      now = 1000;
      const early = new HandoffProofDeadline(now, 500, 2000);
      early.finish();
      assert.equal(early.isExpired(), false, 'finish before the wall deadline is not expired');
      now += 3000;
      early.finish();
      assert.equal(early.isExpired(), true, 'a repeated late finish also records the wall deadline');
    } finally { Date.now = previousNow; }
  });

  await test('P2: manager recovery uses the shared typed policy', async () => {
    const manager = await managerFixture();
    for (const message of ['', 'exit verification failed', 'handoff startup failed',
      'listen tcp: bind: address already in use', 'start canceled by stop',
      'invalid yaml config', 'unrecognized failure']) {
      assert.equal(manager.isRecoverableHandoffError(message), isRecoverableStartupFailure(message), message);
    }
    assert.equal(manager.isRecoverableHandoffError('exit verification failed'), true);
    assert.equal(manager.isRecoverableHandoffError('invalid yaml config'), false);
  });

  await test('P1-3: both manager history readers prefer exact-network samples over newer cross-network hints', async () => {
    const manager = await managerFixture();
    const node = { name: 'A', type: 'trojan', server: 'a.invalid', port: 443,
      airport: 'fixture', lines: ['type: trojan'] };
    const now = Date.now();
    manager.mode = manager.snapshot.mode = ProxyMode.STANDARD;
    manager.getLoadedNodes = () => [node];
    manager.getCurrentNetwork = () => ({ networkKey: 'cellular:current' });
    manager.poolTopologyFingerprint = () => 'topology';
    manager.validatedPool.record(node, 'A', 900, 'cellular:current', 'standard', 'topology', now - 100);
    manager.validatedPool.record(node, 'A', 10, 'wifi:previous', 'standard', 'topology', now - 1);
    const original = manager.validatedPool.orderingSamples.bind(manager.validatedPool);
    let reads = 0;
    manager.validatedPool.orderingSamples = (...args) => {
      reads++;
      assert.equal(args[4], 'cellular:current');
      const result = original(...args);
      assert.equal(result.get('A'), 900, 'exact sample wins even over a faster, newer cross-network hint');
      return result;
    };
    manager.orderScreenedFirst(['unknown', 'A']);
    assert.equal(manager.historicalProbeCosts(ProxyMode.STANDARD).get('A'),
      manager.stickyHealth.liveRouteCost('A', 900));
    assert.equal(reads, 2);
    assert.equal(manager.measuredDelays.has('A'), false, 'history must remain a hint, not live proof');
  });

  await test('P1-1: exhausted primary chained wave leaves executable fallback probes and independent proof', async () => {
    const manager = await managerFixture();
    const clock = installClock();
    try {
      const { formatLandingChainName } = require(path.join(root, 'proxy/chain/ChainModel.ets'));
      const { PRIMARY_PROBE_URL, FALLBACK_PROBE_URL } = core('ProxyConstants');
      const names = Array.from({ length: 6 }, (_, index) => formatLandingChainName('fixture', 'JP-' + index));
      manager.snapshot.activeNode = '';
      manager.snapshot.verifiedExitReady = false;
      manager.snapshot.networkTransitionPending = true;
      manager.autoSwitchEnabled = true;
      manager.bootVerificationDeadlineAt = clock.now() + 100;
      manager.buildAutoSelectPlan = async () => ({ candidates: names, targetGroup: 'fixture-group' });
      manager.routeCurrent = () => true;
      manager.poolProbeContext = () => 'fixture-context';
      manager.persistStickyState = manager.persistValidatedPool = manager.schedulePendingLifecycleDrain = () => {};
      manager.fillAttributionAsync = async () => {};
      manager.publish = () => {};
      const calls = [];
      manager.control = (endpoint, _method, _body, _silent, _timeout, pending) => {
        const parsed = new URL('http://localhost' + endpoint);
        const url = parsed.searchParams.get('url');
        const budget = Number(parsed.searchParams.get('timeout'));
        calls.push({ url, budget, at: clock.now() });
        if (url === PRIMARY_PROBE_URL) {
          return new Promise(resolve => {
            pending.add(() => resolve({ ok: false, body: '', error: 'probe canceled' }));
          });
        }
        assert.equal(url, FALLBACK_PROBE_URL);
        assert.ok(budget >= 1500, 'real /delay request must pass the chained minimum budget');
        return Promise.resolve({ ok: true, body: '{"delay":90}' });
      };
      let proofs = 0;
      manager.selectVerifiedRoute = async (...args) => {
        proofs++;
        assert.ok(args[6].remainingMs() > 0, 'fallback must retain the independent route proof budget');
        return 80;
      };
      assert.equal(await clock.complete(manager.runAutoSelectInternal(true, manager.lifecycleGeneration)), true);
      assert.ok(calls.some(call => call.url === PRIMARY_PROBE_URL));
      assert.ok(calls.some(call => call.url === FALLBACK_PROBE_URL), 'fallback must send network probes');
      assert.equal(proofs, 1);
    } finally { clock.restore(); }
  });

  await test('P1-2: stale standby start/readiness/chain reads stop only their orphan; replacement owners survive', async () => {
    const originalStart = ProxyManagerImpl.startKernelBounded;
    const originalStatus = MihomoCore.statusAsync, originalStop = MihomoCore.stopAsync;
    const originalCancel = MihomoCore.cancelStart;
    try {
      for (const phase of ['start', 'ready', 'chains']) {
        for (const replacement of ['none', 'active', 'standby', 'same-lifecycle-start']) {
          const manager = await managerFixture();
          const blocked = deferred();
          let stops = 0, cancels = 0, reached = false;
          const snap = { mode: phase === 'chains' ? ProxyMode.CHAINED : ProxyMode.STANDARD,
            chainAdvanced: { enabled: phase === 'chains' } };
          manager.state = manager.snapshot.state = ProxyRuntimeState.IDLE;
          manager.mode = manager.snapshot.mode = snap.mode;
          manager.snapshot.networkTransitionPending = false;
          manager.snapshot.verifiedExitReady = false;
          manager.busy = false;
          manager.settings = { getCached: () => snap };
          manager.subs = {
            getActiveLoadedNodes: () => [{ name: 'active', airport: 'fixture' }],
            getEnabledLoadedNodes: () => [{ name: 'enabled', airport: 'fixture' }]
          };
          const route = phase === 'chains' ? 'enabled' : 'active';
          assert.deepEqual(manager.getLoadedNodes().map(node => node.name), [route]);
          manager.measuredDelays.set(route, 42);
          manager.standbyConfigSettingsKey = () => 'fixture-settings';
          manager.ensureCoreLoadedAsync = async () => ({ ok: true });
          manager.buildActiveConfig = async () => ({ ok: true, configPath: 'fixture.yaml',
            mixedPort: 7890, controllerPort: 9090, preseededFallbackChains: [] });
          manager.waitForControllerReady = () => {
            if (phase === 'ready') { reached = true; return blocked.promise; }
            return Promise.resolve(true);
          };
          manager.fetchGroupMembers = () => { reached = true; return blocked.promise; };
          MihomoCore.statusAsync = async () => ({ ok: true, running: 0 });
          MihomoCore.stopAsync = async () => { stops++; return { ok: true }; };
          MihomoCore.cancelStart = () => { cancels++; return { ok: true }; };
          ProxyManagerImpl.startKernelBounded = () => {
            if (phase === 'start') { reached = true; return blocked.promise; }
            return Promise.resolve({ ok: true });
          };
          const pending = manager.ensureStandbyProbeKernelReady();
          await flush();
          assert.ok(reached, phase + ' must reach the intended await');
          manager.beginNetworkChange(true);
          assert.equal(manager.crossNetworkHintDelays.get(route), 42);
          assert.equal(manager.snapshot.verifiedExitReady, false);
          assert.equal(cancels, 1, 'network change cancels an in-flight native standby start');
          assert.equal(manager.standbyProbeStartPromise, null);
          if (replacement === 'active') {
            manager.lifecycleGeneration++;
            manager.state = ProxyRuntimeState.RUNNING;
          } else if (replacement === 'standby') {
            manager.standbyProbeGeneration++;
            manager.standbyProbeStartPromise = Promise.resolve(true);
            manager.standbyProbeActive = true;
          } else if (replacement === 'same-lifecycle-start') {
            ProxyManagerImpl.startKernelBounded = async () => ({ ok: true });
            await manager.startOwnedKernelBounded('replacement.yaml');
          }
          blocked.resolve(phase === 'chains' ? [] : phase === 'ready' ? true : { ok: true });
          assert.equal(await pending, false);
          assert.equal(stops, replacement === 'none' ? 1 : 0, phase + '/' + replacement);
        }
      }
    } finally {
      ProxyManagerImpl.startKernelBounded = originalStart;
      MihomoCore.statusAsync = originalStatus;
      MihomoCore.stopAsync = originalStop;
      MihomoCore.cancelStart = originalCancel;
    }
  });

  await test('P1-4: wedged stop bounds each start to 1600ms, preserves the 10s stop deadline, and later recovers', async () => {
    const clock = installClock();
    const stopped = deferred();
    let nativeStarts = 0, stopSettled = false;
    try {
      MihomoCore.resetForTests();
      MihomoCore.testHooks = {
        start: async () => { nativeStarts++; return { ok: true }; },
        stop: () => {}, stopAsync: () => stopped.promise
      };
      const stopTask = MihomoCore.stopAsync();
      stopTask.then(() => { stopSettled = true; });
      await flush();
      const began = clock.now();
      const first = await clock.complete(MihomoCore.start('first.yaml'));
      assert.equal(clock.now() - began, 1600);
      assert.equal(first.ok, false, 'a pending stop keeps the start fail-closed');
      assert.equal(nativeStarts, 0, 'must never overlap a pending native stop');
      assert.equal(stopSettled, false, 'start cap must not shorten stopAsync itself');
      assert.equal((await clock.complete(stopTask)).ok, false);
      assert.equal(clock.now() - began, 10000, 'stopAsync keeps its native-aligned 10s timeout');
      const retryAt = clock.now();
      assert.equal((await clock.complete(MihomoCore.start('second.yaml'))).ok, false);
      assert.equal(clock.now() - retryAt, 1600, 'an already timed-out native stop is still bounded');
      assert.equal(nativeStarts, 0);
      stopped.resolve({ ok: true });
      await flush();
      assert.equal((await clock.complete(MihomoCore.start('recovered.yaml'))).ok, true);
      assert.equal(nativeStarts, 1, 'settling the original stop unblocks future attempts');
    } finally {
      MihomoCore.testHooks = null;
      MihomoCore.resetForTests();
      clock.restore();
    }
  });

  console.log('Wave C1: ' + passed + ' regression tests passed');
})().catch(error => { console.error(error); process.exitCode = 1; });
