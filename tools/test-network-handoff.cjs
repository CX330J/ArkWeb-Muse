// Executes the real ArkTS watcher, ingress service and manager queue with
// simulated OS/native boundaries. No internet, device state or account data.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
require.extensions['.ets'] = (module, filename) => {
  module._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};
const callbacks = {};
const timers = new Map();
let timerSeq = 0, nativeBlocks = 0, hardBlocks = 0, applied = 0, lastNativeRoute = -1, lastDirectNetwork = 0;
let environment = { netId: 1, bearer: 1, ssid: 'fixture-wifi' };
// This integration fixture represents a process where MyAbilityStage has
// already enabled both advanced-security backstops before proxy ingress.
global.AppStorage = {
  get: key => key === 'muse_advanced_security_udp_disabled' ? true : undefined,
  setOrCreate() {}
};
const originalTimeout = global.setTimeout;
const originalClear = global.clearTimeout;
global.setTimeout = (callback, delay) => { timers.set(++timerSeq, { callback, delay }); return timerSeq; };
global.clearTimeout = id => timers.delete(id);
const log = { info() {}, debug() {}, warn() {}, error() {}, fatal() {} };
const native = {
  webEgressPort: () => 31999,
  // `handoff === true` is the PAUSED path (beginHandoff): new sockets wait at
  // the local ingress while existing ones are left to fail naturally. Only a
  // no-arg/false call is the destructive hard block that wipes the route.
  webEgressBlock: (handoff) => {
    nativeBlocks++;
    if (handoff !== true) { hardBlocks++; }
    lastNativeRoute = -1;
  },
  webEgressRoute: (port, networkId) => {
    lastNativeRoute = port;
    lastDirectNetwork = networkId;
    return port >= 0 && port <= 65535;
  }
};
const connection = {
  NetBearType: { BEARER_WIFI: 1, BEARER_CELLULAR: 2, BEARER_ETHERNET: 3 },
  getDefaultNetSync: () => ({ netId: environment.netId }),
  getNetCapabilitiesSync: () => ({ bearerTypes: [environment.bearer] }),
  createNetConnection: () => ({
    on(name, callback) { callbacks[name] = callback; },
    register(callback) { callback(null); },
    unregister(callback) { callback(null); }
  })
};
class ProxyConfig {
  clearImplicitRules() { this.implicitCleared = true; }
  insertProxyRule(rule) { this.rule = rule; }
}
let ingressConfig;
const kit = {
  '@kit.ArkWeb': { webview: { ProxyConfig, ProxyController: {
    applyProxyOverride(config, callback) { applied++; ingressConfig = config; callback(); }
  } } },
  '@kit.NetworkKit': { connection, http: { RequestMethod: { GET: 'GET', PUT: 'PUT' } } },
  '@kit.ConnectivityKit': { wifiManager: {
    getLinkedInfoSync: () => ({ ssid: environment.ssid }),
    on(name, callback) { callbacks[name] = callback; }, off() {}
  } },
  '@kit.PerformanceAnalysisKit': { hilog: log },
  '@kit.CoreFileKit': { fileIo: { OpenMode: {} } },
  '@kit.ArkTS': { util: { generateRandomUUID: () => 'fixture-random',
    TextEncoder, TextDecoder } },
  'libmihomo.so': { default: native }
};
const originalLoad = Module._load;
Module._load = function (name, parent, main) {
  return Object.hasOwn(kit, name) ? kit[name] : originalLoad.call(this, name, parent, main);
};
const root = path.resolve(__dirname, '../entry/src/main/ets');
const { WebEgressGate } = require(path.join(root, 'proxy/core/WebEgressGate.ets'));
const { NetworkWatcher } = require(path.join(root, 'proxy/core/NetworkWatcher.ets'));
const { ProxyManagerImpl, shouldWaitForSelectionIdle, shouldCommitAutoSelection } = require(path.join(root, 'proxy/core/ProxyManager.ets'));
const { ProxyRuntimeState, ProxyMode } = require(path.join(root, 'contracts/ProxyContracts.ets'));
const flush = () => {
  const pending = [...timers.values()];
  timers.clear();
  for (const timer of pending) timer.callback();
};
const ticks = async () => { for (let i = 0; i < 12; i++) await Promise.resolve(); };
let count = 0;
async function test(name, body) {
  NetworkWatcher.stop();
  timers.clear();
  environment = { netId: 1, bearer: 1, ssid: 'fixture-wifi' };
  const unfinished = () => assert.fail('unsettled handoff test: ' + name);
  process.once('beforeExit', unfinished);
  try { await body(); } finally { process.off('beforeExit', unfinished); }
  count++;
  console.log('PASS ' + name);
}
async function managerFixture() {
  const manager = new ProxyManagerImpl(log);
  manager.state = ProxyRuntimeState.RUNNING;
  manager.mode = ProxyMode.CHAINED;
  manager.snapshot.state = ProxyRuntimeState.RUNNING;
  manager.snapshot.mode = ProxyMode.CHAINED;
  manager.snapshot.verifiedExitReady = true;
  manager.verifiedNetworkEpoch = 0;
  manager.evaluateAndApply = async () => ({ action: 'KEEP' });
  manager.verifyAndSelectInitialExit = async () => true;
  manager.startNetworkWatcher();
  await manager.networkEvaluationTail;
  return manager;
}
function cellular() {
  environment = { netId: 2, bearer: 2, ssid: '' };
  callbacks.netAvailable({ netId: 2 });
}
async function runHandoffRetry(manager) {
  const id = manager.handoffRetryTimer;
  const retry = timers.get(id);
  assert.ok(retry, 'first transient failure schedules a retry for this manager');
  assert.equal(retry.delay, 200, 'handoff settle budget');
  assert.equal(manager.handoffRetryEpoch, manager.networkHandoffEpoch);
  timers.delete(id);
  retry.callback();
  await manager.networkEvaluationTail;
  assert.equal(manager.handoffRetryTimer, -1, 'the one-shot retry must release its timer');
}
(async () => {
  await test('page painted before page-end survives a cut and rejects old errors', () => {
    const { HandoffNavigation } = require(path.join(root, 'web/HandoffNavigation.ets'));
    const page = new HandoffNavigation();
    const chat = 'https://muse.ai/chat/fixture';
    const home = 'https://muse.ai/';
    page.request(chat, 1);
    page.present(chat);
    assert.equal(page.hasContent, true);
    page.request(home, 1);
    assert.equal(page.hasContent, true);
    assert.equal(page.acceptsError(home, 2), false);
    page.request(home, 2);
    assert.equal(page.acceptsError(chat, 2), false);
    assert.equal(page.acceptsError(home, 2), true);
    page.clear();
    page.present('about:blank');
    assert.equal(page.hasContent, false);
  });
  await test('ingress is installed once and clears implicit bypass rules', async () => {
    await Promise.all([WebEgressGate.initialize(), WebEgressGate.initialize()]);
    assert.equal(applied, 1);
    assert.equal(ingressConfig.implicitCleared, true);
    assert.equal(ingressConfig.rule, 'http://127.0.0.1:31999');
  });
  await test('invalid proxy port cannot become direct fallback', () => {
    assert.equal(WebEgressGate.open(true, 0, 1), false);
    assert.equal(lastNativeRoute, -1);
    assert.equal(WebEgressGate.open(false, 0, 17), true);
    assert.equal(lastNativeRoute, 0);
    assert.equal(lastDirectNetwork, 17);
    WebEgressGate.block();
    assert.equal(lastNativeRoute, -1);
  });
  await test('missing approved direct network never uses the OS default', () => {
    assert.equal(WebEgressGate.open(false, 0, 0), false);
    assert.equal(lastNativeRoute, -1);
    assert.equal(WebEgressGate.open(false, 0, Number.NaN), false);
    assert.equal(lastNativeRoute, -1);
  });
  await test('live Wi-Fi IDLE -> cellular STARTING handoff stays paused and never hard-blocks', () => {
    const { resolveClosedGateTransportAction, ClosedGateTransportAction } =
      require(path.join(root, 'proxy/core/ProxyRecoveryPolicy.ets'));
    const applyClosedGateProjection = snapshot => {
      // Mirrors AppCoordinator.refreshGateView()'s closed-gate branch.
      if (resolveClosedGateTransportAction(snapshot) === ClosedGateTransportAction.HANDOFF) {
        if (!WebEgressGate.isWaitingForRoute()) { WebEgressGate.beginHandoff(); }
      } else {
        WebEgressGate.block();
      }
    };
    // A STARTING boot (manual enable / automation) also stays paused, and the
    // live-transition flag wins even when the runtime already reports ERROR.
    assert.equal(resolveClosedGateTransportAction(
      { state: ProxyRuntimeState.STARTING, networkTransitionPending: false }),
      ClosedGateTransportAction.HANDOFF);
    assert.equal(resolveClosedGateTransportAction(
      { state: ProxyRuntimeState.ERROR, networkTransitionPending: true }),
      ClosedGateTransportAction.HANDOFF);
    // A verified proxy route is open on Wi-Fi before the switch.
    assert.equal(WebEgressGate.open(true, 31999, 0, 'route:fixture'), true);
    const hardBefore = hardBlocks;
    // Raw netLost/netAvailable already armed the handoff; the runtime was
    // intentionally IDLE on Wi-Fi (e.g. the home-router DIRECT rule).
    applyClosedGateProjection({ state: ProxyRuntimeState.IDLE, networkTransitionPending: true });
    assert.equal(WebEgressGate.isWaitingForRoute(), true, 'handoff must keep the barrier paused, not block()');
    assert.equal(hardBlocks, hardBefore, 'a live handoff must not wipe the route');
    // Automation boots the chained runtime on the new bearer: STARTING.
    applyClosedGateProjection({ state: ProxyRuntimeState.STARTING, networkTransitionPending: true });
    assert.equal(WebEgressGate.isWaitingForRoute(), true);
    assert.equal(hardBlocks, hardBefore);
    // The verified exit reopens the SAME paused route: zero hard blocks.
    assert.equal(WebEgressGate.open(true, 31999, 0, 'route:fixture'), true);
    assert.equal(WebEgressGate.isWaitingForRoute(), false);
    assert.equal(hardBlocks, hardBefore);
    // A terminal ERROR outside a transition still hard-blocks (fail closed).
    applyClosedGateProjection({ state: ProxyRuntimeState.ERROR, networkTransitionPending: false });
    assert.equal(hardBlocks, hardBefore + 1);
    assert.equal(WebEgressGate.isWaitingForRoute(), false);
    // A non-transition IDLE that still requires the proxy also hard-blocks.
    applyClosedGateProjection({ state: ProxyRuntimeState.IDLE, networkTransitionPending: false });
    assert.equal(hardBlocks, hardBefore + 2);
  });
  await test('already-loaded document is retained with zero reload on gate reopen', () => {
    const { shouldPreserveDocumentAcrossHandoff, shouldReloadOnGateReopen } =
      require(path.join(root, 'web/HandoffGatePolicy.ets'));
    // A painted document behind the protected native ingress is retained.
    const retain = shouldPreserveDocumentAcrossHandoff(true, true);
    assert.equal(retain, true);
    const needsReloadOnGateOpen = !retain;
    assert.equal(needsReloadOnGateOpen, false);
    // Reopen NEVER reloads a retained document, even if firstLoadDone was
    // reset by a remount/aborted navigation during the handoff.
    assert.equal(shouldReloadOnGateReopen(retain, false, needsReloadOnGateOpen), false);
    assert.equal(shouldReloadOnGateReopen(retain, true, needsReloadOnGateOpen), false);
    // Cold / unprotected documents keep the original reload semantics.
    assert.equal(shouldPreserveDocumentAcrossHandoff(true, false), false);
    assert.equal(shouldPreserveDocumentAcrossHandoff(false, true), false);
    assert.equal(shouldReloadOnGateReopen(false, false, false), true);
    assert.equal(shouldReloadOnGateReopen(false, true, false), false);
    assert.equal(shouldReloadOnGateReopen(false, true, true), true);
  });
  await test('raw bearer event blocks before any debounce timer', () => {
    const events = [];
    NetworkWatcher.start(() => events.push('settled'), () => events.push('blocked'));
    cellular();
    assert.deepEqual(events, ['blocked']);
    flush();
    assert.deepEqual(events, ['blocked', 'settled']);
  });
  await test('metadata-only capability event does not interrupt a stable route', () => {
    let cuts = 0, policies = 0;
    NetworkWatcher.start(() => policies++, () => cuts++);
    callbacks.netCapabilitiesChange({});
    flush();
    assert.equal(cuts, 0);
    assert.equal(policies, 0);
  });
  await test('same-key network bounce still settles an armed barrier', () => {
    let cuts = 0, policies = 0;
    NetworkWatcher.start(() => policies++, () => cuts++);
    callbacks.netLost({});
    flush();
    assert.equal(cuts, 1);
    assert.equal(policies, 1);
  });
  await test('SSID stabilization keeps the barrier until bounded retry completes', () => {
    const events = [];
    NetworkWatcher.start(() => events.push('settled'), () => events.push('blocked'));
    environment = { netId: 2, bearer: 1, ssid: '' };
    callbacks.netAvailable({});
    flush();
    assert.deepEqual(events, ['blocked']);
    environment.ssid = 'fixture-second-wifi';
    flush();
    assert.deepEqual(events, ['blocked', 'settled']);
  });
  await test('a confirmed new Wi-Fi identity uses the 50 ms path despite a pending transition', () => {
    const events = [];
    NetworkWatcher.start(() => events.push('settled'), () => events.push('blocked'));
    environment = { netId: 2, bearer: 1, ssid: 'fixture-new-wifi' };
    callbacks.wifiConnectionChange(1);
    assert.deepEqual(events, ['blocked'], 'the fail-closed handoff barrier is synchronous');
    const fastId = NetworkWatcher.pendingTimer;
    const fast = timers.get(fastId);
    assert.equal(fast.delay, 50, 'a readable new Wi-Fi handle uses ONLINE_DEBOUNCE_MS');
    timers.delete(fastId);
    fast.callback();
    assert.deepEqual(events, ['blocked', 'settled'],
      'transitionPending cannot veto the confirmed new Wi-Fi fast path');
  });
  await test('stop invalidates pending timers and old barrier callbacks', () => {
    let policies = 0;
    NetworkWatcher.start(() => policies++, () => {});
    cellular();
    NetworkWatcher.stop();
    flush();
    assert.equal(policies, 0);
  });
  await test('queued stale callbacks cannot steal the current timer or rearm after restart', () => {
    let published = 0;
    NetworkWatcher.start(() => published++);
    const oldWifi = callbacks.wifiConnectionChange;
    cellular();
    const oldTimer = [...timers.values()][0];
    callbacks.netCapabilitiesChange({});
    oldTimer.callback();
    assert.equal(published, 0);
    NetworkWatcher.stop();
    assert.equal(timers.size, 0);
    NetworkWatcher.start(() => published++);
    oldWifi(0);
    oldTimer.callback();
    assert.equal(timers.size, 0);
    assert.equal(published, 0);
  });
  await test('manual refresh enters stepped Wi-Fi confirmation and coalesces reentrant refresh', () => {
    let published = 0;
    NetworkWatcher.start(() => { if (++published === 1) NetworkWatcher.refreshNow(); });
    environment.ssid = '';
    callbacks.netAvailable({});
    flush();
    const retry = timers.get(NetworkWatcher.pendingTimer);
    assert.equal(retry.delay, 80, 'unknown SSID must use stepped confirmation, not the 50 ms path');
    NetworkWatcher.refreshNow();
    environment.ssid = 'fixture-new';
    retry.callback();
    for (let i = 0; i < 5 && published === 0; i++) {
      const next = [...timers.entries()].sort((a, b) => a[1].delay - b[1].delay)[0];
      assert.ok(next, 'bounded Wi-Fi confirmation keeps a next step');
      timers.delete(next[0]);
      next[1].callback();
    }
    assert.equal(published, 1);
    assert.equal(timers.size, 0);
  });
  await test('stopping inside the raw barrier prevents stale scheduling', () => {
    NetworkWatcher.start(() => assert.fail('stale publish'), () => NetworkWatcher.stop());
    cellular();
    NetworkWatcher.refreshNow();
    assert.equal(timers.size, 0);
  });
  await test('manager native cut precedes snapshot publication', async () => {
    const manager = await managerFixture();
    const before = nativeBlocks;
    let publishedAfterCut = false;
    manager.subscribe(snapshot => {
      if (snapshot.networkTransitionPending) publishedAfterCut = nativeBlocks > before;
    });
    cellular();
    assert.equal(publishedAfterCut, true);
    assert.equal(manager.snapshot.verifiedExitReady, false);
    flush();
    await manager.networkEvaluationTail;
    assert.equal(manager.snapshot.networkTransitionPending, false);
    manager.stopNetworkWatcher();
  });
  await test('old verified flag on a new bearer cannot skip re-verification', async () => {
    const manager = await managerFixture();
    let probes = 0;
    manager.verifyAndSelectInitialExit = async () => { probes++; return true; };
    cellular();
    manager.snapshot.verifiedExitReady = true; // late old boot callback
    flush();
    await manager.networkEvaluationTail;
    assert.equal(probes, 1);
    assert.equal(manager.verifiedNetworkEpoch, manager.networkHandoffEpoch);
    manager.stopNetworkWatcher();
  });
  await test('failed exit verification remains blocked without direct fallback', async () => {
    const manager = await managerFixture();
    manager.verifyAndSelectInitialExit = async () => false;
    cellular();
    flush();
    await manager.networkEvaluationTail;
    assert.equal(manager.state, ProxyRuntimeState.ERROR);
    assert.equal(manager.snapshot.networkTransitionPending, true,
      'a transient first proof keeps the handoff pending for its single delayed retry');
    assert.equal(lastNativeRoute, -1);
    manager.stopNetworkWatcher();
  });
  await test('transient RUNNING handoff proof retries once while egress stays blocked', async () => {
    const manager = await managerFixture();
    let proofs = 0;
    manager.verifyAndSelectInitialExit = async () => ++proofs === 2;
    cellular();
    flush();
    await manager.networkEvaluationTail;
    assert.equal(proofs, 1);
    assert.equal(manager.snapshot.networkTransitionPending, true);
    assert.equal(manager.state, ProxyRuntimeState.ERROR);
    assert.equal(WebEgressGate.isOpen(), false);
    await runHandoffRetry(manager);
    assert.equal(proofs, 2);
    assert.equal(manager.snapshot.networkTransitionPending, false);
    assert.equal(manager.snapshot.verifiedExitReady, true);
    assert.equal(WebEgressGate.isOpen(), false, 'gate remains closed until the route publisher opens it');
    assert.equal([...timers.values()].some(timer => timer.delay === 200), false,
      'a successful second proof cannot arm a retry storm');
    manager.stopNetworkWatcher();
  });
  await test('a failed delayed handoff proof stays fail-closed and awaits validation recovery', async () => {
    const manager = await managerFixture();
    let proofs = 0;
    manager.verifyAndSelectInitialExit = async () => { proofs++; return false; };
    cellular();
    flush();
    await manager.networkEvaluationTail;
    await runHandoffRetry(manager);
    assert.equal(proofs, 2, 'the initial proof and one delayed proof ran');
    assert.equal(manager.state, ProxyRuntimeState.ERROR);
    assert.equal(manager.snapshot.networkTransitionPending, true,
      'a failed retry remains eligible for a later VALIDATED recovery edge');
    assert.equal(WebEgressGate.isOpen(), false, 'terminal retry failure remains fail-closed');
    assert.equal([...timers.values()].some(timer => timer.delay === 200), false,
      'the terminal failure cannot arm another retry');
    manager.stopNetworkWatcher();
  });
  await test('retry defers behind a busy lifecycle and the drain resumes handoff proof', async () => {
    const manager = await managerFixture();
    let proofs = 0;
    manager.verifyAndSelectInitialExit = async () => ++proofs > 1;
    cellular();
    flush();
    await manager.networkEvaluationTail;
    manager.routeWriting = true;
    await runHandoffRetry(manager);
    assert.equal(proofs, 1, 'busy lifecycle prevents overlapping verification');
    assert.equal(manager.snapshot.networkTransitionPending, true,
      'busy retry keeps the handoff barrier armed');
    assert.equal(manager.pendingAutomationEval, true, 'busy retry asks lifecycle drain to resume policy');
    assert.equal(WebEgressGate.isOpen(), false);
    manager.routeWriting = false;
    manager.drainPendingLifecycleWork();
    await ticks();
    await manager.networkEvaluationTail;
    assert.equal(proofs, 2, 'lifecycle drain resumes the handoff proof');
    assert.equal(manager.snapshot.networkTransitionPending, false);
    assert.equal(WebEgressGate.isOpen(), false, 'the native gate remains closed pending route publication');
    manager.stopNetworkWatcher();
  });
  await test('late successful verification cannot reopen a newer transition', async () => {
    const manager = await managerFixture();
    let finish;
    manager.verifyAndSelectInitialExit = () => new Promise(resolve => { finish = resolve; });
    cellular();
    flush();
    await ticks();
    assert.equal(typeof finish, 'function');
    environment = { netId: 3, bearer: 1, ssid: 'fixture-next-network' };
    callbacks.netAvailable({});
    finish(true);
    await manager.networkEvaluationTail;
    assert.equal(manager.snapshot.networkTransitionPending, true);
    assert.equal(lastNativeRoute, -1);
    manager.stopNetworkWatcher();
  });
  await test('late lost events and callbacks from a stopped watcher leave both approved paths intact', async () => {
    for (const reverse of [false, true]) {
      const wifi = { netId: 1, bearer: 1, ssid: 'fixture' };
      const mobile = { netId: 2, bearer: 2, ssid: '' };
      environment = reverse ? mobile : wifi;
      const previous = environment.netId;
      const m = await managerFixture();
      environment = reverse ? wifi : mobile;
      callbacks.netAvailable({ netId: environment.netId });
      flush();
      await m.networkEvaluationTail;
      const before = nativeBlocks;
      callbacks.netLost({ netId: previous });
      assert.equal(nativeBlocks, before);
      const stale = callbacks.netLost;
      m.stopNetworkWatcher();
      m.startNetworkWatcher();
      stale({ netId: environment.netId });
      assert.equal(nativeBlocks, before);
      await m.networkEvaluationTail;
      m.stopNetworkWatcher();
    }
  });
  await test('a silent default-network replacement invalidates the outstanding proof and requires a fresh one', async () => {
    const m = await managerFixture();
    const resolvers = [];
    m.verifyAndSelectInitialExit = () => new Promise(resolve => resolvers.push(resolve));
    cellular();
    flush();
    await ticks();
    environment = { netId: 3, bearer: 2, ssid: '' };
    resolvers.shift()(true);
    await ticks();
    assert.equal(m.snapshot.networkTransitionPending, true);
    assert.equal(m.snapshot.verifiedExitReady, false);
    resolvers.shift()(true);
    await m.networkEvaluationTail;
    assert.equal(m.snapshot.approvedDirectNetworkId, 3);
    assert.equal(m.snapshot.networkTransitionPending, false);
    let probes = 0;
    m.verifyAndSelectInitialExit = async () => { probes++; return true; };
    environment.netId = 4;
    m.recordManualOverride();
    await m.applyAutomationNow(false);
    assert.equal(probes, 1);
    assert.ok(m.manualOverrideNetworkKey);
    m.stopNetworkWatcher();
  });
  await test('successful manual retry releases a previously failed handoff', async () => {
    const m = await managerFixture();
    m.verifyAndSelectInitialExit = async () => false;
    cellular();
    flush();
    await m.networkEvaluationTail;
    assert.equal(m.state, ProxyRuntimeState.ERROR);
    m.mode = ProxyMode.STANDARD;
    const cfg = { mode: m.mode, chainAdvanced: { enabled: false } };
    m.settings = { getCached: () => cfg, loadAll: async () => cfg, saveEnabled: async () => {} };
    m.subs = {};
    m.startCore = async () => {
      m.snapshot.verifiedExitReady = true;
      m.verifiedNetworkEpoch = m.networkHandoffEpoch;
      return { ok: true };
    };
    assert.equal(await m.enable(), true);
    await ticks();
    await m.networkEvaluationTail;
    assert.equal(m.snapshot.networkTransitionPending, false);
    assert.equal(m.snapshot.verifiedExitReady, true);
    m.stopNetworkWatcher();
  });
  await test('route proof requires both writes, both readbacks and a working web proxy', async () => {
    const m = await managerFixture();
    m.snapshot.activeGroup = 'outer';
    const calls = [];
    m.putSelection = async (group, name) => { calls.push([group, name]); return { ok: group !== 'outer' }; };
    let probes = 0;
    m.probeWebRoute = async () => { probes++; return 32; };
    const prove = () => m.writeRoute('inner', 'B', m.lifecycleGeneration, m.networkHandoffEpoch, 1);
    assert.equal(await prove(), -1);
    assert.deepEqual(calls, [['inner', 'B'], ['outer', 'inner']]);
    m.putSelection = async () => ({ ok: true });
    m.fetchGroupNow = async g => g === 'outer' ? 'wrong' : 'B';
    assert.equal(await prove(), -1);
    assert.equal(probes, 0);
    m.fetchGroupNow = async g => g === 'outer' ? 'inner' : 'B';
    assert.equal(await prove(), 32);
    m.probeWebRoute = async () => -1;
    assert.equal(await prove(), -1);
    m.stopNetworkWatcher();
  });
  await test('settled handoff verifies a remembered candidate on the new route before release', async () => {
    const m = await managerFixture();
    m.mode = ProxyMode.STANDARD;
    m.snapshot.activeGroup = 'G';
    m.snapshot.activeNode = '';
    m.snapshot.networkTransitionPending = true;
    m.snapshot.verifiedExitReady = false;
    m.rememberedVerifiedNetworkKey = 'wifi:fixture-wifi';
    m.bootPlanCache = { candidates: ['A'], targetGroup: 'G' };
    m.preferredBootPlainNode = () => '';
    m.stickyHealth.getLastGoodNode = () => 'A';
    const events = [];
    m.putSelection = async () => { events.push('select'); return { ok: true }; };
    m.fetchGroupNow = async () => { events.push('read'); return 'A'; };
    m.schedulePostBootPoolReplenish = m.schedulePostBootSilentWarmup = () => {};
    const clock = Date.now;
    let now = clock();
    m.probeWebRoute = async () => { events.push('web'); now += 150; return 150; };
    try {
      Date.now = () => now;
      m.networkObservationSettled = false;
      assert.equal(await m.tryPipelinedRememberedBoot(m.lifecycleGeneration), false);
      assert.deepEqual(events, []);
      m.networkObservationSettled = true;
      assert.equal(await m.tryPipelinedRememberedBoot(m.lifecycleGeneration), true);
      assert.deepEqual(events, ['select', 'read', 'web', 'read']);
      assert.equal(m.snapshot.verifiedExitReady, false);
      assert.equal(m.snapshot.networkTransitionPending, true);
    } finally { Date.now = clock; m.stopNetworkWatcher(); }
  });
  await test('remembered boot consumes one fresh sample and a failed manual choice leaves the old route alone', async () => {
    const m = await managerFixture();
    m.mode = ProxyMode.STANDARD;
    m.snapshot.activeGroup = 'G';
    m.snapshot.verifiedExitReady = false;
    m.buildAutoSelectPlan = async () => ({ candidates: ['A', 'B'], targetGroup: 'G' });
    m.preferredBootPlainNode = () => '';
    m.stickyHealth.getLastGoodNode = () => 'A';
    let samples = 0, puts = 0;
    m.stickyHealth.recordProbe = () => samples++;
    m.putSelection = async () => { puts++; return { ok: true }; };
    m.fetchGroupNow = async () => 'A';
    m.fetchGroupMembers = async () => ['A', 'B'];
    const clock = Date.now;
    let now = clock();
    m.probeWebRoute = async () => { now += 40; return 40; };
    m.schedulePostBootPoolReplenish = m.schedulePostBootSilentWarmup = () => {};
    try {
      Date.now = () => now;
      assert.equal(await m.tryPipelinedRememberedBoot(m.lifecycleGeneration), true);
      assert.equal(m.snapshot.verifiedExitReady, false);
    } finally { Date.now = clock; }
    flush(); await ticks();
    assert.equal(samples, 1);
    m.snapshot.verifiedExitReady = true;
    m.probeDelay = async () => -1;
    assert.equal(await m.selectNode('G', 'B'), false);
    assert.equal(m.snapshot.activeNode, 'A');
    assert.equal(puts, 3, 'failed readback rolls the attempted leaf back to the incumbent');
    m.measuredDelays.set('B', 90);
    assert.equal(await m.stickySwitch('B', 'near', 'proactive'), false);
    assert.equal(m.snapshot.activeNode, 'A');
    const probes = new Map();
    m.probeDelay = name => new Promise(resolve => { probes.set(name, resolve); });
    const pending = m.stickySwitch('B', 'near', 'proactive');
    assert.deepEqual([...probes.keys()], ['A', 'B']);
    m.lifecycleGeneration++;
    m.publish(ProxyRuntimeState.IDLE);
    probes.get('B')(25);
    probes.get('A')(180);
    assert.equal(await pending, false);
    assert.equal(puts, 3, 'late paired samples cannot select a route after stop');
    assert.equal(m.state, ProxyRuntimeState.IDLE);
    m.stopNetworkWatcher();
  });
  await test('deadline stops new probes and late samples; labels never cross providers', async () => {
    const { resolveChainedSelectionTarget } = require(path.join(root, 'proxy/core/ProxyManager.ets'));
    const { formatLandingChainName } = require(path.join(root, 'proxy/chain/ChainModel.ets'));
    assert.equal(resolveChainedSelectionTarget(formatLandingChainName('one', 'same', ''),
      [formatLandingChainName('two', 'same', '')], []), '');
    const m = new ProxyManagerImpl(log);
    let issued = 0, samples = 0, finish;
    const wave = m.stickyHealth.runFastWaveBounded(['A', 'B'], () => {
      issued++; return new Promise(resolve => { finish = resolve; });
    }, 1, 1, 0, 5500, () => samples++, 'fixture', Date.now() + 500);
    flush(); await wave;
    finish(18); await ticks();
    assert.equal(issued, 1);
    assert.equal(samples, 0);
  });
  await test('only a confirmed automatic stop clears the previous proxy failure', async () => {
    const { MihomoCore } = require(path.join(root, 'proxy/core/MihomoCore.ets'));
    const stop = MihomoCore.stopAsync;
    try {
      for (const ok of [false, true]) {
        const m = await managerFixture();
        m.fail('无法确认代理配置，请重试');
        MihomoCore.stopAsync = async () => ({ ok });
        let removed = false;
        m.removeWebProxy = async () => { removed = true; };
        await m.disableInternal(false);
        assert.equal(removed, ok);
        assert.equal(m.state, ok ? ProxyRuntimeState.IDLE : ProxyRuntimeState.ERROR);
        assert.equal(m.snapshot.mode, ok ? ProxyMode.DIRECT : ProxyMode.CHAINED);
        assert.equal(m.snapshot.lastError, ok ? '' : 'kernel stop failed');
        assert.equal(m.lastError, m.snapshot.lastError);
        assert.equal(m.snapshot.verifiedExitReady, false);
        m.stopNetworkWatcher();
      }
    } finally { MihomoCore.stopAsync = stop; }
  });
  await test('candidate files and selected route commit together or roll back under rejection, timeout and stop', async () => {
    const io = kit['@kit.CoreFileKit'].fileIo;
    const oldIo = { ...io };
    const sleep = ProxyManagerImpl.sleep;
    ProxyManagerImpl.sleep = async () => {};
    try {
      for (const failure of ['none', 'reassert', 'timeout', 'stop', 'rollback', 'rename', 'transient', 'proofRetry', 'cancelRetry', 'late405']) {
        const m = await managerFixture();
        let renamed = false, applied = 0, proofs = 0;
        const configDisk = new Map();
        Object.assign(io, {
          async open(key) { return { fd: key }; }, async close() {},
          async write(fd, body) { configDisk.set(fd, body); }, async fsync() {},
          async readText(key) { if (!configDisk.has(key)) throw Error('ENOENT'); return configDisk.get(key); },
          async unlink(key) { configDisk.delete(key); },
          async rename(from, to) {
            if (from.endsWith('.candidate')) {
              if (failure === 'rename') throw Error('disk');
              renamed = true;
            }
            configDisk.set(to, configDisk.get(from)); configDisk.delete(from);
          }
        });
        m.filesDir = '/fixture';
        m.snapshot.activeGroup = 'G'; m.snapshot.activeNode = 'A';
        m.snapshot.controllerPort = 22; m.snapshot.mixedPort = 33;
        m.control = async () => ({ ok: false, statusCode: 404 });
        m.fetchGroupMembersDetailed = async () => ({ ok: true, members: ['A'] });
        m.applyKernelConfig = async file => {
          applied++;
          assert.equal(file.endsWith('.candidate'), applied === 1);
          assert.equal(m.snapshot.verifiedExitReady, false);
          assert.equal(renamed, false);
          if (failure === 'late405') { m.lastApplyKernelStatusCode = 405; return false; }
          if (failure === 'stop') { m.lifecycleGeneration++; m.publish(ProxyRuntimeState.IDLE); }
          if (failure === 'cancelRetry' && applied === 2) { m.lifecycleGeneration++; }
          if (['transient', 'cancelRetry'].includes(failure) && applied <= 2) return false;
          if (failure === 'proofRetry' && applied === 1) return false;
          return failure !== 'rollback' && !(failure === 'timeout' && applied === 1);
        };
        m.writeRoute = async () => { proofs++; return ['reassert', 'proofRetry'].includes(failure) && proofs === 1 ? -1 : 41; };
        m.applyChainPolicy = m.applyAutoScheduleValues = m.restoreValidatedPool = () => {};
        const ok = await m.hotReloadConfig({ candidateSettings: { chainAdvanced: {} }, candidateNodes: [],
          candidateYaml: 'fixture', candidateRevision: m.selectionRevision, controllerPort: 22,
          mixedPort: 33, exitGroup: 'G', signature: 'new' });
        assert.equal(ok, failure === 'none', failure);
        assert.equal(renamed, ok, failure);
        assert.deepEqual([...configDisk.values()], ok ? ['fixture'] : [], 'no stale candidates: ' + failure);
        assert.equal(m.configRevision, ok ? 1 : 0);
        assert.equal(m.snapshot.verifiedExitReady, !['stop', 'rollback', 'cancelRetry'].includes(failure));
        assert.equal(applied, ok || failure === 'stop' || failure === 'late405' ? 1 :
          failure === 'rollback' ? 4 : failure === 'transient' ? 3 : 2, failure);
        if (failure === 'late405') {
          assert.equal(proofs, 1, 'a rejected candidate PUT must re-prove the original route');
          assert.equal(m.hotReloadSupported, false);
        }
        if (failure === 'proofRetry') assert.equal(proofs, 2);
        if (failure === 'rollback') assert.equal(m.state, ProxyRuntimeState.RUNNING);
        if (failure === 'transient') assert.equal(m.state, ProxyRuntimeState.RUNNING);
        m.stopNetworkWatcher();
      }
    } finally {
      ProxyManagerImpl.sleep = sleep;
      for (const key of Object.keys(io)) if (!Object.hasOwn(oldIo, key)) delete io[key];
      Object.assign(io, oldIo);
    }
  });
  await test('same URL retry ignores old request objects, early errors, local content and non-GET replays', () => {
    const { HandoffNavigation } = require(path.join(root, 'web/HandoffNavigation.ets'));
    const nav = new HandoffNavigation();
    const u = 'https://example.invalid/a';
    const old = { getRequestMethod: () => 'GET' };
    const current = { getRequestMethod: () => 'GET' };
    nav.request(u, 1, old); nav.begin(u, 1); nav.clear(); nav.request(u, 2, current);
    assert.equal(nav.acceptsError(u, 2), false);
    nav.begin(u, 2);
    assert.equal(nav.acceptsError(u, 2, old), false);
    assert.equal(nav.acceptsError(u, 2, current), true);
    nav.present('resource://rawfile/web_error.html');
    assert.equal(nav.hasContent, false);
    nav.present(u);
    assert.equal(nav.acceptsError(u, 2, current), false);
    nav.clear(); nav.request(u, 3, { getRequestMethod: () => 'POST' });
    assert.equal(nav.canReplay(), false);
  });
  await test('busy lifecycle defers handoff verification and drains afterwards', async () => {
    const manager = await managerFixture();
    manager.busy = true;
    cellular();
    flush();
    await manager.networkEvaluationTail;
    assert.equal(manager.pendingAutomationEval, true);
    assert.equal(manager.snapshot.networkTransitionPending, true);
    manager.busy = false;
    manager.drainPendingLifecycleWork();
    await ticks();
    await manager.networkEvaluationTail;
    assert.equal(manager.snapshot.networkTransitionPending, false);
    manager.stopNetworkWatcher();
  });
  await test('failed startup never commits enabled=true; success commits after verified start', async () => {
    for (const ok of [false, true]) {
      const manager = new ProxyManagerImpl(log);
      const writes = [];
      manager.settings = {
        getCached: () => ({ chainAdvanced: { enabled: false } }),
        loadAll: async () => ({ mode: ProxyMode.STANDARD, chainAdvanced: { enabled: false } }),
        saveEnabled: async value => writes.push(value)
      };
      manager.subs = {};
      manager.startCore = async () => {
        assert.deepEqual(writes, []);
        return { ok };
      };
      manager.schedulePendingLifecycleDrain = () => {};
      const result = await manager.enableForStartup();
      assert.equal(result, ok);
      assert.deepEqual(writes, [ok]);
    }
  });
  await test('manual tap supersedes auto-select and pool preparation, waits on route write, and reports handoff error', async () => {
    assert.equal(shouldWaitForSelectionIdle(true, false, false), true);
    assert.equal(shouldWaitForSelectionIdle(false, true, true), false);
    assert.equal(shouldCommitAutoSelection(false, 2, 2), true);
    assert.equal(shouldCommitAutoSelection(false, 2, 3), false);
    assert.equal(shouldCommitAutoSelection(true, 2, 3), true);

    const manager = await managerFixture();
    const sleep = ProxyManagerImpl.sleep;
    try {
      ProxyManagerImpl.sleep = async () => { manager.routeWriting = false; };
      manager.mode = ProxyMode.STANDARD;
      manager.snapshot.mode = ProxyMode.STANDARD;
      manager.snapshot.activeGroup = 'PROXY';
      manager.snapshot.activeNode = 'old-node';
      manager.autoSelecting = true;
      manager.replenishingPool = true;
      manager.routeWriting = true;
      manager.fetchGroupMembers = async () => ['old-node', 'node-b', 'node-c'];
      manager.probeDelay = async () => 85;
      manager.writeRoute = async (group, node) => (group === 'PROXY' && node === 'node-b' ? 41 : -1);
      manager.persistStickyState = () => {};
      manager.schedulePendingLifecycleDrain = () => {};
      const revBefore = manager.manualSelectionRevision;
      const ok = await manager.selectNode('PROXY', 'node-b');
      assert.equal(ok, true);
      assert.equal(manager.manualSelectionRevision, revBefore + 1);
      assert.equal(manager.snapshot.activeNode, 'node-b');
      assert.equal(manager.snapshot.activeDelayMs, 0, 'route proof is not a latency sample');
      const refresh = [...timers.entries()].filter(([, timer]) => timer.delay === 650);
      assert.equal(refresh.length, 1);
      timers.delete(refresh[0][0]);
      refresh[0][1].callback();
      await ticks();
      assert.equal(manager.snapshot.activeDelayMs, 85);
      assert.equal(manager.measuredDelays.get('node-b'), 85);
      assert.equal(shouldCommitAutoSelection(false, revBefore, manager.manualSelectionRevision), false);

      // Network transition in progress returns concrete Chinese error instead of silent false.
      manager.snapshot.networkTransitionPending = true;
      const blocked = await manager.selectNode('PROXY', 'node-c');
      assert.equal(blocked, false);
      assert.equal(manager.snapshot.lastError, '网络切换中，完成后可重试节点切换');
    } finally {
      ProxyManagerImpl.sleep = sleep;
      manager.stopNetworkWatcher();
    }
  });
  await test('proxy status projection never reports connected before verified exit and clears stale busy error', async () => {
    const uiModels = require(path.join(root, 'ui/proxy/ProxyUiModels.ets'));
    const base = {
      state: ProxyRuntimeState.RUNNING,
      mode: ProxyMode.CHAINED,
      activeNode: '',
      activeDelayMs: 0,
      verifiedExitReady: false,
      networkTransitionPending: false
    };
    assert.equal(uiModels.hasVerifiedProxyRoute(base), false);
    assert.equal(uiModels.isProxyStatusTransitional(base), true);
    assert.equal(uiModels.formatHubProxyStatusText(base, true), '链式 · 验证出口中');
    assert.equal(uiModels.resolveHeroProxyStateText(base), '验证中');

    const handoff = { ...base, activeNode: 'exit | sub | JP 01', activeDelayMs: 120, verifiedExitReady: true, networkTransitionPending: true };
    assert.equal(uiModels.hasVerifiedProxyRoute(handoff), false);
    assert.equal(uiModels.formatHubProxyStatusText(handoff, true), '链式 · 切网验证中');
    assert.equal(uiModels.resolveHeroProxyStateText(handoff), '切网中');

    const verified = { ...handoff, networkTransitionPending: false };
    assert.equal(uiModels.hasVerifiedProxyRoute(verified), true);
    assert.equal(uiModels.isProxyStatusTransitional(verified), false);
    assert.equal(uiModels.formatHubProxyStatusText(verified, true), '链式 · 120ms');
    assert.equal(uiModels.resolveHeroProxyStateText(verified), '运行中');

    const verifiedUnmeasured = { ...verified, activeDelayMs: 0 };
    assert.equal(uiModels.formatHubProxyStatusText(verifiedUnmeasured, true), '链式 · 已连接');
  });
  await test('auto-select favors lower latency, demotes frequently failing nodes, ignores offline probes, and recovers', async () => {
    const { StickyHealthController, PoolTier, STICKY_PROBE_OFFLINE } = require(path.join(root, 'proxy/chain/StickyHealthController.ets'));
    let fakeSec = 1000;
    const ctrl = new StickyHealthController(() => fakeSec);
    ctrl.setTopology([
      { name: 'JP-Fast', frontName: 'JP-Fast', frontHost: 'h1', provider: 'p1', tier: PoolTier.NEAR },
      { name: 'JP-Slow', frontName: 'JP-Slow', frontHost: 'h2', provider: 'p2', tier: PoolTier.NEAR },
      { name: 'JP-Flaky', frontName: 'JP-Flaky', frontHost: 'h3', provider: 'p3', tier: PoolTier.NEAR }
    ], []);
    // 1. Frequently failing node gets heavily demoted.
    for (let i = 0; i < 4; i++) {
      fakeSec += 5;
      ctrl.recordProbe('JP-Flaky', -1);
      ctrl.recordProbe('JP-Fast', 95);
      ctrl.recordProbe('JP-Slow', 260);
    }
    const fastBefore = ctrl.computeStats('JP-Fast');
    const slowBefore = ctrl.computeStats('JP-Slow');
    const flakyBefore = ctrl.computeStats('JP-Flaky');
    assert.ok(fastBefore.score < slowBefore.score, 'lower latency should beat higher latency');
    assert.ok(slowBefore.score < flakyBefore.score, 'frequently failing node must be demoted behind clean slower node');

    // 2. Offline probes (-2) must not penalize healthy node.
    for (let i = 0; i < 5; i++) {
      fakeSec += 5;
      ctrl.recordProbe('JP-Fast', STICKY_PROBE_OFFLINE);
    }
    const fastAfterOffline = ctrl.computeStats('JP-Fast');
    assert.equal(fastAfterOffline.score, fastBefore.score);

    // 3. Race prefers clean low-latency node even if flaky node answers fast once.
    const delays = { 'JP-Fast': 100, 'JP-Slow': 260, 'JP-Flaky': 80 };
    const pick = await ctrl.selectInitialBestFast(async name => delays[name], 3, 3, 50, 1000, undefined, 3, 5000, 0);
    assert.equal(pick.selected, 'JP-Fast');

    // 4. Previously failing node recovers after sustained successes.
    for (let i = 0; i < 10; i++) {
      fakeSec += 60;
      ctrl.recordProbe('JP-Flaky', 70);
    }
    const flakyRecovered = ctrl.computeStats('JP-Flaky');
    assert.ok(flakyRecovered.score < flakyBefore.score, 'recovered node score should improve');
  });
  await test('HTTP 405 unsupported PUT /configs preserves live proxy without error overlay and caches fast-skip', async () => {
    const oldBegin = WebEgressGate.beginHandoff;
    let handoffs = 0;
    WebEgressGate.beginHandoff = () => { handoffs++; return oldBegin.call(WebEgressGate); };
    try {
      const m = await managerFixture();
      m.filesDir = '/fixture';
      m.snapshot.activeGroup = 'G'; m.snapshot.activeNode = 'A';
      m.snapshot.controllerPort = 22; m.snapshot.mixedPort = 33;
      let controlCalls = 0, proofs = 0;
      m.control = async (reqPath, method, body) => {
        controlCalls++;
        assert.equal(reqPath, '/configs?force=false');
        assert.equal(method, 'PUT');
        assert.match(JSON.parse(body).path, /capability_probe_missing/);
        return { ok: false, body: '405 method not allowed', error: 'controller request failed (405)', statusCode: 405 };
      };
      m.writeRoute = async () => { proofs++; return 55; };
      const cfg = () => ({
        candidateSettings: { chainAdvanced: {} }, candidateNodes: [],
        candidateYaml: 'fixture', candidateRevision: m.selectionRevision,
        controllerPort: 22, mixedPort: 33, exitGroup: 'G', signature: 'new'
      });
      const ok1 = await m.hotReloadConfig(cfg(), true);
      assert.equal(ok1, false);
      assert.equal(controlCalls, 1, 'must not retry PUT /configs 3 times after HTTP 405');
      assert.equal(proofs, 0, 'capability rejection never submits a candidate or invalidates the route');
      assert.equal(m.state, ProxyRuntimeState.RUNNING);
      assert.equal(m.snapshot.verifiedExitReady, true);
      assert.equal(m.snapshot.lastError, '');
      assert.equal(m.hotReloadSupported, false);
      assert.equal(handoffs, 0);

      // Second call: fast-skips BEFORE WebEgressGate.beginHandoff() or any controller call.
      const ok2 = await m.hotReloadConfig(cfg(), true);
      assert.equal(ok2, false);
      assert.equal(controlCalls, 1, 'subsequent call must skip controller entirely');
      assert.equal(handoffs, 0, 'subsequent call must not pause WebEgressGate');
      assert.equal(m.state, ProxyRuntimeState.RUNNING);
      m.stopNetworkWatcher();
    } finally {
      WebEgressGate.beginHandoff = oldBegin;
    }
  });
  await test('healthy upgrades respect dwell, configured cooldown, 30ms gain and fixed mode', async () => {
    const { StickyHealthController, PoolTier } = require(path.join(root, 'proxy/chain/StickyHealthController.ets'));
    const topology = [
      { name: 'Active-Node', frontName: 'Active-Node', frontHost: 'h-active', provider: 'p-active', tier: PoolTier.NEAR },
      { name: 'Fast-Node', frontName: 'Fast-Node', frontHost: 'h-fast', provider: 'p-fast', tier: PoolTier.NEAR }
    ];
    const build = (startSec) => {
      const clock = { now: startSec };
      const ctrl = new StickyHealthController(() => clock.now);
      ctrl.setTopology(topology, []);
      ctrl.observeActive('Active-Node', PoolTier.NEAR);
      return { ctrl, clock };
    };
    const record = (clock, ctrl, activeMs, candidateMs) => {
      for (let i = 0; i < 6; i++) {
        clock.now = clock.now + (i === 0 ? 1 : 10);
        ctrl.recordProbe('Active-Node', activeMs);
        ctrl.recordProbe('Fast-Node', candidateMs);
      }
    };

    for (const [configured, gate] of [[30, 60], [180, 180]]) {
      const { ctrl, clock } = build(5000);
      ctrl.applyAutoSchedule(60, configured, true);
      clock.now = 5000 + gate - 60;
      record(clock, ctrl, 700, 240);
      clock.now = 5000 + gate - 1;
      const early = await ctrl.evaluateProactiveOrPromote(async () => 240, async () => assert.fail('early switch'));
      assert.equal(early.switched, false);
      assert.equal(early.action, 'proactive-deferred');
      assert.ok(early.detail.includes('fast-track=1'));
      clock.now++;
      let switchCalls = 0;
      const fast = await ctrl.evaluateProactiveOrPromote(async () => 240,
        async () => { switchCalls++; return true; });
      assert.equal(switchCalls, 1);
      assert.equal(fast.switched, true);
      assert.equal(fast.switchedTo, 'Fast-Node');
      assert.equal(fast.action, 'proactive-switched');
    }
    for (const gain of [29, 30]) {
      const { ctrl, clock } = build(6000);
      clock.now = 6140;
      record(clock, ctrl, 320, 320 - gain);
      clock.now = 6200;
      let switches = 0;
      const decision = await ctrl.evaluateProactiveOrPromote(async () => 320 - gain,
        async () => { switches++; return true; });
      assert.equal(switches, gain === 30 ? 1 : 0);
      assert.equal(decision.switched, gain === 30);
      assert.equal(decision.action, gain === 30 ? 'proactive-switched' : 'no-candidate');
    }
    const fixed = build(7000);
    fixed.clock.now = 7540;
    record(fixed.clock, fixed.ctrl, 700, 240);
    fixed.ctrl.applyAutoSchedule(60, 180, false);
    fixed.clock.now = 7600;
    let fixedSwitchCalls = 0;
    const fixedDecision = await fixed.ctrl.evaluateProactiveOrPromote(async () => 240,
      async () => { fixedSwitchCalls++; return true; });
    assert.equal(fixedSwitchCalls, 0);
    assert.equal(fixedDecision.switched, false);
    assert.equal(fixedDecision.action, 'skipped');
  });
  await test('manual override suppression is surfaced on the automation card state', () => {
    const { mapAutomationConfig, formatDecisionText } = require(path.join(root, 'app/ProxyAutomationMapper.ets'));
    const config = {
      enabled: true,
      respectManualOverrideUntilNetworkChanges: true,
      cellularAction: 'enable_standard',
      defaultWifiAction: 'keep',
      ethernetAction: 'keep',
      offlineAction: 'disable_proxy',
      ssidRules: []
    };
    const suppressed = {
      matched: false,
      ruleLabel: '',
      action: 'keep',
      suppressedByManualOverride: true,
      networkKey: 'wifi:Home'
    };
    const state = mapAutomationConfig(config, suppressed);
    assert.equal(state.suppressedByManualOverride, true);
    assert.equal(state.lastDecisionText, '已手动覆盖 · 点「立即执行一次」恢复规则');
    assert.equal(formatDecisionText({
      matched: true,
      ruleLabel: 'Home',
      action: 'disable_proxy',
      suppressedByManualOverride: false,
      networkKey: 'wifi:Home'
    }), '匹配 Home → 关闭代理（直连）');
  });
  console.log('Network handoff: ' + count + ' behavior tests passed.');
})().catch(error => { console.error(error); process.exitCode = 1; }).finally(() => {
  NetworkWatcher.stop();
  global.setTimeout = originalTimeout;
  global.clearTimeout = originalClear;
  Module._load = originalLoad;
});
