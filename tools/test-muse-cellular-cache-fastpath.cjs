'use strict';

// Regression coverage for the cellular handoff stall fixes:
//  1. recent cross-network pool cache hints survive a durable restart;
//  2. chained boot screens a small top wave first and opens the verified
//     route without waiting for every transit/chain candidate;
//  3. default startup/handoff active chain pool is lean (12) while the full
//     subscription catalogue stays available to Node Explorer / passive probes.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');

const harnessFile = path.join(__dirname, 'test-network-handoff.cjs');
const harness = new Module(harnessFile, module);
harness.filename = harnessFile;
harness.paths = Module._nodeModulePaths(__dirname);
const harnessSource = fs.readFileSync(harnessFile, 'utf8');
harness._compile(harnessSource.slice(0, harnessSource.indexOf('(async () => {')) +
  '\nmodule.exports = { root, managerFixture, ProxyMode, NetworkWatcher };', harnessFile);
const { root, managerFixture, ProxyMode, NetworkWatcher } = harness.exports;

const { formatLandingChainName } = require(path.join(root, 'proxy/chain/ChainModel.ets'));
const { GROUP_FALLBACK, GROUP_PROBE_ONLY, buildChainedPool } =
  require(path.join(root, 'proxy/chain/ChainBuilder.ets'));
const { yamlScalar } = require(path.join(root, 'proxy/chain/ChainValidator.ets'));
const { ProxySettingsStore } = require(path.join(root, 'proxy/core/ProxySettings.ets'));
const { ProxyManagerImpl } = require(path.join(root, 'proxy/core/ProxyManager.ets'));
const { ProxyRuntimeState, TransitSelectionMode } = require(path.join(root, 'contracts/ProxyContracts.ets'));

const log = { info() {}, debug() {}, warn() {}, error() {} };
let now = 1000000;
let seq = 0;
const jobs = new Map();
Date.now = () => now;
global.setTimeout = (fn, ms) => {
  const id = ++seq;
  jobs.set(id, { at: now + Math.max(0, ms), fn });
  return id;
};
global.clearTimeout = id => jobs.delete(id);
const wait = ms => new Promise(resolve => setTimeout(resolve, ms));

async function complete(task) {
  let settled = false, value, failure;
  task.then(result => { value = result; settled = true; }, err => { failure = err; settled = true; });
  for (let i = 0; i < 2000 && !settled; i++) {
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

let passed = 0;
async function test(name, body) {
  NetworkWatcher.stop();
  jobs.clear();
  await body();
  passed++;
  console.log('PASS ' + name);
}

function prefsWithChain(json) {
  const disk = new Map();
  if (json !== undefined) { disk.set('proxy.chain_advanced', json); }
  return {
    getString: (key, def) => disk.has(key) ? disk.get(key) : def,
    getNumber: (key, def) => disk.has(key) ? disk.get(key) : def,
    getBoolean: (key, def) => disk.has(key) ? disk.get(key) : def,
    putString: async (key, value) => { disk.set(key, value); },
    putStringDurable: async (key, value) => { disk.set(key, value); }
  };
}

function poolNode(region, index, airport) {
  const name = region + ' ' + String(index).padStart(3, '0');
  const server = 'r' + index.toString() + '.reserved.test';
  return {
    name, airport, type: 'trojan', port: 443, server, regionCode: region,
    delayMs: -1, alive: false,
    lines: ['- name: ' + name, '  type: trojan', '  server: ' + server,
      '  port: 443', '  password: fixture']
  };
}

function passiveCatalogue(built) {
  const lines = built.extraGroupsYaml;
  const idx = lines.findIndex(line => line.indexOf(GROUP_PROBE_ONLY) >= 0);
  assert.ok(idx >= 0, 'passive probe-only catalogue group must be emitted');
  const value = yamlScalar(lines.slice(idx, idx + 4), 'proxies');
  assert.ok(value, 'passive catalogue must expose a proxies list');
  return JSON.parse(value);
}

function screenedFixture(count, resultFor) {
  return (async () => {
    jobs.clear();
    const m = await managerFixture();
    const nodes = Array.from({ length: count }, (_, i) => poolNode('JP', i, 'fixture'));
    const names = nodes.map(node => formatLandingChainName('fixture', node.name));
    m.mode = m.snapshot.mode = ProxyMode.CHAINED;
    m.snapshot.activeNode = '';
    m.snapshot.activeGroup = GROUP_FALLBACK;
    m.snapshot.mixedPort = 7891;
    m.snapshot.verifiedExitReady = false;
    m.stickyTargetGroup = GROUP_FALLBACK;
    m.getLoadedNodes = () => nodes;
    m.fetchGroupMembersDetailed = async () => ({ ok: true, members: names });
    m.fetchGroupMembers = async () => names;
    m.getProbeTargets = async () => names;
    m.scheduleValidatedPoolSave = m.persistStickyState = () => {};
    m.schedulePendingLifecycleDrain = () => {};
    m.fillAttributionAsync = async () => {};
    m.schedulePostBootPoolReplenish = m.schedulePostBootSilentWarmup = async () => {};
    m.syncLiveActiveSelection = async () => {};
    m.applyStickyTopology(names);
    m.buildAutoSelectPlan = async () => ({ targetGroup: GROUP_FALLBACK, candidates: names });
    const writes = [], proofs = [], requests = [], published = [];
    const requestsAtProofStart = [];
    let selected = '';
    m.putSelection = async (_group, leaf) => {
      selected = leaf;
      writes.push(leaf);
      return { ok: true };
    };
    m.fetchGroupNow = async () => selected;
    m.probeDelay = (name, url, budget, cacheResult, pending, priority) => new Promise(resolve => {
      const index = requests.length + 1;
      const entry = { name, url, budget, priority, at: now };
      requests.push(entry);
      const plan = resultFor(index, name, entry);
      let settled = false;
      const finish = delay => {
        if (settled) { return; }
        settled = true;
        if (pending) { pending.delete(cancel); }
        resolve(delay);
      };
      const id = setTimeout(() => finish(plan.delay), plan.afterMs);
      const cancel = () => {
        if (settled) { return; }
        settled = true;
        clearTimeout(id);
        resolve(-1);
      };
      if (pending) { pending.add(cancel); }
    });
    m.probeWebRoute = async () => {
      requestsAtProofStart.push(requests.length);
      await wait(500);
      return 500;
    };
    const originalPublish = m.publish.bind(m);
    m.publish = (state, changed) => {
      published.push({ state, active: m.snapshot.activeNode, at: now });
      originalPublish(state, changed);
    };
    return { m, names, nodes, writes, proofs, requests, published, requestsAtProofStart };
  })();
}

process.on('beforeExit', () => {
  if (jobs.size > 0) { jobs.clear(); }
});

(async () => {
  await test('default chain pool is lean 12 with full catalogue and legacy migration', async () => {
    const defaults = new ProxySettingsStore({}, log).getCached().chainAdvanced;
    assert.equal(defaults.fallbackPoolSize, 12, 'default active pool must be 12 chains');
    assert.equal(defaults.maxSlotsPerSharedHost, 4);

    const legacy60 = await new ProxySettingsStore(prefsWithChain(
      JSON.stringify({ fallbackPoolSize: 60 })), log).loadAll();
    assert.equal(legacy60.chainAdvanced.fallbackPoolSize, 12, 'old 60-slot default migrates to lean cap');
    const legacy5 = await new ProxySettingsStore(prefsWithChain(
      JSON.stringify({ fallbackPoolSize: 5 })), log).loadAll();
    assert.equal(legacy5.chainAdvanced.fallbackPoolSize, 12, 'legacy tiny default migrates to lean cap');
    const custom30 = await new ProxySettingsStore(prefsWithChain(
      JSON.stringify({ fallbackPoolSize: 30 })), log).loadAll();
    assert.equal(custom30.chainAdvanced.fallbackPoolSize, 30, 'explicit custom pool size is preserved');

    const near = ['HK', 'JP', 'SG', 'TW'];
    const nodes = Array.from({ length: 60 }, (_, i) =>
      poolNode(i % 5 === 0 ? 'US' : near[i % near.length], i, i % 2 === 0 ? 'alpha' : 'beta'));
    const before = JSON.stringify(nodes);
    const chainConfig = {
      ...defaults,
      enabled: true,
      strictProtocolGate: true,
      transitMode: TransitSelectionMode.AUTO_FALLBACK_POOL,
      landing: {
        enabled: true, name: '', protocol: 'http', server: 'landing.example.test', port: 443,
        username: '', passwordEncrypted: '', uuidOrSecretEncrypted: '', sni: '',
        tls: false, skipCertVerify: false
      }
    };
    const built = buildChainedPool(nodes, chainConfig, '', new Map(), new Set(), '');
    assert.equal(built.pairs.length, 12, 'only the lean 12-chain active pool is emitted as active pairs');
    assert.equal(built.fallbackMembers.length, 12);
    assert.equal(built.pairs.filter(pair => pair.isNear).length, 10, 'near budget preserves diversity');
    assert.equal(built.pairs.filter(pair => !pair.isNear).length, 2, 'far emergency backups stay represented');
    assert.ok(new Set(built.pairs.map(pair => pair.airport)).size >= 2, 'multiple airports participate');
    assert.ok(new Set(built.pairs.map(pair => pair.regionCode)).size >= 3, 'multiple near regions participate');

    const passive = passiveCatalogue(built);
    assert.equal(passive.length, nodes.length - 12, 'remaining eligible chains stay in passive catalogue');
    assert.equal(new Set([...built.fallbackMembers, ...passive]).size, nodes.length,
      'Node Explorer full node catalogue remains covered end to end');
    assert.equal(JSON.stringify(nodes), before, 'building the active pool must not mutate loaded nodes');
  });

  await test('Wi-Fi verified sample persists durably and restores as a cellular warm hint', async () => {
    const node = poolNode('JP', 0, 'fixture');
    const chainName = formatLandingChainName('fixture', node.name);
    const topology = 'fixture-topology';
    const writes = [];
    const first = new ProxyManagerImpl(log);
    first.mode = first.snapshot.mode = ProxyMode.CHAINED;
    first.state = ProxyRuntimeState.RUNNING;
    first.getLoadedNodes = () => [node];
    first.getCurrentNetwork = () => ({ networkKey: 'wifi:fixture' });
    first.poolTopologyFingerprint = () => topology;
    first.stickyPersistencePrefs = {
      putStringDurable: async (key, value) => { writes.push([key, value]); },
      putString: async () => { throw Error('durable write must be preferred'); }
    };
    first.validatedPool.record(node, chainName, 82, 'wifi:fixture', 'chained', topology, now);
    first.persistValidatedPool();
    await first.poolPersistTail;
    assert.equal(writes.length, 1);
    assert.match(writes[0][0], /pool|validated/i);

    const secondLogs = [];
    const second = new ProxyManagerImpl({
      info: (_tag, msg) => secondLogs.push(msg), debug() {}, warn() {}, error() {}
    });
    second.mode = second.snapshot.mode = ProxyMode.CHAINED;
    second.state = ProxyRuntimeState.RUNNING;
    second.getLoadedNodes = () => [node];
    second.getCurrentNetwork = () => ({ networkKey: 'cellular:fixture' });
    second.poolTopologyFingerprint = () => topology;
    second.validatedPool.importJson(writes[0][1]);
    second.restoreValidatedPool([node], ProxyMode.CHAINED);
    second.liveChainMembers = [chainName];
    assert.equal(second.getMeasuredDelays().get(chainName), 82);
    assert.equal(second.getMeasuredDelays().get(node.name), 82);
    assert.equal(second.warmNetworkDelayNames.has(chainName), true);
    assert.equal(second.getLiveAliveNodeCount(), 0, 'a visible Wi-Fi badge is not a live cellular sample');
    assert.notEqual(second.snapshot.verifiedExitReady, true);
    assert.equal(second.crossNetworkHintDelays.get(chainName), 82,
      'reopen on cellular restores recent Wi-Fi verified chain as an ordering-only hint');
    assert.equal(second.restoredCrossNetworkPoolNames.has(chainName), true);
    assert.equal(second.restoredExactPoolNames.size, 0);
    assert.ok(secondLogs.some(line => line.indexOf('pool cache restored candidates=1 exact=0 crossNetwork=1') >= 0),
      'restored log no longer collapses to candidates=0 across a network switch');
    second.scheduleValidatedPoolSave = () => {};
    second.recordMeasuredDelay(chainName, 47);
    assert.equal(second.getLiveAliveNodeCount(), 1);
    assert.equal(second.getMeasuredDelays().get(node.name), 47);
    assert.equal(second.warmNetworkDelayNames.has(chainName), false);
    assert.equal(second.crossNetworkHintDelays.has(chainName), false);
    assert.equal(second.restoredCrossNetworkPoolNames.has(chainName), false);
    assert.notEqual(second.snapshot.verifiedExitReady, true, 'even a fresh delay cannot authorize egress');
  });

  await test('screened-first chained boot opens route on top wave and fills rest asynchronously', async () => {
    const started = now;
    const f = await screenedFixture(12, (index) => index === 1
      ? { afterMs: 1600, delay: 120 }
      : index <= 6
        ? { afterMs: 8500, delay: -1 }
        : { afterMs: 300, delay: 200 });
    const ok = await complete(f.m.runAutoSelectInternal(true, f.m.lifecycleGeneration));
    assert.equal(ok, true);
    assert.equal(f.m.screenedFastGateOpened, true, 'screened fast gate telemetry path must engage');
    assert.equal(f.writes.length, 1);
    assert.equal(f.writes[0], f.requests[0].name, 'the first healthy full chain is the verified winner');
    assert.equal(f.requestsAtProofStart[0], 6, 'Phase 1 probes only the six-candidate top wave before opening the route');
    assert.ok(f.requests.slice(0, 6).every(row => f.names.indexOf(row.name) >= 0),
      'screened boot probes only full landing chains, never transit sweeps');
    assert.ok(f.requests.slice(0, 6).every(row => row.budget !== 5000 && row.budget <= 8500),
      'the old 5000 ms transit screen timeout is gone');
    assert.equal(now - started, 2150, 'initial route opens after first sample, grace and proof without waiting for stragglers');
    assert.equal(f.m.snapshot.activeNode, f.writes[0]);

    // The remaining lean-pool candidates must be filled in the background at
    // low concurrency after the gate is already open, not in the boot race.
    for (let i = 0; i < 40; i++) {
      const measured = f.m.getMeasuredDelays();
      if (f.names.every(name => measured.has(name))) { break; }
      await complete(wait(200));
    }
    const settledDelays = f.m.getMeasuredDelays();
    assert.ok(f.names.every(name => settledDelays.has(name)),
      'background fill eventually measured the remaining active candidates');
    const background = f.requests.slice(6);
    assert.ok(background.length > 0, 'background fill ran after the verified route commit');
    const perTime = new Map();
    for (const row of background) { perTime.set(row.at, (perTime.get(row.at) || 0) + 1); }
    assert.ok([...perTime.values()].every(count => count <= 2),
      'background fill respects its concurrency cap of 2');
    assert.ok(background.every(row => f.names.indexOf(row.name) >= 0 && row.budget !== 5000));
  });

  await test('Phase 2 probes remaining active candidates in small batches only after Phase 1 fails', async () => {
    const started = now;
    const f = await screenedFixture(12, (index) => index <= 6
      ? { afterMs: 300, delay: -1 }
      : index === 7
        ? { afterMs: 120, delay: 90 }
        : { afterMs: 8500, delay: -1 });
    const ok = await complete(f.m.runAutoSelectInternal(true, f.m.lifecycleGeneration));
    assert.equal(ok, true);
    assert.equal(f.m.screenedFastGateOpened, true);
    assert.equal(f.writes.length, 1);
    assert.equal(f.writes[0], f.requests[6].name,
      'the first healthy chain in the next small batch wins once Phase 1 yields nothing');
    assert.equal(f.requestsAtProofStart[0], 10,
      'Phase 2 starts one four-chain batch, not the whole 12-chain active pool');
    assert.ok(f.requests.slice(0, 10).every(row => f.names.indexOf(row.name) >= 0 && row.budget !== 5000));
    assert.equal(now - started, 970, 'failed first wave then bounded batch opens route quickly');
    assert.ok(f.requests.length >= 10);
    f.m.cancelScreenedBackgroundFill();
  });

  console.log('RESULT passed=' + passed + ' failed=0');
  jobs.clear();
  NetworkWatcher.stop();
})().catch(err => {
  console.error(err.stack || err);
  process.exitCode = 1;
});
