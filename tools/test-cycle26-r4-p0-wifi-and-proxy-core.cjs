// Run the real manager, watcher, subscription cache and ranking policy offline.
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const file = path.join(__dirname, 'test-network-handoff.cjs');
const harness = new Module(file, module);
harness.filename = file;
harness.paths = module.paths;
harness._compile(fs.readFileSync(file, 'utf8').split('(async () => {')[0] + `
  module.exports = { root, log, kit, callbacks, timers, ticks, WebEgressGate, NetworkWatcher,
    ProxyManagerImpl, ProxyRuntimeState, ProxyMode, environment, nativeRoute: () => lastNativeRoute };
`, file);
const { root, log, kit, callbacks, timers, ticks, WebEgressGate, NetworkWatcher,
  ProxyManagerImpl, ProxyRuntimeState, ProxyMode, environment, nativeRoute } = harness.exports;
const load = name => require(path.join(root, 'proxy', name + '.ets'));
const { createDefaultAutomationConfig, UNKNOWN_WIFI_HOLD_LABEL } = load('core/NetworkAutoRuleEngine');
const { computeProxyGateView, computePoolSignature } = load('core/ProxyRecoveryPolicy');
const { Subscriptions, KEY_REGISTRY, KEY_ACTIVE_ID } = load('subscription/Subscriptions');
const { SubscriptionLoader } = load('subscription/SubscriptionLoader');
const { LatencyHealthController } = load('core/ProxyRankingPolicy');
const { PoolTier, FAILOVER_MAX_CANDIDATES } = load('chain/StickyHealthController');
const { MihomoCore } = load('core/MihomoCore');
const disk = new Map();
const writes = [];
Object.assign(kit['@kit.CoreFileKit'].fileIo, {
  OpenMode: { CREATE: 1, READ_WRITE: 2, TRUNC: 4 },
  async access(key) { return disk.has(key); }, async mkdir() {},
  async open(key) { return { fd: key }; },
  async write(key, body) { writes.push(key); disk.set(key, body); return Buffer.byteLength(body); },
  async readText(key) { if (!disk.has(key)) throw Error('ENOENT'); return disk.get(key); },
  async fsync() {}, async close() {},
  async rename(from, to) { disk.set(to, disk.get(from)); disk.delete(from); },
  async unlink(key) { disk.delete(key); },
  accessSync: key => disk.has(key), mkdirSync() {}, closeSync() {},
  openSync: key => ({ fd: key }), readTextSync: key => disk.get(key),
  writeSync(key, body) { writes.push(key); disk.set(key, body); },
  renameSync(from, to) { disk.set(to, disk.get(from)); disk.delete(from); },
  unlinkSync: key => disk.delete(key)
});

const cases = [];
const test = (name, run) => cases.push({ name, run });
const settle = () => new Promise(resolve => setImmediate(resolve));
function deferred() {
  let resolve;
  const promise = new Promise(done => { resolve = done; });
  return { resolve, promise };
}
function fire(ms) {
  const entry = [...timers].find(([, timer]) => timer.delay === ms);
  assert.ok(entry, `missing ${ms}ms timer`);
  timers.delete(entry[0]);
  entry[1].callback();
}
function wifiManager() {
  const m = new ProxyManagerImpl(log);
  m.appForeground = true;
  m.ensureCoreLoadedAsync = async () => ({ ok: true });
  const config = { ...createDefaultAutomationConfig(), enabled: true,
    ssidRules: [{ enabled: true, pattern: 'home', matchMode: 'exact', action: 'disable_proxy' }] };
  m.getAutomationConfig = async () => config;
  m.subscribe(snap => {
    if (computeProxyGateView(true, false, snap, m.mode).ready) {
      WebEgressGate.open(false, 0, snap.approvedDirectNetworkId ?? 0);
    }
  });
  return { m, config };
}
test('P0-1 DIRECT to unknown Wi-Fi stays closed after debounce and SSID retry, then recovers', async () => {
  const { m } = wifiManager();
  m.startNetworkWatcher();
  await m.networkEvaluationTail;
  assert.equal(m.snapshot.approvedDirectNetworkId, 1);
  assert.equal(nativeRoute(), 0);
  Object.assign(environment, { netId: 2, ssid: '<unknown ssid>' });
  callbacks.netAvailable({ netId: 2 });
  assert.equal(nativeRoute(), -1);
  for (const delay of [80, 80, 120, 120, 100]) fire(delay);
  await m.networkEvaluationTail;
  assert.equal(m.lastDecision.ruleLabel, UNKNOWN_WIFI_HOLD_LABEL);
  assert.equal(m.snapshot.approvedDirectNetworkId, 0);
  assert.equal(computeProxyGateView(true, false, m.snapshot, m.mode).ready, false);
  assert.equal(nativeRoute(), -1);
  environment.ssid = 'home';
  callbacks.wifiConnectionChange(1);
  fire(80);
  fire(80);
  await m.networkEvaluationTail;
  assert.equal(m.snapshot.approvedDirectNetworkId, 2);
  assert.equal(m.snapshot.lastError, '');
  assert.equal(nativeRoute(), 0);
});
test('P0-1 non-handoff HOLD revokes approval, while no rules and a current manual override work', async () => {
  environment.ssid = '';
  const { m, config } = wifiManager();
  m.snapshot.approvedDirectNetworkId = 1;
  assert.ok(WebEgressGate.open(false, 0, 1));
  await m.applyAutomationNow(false);
  assert.equal(nativeRoute(), -1);
  assert.equal(m.snapshot.approvedDirectNetworkId, 0);
  m.recordManualOverride();
  assert.ok((await m.applyAutomationNow(false)).suppressedByManualOverride);
  assert.equal(m.snapshot.approvedDirectNetworkId, 1);
  environment.netId = 3;
  await m.applyAutomationNow(false);
  assert.equal(nativeRoute(), -1, 'placeholder SSID must not transfer a manual override');
  config.ssidRules = [];
  await m.applyAutomationNow(false);
  assert.equal(m.snapshot.approvedDirectNetworkId, 3);
  assert.equal(nativeRoute(), 0);
});

const node = name => ({ name, type: 'ss', server: 'proxy.example.org', port: 443, airport: 'fixture',
  regionCode: '', regionLabel: '', regionTier: 'other', isNativeTag: false, delayMs: -1, alive: false,
  lines: ['- name: ' + name, '  type: ss', '  server: proxy.example.org', '  port: 443'] });
const parsed = name => ({ proxies: [node(name)], groups: [], rules: [], ruleProviders: [] });
const response = name => ({ ok: true, rawYaml: 'proxies: [' + name + ']', data: parsed(name), updateIntervalHours: 6 });
function subscriptions(...ids) {
  const records = ids.map(id => ({ id, name: id, url: 'https://fixture.invalid/' + id,
    enabled: true, updatedAt: 0, nodeCount: 0 }));
  const stored = new Map([[KEY_REGISTRY, JSON.stringify(records)], [KEY_ACTIVE_ID, ids[0]]]);
  return new Subscriptions({ getString: (key, fallback) => stored.get(key) ?? fallback,
    async putStringDurable(key, value) { stored.set(key, value); } }, '/offline', log);
}
test('P1-2 removed provider cannot write YAML or parsed cache from a late response', async () => {
  const subs = subscriptions('one');
  const late = deferred(), started = deferred();
  SubscriptionLoader.fetchAndParse = () => { started.resolve(); return late.promise; };
  const task = subs.refreshSubscription('one');
  await started.promise;
  await subs.remove('one');
  late.resolve(response('stale'));
  assert.equal((await task).ok, false);
  assert.equal(writes.length, 0);
  assert.equal(disk.size, 0);
  assert.equal(subs.dataCache.size, 0);
  assert.deepEqual(subs.getLoadedNodes(), []);
});
test('P1-2 latest request wins and queued batch items cannot revive a removed provider', async () => {
  const subs = subscriptions('one', 'two', 'three');
  const late = deferred(), started = deferred();
  let calls = 0;
  SubscriptionLoader.fetchAndParse = async () => { started.resolve(); return ++calls === 1 ? late.promise : response('fresh' + calls); };
  const batch = subs.refreshAllSubscriptions(1);
  await started.promise;
  await subs.remove('two');
  assert.ok((await subs.refreshSubscription('one')).ok);
  assert.ok((await subs.refreshSubscription('three')).ok);
  late.resolve(response('stale'));
  assert.equal((await batch).succeeded, 0);
  assert.equal(calls, 3);
  assert.equal(subs.dataCache.get('one').proxies[0].name, 'fresh2');
  assert.equal(disk.get(subs.cachePath('one')), response('fresh2').rawYaml);
  assert.equal(disk.get(subs.cachePath('three')), response('fresh3').rawYaml);
  assert.equal(disk.has(subs.cachePath('two')), false);
});
test('P1-2 deletion after atomic rename and before the cache continuation stays final', async () => {
  const subs = subscriptions('one');
  const gate = deferred(), written = deferred();
  const write = subs.writeRawYaml.bind(subs);
  subs.writeRawYaml = async (...args) => { const ok = await write(...args); written.resolve(ok); await gate.promise; return ok; };
  SubscriptionLoader.fetchAndParse = async () => response('will-delete');
  const task = subs.refreshSubscription('one');
  assert.equal(await written.promise, true);
  assert.ok(disk.has(subs.cachePath('one')));
  await subs.remove('one');
  gate.resolve();
  assert.equal((await task).ok, false);
  assert.equal(subs.dataCache.size + disk.size, 0);
});

async function running(checkVersion = async () => ({ ok: true })) {
  const m = new ProxyManagerImpl(log);
  m.filesDir = '/offline';
  m.state = m.snapshot.state = ProxyRuntimeState.RUNNING;
  m.mode = m.snapshot.mode = ProxyMode.STANDARD;
  const data = parsed('JP');
  data.proxies.push(node('US'));
  const settings = { mode: m.mode, chainAdvanced: { enabled: false }, groupSelections: [],
    controllerPort: 9090, mixedPort: 7890, autoProbeIntervalSec: 60, autoSwitchCooldownSec: 180,
    autoSwitchEnabled: true };
  m.settings = { getCached: () => settings, loadAll: async () => settings,
    saveGroupSelection: async (group, node) => { settings.groupSelections = [{ group, node }]; },
    async clearPendingPreferredNode() {} };
  m.subs = { getActiveData: async () => data, getActiveLoadedNodes: () => data.proxies,
    refreshAllSubscriptions: async () => ({ succeeded: 1 }) };
  const cfg = await m.buildActiveConfig(false, true);
  assert.ok(cfg.ok);
  m.recordAppliedConfig(cfg);
  m.lastTimedPoolRefreshAt = Date.now();
  Object.assign(m.snapshot, { activeGroup: cfg.exitGroup, activeNode: 'JP', verifiedExitReady: true,
    mixedPort: cfg.mixedPort, controllerPort: cfg.controllerPort, approvedDirectNetworkId: 1 });
  m.verifiedNetworkEpoch = m.networkHandoffEpoch;
  m.applyChainPolicy = () => {};
  m.fetchGroupMembers = async () => data.proxies.map(item => item.name);
  m.fetchGroupMembersDetailed = async () => ({ ok: true, members: await m.fetchGroupMembers() });
  let leaf = 'JP';
  m.putSelection = async (_, name) => { leaf = name; return { ok: true }; };
  m.fetchGroupNow = async () => leaf;
  m.probeWebRoute = m.probeDelay = async () => 25;
  const control = m.control.bind(m);
  m.control = (route, ...args) => route === '/version' ? checkVersion() : control(route, ...args);
  const reloads = [];
  m.applyKernelConfig = async key => { reloads.push(disk.get(key)); return true; };
  m.startCore = async () => { throw Error('unexpected restart'); };
  return { m, data, reloads, leaf: () => leaf };
}
test('P1-3 a tap during timed download wins, then one reload reasserts the new leaf', async () => {
  const { m, data, reloads, leaf } = await running();
  const download = deferred(), selection = deferred();
  m.subs.refreshAllSubscriptions = () => download.promise;
  const refresh = m.silentTimedPoolRefresh(m.lifecycleGeneration);
  m.probeDelay = () => selection.promise;
  const tap = m.selectNode(m.snapshot.activeGroup, 'US');
  data.proxies.push(node('SG'));
  download.resolve({ succeeded: 1 });
  await refresh;
  await ticks();
  assert.ok(m.downloadedPoolVersion > m.appliedPoolVersion);
  assert.equal(reloads.length, 0);
  selection.resolve(30);
  assert.ok(await tap);
  await settle();
  assert.equal(reloads.length, 1);
  assert.match(reloads[0], /SG/);
  assert.equal(leaf(), 'US');
  assert.equal(m.snapshot.activeNode, 'US');
  assert.ok(m.stickyTopologyNames.has('SG'), 'new nodes must join live failover');
  assert.equal(m.downloadedPoolVersion, m.appliedPoolVersion);
});
test('P1-3 epoch change during candidate build waits for a verified new network', async () => {
  const { m, data, reloads } = await running();
  const gate = deferred();
  m.subs.getActiveData = () => gate.promise;
  data.rules.push('DOMAIN,blocked.example,REJECT');
  await m.silentTimedPoolRefresh(m.lifecycleGeneration);
  await ticks();
  assert.ok(m.poolApplyRunning);
  environment.netId = 2;
  m.beginNetworkChange(false);
  gate.resolve(data);
  await settle();
  assert.equal(reloads.length, 0);
  m.evaluateAndApply = async () => ({ action: 'keep' });
  m.verifyAndSelectInitialExit = async () => true;
  await m.handleNetworkChange(NetworkWatcher.queryCurrentEnvironment());
  await settle();
  assert.equal(reloads.length, 1);
  assert.equal(m.appliedPoolVersion, m.downloadedPoolVersion);
});
test('P1-3 rejected timer reload retains its pending version without a restart or tight retry', async () => {
  const { m, data } = await running();
  data.rules.push('DOMAIN,blocked.example,REJECT');
  let attempts = 0;
  m.hotReloadConfig = async () => { attempts++; return false; };
  await m.silentTimedPoolRefresh(m.lifecycleGeneration);
  await settle();
  m.drainPendingLifecycleWork();
  assert.equal(attempts, 1);
  assert.ok(m.appliedPoolVersion < m.downloadedPoolVersion);
  assert.equal(m.state, ProxyRuntimeState.RUNNING);
});
test('P1-4 emitted STANDARD rules, order, group members and local providers drive reloads', async () => {
  const { m, data, reloads } = await running();
  const nodes = computePoolSignature(data.proxies);
  await m.notifyPoolChanged();
  data.rules.push('DOMAIN,discard.example,DIRECT', 'MATCH,REJECT');
  await m.notifyPoolChanged();
  assert.equal(reloads.length, 0, 'filtered input must not disturb the live route');
  data.rules.push('DOMAIN,blocked.example,REJECT');
  await m.notifyPoolChanged();
  assert.equal(reloads.length, 1);
  assert.match(reloads[0], /blocked\.example,REJECT/);
  data.rules.push('DOMAIN,other.example,REJECT');
  await m.notifyPoolChanged();
  data.rules.reverse();
  await m.notifyPoolChanged();
  assert.equal(reloads.length, 3);
  data.groups.push({ name: 'regional', type: 'select', members: ['JP', 'US'] });
  await m.notifyPoolChanged();
  data.groups[0].members.reverse();
  await m.notifyPoolChanged();
  assert.equal(reloads.length, 5);
  data.ruleProviders.push('local:', '  type: file', '  path: ./one.yaml');
  data.rules.push('RULE-SET,local,REJECT');
  await m.notifyPoolChanged();
  data.ruleProviders[2] = '  path: ./two.yaml';
  await m.silentTimedPoolRefresh(m.lifecycleGeneration);
  await settle();
  assert.equal(reloads.length, 7);
  await m.notifyPoolChanged();
  assert.equal(reloads.length, 7);
  assert.equal(m.lastPoolSignature, nodes);
  assert.equal(m.snapshot.verifiedExitReady, true);
});
test('P1-5 failover route write excludes restarts and coalesces notifications', async () => {
  const { m, data, reloads } = await running();
  const gate = deferred();
  m.probeWebRoute = () => gate.promise;
  const write = m.selectVerifiedRoute(m.snapshot.activeGroup, 'JP', m.lifecycleGeneration, m.networkHandoffEpoch, 1);
  await ticks();
  assert.equal(m.routeWriting, true);
  data.rules.push('DOMAIN,first.example,REJECT');
  await m.notifyPoolChanged();
  data.rules.push('DOMAIN,latest.example,REJECT');
  await m.notifyPoolChanged();
  assert.equal(await m.restartIfRunning(), false);
  assert.equal(reloads.length, 0);
  gate.resolve(40);
  assert.equal(await write, 40);
  await settle();
  assert.equal(reloads.length, 1);
  assert.match(reloads[0], /latest\.example/);
  assert.equal(m.pendingPoolChanged, false);
});
test('P1-5 all config owners defer the same version until released', async () => {
  for (const flag of ['busy', 'autoSelecting', 'probeAdmissionRunning', 'silentScreenRunning',
    'replenishingPool', 'timedRefreshRunning', 'poolApplyRunning']) {
    const { m, data, reloads } = await running();
    m[flag] = true;
    data.proxies.push(node('SG'));
    await m.notifyPoolChanged();
    assert.equal(await m.restartIfRunning(), false, flag);
    assert.equal(reloads.length, 0, flag);
    m[flag] = false;
    m.schedulePendingLifecycleDrain();
    await settle();
    assert.equal(reloads.length, 1, flag);
  }
});
test('P1-5/P2-1 background failover retains ownership through dead-connection cleanup', async () => {
  const { m, data, reloads, leaf } = await running();
  const cleanup = deferred();
  m.syncLiveActiveSelection = async () => {};
  m.applyStickyTopology(['JP', 'US']);
  m.stickyHealth.observeActive('JP', PoolTier.NEAR);
  m.stickyHealth.applyPolicyOverrides(1, 120);
  m.stickyHealth.lastSwitchAt = 0;
  m.probeDelay = async name => name === 'JP' ? -1 : 40;
  let cleaning = false;
  m.closeConnectionsForDeadProxy = async () => { cleaning = true; await cleanup.promise; };
  m.setAppForeground(false);
  const heartbeat = m.stickyTick();
  await settle();
  assert.equal(cleaning, true);
  assert.equal(leaf(), 'US');
  data.rules.push('DOMAIN,new.example,REJECT');
  await m.notifyPoolChanged();
  assert.equal(reloads.length, 0);
  cleanup.resolve();
  await heartbeat;
  await settle();
  assert.equal(reloads.length, 1);
  assert.equal(leaf(), 'US');
  assert.equal(m.snapshot.activeNode, 'US');
});

test('P1-6 eight fast NEAR hints cannot crowd out the only healthy FAR or vice versa', async () => {
  for (const opposite of [PoolTier.FAR, PoolTier.NEAR]) {
    let now = 1000;
    const health = new LatencyHealthController(() => now);
    const tier = opposite === PoolTier.FAR ? PoolTier.NEAR : PoolTier.FAR;
    const meta = (name, tier) => ({ name, frontName: name, frontHost: name, provider: name, tier });
    const crowded = Array.from({ length: 8 }, (_, i) => meta('dead' + i, tier));
    const other = [meta('live', opposite)];
    health.setTopology(tier === PoolTier.NEAR ? crowded : other, tier === PoolTier.FAR ? crowded : other);
    health.observeActive('incumbent', tier);
    health.applyPolicyOverrides(1, 120);
    for (const item of crowded) health.recordProbe(item.name, 10);
    health.recordProbe('live', 500);
    now += 180;
    const tried = new Set();
    const decision = await health.tickActiveHealth(async name => {
      if (name !== 'incumbent') tried.add(name);
      return name === 'live' ? 200 : -1;
    }, async name => name === 'live');
    assert.equal(decision.switched, true, decision.detail);
    assert.equal(health.getActiveNode(), 'live');
    assert.equal(tried.size, FAILOVER_MAX_CANDIDATES);
  }
});
test('P1-6 equal verified RTT prefers healthier history over alphabetical order', async () => {
  const health = new LatencyHealthController();
  for (let i = 0; i < 12; i++) {
    health.recordProbe('A', 330);
    health.recordProbe('Z', 30);
  }
  const rows = await health.compareVerified(['A', 'Z'], async () => 60, () => true, 3000, 500);
  assert.deepEqual(rows.map(r => r.name), ['Z', 'A']);
  assert.ok(rows[0].score < rows[1].score);
});

test('P2-1 background cancels warmup, skips refill and refresh, keeps active checks and catches up once', async () => {
  const probe = deferred();
  let probes = 0;
  const { m } = await running(() => { probes++; return probe.promise; });
  let refreshes = 0, health = 0, plans = 0;
  m.subs.refreshAllSubscriptions = async () => { refreshes++; return { succeeded: 1 }; };
  m.lastTimedPoolRefreshAt = 0;
  m.syncLiveActiveSelection = async () => {};
  m.buildAutoSelectPlan = async () => { plans++; return { candidates: [] }; };
  m.probeDelay = async () => { health++; return 30; };
  m.schedulePostBootSilentWarmup(m.lifecycleGeneration);
  assert.ok(m.postBootWarmupTimerId >= 0);
  m.setAppForeground(false);
  assert.equal(m.postBootWarmupTimerId, -1);
  await m.stickyTick();
  assert.ok(health > 0);
  assert.equal(await m.maybeRunSilentPoolScreen('post-boot'), 0);
  await m.maintainValidatedPool(m.lifecycleGeneration);
  m.maybeStartTimedPoolRefresh(m.lifecycleGeneration);
  await m.silentTimedPoolRefresh(m.lifecycleGeneration);
  assert.equal(plans + refreshes, 0);
  assert.equal(m.lastTimedPoolRefreshAt, 0);
  assert.equal(m.state, ProxyRuntimeState.RUNNING);
  m.setAppForeground(true);
  m.setAppForeground(true);
  await settle();
  assert.equal(probes, 1);
  assert.equal(refreshes, 0);
  assert.equal(m.foregroundCatchupPending, true);
  probe.resolve({ ok: true });
  await settle();
  assert.equal(refreshes, 1);
  assert.equal(m.foregroundCatchupPending, false);
  assert.equal(m.appliedPoolVersion, m.downloadedPoolVersion);
});
test('P2-1 delayed foreground checks cannot resume a hidden, disposed or unverified pool', async () => {
  for (const outcome of ['hidden', 'disposed', 'rejected']) {
    const probe = deferred();
    const { m } = await running(async () => {
      await probe.promise;
      if (outcome === 'rejected') throw Error('fixture');
      return { ok: true };
    });
    let refreshes = 0;
    m.lastTimedPoolRefreshAt = 0;
    m.subs.refreshAllSubscriptions = async () => { refreshes++; return { succeeded: 1 }; };
    m.setAppForeground(false);
    m.setAppForeground(true);
    await settle();
    assert.equal(m.foregroundHealPending, true);
    if (outcome === 'hidden') m.setAppForeground(false);
    if (outcome === 'disposed') await m.shutdown();
    probe.resolve();
    await settle();
    assert.equal(m.foregroundHealPending, false);
    assert.equal(refreshes, 0, outcome);
    assert.equal(m.lastTimedPoolRefreshAt, 0, outcome);
  }
});
test('P2-1 a download finishing while hidden applies on return without another download', async () => {
  const { m, data, reloads } = await running();
  const gate = deferred();
  let downloads = 0;
  m.subs.refreshAllSubscriptions = () => { downloads++; return gate.promise; };
  m.lastTimedPoolRefreshAt = 0;
  m.maybeStartTimedPoolRefresh(m.lifecycleGeneration);
  m.setAppForeground(false);
  data.rules.push('DOMAIN,blocked.example,REJECT');
  gate.resolve({ succeeded: 1 });
  await settle();
  assert.equal(reloads.length, 0);
  m.setAppForeground(true);
  await settle();
  assert.equal(downloads, 1);
  assert.equal(reloads.length, 1);
});
test('P2-1 a paused batch starts no queued requests until foreground and applies once', async () => {
  const { m, reloads } = await running();
  const first = deferred(), started = deferred();
  const subs = subscriptions('one', 'two', 'three');
  subs.dataCache.set('one', parsed('JP'));
  m.subs = subs;
  const requests = [];
  SubscriptionLoader.fetchAndParse = async url => {
    requests.push(url);
    if (requests.length === 2) started.resolve();
    const result = response('JP');
    result.data.rules.push('DOMAIN,updated.example,REJECT');
    if (requests.length <= 2) await first.promise;
    return result;
  };
  m.lastTimedPoolRefreshAt = 0;
  m.maybeStartTimedPoolRefresh(m.lifecycleGeneration);
  await started.promise;
  assert.equal(requests.length, 2);
  m.setAppForeground(false);
  first.resolve();
  await settle();
  assert.equal(requests.length, 2);
  assert.equal(reloads.length, 0);
  m.setAppForeground(true);
  await settle();
  assert.equal(requests.length, 3, 'foreground catch-up must skip completed providers');
  assert.equal(requests.filter(url => url.endsWith('/three')).length, 1);
  assert.equal(reloads.length, 1);
  assert.equal(m.appliedPoolVersion, m.downloadedPoolVersion);
});
test('P2-1 hiding the app cancels refill timers and preempts in-flight refill preparation', async () => {
  const { m, reloads } = await running();
  m.mode = m.snapshot.mode = ProxyMode.CHAINED;
  const inspection = deferred();
  let reads = 0;
  m.inspectChainedPoolHealth = () => { reads++; return inspection.promise; };
  m.schedulePostBootPoolReplenish(m.lifecycleGeneration);
  assert.ok(m.postBootReplenishTimerId >= 0);
  const active = m.replenishDepletedChainedPool();
  m.setAppForeground(false);
  assert.equal(m.postBootReplenishTimerId, -1);
  inspection.resolve({ members: ['dead'], aliveCount: 0, deadCount: 1, unusedSpareCount: 5 });
  assert.equal((await active).replenished, false);
  assert.equal((await m.replenishDepletedChainedPool()).replenished, false);
  assert.equal(reads, 1);
  assert.equal(reloads.length, 0);
});
test('P2-1 background prevents standby and cancels an in-flight build without leaking mode, ports or YAML', async () => {
  const m = new ProxyManagerImpl(log);
  m.appForeground = true;
  const gate = deferred();
  const standbySettings = { mode: ProxyMode.STANDARD, mixedPort: 7890, controllerPort: 9090,
    groupSelections: [], chainAdvanced: {
      enabled: false, transitMode: 'auto_fallback_pool', pinnedTransitNode: '',
      landing: { enabled: false, name: '', protocol: 'vless', server: '', port: 0, username: '',
        passwordEncrypted: '', uuidOrSecretEncrypted: '', sni: '', skipCertVerify: false, tls: false },
      probeTransitSeparately: false, consecutiveFailThreshold: 3, switchCooldownSeconds: 60,
      fallbackPoolSize: 60, maxSlotsPerSharedHost: 4, strictProtocolGate: true,
      rejectOverseasQuic: true, bypassAirportDomains: true
    } };
  m.settings = { getCached: () => standbySettings, loadAll: () => gate.promise };
  m.subs = {};
  m.snapshot.mixedPort = 8123;
  m.ensureCoreLoadedAsync = async () => ({ ok: true });
  const boot = m.ensureStandbyProbeKernelReady();
  await ticks();
  await ticks();
  assert.ok(m.standbyProbeStartPromise);
  m.setAppForeground(false);
  gate.resolve(standbySettings);
  assert.equal(await boot, false);
  assert.equal(m.standbyProbeStartPromise, null);
  assert.equal(m.standbyProbeActive, false);
  assert.equal(m.mode, ProxyMode.DIRECT);
  assert.equal(m.snapshot.mixedPort, 8123);
  assert.equal(await m.ensureStandbyProbeKernelReady(), false);
  assert.equal(writes.length, 0);
});

let complete = false;
process.on('beforeExit', () => {
  if (!complete && !process.exitCode) throw Error('unsettled Cycle 26 fixture');
});
(async () => {
  await WebEgressGate.initialize();
  const fetch = SubscriptionLoader.fetchAndParse;
  const stop = MihomoCore.stop;
  for (const { name, run } of cases) {
    NetworkWatcher.stop();
    timers.clear();
    disk.clear();
    writes.length = 0;
    Object.assign(environment, { netId: 1, bearer: 1, ssid: 'home' });
    WebEgressGate.block();
    MihomoCore.stop = () => ({ ok: true });
    try {
      await run();
      console.log('PASS ' + name);
    } finally {
      SubscriptionLoader.fetchAndParse = fetch;
      MihomoCore.stop = stop;
    }
  }
  complete = true;
  console.log(`Cycle 26 passed ${cases.length} offline tests`);
})().catch(error => { console.error(error.stack); process.exitCode = 1; });
