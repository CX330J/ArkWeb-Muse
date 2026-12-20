// Real manager methods with the existing deterministic OS/native test boundary.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const harnessFile = path.join(__dirname, 'test-network-handoff.cjs');
const harness = new Module(harnessFile, module);
harness.filename = harnessFile;
harness.paths = module.paths;
harness._compile(fs.readFileSync(harnessFile, 'utf8').split('(async () => {')[0] +
  String.fromCharCode(10) + 'module.exports = { ProxyManagerImpl, ProxyMode, ProxyRuntimeState, timers, ticks, kit };', harnessFile);
const { ProxyManagerImpl, ProxyMode, ProxyRuntimeState, timers, ticks, kit } = harness.exports;
// Sibling managers use monotonic telemetry. Keep that OS boundary simulated
// when the cross-repository lifecycle fixtures are available.
kit['@kit.BasicServicesKit'] = {
  systemDateTime: { TimeType: { STARTUP: 0 }, getUptime: () => 0 }
};
const fixtureNode = { name: 'original', type: 'ss', server: 'reserved.test', port: 443,
  airport: 'fixture', lines: ['- name: original', '  type: ss'] };
const chainName = '落地出口 | fixture | original';
const poolFixtureRepos = [];
const durableStoreFixtureRepos = [];
function fixture() {
  const warnings = [];
  const manager = new ProxyManagerImpl({ info() {}, debug() {}, warn(...args) { warnings.push(args); }, error() {} });
  manager.state = ProxyRuntimeState.RUNNING;
  manager.mode = ProxyMode.CHAINED;
  manager.getCurrentNetwork = () => ({ networkKey: 'wifi:fixture' });
  manager.getLoadedNodes = () => [fixtureNode];
  manager.poolTopologyFingerprint = () => 'topology';
  manager.publish = () => {};
  return { manager, warnings };
}
(async () => {
  for (const repo of ['ArkWeb-Muse', 'ArkWeb-ChatGPT', 'ArkWeb-Gemini']) {
    const repoRoot = repo === 'ArkWeb-Muse' ? path.resolve(__dirname, '..')
      : path.resolve(__dirname, '../../', repo);
    const managerPath = path.join(repoRoot, 'entry/src/main/ets/proxy/core/ProxyManager.ets');
    if (!fs.existsSync(managerPath)) {
      console.log('SKIP ' + repo + ' pool lifecycle fixture is not present in this isolated worktree');
      continue;
    }
    poolFixtureRepos.push(repo);
    const { ProxyManagerImpl: Manager } = require(managerPath);
    const manager = new Manager({ info() {}, debug() {}, warn() {}, error() {} });
    let healthSamples = 0;
    manager.measuredDelays.set(chainName, 91);
    manager.buildAutoSelectPlan = async () => ({ candidates: [chainName], targetGroup: '' });
    manager.applyStickyTopology = () => {};
    manager.bootFrontLoadName = () => '';
    manager.startStickyHeartbeat = () => {};
    manager.stickyHealth = { recordProbe() { healthSamples++; }, observeActive() {}, onNetworkChanged() {} };
    await manager.prepareStickyRuntime();
    assert.equal(healthSamples, 0, repo + ': cached ranking must not fabricate fresh health samples');
    assert.equal(manager.measuredDelays.get(chainName), 91, repo + ': cached ranking remains available');
  }
  {
    const { manager } = fixture();
    let finish;
    manager.control = () => new Promise(resolve => { finish = resolve; });
    const probe = manager.probeDelay(chainName);
    manager.getCurrentNetwork = () => ({ networkKey: 'wifi:changed' });
    finish({ ok: true, body: '{"delay":90}' });
    assert.equal(await probe, -2);
    assert.equal(manager.measuredDelays.size, 0);
    assert.equal(JSON.parse(manager.validatedPool.exportJson()).samples.length, 0);
  }
  {
    const { manager } = fixture();
    manager.recordMeasuredDelay(chainName, 120);
    manager.recordMeasuredDelay('original', 20);
    const entries = JSON.parse(manager.validatedPool.exportJson()).samples;
    assert.equal(entries.length, 1);
    assert.equal(entries[0].route, chainName);
    assert.equal(entries[0].delayMs, 120);
    assert.equal(manager.measuredDelays.has('original'), false);
    manager.syncDelayFromExternalProbe('original', 20);
    assert.equal(manager.manualPoolAdmissionPending, false, '1-hop fallback cannot request chained admission');
  }
  {
    const { manager, warnings } = fixture();
    const writes = [];
    let finish;
    manager.stickyPersistencePrefs = { putStringDurable: (key, value) => {
      writes.push(value); return writes.length === 1 ? new Promise(resolve => { finish = resolve; }) : Promise.resolve();
    } };
    manager.recordMeasuredDelay(chainName, 120); manager.persistValidatedPool();
    await ticks();
    manager.recordMeasuredDelay(chainName, 80); manager.persistValidatedPool();
    manager.recordMeasuredDelay(chainName, 60); manager.persistValidatedPool();
    await ticks(); assert.equal(writes.length, 1, 'new writes wait for older persistence');
    finish(); await manager.poolPersistTail;
    assert.equal(writes.length, 2);
    assert.equal(JSON.parse(writes[1]).samples[0].delayMs, 60, 'latest snapshot wins');
    manager.stickyPersistencePrefs.putStringDurable = async () => { throw Error('fixture flush failed'); };
    manager.persistValidatedPool(); await manager.poolPersistTail;
    assert.ok(warnings.length > 0, 'write/flush failure remains observable');
  }
  {
    const { manager } = fixture();
    let planned = 0;
    manager.buildAutoSelectPlan = async () => { planned++; return { candidates: [chainName] }; };
    manager.probeAdmissionRunning = true;
    await manager.maintainValidatedPool(manager.lifecycleGeneration);
    assert.equal(planned, 0, 'background maintenance yields to manual chain admission');
    manager.probeAdmissionRunning = false; manager.manualPoolAdmissionPending = true;
    manager.replenishDepletedChainedPool = async () => { manager.manualPoolAdmissionRevision++; manager.busy = true; return { replenished: true }; };
    await manager.maintainValidatedPool(manager.lifecycleGeneration);
    assert.equal(manager.manualPoolAdmissionPending, true, 'new manual admission is not cleared by an older completion');
  }
  {
    const { manager } = fixture();
    manager.scheduleValidatedPoolSave(); assert.ok(timers.size > 0);
    manager.stopStandbyProbeKernel = () => {}; manager.stopStickyHeartbeat = () => {};
    manager.clearPostBootPoolReplenish = () => {}; manager.clearPostBootSilentWarmup = () => {};
    manager.stopNetworkWatcher = () => {};
    await manager.shutdown();
    assert.equal(manager.poolPersistTimer, -1);
    const size = timers.size; manager.scheduleValidatedPoolSave(); assert.equal(timers.size, size);
    manager.recordMeasuredDelay(chainName, 50); assert.equal(manager.measuredDelays.size, 0);
  }
  {
    const load = Module._load;
    Module._load = function (name, parent, main) {
      if (name === '@kit.ArkData') return { preferences: {} };
      return load.call(this, name, parent, main);
    };
    for (const repo of ['ArkWeb-Muse', 'ArkWeb-ChatGPT', 'ArkWeb-Gemini']) {
      const repoRoot = repo === 'ArkWeb-Muse' ? path.resolve(__dirname, '..')
        : path.resolve(__dirname, '../../', repo);
      const preferencesStorePath = path.join(repoRoot, 'entry/src/main/ets/core/storage/PreferencesStore.ets');
      if (!fs.existsSync(preferencesStorePath)) {
        console.log('SKIP ' + repo + ' durable-store fixture is not present in this isolated worktree');
        continue;
      }
      durableStoreFixtureRepos.push(repo);
      const { PreferencesStore } = require(preferencesStorePath);
      const store = new PreferencesStore();
      await assert.rejects(store.putStringDurable('fixture', 'value'));
      store.store = { putSync() { throw Error('fixture write'); }, flush: async () => {} };
      await assert.rejects(store.putStringDurable('fixture', 'value'));
      store.store = { putSync() {}, flush: async () => { throw Error('fixture flush'); } };
      await assert.rejects(store.putStringDurable('fixture', 'value'));
      let flushed = false; store.store = { putSync() {}, flush: async () => { flushed = true; } };
      await store.putStringDurable('fixture', 'value'); assert.equal(flushed, true);
    }
    Module._load = load;
  }
  console.log('PASS cached-ranking isolation fixtures: ' +
    (poolFixtureRepos.length > 0 ? poolFixtureRepos.join(', ') : 'none') +
    '; durable-store fixtures: ' +
    (durableStoreFixtureRepos.length > 0 ? durableStoreFixtureRepos.join(', ') : 'none') +
    '; shared stale-probe, strict-chain, ordered-write, manual-admission and teardown cases');
})().catch(error => { console.error(error); process.exitCode = 1; });
