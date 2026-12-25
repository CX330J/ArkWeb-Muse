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
const { ProbePriority } = require(path.join(root, 'proxy/core/ProxyProbeScheduler.ets'));
const { DEFAULT_MOBILE_STICKY_POLICY, FAILOVER_MAX_WALL_MS } =
  require(path.join(root, 'proxy/chain/StickyHealthController.ets'));
const { PIPELINED_REMEMBERED_PROBE_TIMEOUT_MS, PIPELINED_SLOT0_MAX_WALL_MS } =
  require(path.join(root, 'proxy/core/ProxyManager.ets'));
const { connection, http } = require('@kit.NetworkKit');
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
async function fixture(count = 1, primaryFails = false, delays = [], proofMs = 6100, proofCodes = []) {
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
          const duration = Array.isArray(proofMs) ? proofMs[proofs.length] : proofMs;
          const responseCode = proofCodes[proofs.length] ?? 204;
          proofs.push({ timeout: options.readTimeout, selected, at: now, url });
          await wait(Math.min(duration, options.readTimeout));
          return { responseCode: options.readTimeout >= duration ? responseCode : 504 };
        }
        const parsed = new URL(url);
        const timeout = Number(parsed.searchParams.get('timeout'));
        const primary = parsed.searchParams.get('url') === PRIMARY_PROBE_URL;
        const name = decodeURIComponent(parsed.pathname.split('/')[2]);
        const duration = delays[names.indexOf(name)] ?? 6100;
        requests.push({ name, timeout, readTimeout: options.readTimeout, primary });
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
function handoffPlan(scenario, { sameNetwork = false, foreground = true } = {}) {
  const manager = scenario.m;
  manager.snapshot.networkTransitionPending = true;
  manager.snapshot.verifiedExitReady = false;
  manager.networkObservationSettled = true;
  manager.appForeground = foreground;
  manager.rememberedVerifiedNetworkKey = sameNetwork ? NetworkWatcher.queryCurrentEnvironment().networkKey : '';
  return { targetGroup: GROUP_FALLBACK, candidates: scenario.names };
}
async function checkHandoffCutoff(sameNetwork, stage, readMs, queryMs) {
  const limit = sameNetwork ? 1900 : 1800;
  const recovery = stage === 'recovery';
  const proofMs = recovery ? (sameNetwork ? 399 : 699) : limit - 1;
  const scenario = recovery ? await fixture(2, false, [8500, 90], [5000, proofMs]) :
    await fixture(2, false, [8500, 8500], [proofMs]);
  const manager = scenario.m;
  const selected = scenario.names[recovery ? 1 : 0];
  manager.bootPlanCache = handoffPlan(scenario, { sameNetwork });
  manager.bootVerificationDeadlineAt = now + 8500;
  const started = now;
  const fetchGroupNow = manager.fetchGroupNow;
  let readAt, queryAt;
  manager.fetchGroupNow = async () => {
    if (scenario.proofs.at(-1)?.selected === selected) {
      readAt = now - started;
      now += readMs;
    }
    return fetchGroupNow();
  };
  const capabilities = connection.getNetCapabilitiesSync;
  connection.getNetCapabilitiesSync = (...args) => {
    if (manager.realProbeWallMs.has(selected) && queryAt === undefined) {
      queryAt = now - started;
      now += queryMs;
    }
    return capabilities(...args);
  };
  let accepted;
  try {
    accepted = await complete(manager.tryPipelinedRememberedBoot(manager.lifecycleGeneration));
  } finally {
    connection.getNetCapabilitiesSync = capabilities;
  }
  const label = `${stage} limit=${limit} read=${readMs} query=${queryMs}`;
  const timely = readMs === 0 && queryMs === 0;
  assert.deepEqual(scenario.proofs.map(row => row.selected), recovery ? scenario.names : [selected], label);
  assert.equal(readAt, limit - 1, label);
  assert.equal(manager.realProbeWallMs.get(selected), readMs === 0 ? proofMs : undefined,
    'terminal read must precede the deadline for proof caching: ' + label);
  assert.equal(queryAt, readMs === 0 ? limit - 1 : undefined, label);
  assert.equal(now - started, limit - 1 + readMs + queryMs, label);
  assert.equal(accepted, timely, 'acceptance must precede the deadline: ' + label);
  assert.deepEqual([...new Set(manager.getMeasuredDelays().values())], timely ? [proofMs] : [], label);
  assert.equal(manager.snapshot.activeNode, timely ? selected : '', label);
  assert.equal(manager.snapshot.verifiedExitReady, false, label);
  assert.equal(scenario.active(), 0, label);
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
    const scenario = await fixture(1, false, [50]);
    const probe = (timeout, cache, priority) => scenario.m.probeDelay(
      scenario.names[0], PRIMARY_PROBE_URL, timeout, cache, new Set(), priority);
    const reserve = probe(800, false, ProbePriority.HANDOFF_RESERVE);
    for (const budget of [undefined, NaN, Infinity, -Infinity, -1, 0, 799]) {
      assert.equal(await probe(budget, false, ProbePriority.HANDOFF_RESERVE), -3);
    }
    assert.equal(await probe(800, true, ProbePriority.HANDOFF_RESERVE), -3);
    assert.equal(await probe(800, false, ProbePriority.RESERVE), -3);
    assert.equal(await complete(reserve), 800);
    assert.equal(await complete(probe(1499, false, ProbePriority.ACTIVE)), -3);
    assert.equal(await complete(probe(1500, false, ProbePriority.ACTIVE)), 800);
    assert.deepEqual(scenario.requests.map(row => row.timeout), [800, 1500]);
    assert.equal(scenario.m.getMeasuredDelays().size, 0);
  }
  console.log('PASS only read-only handoff reserves admit short chain windows and never share ordinary probes');
  for (const recoveryMs of [699, 700, 701]) {
    const scenario = await fixture(2, false, [8500, 90], [5000, recoveryMs]);
    const manager = scenario.m;
    const plan = handoffPlan(scenario);
    manager.bootVerificationDeadlineAt = now + 8500;
    assert.equal(await manager.probeDelay(scenario.names[1], PRIMARY_PROBE_URL, 1075, false), -3);
    assert.equal(scenario.requests.length, 0, 'ordinary chain admission still needs 1500 ms');
    const started = now;
    const accepted = await complete(manager.tryHandoffPlan(plan, scenario.names[0], manager.lifecycleGeneration));
    assert.deepEqual(scenario.requests.map(row => row.timeout), [1075], 'the reserve must actually reach the controller');
    assert.deepEqual(scenario.proofs.map(row => [row.at - started, row.timeout]), [[0, 1800], [1100, 700]]);
    assert.deepEqual(scenario.proofs.map(row => row.selected), scenario.names);
    assert.deepEqual(scenario.writes, scenario.names);
    assert.equal(accepted, recoveryMs < 700, 'recovery latency: ' + recoveryMs);
    assert.equal(now - started, 1100 + Math.min(recoveryMs, 700));
    assert.equal(manager.snapshot.verifiedExitReady, false);
    assert.equal(scenario.active(), 0);
  }
  console.log('PASS a chained reserve requires a separate proof before the 700 ms remainder expires');
  for (const launchMs of [300, 301]) {
    const scenario = await fixture(2, true, [8500, 90], [5000]);
    const manager = scenario.m;
    const plan = handoffPlan(scenario);
    const started = now;
    const handoff = manager.tryHandoffPlan(plan, scenario.names[0], manager.lifecycleGeneration);
    await new Promise(resolve => setImmediate(resolve));
    const launches = [...jobs.values()].filter(job => job.at === started + 25);
    assert.equal(launches.length, 1);
    launches[0].at = started + launchMs;
    assert.equal(await complete(handoff), false);
    assert.equal(now - started, 1800);
    const sent = launchMs === 300;
    assert.deepEqual(scenario.requests.map(row => row.timeout), sent ? [800] : []);
    assert.equal(manager.lastHandoffFastFailure, sent, 'only a sent reserve can signal a fast failure');
    assert.deepEqual(plan.exhaustedHandoff.names, sent ? scenario.names : [scenario.names[0]]);
    assert.equal(manager.snapshot.verifiedExitReady, false);
    assert.equal(scenario.active(), 0);
  }
  console.log('PASS delayed reserve launch distinguishes an 800 ms failed request from an unsent 799 ms probe');
  for (const recoveryMs of [399, 400, 401]) {
    const scenario = await fixture(2, false, [8500, 90], [5000, recoveryMs]);
    const manager = scenario.m;
    const plan = handoffPlan(scenario, { sameNetwork: true });
    const started = now;
    const accepted = await complete(manager.tryHandoffPlan(plan, scenario.names[0], manager.lifecycleGeneration));
    assert.deepEqual(scenario.requests.map(row => row.timeout), [1425]);
    assert.deepEqual(scenario.proofs.map(row => [row.at - started, row.timeout]), [[0, 1900], [1500, 400]]);
    assert.equal(accepted, recoveryMs < 400, 'same-network recovery latency: ' + recoveryMs);
    assert.equal(now - started, 1500 + Math.min(recoveryMs, 400));
    assert.deepEqual([...new Set(manager.getMeasuredDelays().values())], accepted ? [399] : []);
    assert.equal(manager.snapshot.verifiedExitReady, false);
    assert.equal(scenario.active(), 0);
  }
  console.log('PASS same-network reserves publish only an independent proof strictly before the 400 ms remainder');
  for (const late of [
    { sameNetwork: false, primaryMs: 1700, recoveryMs: 101, wallLimit: 1800, label: 'cross-bearer' },
    { sameNetwork: true, primaryMs: 1800, recoveryMs: 101, wallLimit: 1900, label: 'same-network' }
  ]) {
    const scenario = await fixture(2, false, [8500, 90]);
    const manager = scenario.m;
    const plan = handoffPlan(scenario, { sameNetwork: late.sameNetwork });
    let proofIndex = 0;
    manager.probeWebRoute = async () => {
      proofIndex++;
      const duration = proofIndex === 1 ? late.primaryMs : late.recoveryMs;
      await wait(duration);
      return proofIndex === 1 ? -1 : late.recoveryMs;
    };
    const started = now;
    assert.equal(await complete(manager.tryHandoffPlan(plan, scenario.names[0], manager.lifecycleGeneration)), false,
      late.label + ' recovery cannot extend the original hard cutoff');
    assert.equal(now - started, late.wallLimit + 1, late.label + ' late recovery reaches exactly one ms beyond the cutoff');
    assert.equal(manager.getMeasuredDelays().size, 0, late.label + ' late proof is not recorded as a sample');
    assert.equal(manager.snapshot.verifiedExitReady, false);
    assert.equal(scenario.active(), 0);
  }
  for (const sameNetwork of [false, true]) {
    for (const cost of [0, 1, 2]) {
      for (const stage of ['recovery', 'primary']) {
        await checkHandoffCutoff(sameNetwork, stage, 0, cost);
        if (cost > 0) await checkHandoffCutoff(sameNetwork, stage, cost, 0);
      }
    }
  }
  console.log('PASS late cross-bearer and same-network recovery cannot extend the absolute handoff cutoff');
  {
    const scenario = await fixture(2, false, [8500, 90], [5000, 100]);
    const manager = scenario.m;
    const plan = handoffPlan(scenario, { sameNetwork: true, foreground: false });
    manager.bootVerificationDeadlineAt = now + 18000;
    manager.bootPlanCache = plan;
    const started = now;
    assert.equal(await complete(manager.tryHandoffPlan(plan, scenario.names[0], manager.lifecycleGeneration)), false);
    assert.equal(now - started, 1900);
    assert.equal(scenario.requests.length, 0, '500 ms of hidden reserve budget cannot start a controller request');
    assert.equal(manager.getMeasuredDelays().size, 0);
    assert.equal(manager.snapshot.verifiedExitReady, false);
    assert.deepEqual(plan.exhaustedHandoff.names, [scenario.names[0]], 'an unsent reserve is not exhausted');
    assert.equal(await complete(manager.runAutoSelectInternal(true, manager.lifecycleGeneration)), true);
    assert.deepEqual(scenario.requests.map(row => row.primary), [true]);
    assert.deepEqual(scenario.proofs.map(row => row.selected), scenario.names);
    assert.equal(scenario.active(), 0);
  }
  console.log('PASS a budget-skipped hidden reserve remains eligible for the next primary endpoint and fresh proof');
  for (const primaryEnd of [1500, 1501, 1900]) {
    const scenario = await fixture(3, false, [8500, 90, 90], [750, primaryEnd - 750, 100], [504, 504]);
    const manager = scenario.m;
    const plan = handoffPlan(scenario, { sameNetwork: true, foreground: false });
    manager.bootVerificationDeadlineAt = now + 18000;
    manager.bootPlanCache = plan;
    const probeDelay = manager.probeDelay.bind(manager);
    const settledAt = [];
    manager.probeDelay = async (name, url, budget, cacheResult, pending, priority) => {
      if (priority === ProbePriority.HANDOFF_RESERVE) {
        await wait(budget);
        settledAt.push(now - started);
        return -3;
      }
      return probeDelay(name, url, budget, cacheResult, pending, priority);
    };
    const started = now;
    assert.equal(await complete(manager.tryHandoffPlan(plan, scenario.names[0], manager.lifecycleGeneration)), false);
    await complete(wait(0));
    assert.equal(now - started, primaryEnd);
    assert.deepEqual(scenario.proofs.map(row => row.at - started), [0, 750]);
    assert.notEqual(scenario.proofs[0].url, scenario.proofs[1].url);
    assert.deepEqual(settledAt, [1500, 1500]);
    assert.equal(scenario.requests.length, 0, 'exact-expiry reserve candidates never create controller requests');
    assert.deepEqual(plan.exhaustedHandoff.names, [scenario.names[0]],
      'settled unsent reserves must be eligible at primary end ' + primaryEnd);
    assert.equal(manager.getMeasuredDelays().size, 0);
    assert.equal(manager.snapshot.verifiedExitReady, false);
    assert.equal(await complete(manager.runAutoSelectInternal(true, manager.lifecycleGeneration)), true);
    assert.deepEqual(scenario.requests.map(row => [row.name, row.primary]),
      scenario.names.slice(1).map(name => [name, true]));
    assert.equal(scenario.proofs.length, 3);
    assert.ok(scenario.names.slice(1).includes(scenario.proofs[2].selected));
    assert.equal(scenario.active(), 0);
  }
  for (const offline of [false, true]) {
    const scenario = await fixture(4, true, [90, 90, 90, 8500], [750, 750, 100], [504, 504]);
    const { m: manager, names } = scenario;
    const plan = handoffPlan(scenario, { sameNetwork: true });
    manager.bootVerificationDeadlineAt = now + 18000;
    manager.bootPlanCache = plan;
    const probeDelay = manager.probeDelay.bind(manager);
    const outcomes = new Map();
    manager.probeDelay = async (name, url, budget, cacheResult, pending, priority) => {
      if (priority !== ProbePriority.HANDOFF_RESERVE) {
        return probeDelay(name, url, budget, cacheResult, pending, priority);
      }
      let result;
      if (name === names[1]) {
        await wait(budget);
        result = -3;
      } else if (offline && name === names[2]) {
        await wait(90);
        result = -2;
      } else {
        result = await probeDelay(name, url, budget, cacheResult, pending, priority);
        if (name === names[3]) await wait(1);
      }
      outcomes.set(name, result);
      return result;
    };
    const started = now;
    assert.equal(await complete(manager.tryHandoffPlan(plan, names[0], manager.lifecycleGeneration)), false);
    await complete(wait(0));
    assert.equal(now - started, 1500);
    assert.equal(outcomes.get(names[1]), -3);
    assert.equal(outcomes.get(names[2]), offline ? -2 : -1);
    assert.equal(outcomes.has(names[3]), false, 'sent reserve callback is still pending');
    assert.deepEqual(scenario.requests.map(row => row.name), offline ? [names[3]] : names.slice(2));
    assert.ok(scenario.requests.every(row => row.primary && row.timeout === 1425));
    assert.deepEqual(plan.exhaustedHandoff.names, [names[0], names[2], names[3]]);
    assert.equal(manager.getMeasuredDelays().size, 0);
    assert.equal(manager.snapshot.verifiedExitReady, false);
    assert.equal(scenario.active(), 0);
    const sent = scenario.requests.length;
    assert.equal(await complete(manager.runAutoSelectInternal(true, manager.lifecycleGeneration)), true);
    const next = scenario.requests.slice(sent);
    assert.deepEqual(next.filter(row => row.primary).map(row => row.name), [names[1]]);
    assert.deepEqual(next.filter(row => !row.primary).map(row => row.name), names);
    assert.equal(outcomes.get(names[3]), -2);
    assert.equal(scenario.active(), 0);
  }
  console.log('PASS exact-expiry reserve settlement records unsent candidates independently of dropped rows');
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
    reserveDelays[1] = 90;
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
    assert.equal(now - started, 1600, '1100 ms soft cutoff plus an independent 500 ms proof');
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
    assert.equal(PIPELINED_SLOT0_MAX_WALL_MS, 1900);
    assert.equal(PIPELINED_REMEMBERED_PROBE_TIMEOUT_MS, 1800);
    const f = await fixture(2, false, [], 1799);
    f.m.snapshot.verifiedExitReady = false;
    f.m.snapshot.networkTransitionPending = false;
    f.m.networkObservationSettled = true;
    f.m.bootPlanCache = { targetGroup: GROUP_FALLBACK, candidates: f.names };
    f.m.stickyHealth.getLastGoodNode = () => f.names[0];
    f.m.preferredBootChainName = () => '';
    const started = now;
    assert.equal(await complete(f.m.tryPipelinedRememberedBoot(f.m.lifecycleGeneration)), true);
    assert.equal(now - started, 1799);
    assert.deepEqual(f.writes, [f.names[0]]);
    assert.equal(f.m.lastBootSlot0Hit, true);
    assert.equal(f.m.snapshot.activeNode, f.names[0]);
    assert.equal(f.proofs[0].timeout, PIPELINED_REMEMBERED_PROBE_TIMEOUT_MS);
    assert.equal(f.requests.length, 0, 'a healthy remembered proof launches no speculative probes');
  }
  console.log('PASS a chained remembered-route proof succeeds 1 ms before the timeout');
  {
    const f = await fixture(2, false, [], 1801);
    f.m.snapshot.verifiedExitReady = false;
    f.m.snapshot.networkTransitionPending = false;
    f.m.networkObservationSettled = true;
    f.m.bootPlanCache = { targetGroup: GROUP_FALLBACK, candidates: f.names };
    f.m.stickyHealth.getLastGoodNode = () => f.names[0];
    f.m.preferredBootChainName = () => '';
    const started = now;
    assert.equal(await complete(f.m.tryPipelinedRememberedBoot(f.m.lifecycleGeneration)), false);
    assert.equal(now - started, PIPELINED_REMEMBERED_PROBE_TIMEOUT_MS,
      'a route 1 ms beyond the ceiling fails closed at the configured budget');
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
