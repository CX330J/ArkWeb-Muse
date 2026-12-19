'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');

const harnessFile = path.join(__dirname, 'test-network-handoff.cjs');
const harnessText = fs.readFileSync(harnessFile, 'utf8');
const boundary = harnessText.indexOf('(async () => {');
assert.ok(boundary >= 0, 'network handoff fixture boundary is missing');
const harness = new Module(harnessFile, module);
harness.filename = harnessFile;
harness.paths = Module._nodeModulePaths(path.dirname(harnessFile));
const savedArgv = process.argv;
const compilerFile = process.env.POOL_TYPESCRIPT_JS ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js';
try {
  process.argv = [savedArgv[0], harnessFile, compilerFile];
  harness._compile(harnessText.slice(0, boundary) +
    '\nmodule.exports = { ProxyManagerImpl, ProxyRuntimeState, ProxyMode, NetworkWatcher, WebEgressGate, '
    + 'managerFixture, kit, getEnvironment: () => environment, setEnvironment: value => { environment = value; }, '
    + 'originalTimeout, originalClear, log };',
  harnessFile);
} finally {
  process.argv = savedArgv;
}

const { ProxyManagerImpl, ProxyRuntimeState, ProxyMode, NetworkWatcher, WebEgressGate,
  managerFixture, kit, getEnvironment, setEnvironment, originalTimeout, originalClear, log } = harness.exports;
const root = path.resolve(__dirname, '../entry/src/main/ets');
const { MihomoCore } = require(path.join(root, 'proxy/core/MihomoCore.ets'));
const { NetworkAutoAction } = require(path.join(root, 'contracts/NetworkAutomationContracts.ets'));
const { createDefaultAutomationConfig } = require(path.join(root, 'proxy/core/NetworkAutoRuleEngine.ets'));
const { HandoffProofDeadline } = require(path.join(root, 'proxy/core/HandoffProofDeadline.ets'));
const ts = require(compilerFile);

async function run(name, body) {
  NetworkWatcher.stop();
  await body();
  console.log('PASS ' + name);
}

(async () => {
  await run('F-04 unsupported reload is sticky, quiet, and background refill never builds', async () => {
    const { fileIo } = kit['@kit.CoreFileKit'];
    const configDisk = new Map();
    Object.assign(fileIo, {
      async open(key) { return { fd: key }; }, async close() {},
      async write(fd, body) { configDisk.set(fd, body); }, async fsync() {},
      async readText(key) { if (!configDisk.has(key)) throw Error('ENOENT'); return configDisk.get(key); },
      async unlink(key) { configDisk.delete(key); },
      async rename(from, to) { configDisk.set(to, configDisk.get(from)); configDisk.delete(from); }
    });
    const m = await managerFixture();
    m.filesDir = '/fixture';
    m.snapshot.activeGroup = 'G';
    m.snapshot.activeNode = 'A';
    m.snapshot.controllerPort = 22;
    m.snapshot.mixedPort = 33;
    m.hotReloadSupported = true;
    let requests = 0;
    let builds = 0;
    const warnings = [];
    m.logger = { info() {}, debug() {}, error() {}, warn: message => warnings.push(message) };
    m.control = async () => {
      requests++;
      return { ok: false, body: 'method not allowed', error: 'request failed', statusCode: 405 };
    };
    m.writeRoute = async () => 40;
    m.buildActiveConfig = async () => { builds++; return { ok: false }; };
    const candidate = () => ({ candidateSettings: { chainAdvanced: {} }, candidateNodes: [],
      candidateYaml: 'fixture', candidateRevision: m.selectionRevision, controllerPort: 22,
      mixedPort: 33, exitGroup: 'G', signature: 'next' });
    assert.equal(await m.hotReloadConfig(candidate(), true), false);
    assert.equal(m.hotReloadSupported, false);
    assert.equal(m.lastHotReloadRejectReason, 'unsupported');
    const diagnosticReason = m.lastHotReloadRejectReason;
    for (let i = 0; i < 5; i++) {
      assert.equal(await m.hotReloadConfig(candidate(), true), false);
      assert.equal(m.lastHotReloadRejectReason, diagnosticReason);
      await m.replenishDepletedChainedPool();
    }
    assert.equal(requests, 1, '405 must disable repeated PUT /configs requests');
    const oldVersion = m.appliedPoolVersion;
    m.appForeground = true;
    const replenished = await m.replenishDepletedChainedPool();
    assert.equal(replenished.replenished, false);
    assert.equal(builds, 0, 'unsupported background refill must return before rebuilding');
    assert.equal(m.appliedPoolVersion, oldVersion);
    assert.equal(m.snapshot.activeNode, 'A');
    assert.equal(m.snapshot.verifiedExitReady, true);
    assert.equal(warnings.some(message => String(message).includes('notCommitted')), false,
      'unsupported background retries must not spam notCommitted logs');
    assert.equal(warnings.some(message => /reason=\s*$/.test(String(message))), false);
    assert.equal(await m.hotReloadConfig(candidate(), false), false);
    assert.equal(m.lastHotReloadRejectReason, 'unsupported');
    m.stopNetworkWatcher();
    const m501 = await managerFixture();
    m501.filesDir = '/fixture';
    m501.snapshot.activeGroup = 'G';
    m501.snapshot.activeNode = 'A';
    m501.snapshot.controllerPort = 22;
    m501.snapshot.mixedPort = 33;
    m501.control = async () => ({ ok: false, body: 'not implemented', error: 'request failed', statusCode: 501 });
    m501.writeRoute = async () => 40;
    assert.equal(await m501.hotReloadConfig({ ...candidate(), candidateRevision: m501.selectionRevision }, true), false);
    assert.equal(m501.hotReloadSupported, false);
    assert.equal(m501.lastHotReloadRejectReason, 'unsupported');
    m501.stopNetworkWatcher();
  });

  await run('F-04 explicit pool change keeps verified restart fallback', async () => {
    const m = await managerFixture();
    m.hotReloadSupported = false;
    m.pendingPoolChanged = true;
    m.downloadedPoolVersion = 1;
    m.appliedPoolVersion = 0;
    m.state = ProxyRuntimeState.RUNNING;
    m.snapshot.state = ProxyRuntimeState.RUNNING;
    m.mode = ProxyMode.STANDARD;
    m.snapshot.networkTransitionPending = false;
    m.poolApplyRunning = false;
    m.isKernelLifecycleBusy = () => false;
    m.buildActiveConfig = async () => ({ ok: true, effectiveDigest: 'new', signature: 'changed' });
    let restarts = 0;
    m.restartIfRunning = async () => { restarts++; return true; };
    await m.applyPendingPoolChange();
    assert.equal(restarts, 1);
    assert.equal(m.appliedPoolVersion, 0, 'version is not advanced before verified restart');
    m.stopNetworkWatcher();
  });

  await run('F-05 only settled same-network DISABLE policy re-approves direct mode', async () => {
    const originalStop = MihomoCore.stopAsync;
    try {
      const cases = [
        { label: 'matching settled network', net: 1, ssid: 'home', online: true, settled: true, transition: false,
          policy: NetworkAutoAction.DISABLE_PROXY, approved: true },
        { label: 'offline', net: 0, ssid: '', online: false, settled: true, transition: false,
          policy: NetworkAutoAction.DISABLE_PROXY, approved: false },
        { label: 'unknown identity', net: 1, ssid: '', online: true, settled: true, transition: false,
          policy: NetworkAutoAction.DISABLE_PROXY, unknownHold: true, approved: false },
        { label: 'network changed during stop', net: 1, ssid: 'home', online: true, settled: true, transition: false,
          policy: NetworkAutoAction.DISABLE_PROXY, changedAfterObservation: true, approved: false },
        { label: 'unsettled', net: 1, ssid: 'home', online: true, settled: false, transition: true,
          policy: NetworkAutoAction.DISABLE_PROXY, approved: false },
        { label: 'policy flipped', net: 1, ssid: 'home', online: true, settled: true, transition: false,
          policy: NetworkAutoAction.ENABLE_STANDARD, approved: false }
      ];
      for (const item of cases) {
        setEnvironment({ netId: item.net, bearer: item.online ? 1 : 0, ssid: item.ssid });
        const m = await managerFixture();
        if (item.changedAfterObservation) { setEnvironment({ netId: 9, bearer: 1, ssid: 'other' }); }
        m.networkObservationSettled = item.settled;
        m.snapshot.networkTransitionPending = item.transition;
        m.settings = { saveEnabled: async () => {} };
        m.getAutomationConfig = async () => {
          const config = createDefaultAutomationConfig();
          config.enabled = true;
          config.defaultWifiAction = item.policy;
          config.offlineAction = item.policy;
          config.cellularAction = item.policy;
          if (item.unknownHold) {
            config.ssidRules = [{ enabled: true, pattern: 'expected', matchMode: 'exact', action: NetworkAutoAction.DISABLE_PROXY }];
          }
          return config;
        };
        MihomoCore.stopAsync = async () => ({ ok: true });
        m.removeWebProxy = async () => {};
        await m.disableInternal(false);
        assert.equal(m.snapshot.approvedDirectNetworkId === item.net && item.net > 0, item.approved, item.label);
        m.stopNetworkWatcher();
      }
    } finally {
      MihomoCore.stopAsync = originalStop;
    }
  });

  await run('F-07 candidate deadline reserves rollback and incumbent proof reopens gate', async () => {
    const m = await managerFixture();
    m.mode = ProxyMode.STANDARD;
    m.snapshot.activeGroup = 'G';
    m.snapshot.activeNode = 'incumbent';
    m.snapshot.verifiedExitReady = true;
    m.snapshot.mixedPort = 33;
    await WebEgressGate.initialize();
    m.subscribe(snapshot => {
      if (snapshot.verifiedExitReady) { WebEgressGate.open(true, 33, 0, 'fixture-route'); }
    });
    m.routeWriting = false;
    m.busy = true;
    const originalNow = Date.now;
    let now = 100000;
    Date.now = () => now;
    const routeCalls = [];
    m.writeRoute = async (group, leaf, generation, epoch, id, timeout, deadline) => {
      routeCalls.push({ leaf, remaining: deadline.remainingMs(), deadline });
      if (leaf === 'candidate') {
        assert.ok(routeCalls[0].remaining <= 5500 && routeCalls[0].remaining > 0,
          'candidate receives at most 7.5s minus reserved 2s');
        now += routeCalls[0].remaining + 20;
        return -1;
      }
      return 35;
    };
    try {
      const deadline = new HandoffProofDeadline(now, 7500, 7500);
      assert.equal(await m.selectVerifiedRoute('G', 'candidate', m.lifecycleGeneration,
        m.networkHandoffEpoch, 1, 2000, deadline, true), -1);
      assert.deepEqual(routeCalls.map(call => call.leaf), ['candidate', 'incumbent']);
      assert.ok(routeCalls[1].remaining > 0 && routeCalls[1].remaining <= 2000);
      assert.equal(m.snapshot.activeNode, 'incumbent');
      assert.equal(m.snapshot.verifiedExitReady, true);
      assert.equal(m.state, ProxyRuntimeState.RUNNING);
      assert.equal(WebEgressGate.isOpen(), true, 'verified incumbent publication reopens the ingress gate');

      m.snapshot.verifiedExitReady = true;
      m.state = ProxyRuntimeState.RUNNING;
      m.writeRoute = async () => -1;
      const dualDeadline = new HandoffProofDeadline(now, 7500, 7500);
      assert.equal(await m.selectVerifiedRoute('G', 'candidate', m.lifecycleGeneration,
        m.networkHandoffEpoch, 1, 2000, dualDeadline, true), -1);
      assert.equal(m.state, ProxyRuntimeState.ERROR);
      assert.equal(m.snapshot.verifiedExitReady, false);
      assert.equal(WebEgressGate.isOpen(), false);
    } finally {
      Date.now = originalNow;
      m.stopNetworkWatcher();
    }
  });

  await run('F-07 coordinator displays the manager failure message', async () => {
    const source = fs.readFileSync(path.join(root, 'app/AppCoordinator.ets'), 'utf8').replace(/\r/g, '');
    const method = source.match(/^  async runSmartAutoSelect\(\): Promise<void> \{[\s\S]*?^  \}/m);
    assert.ok(method, 'runSmartAutoSelect method is present');
    const js = ts.transpileModule('class Coordinator {\n' + method[0] + '\n}', {
      compilerOptions: { target: ts.ScriptTarget.ES2021 }
    }).outputText;
    const Coordinator = new Function('ProxyRuntimeState', js + '\nreturn Coordinator;')(ProxyRuntimeState);
    const shown = [];
    const c = Object.assign(new Coordinator(), {
      screeningActive: false,
      screeningDraining: false,
      batchTesting: false,
      autoSelecting: false,
      proxySnapshot: { state: ProxyRuntimeState.RUNNING },
      proxyManager: { isAutoSelecting: () => false, runAutoSelect: async () => false,
        getLastAutoSelectFailure: () => ({ code: 'no_candidates', message: '没有可验证的代理线路' }) },
      cancelDirectPrewarm() {},
      shouldStartDirectPrewarm: () => false,
      refreshProxyData() {},
      publish() {},
      toast: message => shown.push(message),
      pageVisible: false,
      disposed: false
    });
    await c.runSmartAutoSelect();
    assert.deepEqual(shown, ['没有可验证的代理线路']);
  });
  global.setTimeout = originalTimeout;
  global.clearTimeout = originalClear;
  process.exit(0);
})().catch(error => {
  global.setTimeout = originalTimeout;
  global.clearTimeout = originalClear;
  console.error(error.stack || error);
  process.exit(1);
});
