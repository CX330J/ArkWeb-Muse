'use strict';

// Production manager, scheduler and HTTP timeout handling with a virtual clock.
// Controller responses model a 6.1 s two-hop dial and a 800 ms unified delay.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const file = path.join(__dirname, 'test-network-handoff.cjs');
const harness = new Module(file, module);
harness.filename = file;
harness.paths = Module._nodeModulePaths(__dirname);
harness._compile(fs.readFileSync(file, 'utf8').split('(async () => {')[0] +
  '\nmodule.exports={managerFixture,ProxyMode,NetworkWatcher,root};', file);
const { managerFixture, ProxyMode, NetworkWatcher, root } = harness.exports;
const { formatLandingChainName } = require(path.join(root, 'proxy/chain/ChainModel.ets'));
const { PRIMARY_PROBE_URL } = require(path.join(root, 'proxy/core/ProxyConstants.ets'));
const { GROUP_FALLBACK } = require(path.join(root, 'proxy/chain/ChainBuilder.ets'));
const { DEFAULT_MOBILE_STICKY_POLICY, FAILOVER_MAX_WALL_MS } =
  require(path.join(root, 'proxy/chain/StickyHealthController.ets'));
const { PIPELINED_REMEMBERED_PROBE_TIMEOUT_MS, PIPELINED_SLOT0_MAX_WALL_MS } =
  require(path.join(root, 'proxy/core/ProxyManager.ets'));
const { http } = require('@kit.NetworkKit');
http.RequestMethod = { GET: 'GET', PUT: 'PUT', HEAD: 'HEAD' };
http.HttpDataType = { STRING: 0 };
const jobs = new Map();
let now = 1000000, seq = 0, finished = false;
Date.now = () => now;
global.setTimeout = (fn, ms) => {
  jobs.set(++seq, { at: now + ms, fn });
  return seq;
};
global.clearTimeout = id => jobs.delete(id);
const wait = ms => new Promise(resolve => setTimeout(resolve, ms));
async function complete(task) {
  let settled = false, value, failure;
  task.then(result => { value = result; settled = true; }, err => { failure = err; settled = true; });
  for (let i = 0; i < 1000 && !settled; i++) {
    await new Promise(resolve => setImmediate(resolve));
    if (settled) break;
    const next = [...jobs].sort((a, b) => a[1].at - b[1].at)[0];
    assert.ok(next, 'an unresolved operation must own a timer');
    jobs.delete(next[0]);
    now = next[1].at;
    next[1].fn();
  }
  assert.ok(settled, 'bounded operations must settle');
  if (failure) throw failure;
  return value;
}
async function fixture(count = 1, primaryFails = false, delays = [], proofMs = 6100) {
  jobs.clear();
  const m = await managerFixture();
  const nodes = Array.from({ length: count }, (_, i) => ({
    name: 'JP ' + i, airport: 'fixture', type: 'ss', server: 'fixture.reserved.test',
    port: 8000 + i, lines: [], alive: false, delayMs: -1
  }));
  const names = nodes.map(node => formatLandingChainName('fixture', node.name));
  m.mode = m.snapshot.mode = ProxyMode.CHAINED;
  m.snapshot.activeNode = '';
  m.snapshot.activeGroup = GROUP_FALLBACK;
  m.snapshot.mixedPort = 7891;
  m.stickyTargetGroup = GROUP_FALLBACK;
  m.getLoadedNodes = () => nodes;
  m.fetchGroupMembersDetailed = async () => ({ ok: true, members: names });
  m.getProbeTargets = async () => names;
  m.scheduleValidatedPoolSave = m.persistStickyState = () => {};
  m.schedulePendingLifecycleDrain = () => {};
  m.fillAttributionAsync = async () => {};
  m.schedulePostBootPoolReplenish = m.schedulePostBootSilentWarmup = () => {};
  m.syncLiveActiveSelection = async () => {};
  m.applyStickyTopology(names);
  m.buildAutoSelectPlan = async () => ({ targetGroup: GROUP_FALLBACK, candidates: names });
  const writes = [], proofs = [];
  let selected = '';
  m.putSelection = async (_group, leaf) => { selected = leaf; writes.push(leaf); return { ok: true }; };
  m.fetchGroupNow = async () => selected;
  const requests = [];
  let active = 0, peak = 0;
  http.createHttp = () => {
    let owned = false;
    return {
      async request(url, options) {
        if (options.method === 'HEAD') {
          proofs.push({ timeout: options.readTimeout, selected });
          await wait(Math.min(proofMs, options.readTimeout));
          return { responseCode: options.readTimeout >= proofMs ? 204 : 504 };
        }
        const parsed = new URL(url);
        const timeout = Number(parsed.searchParams.get('timeout'));
        const primary = parsed.searchParams.get('url') === PRIMARY_PROBE_URL;
        const name = decodeURIComponent(parsed.pathname.split('/')[2]);
        const duration = delays[names.indexOf(name)] ?? 6100;
        requests.push({ timeout, readTimeout: options.readTimeout, primary });
        owned = true;
        peak = Math.max(peak, ++active);
        await wait(Math.min(duration, timeout));
        const ok = timeout >= duration && !(primaryFails && primary);
        return { responseCode: ok ? 200 : 504, result: ok ? '{"delay":800}' : '' };
      },
      destroy() { if (owned) { owned = false; active--; } }
    };
  };
  return { m, names, requests, writes, proofs, peak: () => peak, active: () => active };
}
process.on('beforeExit', () => {
  if (!finished && !process.exitCode) throw Error('slow-chain regression did not finish');
});
(async () => {
  for (const primaryFails of [false, true]) {
    const f = await fixture(1, primaryFails);
    const started = now;
    assert.equal(await complete(f.m.pingNode(f.names[0])), 800);
    assert.equal(now - started, primaryFails ? 12200 : 6100);
    assert.deepEqual(f.requests.map(row => row.timeout), primaryFails ? [8500, 8500] : [8500]);
    assert.ok(f.requests.every(row => row.readTimeout === 9100));
  }
  console.log('PASS slow chained single-node primary and fallback probes retain the full controller budget');
  for (const primaryFails of [false, true]) {
    const f = await fixture(5, primaryFails, [4000, 4000, 4000, 4000, 4000]);
    const plan = await f.m.prepareManualProbeScan(() => false);
    const started = now;
    const results = await complete(Promise.all(plan.remaining.map(name => plan.measure(name))));
    plan.finish();
    assert.deepEqual(results, [800, 800, 800, 800, 800]);
    assert.equal(f.peak(), 4);
    assert.equal(now - started, primaryFails ? 16000 : 8000);
    assert.ok(f.requests.every(row => row.timeout === 5000 && row.readTimeout === 5600));
    assert.equal(f.m.manualProbeResumeText(), '');
  }
  console.log('PASS five slow chained candidates finish across two bounded waves, including secondary URL recovery');
  for (const initial of [false, true]) {
    const f = await fixture(2);
    f.m.snapshot.verifiedExitReady = false;
    if (initial) {
      delete f.m.verifyAndSelectInitialExit;
      // Preserve a fresh boot's shared absolute deadline across the race.
      f.m.bootVerificationDeadlineAt = now + 18000;
    }
    const started = now;
    const run = initial ? f.m.verifyAndSelectInitialExit(f.m.lifecycleGeneration) :
      f.m.runAutoSelectInternal(false, f.m.lifecycleGeneration);
    assert.equal(await complete(run), true);
    assert.equal(now - started, 12200);
    assert.equal(f.writes.length, 1);
    assert.equal(f.proofs.length, 1);
    assert.equal(f.proofs[0].timeout, 8500);
    assert.ok(f.requests.every(row => row.timeout === 8500),
      'chained startup probes full chains directly without a transit sweep');
  }
  console.log('PASS chained startup and manual selection complete a 6.1 s comparison plus independent 6.1 s proof');
  {
    const f = await fixture(4, false, [1600, 8500, 8500, 8500], 500);
    f.m.snapshot.verifiedExitReady = false;
    const proof = f.m.probeWebRoute.bind(f.m);
    f.m.probeWebRoute = async (...args) => {
      assert.equal(f.active(), 0, 'remaining comparison requests are destroyed before the website proof');
      return proof(...args);
    };
    const started = now;
    assert.equal(await complete(f.m.runAutoSelectInternal(true, f.m.lifecycleGeneration)), true);
    assert.equal(now - started, 2150, 'first live sample, 50 ms collection and independent website proof');
    assert.deepEqual(f.writes, [f.names[0]]);
    assert.equal(f.requests.length, 4, 'only the screened first wave of chain probes is started');
    assert.equal(f.proofs.length, 1);
    assert.equal(f.active(), 0);
  }
  console.log('PASS startup promptly proves the fresh winner and cancels all abandoned comparison requests');
  {
    const f = await fixture(5);
    const started = now;
    assert.equal(await complete(f.m.probeSilentCandidates(f.names, f.m.lifecycleGeneration, true)), 5);
    assert.equal(now - started, 8000);
    assert.equal(f.peak(), 4);
    assert.ok(f.requests.every(row => row.timeout === 4000 && row.readTimeout === 4600));
  }
  console.log('PASS silent chained screening gives both waves enough time without cancelling the last wave');
  {
    const f = await fixture();
    const budgets = [];
    assert.equal(await complete(f.m.stickyHealth.checkRouteDualUrl(f.names[0],
      async (_name, _url, budget) => { budgets.push(budget); await wait(6100); return 800; })), 800);
    assert.deepEqual(budgets, [8500]);
    for (const key of ['probeMinBudgetMs', 'probeMaxBudgetMs', 'verifyProbeBudgetMs', 'promoteProbeBudgetMs']) {
      assert.equal(DEFAULT_MOBILE_STICKY_POLICY[key], 8500);
    }
    assert.equal(FAILOVER_MAX_WALL_MS, 30000);
  }
  console.log('PASS sticky health accepts a healthy slow chained response');
  {
    const f = await fixture(2);
    f.m.snapshot.activeNode = f.names[0];
    f.m.snapshot.verifiedExitReady = true;
    let proofIndex = 0;
    f.m.probeWebRoute = async (timeout, deadline) => {
      proofIndex++;
      assert.equal(timeout, 8500);
      assert.ok(deadline.remainingMs() >= 8500);
      await wait(proofIndex === 1 ? 8500 : 6100);
      return proofIndex === 1 ? -1 : 6100;
    };
    const { HandoffProofDeadline } = require(path.join(root, 'proxy/core/HandoffProofDeadline.ets'));
    const limit = new HandoffProofDeadline(now, 8500, 8500);
    const started = now;
    assert.equal(await complete(f.m.selectVerifiedRoute(GROUP_FALLBACK, f.names[1],
      f.m.lifecycleGeneration, f.m.networkHandoffEpoch, NetworkWatcher.currentNetId(), 8500, limit, true)), -1);
    limit.finish();
    assert.equal(now - started, 14600);
    assert.deepEqual(f.writes, [f.names[1], f.names[0]]);
    assert.equal(f.m.snapshot.verifiedExitReady, true);
  }
  console.log('PASS a timed-out chained switch restores the incumbent with a fresh complete proof window');
  {
    const f = await fixture(2);
    f.m.snapshot.networkTransitionPending = true;
    f.m.snapshot.verifiedExitReady = false;
    f.m.networkObservationSettled = true;
    f.m.bootVerificationDeadlineAt = now + 8500;
    let proofs = 0;
    const started = now;
    f.m.probeWebRoute = async (timeout, deadline) => {
      proofs++;
      // Cross-bearer primary is capped at CROSS_BEARER_PRIMARY_PROOF_MS; the
      // reserve-winner recovery proof keeps the full STARTUP budget.
      assert.equal(timeout, proofs === 1 ? 5500 : 8500);
      assert.ok(deadline.remainingMs() > 0);
      await wait(proofs === 1 ? 5500 : 6100);
      return proofs === 1 ? -1 : 6100;
    };
    assert.equal(await complete(f.m.tryHandoffPlan(
      { targetGroup: GROUP_FALLBACK, candidates: f.names }, f.names[0], f.m.lifecycleGeneration)), true);
    assert.equal(now - started, 12350);
    assert.deepEqual(f.writes, f.names);
    assert.equal(proofs, 2);
  }
  console.log('PASS a handoff reserve winner receives a full proof after the bounded primary window expires');
  {
    const f = await fixture(8, false, [], 900);
    f.m.snapshot.networkTransitionPending = true;
    f.m.snapshot.verifiedExitReady = false;
    f.m.networkObservationSettled = true;
    const started = now;
    assert.equal(await complete(f.m.tryHandoffPlan(
      { targetGroup: GROUP_FALLBACK, candidates: f.names }, f.names[0], f.m.lifecycleGeneration)), true);
    assert.equal(now - started, 900);
    assert.ok(f.requests.length > 0, 'the bounded reserve race starts while the primary proof is pending');
    assert.equal(f.active(), 0, 'a successful primary cancels every outstanding reserve request');
    assert.deepEqual(f.writes, [f.names[0]]);
  }
console.log('PASS a successful cross-bearer proof cancels the bounded reserve readers');
  {
    const reserveDelays = Array(8).fill(8500);
    reserveDelays[1] = 1600;
    const f = await fixture(8, false, reserveDelays);
    f.m.snapshot.networkTransitionPending = true;
    f.m.snapshot.verifiedExitReady = false;
    f.m.networkObservationSettled = true;
    const originalCreate = http.createHttp;
    let headCount = 0, cancelledHead = 0;
    http.createHttp = () => {
      const request = originalCreate();
      let head = false, completed = false;
      return {
        async request(url, options) {
          if (options.method !== 'HEAD') return request.request(url, options);
          head = true;
          const first = ++headCount === 1;
          await wait(first ? 8500 : 500);
          completed = true;
          return { responseCode: first ? 504 : 204 };
        },
        destroy() {
          if (head && !completed) cancelledHead++;
          request.destroy();
        }
      };
    };
    const started = now;
    assert.equal(await complete(f.m.tryHandoffPlan(
      { targetGroup: GROUP_FALLBACK, candidates: f.names }, f.names[0], f.m.lifecycleGeneration)), true);
    assert.equal(now - started, 2300, 'the 150 ms reserve starts promptly and beats the stalled primary');
    assert.equal(cancelledHead, 1);
    assert.equal(headCount, 2, 'the reserve still needs an independent website proof');
    assert.equal(f.requests.length, 3, 'cross-bearer fallback is limited to three read-only probes');
    assert.equal(f.writes.length, 2);
    assert.notEqual(f.writes[0], f.writes[1]);
  }
  console.log('PASS a fresh reserve cancels a stalled cross-bearer proof and independently verifies its replacement');
  {
    const f = await fixture(2);
    f.m.snapshot.activeNode = f.names[0];
    f.m.snapshot.verifiedExitReady = true;
    const budgets = [];
    f.m.probeDelay = async (name, _url, budget) => {
      budgets.push(budget);
      await wait(6100);
      return name === f.names[0] ? 900 : 800;
    };
    const started = now;
    assert.equal(await complete(f.m.stickySwitch(f.names[1], f.m.tierForName(f.names[1]),
      'pool-replenish')), true);
    assert.equal(now - started, 12200);
    assert.equal(budgets.length, 2);
    assert.ok(budgets.every(budget => budget === 8500));
    assert.deepEqual(f.writes, [f.names[1]]);
  }
console.log('PASS one fresh paired confirmation and the independent route proof each cover the slow dial');
  {
    const f = await fixture(2);
    f.m.snapshot.verifiedExitReady = false;
    f.m.networkObservationSettled = true;
    f.m.bootPlanCache = { targetGroup: GROUP_FALLBACK, candidates: f.names };
    f.m.stickyHealth.getLastGoodNode = () => f.names[0];
    f.m.preferredBootChainName = () => '';
    f.m.probeWebRoute = async () => { await wait(1400); return 1400; };
    const started = now;
    assert.equal(await complete(f.m.tryPipelinedRememberedBoot(f.m.lifecycleGeneration)), true);
    assert.equal(now - started, 1400);
    assert.deepEqual(f.writes, [f.names[0]]);
    assert.equal(f.requests.length, 0, 'speculative comparisons cannot compete with the first chained document');
  }
  console.log('PASS remembered chained boot proves its route without speculative delay traffic on the first connection');
  {
    assert.equal(PIPELINED_SLOT0_MAX_WALL_MS, 3200,
      'the wall-clock health bar stays strict while the proof request timeout gains margin');
    assert.ok(PIPELINED_REMEMBERED_PROBE_TIMEOUT_MS >= 3500 && PIPELINED_REMEMBERED_PROBE_TIMEOUT_MS <= 4000,
      'remembered-route proof budget covers the observed ~2250 ms emulator proofs');
    const f = await fixture(2, false, [], 2500);
    f.m.snapshot.verifiedExitReady = false;
    f.m.snapshot.networkTransitionPending = false;
    f.m.networkObservationSettled = true;
    f.m.bootPlanCache = { targetGroup: GROUP_FALLBACK, candidates: f.names };
    f.m.stickyHealth.getLastGoodNode = () => f.names[0];
    f.m.preferredBootChainName = () => '';
    const started = now;
    assert.equal(await complete(f.m.tryPipelinedRememberedBoot(f.m.lifecycleGeneration)), true);
    assert.equal(now - started, 2500,
      'a 2500 ms chained proof succeeds without waiting out the full ceiling');
    assert.deepEqual(f.writes, [f.names[0]]);
    assert.equal(f.m.lastBootSlot0Hit, true);
    assert.equal(f.m.snapshot.activeNode, f.names[0]);
    assert.equal(f.proofs[0].timeout, PIPELINED_REMEMBERED_PROBE_TIMEOUT_MS);
    assert.equal(f.requests.length, 0, 'a healthy remembered proof launches no speculative probes');
  }
  console.log('PASS a 2500 ms chained remembered-route proof succeeds inside the widened timeout');
  {
    const f = await fixture(2, false, [], 6000);
    f.m.snapshot.verifiedExitReady = false;
    f.m.snapshot.networkTransitionPending = false;
    f.m.networkObservationSettled = true;
    f.m.bootPlanCache = { targetGroup: GROUP_FALLBACK, candidates: f.names };
    f.m.stickyHealth.getLastGoodNode = () => f.names[0];
    f.m.preferredBootChainName = () => '';
    const started = now;
    assert.equal(await complete(f.m.tryPipelinedRememberedBoot(f.m.lifecycleGeneration)), false);
    assert.equal(now - started, PIPELINED_REMEMBERED_PROBE_TIMEOUT_MS,
      'a route beyond the widened ceiling still fails closed at the configured budget');
    assert.deepEqual(f.writes, [f.names[0]]);
    assert.equal(f.m.lastBootSlot0Hit, false);
    assert.equal(f.m.snapshot.activeNode, '');
    assert.equal(f.m.snapshot.verifiedExitReady, false);
    assert.equal(f.proofs[0].timeout, PIPELINED_REMEMBERED_PROBE_TIMEOUT_MS);
    assert.equal(f.requests.length, 0, 'a failed remembered proof launches no speculative probes');
  }
  console.log('PASS a remembered-route proof beyond the ceiling remains fail-closed');
  finished = true;
})().catch(err => { console.error(err.stack); process.exitCode = 1; })
  .finally(() => { NetworkWatcher.stop(); jobs.clear(); });
