'use strict';

// Run the production store, registry, manager and coordinator paths with
// controllable disk, controller and network boundaries. No device or network.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const file = path.join(__dirname, 'test-network-handoff.cjs');
const harness = new Module(file, module);
harness.filename = file;
harness.paths = module.paths;
harness._compile(fs.readFileSync(file, 'utf8').split('(async () => {')[0] +
  '\nmodule.exports = { ts, root, kit, log, test, ticks, managerFixture, NetworkWatcher };', file);
const { ts, root, kit, log, test, ticks, managerFixture, NetworkWatcher } = harness.exports;
kit['@kit.ArkData'] = { preferences: {} };
const load = name => require(path.join(root, name + '.ets'));
const contracts = load('contracts/ProxyContracts');
const { ProxyMode: Mode, ProxyRuntimeState: State } = contracts;
const { ProxySettingsStore } = load('proxy/core/ProxySettings');
const { Subscriptions } = load('proxy/subscription/Subscriptions');
const { SubscriptionLoader } = load('proxy/subscription/SubscriptionLoader');
const { SubscriptionUpdater } = load('proxy/subscription/SubscriptionUpdater');
const queue = load('app/ProxyLifecycleQueue');
const noop = () => {};
const turn = () => new Promise(resolve => setImmediate(resolve));
function deferred() {
  let resolve, reject;
  const promise = new Promise((yes, no) => { resolve = yes; reject = no; });
  return { promise, resolve, reject };
}

const disk = new Map();
Object.assign(kit['@kit.CoreFileKit'].fileIo, {
  accessSync: name => disk.has(name), mkdirSync: noop, closeSync: noop,
  openSync: name => ({ fd: name }), writeSync: (fd, data) => disk.set(fd, data),
  readTextSync: name => disk.get(name), unlinkSync: name => disk.delete(name),
  renameSync(from, to) { assert.ok(disk.has(from)); disk.set(to, disk.get(from)); disk.delete(from); }
});
for (const operation of ['access', 'mkdir', 'open', 'write', 'close', 'readText', 'rename', 'unlink']) {
  kit['@kit.CoreFileKit'].fileIo[operation] = async (...args) =>
    kit['@kit.CoreFileKit'].fileIo[operation + 'Sync'](...args);
}
kit['@kit.CoreFileKit'].fileIo.fsync = async () => {};


function coordinator(m) {
  const source = fs.readFileSync(path.join(root, 'app/AppCoordinator.ets'), 'utf8').replace(/\r/g, '');
  const methods = ['maybeAutoUpdateSubscriptions', 'reloadKernelAfterSubscriptionUpdate'].map(name =>
    source.match(new RegExp('^  private (?:async )?' + name + '\\([\\s\\S]*?^  }', 'm'))[0]);
  const js = ts.transpileModule('class Coordinator {\n' + methods.join('\n') + '\n}',
    { compilerOptions: { target: ts.ScriptTarget.ES2021 } }).outputText;
  const bindings = { ...queue, ...contracts, SubscriptionUpdater, CoreServices: { logger: log } };
  const Coordinator = new Function(...Object.keys(bindings), js + '\nreturn Coordinator;')(...Object.values(bindings));
  return Object.assign(new Coordinator(), {
    initialized: true, disposed: false, proxyManager: m, subs: m.subs, pageVisible: true,
    proxySnapshot: m.snapshot,
    lifecycleQueue: new queue.ProxyLifecycleQueue(), refreshProxyData: noop, publish: noop,
    isKernelBusy: () => m.isBusy(), errText: () => 'fixture'
  });
}
function data(label = 'A') {
  return SubscriptionLoader.parseYaml(`proxies:
  - name: ${label}
    type: ss
    server: host.invalid
    port: 443
  - name: B
    type: ss
    server: other.invalid
    port: 443
proxy-groups:
  - name: Local
    type: select
    proxies: [${label}, B]
rules:
  - DOMAIN,first.invalid,Local
  - DOMAIN,second.invalid,REJECT
`);
}
const response = label => ({ ok: true, rawYaml: 'yaml-' + label, data: data(label), updateIntervalHours: 1 });
async function registry() {
  disk.clear();
  const subs = new Subscriptions(null, '/fixture', log);
  await subs.init();
  subs.records = [{ id: 'one', name: 'provider', url: 'https://provider.invalid/list',
    nodeCount: 2, updatedAt: 1, updateIntervalHours: 1, enabled: true }];
  subs.activeId = 'one';
  subs.dataCache.set('one', data());
  return subs;
}

async function runtime() {
  const m = await managerFixture();
  m.mode = m.snapshot.mode = Mode.STANDARD;
  m.settings = new ProxySettingsStore(null, log);
  const settings = m.settings.getCached();
  settings.mode = Mode.STANDARD;
  m.settings.loadAll = async () => settings;
  m.subs = await registry();
  m.filesDir = '/fixture';
  const base = await m.buildActiveConfig(false, true);
  assert.equal(base.ok, true);
  m.recordAppliedConfig(base);
  Object.assign(m.snapshot, { activeNode: 'A', activeGroup: base.exitGroup,
    mixedPort: base.mixedPort, controllerPort: base.controllerPort, verifiedExitReady: true });
  const puts = [];
  m.applyKernelConfig = async name => {
    assert.equal(m.snapshot.verifiedExitReady, false, 'egress remains blocked during PUT');
    assert.ok(name.endsWith('.candidate'));
    puts.push(disk.get(name));
    return true;
  };
  m.fetchGroupMembersDetailed = async () => ({ ok: true, members: ['A', 'B'] });
  m.writeRoute = async () => 30;
  m.applyAutoScheduleValues = m.restoreValidatedPool = m.applyChainPolicy = noop;
  m.restartIfRunning = async () => { throw Error('unexpected full restart'); };
  return { m, puts };
}

let finished = false;
process.on('beforeExit', () => {
  if (!finished && !process.exitCode) throw Error('An asynchronous fixture did not settle');
});
(async () => {
  await test('P1-4 foreground subscription updater also detects a rule-only refresh', async () => {
    const { m, puts } = await runtime();
    const c = coordinator(m);
    SubscriptionLoader.fetchAndParse = async () => {
      const fresh = response('A');
      fresh.data.rules.reverse();
      return fresh;
    };
    c.maybeAutoUpdateSubscriptions();
    await SubscriptionUpdater.inFlight;
    await turn();
    assert.equal(puts.length, 0, 'automatic refresh leaves the verified running tunnel untouched');
    assert.notEqual(m.subs.getActiveLoadedData().rules[0], 'DOMAIN,first.invalid,Local',
      'fresh provider data is retained in the local subscription cache');
    assert.equal(await m.notifyPoolChanged(), true,
      'the normal explicit pool-change path still applies after a user action');
    assert.equal(puts.length, 1);
  });
  await test('P1-4 ignored rules produce no PUT, rejected PUT keeps the last verified digest', async () => {
    const { m, puts } = await runtime();
    const active = m.subs.getActiveLoadedData();
    active.rules.push('DOMAIN,blocked.invalid,DIRECT');
    assert.equal(await m.notifyPoolChanged(), true);
    assert.equal(puts.length, 0);
    const before = m.appliedConfigDigest;
    active.rules.reverse();
    let attempts = 0;
    m.applyKernelConfig = async () => { attempts++; m.lastApplyKernelStatusCode = 405; return false; };
    assert.equal(await m.notifyPoolChanged(), false);
    await turn();
    assert.equal(attempts, 1);
    assert.equal(m.appliedConfigDigest, before);
    assert.equal(m.snapshot.verifiedExitReady, true);
    assert.equal(m.snapshot.state, State.RUNNING);
  });
  await test('a failed candidate stays pending until a later verified heartbeat, without another fetch', async () => {
    const { m, puts } = await runtime();
    let fetched = 0, attempts = 0;
    const digest = m.appliedConfigDigest;
    m.subs.refreshAllSubscriptions = async () => {
      fetched++;
      m.subs.getActiveLoadedData().rules.reverse();
      return { succeeded: 1 };
    };
    const submit = m.applyKernelConfig;
    let rollbacks = 0;
    m.applyKernelConfig = async path => {
      if (!path.endsWith('.candidate')) { rollbacks++; return true; }
      attempts++;
      m.lastApplyKernelStatusCode = 503;
      return false;
    };
    await m.silentTimedPoolRefresh(m.lifecycleGeneration);
    await turn();
    assert.equal(m.appliedConfigDigest, digest);
    assert.ok(m.downloadedPoolVersion > m.appliedPoolVersion);
    assert.equal(m.snapshot.verifiedExitReady, true);
    assert.equal(m.snapshot.activeNode, 'A');
    assert.ok(m.hotReloadCooldownUntil > Date.now());
    m.schedulePendingLifecycleDrain();
    await turn();
    assert.equal(attempts, 1, 'no immediate loop after rejection');
    assert.equal(rollbacks, 1);
    m.hotReloadCooldownUntil = m.poolRetryAfter = 0;
    m.lastTimedPoolRefreshAt = Date.now();
    m.applyKernelConfig = submit;
    m.schedulePendingLifecycleDrain();
    await turn();
    assert.equal(fetched, 1);
    assert.equal(puts.length, 1);
    assert.equal(m.appliedPoolVersion, m.downloadedPoolVersion);
    assert.equal(m.snapshot.verifiedExitReady, true);
    assert.notEqual(m.appliedConfigDigest, digest);
  });
  await test('a failed rollback never opens the gate or claims the candidate', async () => {
    const { m } = await runtime();
    const digest = m.appliedConfigDigest;
    const oldSleep = m.constructor.sleep;
    let restores = 0;
    m.constructor.sleep = async () => {};
    m.applyKernelConfig = async path => {
      if (!path.endsWith('.candidate')) restores++;
      m.lastApplyKernelStatusCode = 503;
      return false;
    };
    try {
      m.subs.getActiveLoadedData().rules.reverse();
      assert.equal(await m.notifyPoolChanged(), false);
      await turn();
      assert.equal(restores, 3);
      assert.equal(m.appliedConfigDigest, digest);
      assert.equal(m.snapshot.verifiedExitReady, false);
      assert.equal(m.snapshot.state, State.RUNNING);
      assert.equal(m.pendingReloadRecovery, true);
    } finally { m.constructor.sleep = oldSleep; }
  });
  await test('route writers and probe admission defer the newest explicit update without restarting', async () => {
    for (const lock of ['routeWriting', 'probeAdmissionRunning']) {
      const { m, puts } = await runtime();
      m[lock] = true;
      m.subs.getActiveLoadedData().rules.reverse();
      assert.equal(await m.notifyPoolChanged(), false);
      await m.notifyPoolChanged();
      assert.equal(m.pendingPoolChanged, true);
      assert.equal(puts.length, 0);
      m[lock] = false;
      m.schedulePendingLifecycleDrain();
      await turn();
      assert.equal(puts.length, 1);
      assert.equal(m.pendingPoolChanged, false);
      assert.equal(m.snapshot.verifiedExitReady, true);
    }
  });
  await test('an edit after the boot snapshot is checked once the exit is verified', async () => {
    const { m, puts } = await runtime();
    m.state = State.STARTING;
    m.subs.getActiveLoadedData().rules.reverse();
    assert.equal(await m.notifyPoolChanged(), false);
    assert.equal(m.pendingPoolChanged, true);
    assert.equal(puts.length, 0);
    m.state = State.RUNNING;
    m.schedulePendingLifecycleDrain();
    await turn();
    assert.equal(puts.length, 1);
    assert.equal(m.pendingPoolChanged, false);
  });
  await test('no timed HTTP requests while hidden or during handoff', async () => {
    const { m } = await runtime();
    let downloads = 0;
    m.subs.refreshAllSubscriptions = async () => { downloads++; return { succeeded: 0 }; };
    m.setAppForeground(false);
    await m.silentTimedPoolRefresh(m.lifecycleGeneration);
    m.snapshot.networkTransitionPending = true;
    m.setAppForeground(true);
    m.lastTimedPoolRefreshAt = 0;
    m.maybeStartTimedPoolRefresh(m.lifecycleGeneration);
    await turn();
    assert.equal(downloads, 0);
  });
  finished = true;
})().catch(error => { console.error(error); process.exitCode = 1; });
