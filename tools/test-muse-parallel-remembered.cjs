'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');

const sourceFile = path.join(__dirname, 'test-cycle21-autoselect-latency.cjs');
const harness = new Module(sourceFile, module);
harness.filename = sourceFile;
harness.paths = Module._nodeModulePaths(__dirname);
const source = fs.readFileSync(sourceFile, 'utf8');
harness._compile(source.slice(0, source.lastIndexOf('\n(async () => {'))
  .replace("if (!finished && !process.exitCode) throw Error('An offline fixture never settled');", '')
  .replace('managerFixture, test, ProxyMode, NetworkWatcher };',
    'managerFixture, test, ProxyMode, NetworkWatcher, environment };')
  .replace('managerFixture, test, ProxyMode, NetworkWatcher } = harness.exports;',
    'managerFixture, test, ProxyMode, NetworkWatcher, environment } = harness.exports;') +
  '\nconst advance = ms => { now += ms; };\nmodule.exports = { fixture, ProxyMode, environment, advance, timers, ticks, NetworkWatcher };', sourceFile);

const { fixture, ProxyMode, environment, advance, ticks, NetworkWatcher } = harness.exports;
const deferred = () => {
  let resolve;
  const promise = new Promise(done => { resolve = done; });
  return { promise, resolve };
};
let failures = 0;
async function test(name, action) {
  try {
    await action();
    console.log('PASS ' + name);
  } catch (error) {
    failures++;
    console.error('FAIL ' + name + ': ' + error.stack);
  }
}

(async () => {
  await test('cross-bearer transition races remembered and warm candidates without serial slot-0', async () => {
    Object.assign(environment, { netId: 1, bearer: 1, ssid: 'fixture-wifi' });
    const { m, probes } = await fixture({ A: 180, B: 45, C: 70 }, 'A');
    delete m.verifyAndSelectInitialExit;
    Object.assign(environment, { netId: 2, bearer: 2, ssid: '' });
    assert.equal(NetworkWatcher.queryCurrentEnvironment().networkKey, 'cellular');
    m.snapshot.networkTransitionPending = true;
    m.snapshot.verifiedExitReady = false;
    m.rememberedVerifiedNetworkKey = 'wifi:fixture-wifi';
    m.bootPlanCache = { targetGroup: 'fixture-group', candidates: ['B', 'C', 'A'] };
    const serial = [];
    const writeRoute = m.writeRoute.bind(m);
    m.writeRoute = async (group, name, generation, epoch, id, timeout) => {
      serial.push([name, timeout]);
      return writeRoute(group, name, generation, epoch, id, timeout);
    };
    const runAutoSelect = m.runAutoSelectInternal.bind(m);
    m.runAutoSelectInternal = async (initial, generation, concurrency, timeout, successes, grace, wave,
      budget, remembered) => runAutoSelect(initial, generation, concurrency, timeout, successes, 0, wave,
        budget, remembered);
    assert.equal(await m.verifyAndSelectInitialExit(m.lifecycleGeneration), true);
    assert.deepEqual(probes.map(row => row[0]).slice(0, 3), ['A', 'B', 'C']);
    assert.ok(probes.length >= 3, 'all fast candidates start in the bounded race');
    assert.deepEqual(serial.map(row => row[0]), ['B'], 'the old bearer must not get a serial write before the race');
    assert.equal(m.snapshot.activeNode, 'B', 'freshly verified candidate is selected');
    assert.equal(m.snapshot.verifiedExitReady, false, 'selector proof alone does not open the gate');
    assert.equal(m.snapshot.networkTransitionPending, true);
  });

  await test('same-bearer transition retains the fast slot-0 remembered proof', async () => {
    Object.assign(environment, { netId: 1, bearer: 1, ssid: 'fixture-wifi' });
    const { m } = await fixture({ A: 50, B: 100 }, 'A');
    delete m.verifyAndSelectInitialExit;
    m.snapshot.networkTransitionPending = true;
    m.snapshot.verifiedExitReady = false;
    m.rememberedVerifiedNetworkKey = 'wifi:fixture-wifi';
    const writes = [];
    m.writeRoute = async (group, name, generation, epoch, id, timeout) => {
      writes.push([name, timeout]);
      advance(1900);
      return 200;
    };
    m.runAutoSelectInternal = async () => { throw Error('same bearer must not start the candidate race'); };
    assert.equal(await m.verifyAndSelectInitialExit(m.lifecycleGeneration), true);
    assert.deepEqual(writes, [['A', 1800]]);
  });

  await test('same-bearer transition demotes an over-wall slot-0 proof into the verified race', async () => {
    Object.assign(environment, { netId: 1, bearer: 1, ssid: 'fixture-wifi' });
    const { m } = await fixture({ A: 50, B: 100 }, 'A');
    delete m.verifyAndSelectInitialExit;
    m.snapshot.networkTransitionPending = true;
    m.snapshot.verifiedExitReady = false;
    m.rememberedVerifiedNetworkKey = 'wifi:fixture-wifi';
    const writes = [];
    m.writeRoute = async (group, name, generation, epoch, id, timeout) => {
      writes.push([name, timeout]);
      advance(1901);
      return 200;
    };
    let raceCalls = 0;
    m.hasActiveExitCandidates = () => false;
    m.runAutoSelectInternal = async () => { raceCalls++; return false; };
    assert.equal(await m.verifyAndSelectInitialExit(m.lifecycleGeneration), false);
    assert.deepEqual(writes, [['A', 1800]]);
    assert.equal(raceCalls, 1, 'an over-wall same-bearer proof falls through to the full verified race');
    assert.equal(m.snapshot.verifiedExitReady, false, 'the fast gate never opens on an over-wall proof');
  });

  await test('unknown remembered bearer also skips serial proof and enters race', async () => {
    Object.assign(environment, { netId: 1, bearer: 1, ssid: 'fixture-wifi' });
    const { m, probes } = await fixture({ A: 100, B: 45 }, 'A');
    delete m.verifyAndSelectInitialExit;
    Object.assign(environment, { netId: 2, bearer: 2, ssid: '' });
    m.snapshot.networkTransitionPending = true;
    m.snapshot.verifiedExitReady = false;
    m.rememberedVerifiedNetworkKey = '';
    m.bootPlanCache = { targetGroup: 'fixture-group', candidates: ['B', 'A'] };
    const calls = [];
    const writeRoute = m.writeRoute.bind(m);
    m.writeRoute = async (group, name, generation, epoch, id, timeout) => {
      calls.push([name, timeout]);
      return writeRoute(group, name, generation, epoch, id, timeout);
    };
    const runAutoSelect = m.runAutoSelectInternal.bind(m);
    m.runAutoSelectInternal = async (initial, generation, concurrency, timeout, successes, grace, wave,
      budget, remembered) => runAutoSelect(initial, generation, concurrency, timeout, successes, 0, wave,
        budget, remembered);
    assert.equal(await m.verifyAndSelectInitialExit(m.lifecycleGeneration), true);
    assert.deepEqual(calls.map(row => row[0]), ['B'], 'unknown remembered identity never gets serial proof');
    assert.deepEqual(probes.map(row => row[0]).slice(0, 2), ['A', 'B']);
  });

  await test('settled handoff with no active node bypasses the serial sticky-route shortcut', async () => {
    Object.assign(environment, { netId: 1, bearer: 1, ssid: 'fixture-wifi' });
    const { m, probes } = await fixture({ A: 100, B: 45 }, '');
    delete m.verifyAndSelectInitialExit;
    Object.assign(environment, { netId: 2, bearer: 2, ssid: '' });
    m.snapshot.networkTransitionPending = true;
    m.snapshot.verifiedExitReady = false;
    m.rememberedVerifiedNetworkKey = '';
    m.stickyHealth.getLastGoodNode = () => 'A';
    m.bootPlanCache = { targetGroup: 'fixture-group', candidates: ['B', 'A'] };
    let handoffShortcut = false;
    m.tryHandoffPlan = async () => { handoffShortcut = true; return false; };
    assert.equal(await m.tryPipelinedRememberedBoot(m.lifecycleGeneration), false);
    assert.equal(handoffShortcut, true, 'unknown bearer enters the verified parallel handoff path');
    const runAutoSelect = m.runAutoSelectInternal.bind(m);
    m.runAutoSelectInternal = async (initial, generation, concurrency, timeout, successes, grace, wave,
      budget, remembered) => runAutoSelect(initial, generation, concurrency, timeout, successes, 0, wave,
        budget, remembered);
    assert.equal(await m.verifyAndSelectInitialExit(m.lifecycleGeneration), true);
    assert.deepEqual(probes.map(row => row[0]).slice(0, 2), ['A', 'B']);
  });

  await test('settled handoff ignores a stale active leaf and enters the parallel proof path', async () => {
    Object.assign(environment, { netId: 1, bearer: 1, ssid: 'fixture-wifi' });
    const { m } = await fixture({ A: 100, B: 45 }, 'A');
    delete m.verifyAndSelectInitialExit;
    Object.assign(environment, { netId: 2, bearer: 2, ssid: '' });
    m.snapshot.networkTransitionPending = true;
    m.snapshot.verifiedExitReady = false;
    m.snapshot.activeNode = 'A';
    m.rememberedVerifiedNetworkKey = 'wifi:fixture-wifi';
    m.bootPlanCache = { targetGroup: 'fixture-group', candidates: ['A', 'B'] };
    let handoffCalls = 0;
    m.tryHandoffPlan = async () => { handoffCalls++; return true; };
    assert.equal(await m.tryPipelinedRememberedBoot(m.lifecycleGeneration), true);
    assert.equal(handoffCalls, 1, 'the stale active leaf cannot force a serial full-pool scan');
  });

  await test('all failed race candidates keep the egress gate closed', async () => {
    Object.assign(environment, { netId: 1, bearer: 1, ssid: 'fixture-wifi' });
    const { m } = await fixture({ A: -1, B: -1 }, 'A');
    delete m.verifyAndSelectInitialExit;
    Object.assign(environment, { netId: 2, bearer: 2, ssid: '' });
    m.snapshot.networkTransitionPending = true;
    m.snapshot.verifiedExitReady = false;
    m.rememberedVerifiedNetworkKey = 'wifi:fixture-wifi';
    m.bootPlanCache = { targetGroup: 'fixture-group', candidates: ['B', 'A'] };
    m.bootVerificationDeadlineAt = Date.now() + 1;
    m.hasActiveExitCandidates = () => true;
    m.isNetworkOffline = () => false;
    m.constructor.sleep = async () => {};
    let attempts = 0;
    m.runAutoSelectInternal = async () => { attempts++; return false; };
    assert.equal(await m.verifyAndSelectInitialExit(m.lifecycleGeneration), false);
    assert.equal(attempts, 1, 'an expired startup deadline cannot trigger a fresh full-window retry');
    assert.equal(m.snapshot.verifiedExitReady, false);
    assert.equal(m.snapshot.networkTransitionPending, true);
  });

  await test('cold-boot retry uses only the original startup deadline remainder', async () => {
    Object.assign(environment, { netId: 1, bearer: 1, ssid: 'fixture-wifi' });
    const { m } = await fixture({ A: 80 }, 'A');
    delete m.verifyAndSelectInitialExit;
    let now = Date.now();
    const originalClock = Date.now;
    Date.now = () => now;
    m.bootVerificationDeadlineAt = now + 18000;
    m.hasActiveExitCandidates = () => true;
    m.isNetworkOffline = () => false;
    m.constructor.sleep = async (delay) => { now += delay; };
    const budgets = [];
    let retryDeadline = 0;
    m.runAutoSelectInternal = async (initial, generation, concurrency, timeout, successes, grace, wave,
      budget) => {
      budgets.push(budget);
      if (budgets.length === 1) { now += 5000; return false; }
      retryDeadline = m.bootVerificationDeadlineAt;
      return true;
    };
    try {
      assert.equal(await m.verifyAndSelectInitialExit(m.lifecycleGeneration), true);
      assert.equal(budgets.length, 2, 'one transient failure can retry while proof time remains');
      assert.equal(budgets[0], 22000);
      assert.equal(budgets[1], 12750, 'retry only receives time left after the first pass and backoff');
      assert.equal(retryDeadline, now + 12750,
        'retry does not replace the original absolute deadline');
    } finally {
      Date.now = originalClock;
    }
  });

  await test('near-expired cellular startup skips a second full verification window', async () => {
    Object.assign(environment, { netId: 1, bearer: 1, ssid: 'fixture-wifi' });
    const { m } = await fixture({ A: 80 }, 'A');
    delete m.verifyAndSelectInitialExit;
    m.snapshot.verifiedExitReady = false;
    let now = Date.now();
    const originalClock = Date.now;
    Date.now = () => now;
    m.bootVerificationDeadlineAt = now + 18000;
    m.hasActiveExitCandidates = () => true;
    m.isNetworkOffline = () => false;
    m.constructor.sleep = async (delay) => { now += delay; };
    let attempts = 0;
    m.runAutoSelectInternal = async () => { attempts++; now += 17000; return false; };
    try {
      assert.equal(await m.verifyAndSelectInitialExit(m.lifecycleGeneration), false);
      assert.equal(attempts, 1, 'the retry is skipped when the shared deadline cannot hold a route proof');
      assert.equal(m.snapshot.verifiedExitReady, false);
    } finally {
      Date.now = originalClock;
    }
  });

  await test('stale generation and bearer results cannot reopen a newer transition', async () => {
    Object.assign(environment, { netId: 1, bearer: 1, ssid: 'fixture-wifi' });
    const pending = deferred();
    const { m } = await fixture({ A: () => pending.promise, B: 60 }, 'A');
    delete m.verifyAndSelectInitialExit;
    Object.assign(environment, { netId: 2, bearer: 2, ssid: '' });
    m.snapshot.networkTransitionPending = true;
    m.snapshot.verifiedExitReady = false;
    m.rememberedVerifiedNetworkKey = 'wifi:fixture-wifi';
    m.bootPlanCache = { targetGroup: 'fixture-group', candidates: ['A', 'B'] };
    const runAutoSelect = m.runAutoSelectInternal.bind(m);
    m.runAutoSelectInternal = async (initial, generation, concurrency, timeout, successes, grace, wave,
      budget, remembered) => runAutoSelect(initial, generation, concurrency, timeout, successes, 0, wave,
        budget, remembered);
    const result = m.verifyAndSelectInitialExit(m.lifecycleGeneration);
    await ticks();
    m.lifecycleGeneration++;
    Object.assign(environment, { netId: 3, bearer: 1, ssid: 'newer-wifi' });
    pending.resolve(20);
    assert.equal(await result, false);
    assert.equal(m.snapshot.verifiedExitReady, false);
    assert.equal(m.snapshot.networkTransitionPending, true);
    assert.equal(m.snapshot.activeNode, 'A');
  });

  if (failures > 0) process.exitCode = 1;
})().catch(error => {
  console.error(error.stack);
  process.exitCode = 1;
});
