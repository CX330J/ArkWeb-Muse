// Focused Cycle 17 regressions using the real ArkTS manager, watcher and gate.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');

const harnessFile = path.join(__dirname, 'test-network-handoff.cjs');
const harness = new Module(harnessFile, module);
harness.filename = harnessFile;
harness.paths = module.paths;
const harnessSource = fs.readFileSync(harnessFile, 'utf8').split('(async () => {')[0];
harness._compile(harnessSource + String.fromCharCode(10) +
  'module.exports = { WebEgressGate, NetworkWatcher, ProxyManagerImpl, ProxyMode, ProxyRuntimeState, ' +
  'callbacks, timers, environment, kit, ticks, counts: () => ({ nativeBlocks, hardBlocks, lastNativeRoute }) };', harnessFile);

const {
  WebEgressGate,
  NetworkWatcher,
  ProxyManagerImpl,
  ProxyMode,
  ProxyRuntimeState,
  callbacks,
  timers,
  environment,
  kit,
  counts,
  ticks
} = harness.exports;
const coreRoot = path.resolve(__dirname, '../entry/src/main/ets/proxy/core');
const { MihomoCore } = require(path.join(coreRoot, 'MihomoCore.ets'));
const { computeProxyGateView } = require(path.join(coreRoot, 'ProxyRecoveryPolicy.ets'));
const { createDefaultAutomationConfig, evaluateNetworkPolicy } = require(path.join(coreRoot, 'NetworkAutoRuleEngine.ets'));
const tests = [];
const test = (name, run) => tests.push({ name, run });

function setEnvironment(netId, bearer, ssid) {
  environment.netId = netId;
  environment.bearer = bearer;
  environment.ssid = ssid;
}

function runTimer(delay) {
  const entry = [...timers.entries()].find(([, timer]) => timer.delay === delay);
  assert.ok(entry, 'expected timer delay ' + delay + 'ms; pending=' +
    JSON.stringify([...timers.values()].map(timer => timer.delay)));
  timers.delete(entry[0]);
  entry[1].callback();
}

function runTimerId(id) {
  const timer = timers.get(id);
  assert.ok(timer, 'expected timer id ' + id);
  timers.delete(id);
  timer.callback();
}

async function readyGate() {
  await WebEgressGate.initialize();
  WebEgressGate.block();
  assert.equal(WebEgressGate.open(true, 31999, 1, 'cycle17-route'), true);
}

function managerFixture() {
  const manager = new ProxyManagerImpl({ info() {}, debug() {}, warn() {}, error() {}, fatal() {} });
  manager.state = ProxyRuntimeState.RUNNING;
  manager.mode = ProxyMode.STANDARD;
  manager.snapshot.state = ProxyRuntimeState.RUNNING;
  manager.snapshot.mode = ProxyMode.STANDARD;
  manager.snapshot.activeGroup = 'Proxy';
  manager.snapshot.activeNode = 'node-a';
  manager.snapshot.controllerPort = 9090;
  manager.snapshot.mixedPort = 7890;
  manager.snapshot.verifiedExitReady = true;
  manager.verifiedNetworkEpoch = manager.networkHandoffEpoch;
  manager.verifyAndSelectInitialExit = async () => true;
  return manager;
}

function assertFailed(manager, error) {
  assert.equal(manager.state, ProxyRuntimeState.ERROR);
  assert.equal(manager.snapshot.networkTransitionPending, false);
  assert.equal(manager.pendingAutomationEval, false);
  assert.equal(manager.snapshot.verifiedExitReady, false);
  assert.match(manager.snapshot.lastError, error);
  assert.equal(manager.lastError, manager.snapshot.lastError);
  assert.equal(WebEgressGate.isOpen(), false);
  assert.equal(WebEgressGate.isWaitingForRoute(), false);
  assert.equal(counts().lastNativeRoute, -1);
  for (const required of [false, true]) {
    const view = computeProxyGateView(true, required, manager.snapshot, manager.mode);
    assert.equal(view.ready, false, 'a stale direct preference cannot open ERROR');
    assert.equal(view.errorText, manager.lastError);
    assert.doesNotMatch(view.statusText, /网络切换中/);
  }
}

test('terminal verification failure releases manual selection and hot reload after verified recovery', async () => {
  const manager = managerFixture();
  manager.snapshot.gateReason = 'verified route was lost';
  manager.verifyAndSelectInitialExit = async () => false;
  manager.startNetworkWatcher();
  await manager.networkEvaluationTail;
  setEnvironment(2, 2, '');
  callbacks.netAvailable({ netId: 2 });
  const blockedBefore = counts().hardBlocks;
  runTimer(80);
  await manager.networkEvaluationTail;
  assert.equal(manager.snapshot.networkTransitionPending, true,
    'transient first proof retains the blocked handoff while one retry is pending');
  runTimerId(manager.handoffRetryTimer);
  await manager.networkEvaluationTail;
  assertFailed(manager, /验证失败/);
  assert.notEqual(manager.snapshot.approvedDirectNetworkId, 2);
  assert.equal(manager.snapshot.gateReason, 'verified route was lost', 'failure must preserve the existing gate reason');
  assert.ok(counts().hardBlocks > blockedBefore);

  manager.subs = { getActiveLoadedNodes: () => [] };
  manager.getLoadedNodes = () => [];
  manager.settings = {
    getCached: () => ({ mode: ProxyMode.STANDARD, chainAdvanced: { enabled: false } }),
    async saveGroupSelection() {},
    async savePendingPreferredNode() {},
    async clearPendingPreferredNode() {}
  };
  let restarts = 0;
  manager.startCore = async () => {
    restarts++;
    assert.equal(WebEgressGate.isOpen(), false);
    manager.snapshot.verifiedExitReady = true;
    manager.verifiedNetworkEpoch = manager.networkHandoffEpoch;
    return { ok: true };
  };
  manager.probeDelay = async () => 45;
  manager.fetchGroupMembers = async () => ['node-a'];
  manager.selectVerifiedRoute = async () => 45;
  assert.equal(await manager.selectNode('Proxy', 'node-a'), true,
    'selection should enter recovery rather than remain rejected as network-transition-pending');
  assert.equal(restarts, 1);

  const fileIo = kit['@kit.CoreFileKit'].fileIo;
  const configDisk = new Map();
  fileIo.open = async key => ({ fd: key });
  fileIo.write = async (fd, body) => { configDisk.set(fd, body); return Buffer.byteLength(body); };
  fileIo.fsync = async () => {};
  fileIo.close = async () => {};
  fileIo.readText = async key => {
    if (!configDisk.has(key)) throw Error('ENOENT');
    return configDisk.get(key);
  };
  fileIo.unlink = async key => { configDisk.delete(key); };
  fileIo.rename = async (from, to) => { configDisk.set(to, configDisk.get(from)); configDisk.delete(from); };
  manager.filesDir = '/fixture/';
  manager.applyKernelConfig = async () => true;
  manager.fetchGroupMembersDetailed = async () => ({ ok: true, members: ['node-a'] });
  manager.writeRoute = async () => 45;
  manager.applyChainPolicy = () => {};
  manager.applyAutoScheduleValues = () => {};
  manager.restoreValidatedPool = () => {};
  const reloaded = await manager.hotReloadConfig({
    candidateSettings: { chainAdvanced: { enabled: false }, autoProbeIntervalSec: 30,
      autoSwitchCooldownSec: 20, autoSwitchEnabled: true },
    candidateNodes: [],
    candidateYaml: 'fixture',
    candidateRevision: manager.selectionRevision,
    exitGroup: 'Proxy',
    controllerPort: 9090,
    mixedPort: 7890,
    signature: 'cycle17'
  });
  assert.equal(reloaded, true, 'config reload should be available after recovery clears the stale transition');
  assert.equal(WebEgressGate.isOpen(), false, 'failed-route recovery must not open the gate before verification');
  manager.stopNetworkWatcher();
});

test('evaluation exception is terminal and exposes its real error without opening egress', async () => {
  const manager = managerFixture();
  manager.beginNetworkChange(true);
  manager.evaluateAndApply = async () => { throw new Error('policy evaluation failed'); };
  await assert.rejects(manager.applyAutomationNow(), /policy evaluation failed/);
  assertFailed(manager, /policy evaluation failed/);
});

test('failed automation boot releases the transition and never approves direct access', async () => {
  const manager = managerFixture();
  manager.publish(ProxyRuntimeState.IDLE);
  manager.subs = { getActiveLoadedNodes: () => [] };
  const automation = { ...createDefaultAutomationConfig(), enabled: true };
  const cfg = { mode: manager.mode, chainAdvanced: { enabled: false }, automation };
  manager.settings = { getCached: () => cfg, loadAll: async () => cfg, saveEnabled: async () => {} };
  manager.startCore = async () => ({ ok: false, error: 'boot failed' });
  setEnvironment(2, 2, '');
  manager.beginNetworkChange(true);
  await manager.applyAutomationNow();
  assertFailed(manager, /boot failed/);
  assert.notEqual(manager.snapshot.approvedDirectNetworkId, 2);
});

test('stop, confirmed disable, failed disable and shutdown release the transition', async () => {
  for (const operation of ['stop', 'disable', 'failed disable', 'shutdown', 'failed shutdown']) {
    await readyGate();
    const manager = managerFixture();
    manager.startNetworkWatcher();
    await manager.networkEvaluationTail;
    callbacks.netLost({});
    assert.equal(manager.snapshot.networkTransitionPending, true);
    MihomoCore.stop = () => ({ ok: !operation.startsWith('failed') });
    if (operation === 'stop') manager.stopNetworkWatcher();
    else if (operation.endsWith('shutdown')) await manager.shutdown();
    else await manager.disable();
    assert.equal(manager.snapshot.networkTransitionPending, false, operation);
    assert.equal(manager.pendingAutomationEval, false);
    assert.equal(manager.snapshot.verifiedExitReady, false);
    assert.equal(counts().lastNativeRoute, -1);
    if (operation === 'stop') assertFailed(manager, /监听已停止/);
    if (operation.startsWith('failed')) assertFailed(manager, /stop failed/);
    if (operation === 'disable') assert.equal(manager.state, ProxyRuntimeState.IDLE);
    manager.stopNetworkWatcher();
  }
});

test('a manual disable cannot authorize a different network that arrived during teardown', async () => {
  const manager = managerFixture();
  manager.startNetworkWatcher();
  await manager.networkEvaluationTail;
  let finish;
  manager.settings = { saveEnabled: () => new Promise(resolve => { finish = resolve; }) };
  const stopping = manager.disable();
  setEnvironment(2, 2, '');
  callbacks.netAvailable({ netId: 2 });
  finish();
  await stopping;
  assert.equal(manager.state, ProxyRuntimeState.IDLE);
  assert.equal(manager.snapshot.networkTransitionPending, true);
  assert.equal(manager.pendingAutomationEval, true);
  assert.equal(manager.snapshot.approvedDirectNetworkId, undefined);
  assert.equal(manager.manualOverrideNetworkKey, '');
  assert.equal(computeProxyGateView(true, false, manager.snapshot, manager.mode).ready, false);
  assert.equal(counts().lastNativeRoute, -1);
  manager.settings = null;
  runTimer(80);
  await manager.networkEvaluationTail;
  assert.equal(manager.snapshot.networkTransitionPending, false);
  assert.equal(manager.snapshot.approvedDirectNetworkId, 2);
  manager.stopNetworkWatcher();
});

test('an ERROR or abandoned lifecycle state cannot retain an ownerless barrier', async () => {
  for (const state of [ProxyRuntimeState.ERROR, ProxyRuntimeState.STARTING, ProxyRuntimeState.STOPPING]) {
    const manager = managerFixture();
    manager.beginNetworkChange(true);
    manager.evaluateAndApply = async () => {
      manager.snapshot.lastError = 'operation failed';
      manager.publish(state);
      return { action: 'keep' };
    };
    await manager.applyAutomationNow();
    assertFailed(manager, /operation failed/);
  }
});

test('offline then online reuse the original native pause through verification', async () => {
  const manager = managerFixture();
  manager.startNetworkWatcher();
  await manager.networkEvaluationTail;
  const before = counts();
  setEnvironment(0, 0, '');
  callbacks.netLost({ netId: 1 });
  assert.equal(WebEgressGate.isWaitingForRoute(), true);
  const afterFirst = counts();
  assert.equal(afterFirst.nativeBlocks, before.nativeBlocks + 1);
  assert.equal(afterFirst.hardBlocks, before.hardBlocks);
  assert.equal(afterFirst.lastNativeRoute, -1);
  runTimer(1200);
  await manager.networkEvaluationTail;
  assert.equal(manager.snapshot.networkTransitionPending, true);
  setEnvironment(2, 2, '');
  callbacks.netAvailable({ netId: 2 });
  WebEgressGate.beginHandoff(); // A concurrent projection must be idempotent too.
  assert.equal(WebEgressGate.isWaitingForRoute(), true);
  assert.deepEqual(counts(), afterFirst, 'the second barrier must not block or kill paused streams');
  runTimer(80);
  await manager.networkEvaluationTail;
  assert.equal(manager.snapshot.networkTransitionPending, false);
  assert.equal(manager.snapshot.verifiedExitReady, true);
  assert.equal(WebEgressGate.open(true, 31999, 2, 'cycle17-route'), true);
  assert.equal(counts().hardBlocks, before.hardBlocks);
  manager.stopNetworkWatcher();
});

test('a stale proof cannot finish a newer same-ID transition or release its pause', async () => {
  const manager = managerFixture();
  let finish;
  manager.verifyAndSelectInitialExit = () => new Promise(resolve => { finish = resolve; });
  manager.startNetworkWatcher();
  await manager.networkEvaluationTail;
  callbacks.netLost({});
  runTimer(500);
  await ticks();
  callbacks.netLost({});
  runTimer(500);
  manager.verifyAndSelectInitialExit = async () => false;
  finish(true);
  await manager.networkEvaluationTail;
  assert.equal(manager.snapshot.networkTransitionPending, true,
    'failed proof leaves the current barrier armed while the single retry waits');
  runTimerId(manager.handoffRetryTimer);
  await manager.networkEvaluationTail;
  assertFailed(manager, /验证失败/);
  manager.stopNetworkWatcher();
});

test('Wi-Fi link events recheck a stale same-ID SSID and apply the matching rule exactly once', () => {
  const config = { ...createDefaultAutomationConfig(), enabled: true, ssidRules: [
    { pattern: 'new-wifi', matchMode: 'exact', action: 'disable_proxy', enabled: true }
  ] };
  for (const event of ['netAvailable', 'netCapabilitiesChange']) {
    setEnvironment(1, 1, 'old-wifi');
    const seen = [];
    NetworkWatcher.start(env => seen.push(evaluateNetworkPolicy(config, env, '').action), () => seen.push('cut'));
    callbacks[event](event === 'wifiConnectionChange' ? 1 : { netId: 1 });
    runTimer(80);
    assert.deepEqual(seen, [], event);
    setEnvironment(1, 1, 'new-wifi');
    callbacks[event](event === 'wifiConnectionChange' ? 1 : { netId: 1 });
    assert.deepEqual(seen, ['cut'], event);
    runTimer(500);
    runTimer(80);
    assert.deepEqual(seen, ['cut'], event + ' needs a first matching read');
    runTimer(80);
    assert.deepEqual(seen, ['cut', 'disable_proxy'], event);
    assert.equal(timers.size, 0);
    NetworkWatcher.stop();
  }
});

test('same-handle unknown Wi-Fi requires two stable reads before identity publication', () => {
  setEnvironment(1, 1, 'old-wifi');
  const seen = [];
  NetworkWatcher.start(env => seen.push(env.networkKey), () => {});
  setEnvironment(1, 1, '<unknown ssid>');
  callbacks.netCapabilitiesChange({});
  runTimer(500);
  runTimer(80);
  assert.deepEqual(seen, []);
  setEnvironment(1, 1, 'known-wifi');
  runTimer(80);
  assert.deepEqual(seen, []);
  runTimer(120);
  assert.deepEqual(seen, []);
  runTimer(120);
  assert.deepEqual(seen, ['wifi:known-wifi']);
  assert.equal(timers.size, 0);
});

test('superseded or disposed Wi-Fi timers cannot steal a pending deadline or rearm', () => {
  setEnvironment(1, 1, '');
  NetworkWatcher.start(() => assert.fail('stale publish'), () => assert.fail('stale barrier'));
  callbacks.wifiConnectionChange(1);
  const stale = [...timers.values()].find(timer => timer.delay === 500);
  callbacks.netCapabilitiesChange({});
  const current = [...timers.values()].find(timer => timer.delay === 500);
  setEnvironment(1, 1, 'changed');
  stale.callback();
  assert.equal(timers.size, 2);
  NetworkWatcher.stop();
  current.callback();
  assert.equal(timers.size, 0);
});

test('all kernel owners defer automation, enable, mode changes and drain until release', async () => {
  for (const owner of ['silentScreenRunning', 'probeAdmissionRunning', 'routeWriting', 'busy',
    'autoSelecting', 'replenishingPool', 'timedRefreshRunning']) {
    const manager = managerFixture();
    let applied = 0, verified = 0;
    manager.evaluateAndApply = async () => { applied++; return { action: 'keep' }; };
    manager.verifyAndSelectInitialExit = async () => { verified++; return true; };
    manager[owner] = true;
    manager.beginNetworkChange(true);
    await manager.applyAutomationNow();
    assert.equal(applied, 0, owner);
    assert.equal(manager.pendingAutomationEval, true);
    assert.equal(await manager.enableInternal(false), false, owner);
    assert.equal(await manager.setModeInternal(ProxyMode.CHAINED, false), false, owner);
    assert.equal(manager.mode, ProxyMode.STANDARD);
    manager.drainPendingLifecycleWork();
    await ticks();
    assert.equal(applied, 0);
    assert.equal(manager.snapshot.networkTransitionPending, true);
    manager[owner] = false;
    manager.drainPendingLifecycleWork();
    await manager.networkEvaluationTail;
    assert.equal(applied, 1, owner);
    assert.equal(verified, 1);
    assert.equal(manager.snapshot.networkTransitionPending, false);
    assert.equal(manager.pendingAutomationEval, false);
  }
});

(async () => {
  for (const { name, run } of tests) {
    NetworkWatcher.stop();
    timers.clear();
    setEnvironment(1, 1, 'wifi-cycle17');
    MihomoCore.stop = () => ({ ok: true });
    await readyGate();
    await run();
    console.log('PASS ' + name);
  }
  console.log('Cycle 17 passed ' + tests.length + ' focused tests');
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
