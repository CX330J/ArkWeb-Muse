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

function deferred() {
  let resolve;
  const promise = new Promise(yes => { resolve = yes; });
  return { promise, resolve };
}
async function flush() { for (let i = 0; i < 30; i++) await Promise.resolve(); }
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
      now += 3000;
      early.finish();
      assert.equal(early.isExpired(), false, 'successful early finish stays finished');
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

  console.log('Wave C1: ' + passed + ' regression tests passed');
})().catch(error => { console.error(error); process.exitCode = 1; });
