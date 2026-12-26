'use strict';
// Wave B1 regression coverage: remaining Agent-6 simulated P0/P1 proxy fixes.
// Runs the real ArkTS modules against deterministic fixtures plus source
// contract assertions for wiring that is only exercised through live boot.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');

const harnessFile = path.join(__dirname, 'test-network-handoff.cjs');
const harnessSource = fs.readFileSync(harnessFile, 'utf8');
const boundary = harnessSource.indexOf('(async () => {');
assert.ok(boundary >= 0, 'network handoff fixture boundary is missing');
const harness = new Module(harnessFile, module);
harness.filename = harnessFile;
harness.paths = Module._nodeModulePaths(__dirname);
harness._compile(harnessSource.slice(0, boundary) +
  '\nmodule.exports = { root, ProxyManagerImpl, ProxyRuntimeState, ProxyMode, NetworkWatcher, WebEgressGate, '
  + 'managerFixture, log, timers };', harnessFile);
const { root, ProxyManagerImpl, ProxyRuntimeState, ProxyMode, NetworkWatcher, WebEgressGate,
  managerFixture, log } = harness.exports;

const {
  DEFAULT_CONCURRENCY, PROBE_URL, ScreeningPipeline
} = require(path.join(root, 'proxy/filter/ScreeningPipeline.ets'));
const { defaultFilterConfig } = require(path.join(root, 'proxy/filter/FilterEngine.ets'));

const managerSource = fs.readFileSync(path.join(root, 'proxy/core/ProxyManager.ets'), 'utf8').replace(/\r/g, '');
const screeningSource = fs.readFileSync(path.join(root, 'proxy/filter/ScreeningPipeline.ets'), 'utf8').replace(/\r/g, '');
const watcherSource = fs.readFileSync(path.join(root, 'proxy/core/NetworkWatcher.ets'), 'utf8').replace(/\r/g, '');

let passed = 0;
async function test(name, body) {
  NetworkWatcher.stop();
  await body();
  passed++;
  console.log('PASS ' + name);
}

function fakeSubscriptions(version, ids, nodes, updatedAt) {
  return {
    getPoolCacheStats: () => ({ generation: version }),
    getActiveId: () => ids[0] || '',
    getEnabledSubscriptionIds: () => ids.slice(),
    list: () => ids.map((id, index) => ({
      id: id, name: 'Airport ' + index, updatedAt: updatedAt + index,
      nodeCount: nodes.length, enabled: true
    })),
    getEnabledLoadedNodes: () => nodes.slice(),
    getActiveLoadedNodes: () => nodes.slice()
  };
}

function settingsSnapshot(filter) {
  return {
    mode: ProxyMode.CHAINED,
    enabled: false,
    chainAdvanced: {
      enabled: false, transitMode: 'auto', pinnedTransitNode: '',
      landing: {
        enabled: false, name: '', protocol: 'vless', server: '', port: 443, username: '',
        passwordEncrypted: '', uuidOrSecretEncrypted: '', sni: '', skipCertVerify: false
      },
      probeTransitSeparately: true, consecutiveFailThreshold: 3, switchCooldownSeconds: 60,
      fallbackPoolSize: 12, maxSlotsPerSharedHost: 2, strictProtocolGate: true,
      rejectOverseasQuic: true, bypassAirportDomains: true
    },
    nodeFilter: filter,
    automation: {},
    groupSelections: [],
    pendingPreferredNode: '',
    refreshAfterSwitch: false,
    autoSelectOnStart: false,
    mixedPort: 7890,
    controllerPort: 9090,
    autoProbeIntervalSec: 20,
    autoSwitchCooldownSec: 60,
    autoSwitchEnabled: false,
    autoSwitchGainMs: 0
  };
}

function scanNode(name) {
  return {
    name: name, type: 'vless', server: '203.0.113.10', port: 443,
    lines: ['  - name: ' + name + '\n    type: vless\n    server: 203.0.113.10\n    port: 443'],
    airport: 'fixture', regionCode: '', regionLabel: '', regionTier: 0,
    isNativeTag: false, delayMs: 0, alive: false
  };
}

async function manualFixture(mode) {
  const m = await managerFixture();
  m.mode = ProxyMode.STANDARD;
  m.snapshot.mode = ProxyMode.STANDARD;
  m.state = ProxyRuntimeState.RUNNING;
  m.snapshot.state = ProxyRuntimeState.RUNNING;
  m.appForeground = true;
  m.poolTasksStopped = false;
  m.snapshot.networkTransitionPending = false;
  m.getCurrentNetwork = () => ({ networkKey: 'wifi:fixture' });
  if (mode !== undefined) { m.mode = mode; m.snapshot.mode = mode; }
  return m;
}

(async () => {
  // --- Fix 1: STANDARD manual switch gets a dedicated rollback budget ---
  await test('STANDARD manual switch rolls back to incumbent and never strands RUNNING unverified', async () => {
    const m = await managerFixture();
    m.mode = ProxyMode.STANDARD;
    m.snapshot.mode = ProxyMode.STANDARD;
    m.snapshot.activeGroup = 'G';
    m.snapshot.activeNode = 'incumbent';
    m.snapshot.verifiedExitReady = true;
    m.snapshot.mixedPort = 33;
    await WebEgressGate.initialize();
    m.subscribe(snapshot => {
      if (snapshot.verifiedExitReady) { WebEgressGate.open(true, 33, 0, 'fixture-route'); }
    });
    const originalNow = Date.now;
    let now = 200000;
    Date.now = () => now;
    const calls = [];
    try {
      m.writeRoute = async (group, leaf, generation, epoch, id, timeout, deadline) => {
        calls.push({ leaf: leaf, remaining: deadline.remainingMs() });
        if (leaf === 'candidate') {
          // Consume the whole candidate window; the separate rollback must
          // still receive its own fresh budget.
          now += deadline.remainingMs() + 50;
          return -1;
        }
        return 35;
      };
      assert.equal(await m.selectVerifiedRoute('G', 'candidate', m.lifecycleGeneration,
        m.networkHandoffEpoch, 1, 2000), -1);
      assert.deepEqual(calls.map(call => call.leaf), ['candidate', 'incumbent']);
      assert.ok(calls[1].remaining > 0, 'STANDARD rollback owns a fresh non-expired budget');
      assert.equal(m.snapshot.verifiedExitReady, true, 're-verified incumbent restores verifiedExitReady');
      assert.equal(m.snapshot.activeNode, 'incumbent');
      assert.equal(m.state, ProxyRuntimeState.RUNNING);

      m.snapshot.verifiedExitReady = true;
      m.state = ProxyRuntimeState.RUNNING;
      m.writeRoute = async () => -1;
      assert.equal(await m.selectVerifiedRoute('G', 'candidate', m.lifecycleGeneration,
        m.networkHandoffEpoch, 1, 2000), -1);
      assert.equal(m.state, ProxyRuntimeState.ERROR,
        'failed incumbent rollback transitions explicitly to recoverable ERROR');
      assert.equal(m.snapshot.verifiedExitReady, false);
      assert.equal(WebEgressGate.isOpen(), false);
    } finally {
      Date.now = originalNow;
      m.stopNetworkWatcher();
    }
    assert.match(managerSource, /const standardManualRollback: boolean = approved && this\.mode === ProxyMode\.STANDARD &&/);
    assert.match(managerSource, /const separateRollback: boolean = approved &&\s*\(this\.mode === ProxyMode\.CHAINED \|\| standardManualRollback\);/);
    assert.match(managerSource, /proxyDeadline|代理出口验证失败，请重试/);
  });

  // --- Fix 2: manual batch speedtest never hangs after cancellation/preemption ---
  await test('manual batch round closes on preemption and releases all waiters immediately', async () => {
    const m = await manualFixture();
    try {
      m.getProbeTargets = async () => ['A'];
      let deferredScan = null;
      m.probeScheduler = {
        cancelBackgroundReserves() {},
        runRound(names, options) {
          deferredScan = Promise.resolve([]);
          return deferredScan;
        },
        wasBusyRoundDeferred(scan) { return scan === deferredScan; },
        cancelRoundOwner() {},
        cancelPriority() {}
      };
      const plan = await m.prepareManualProbeScan(() => false, new Set());
      assert.deepEqual(plan.remaining, ['A']);
      const first = plan.measure('A');
      const second = plan.measure('A');
      assert.equal(await first, -1, 'preempted round flushes waiting resolver');
      assert.equal(await second, -1, 'measure after round close resolves without hanging');
      assert.equal(await plan.measure('A'), -1, 'subsequent measures resolve immediately');
      plan.finish();
    } finally {
      m.stopNetworkWatcher();
    }
  });

  await test('manual batch stop marks the round closed and flushes pending resolvers', async () => {
    const m = await manualFixture();
    try {
      m.getProbeTargets = async () => ['A'];
      const never = new Promise(() => {});
      m.probeScheduler = {
        cancelBackgroundReserves() {},
        runRound() { return never; },
        wasBusyRoundDeferred() { return false; },
        cancelRoundOwner() {},
        cancelPriority() {}
      };
      const pending = new Set();
      const plan = await m.prepareManualProbeScan(() => false, pending);
      const waiting = plan.measure('A');
      assert.equal(pending.size, 1, 'scan owner is cancellable while pending');
      for (const cancel of pending) { cancel(); }
      assert.equal(await waiting, -2, 'stopped round releases waiter with offline sentinel');
      assert.equal(await plan.measure('A'), -2, 'measure after stop returns immediately');
      plan.finish();
    } finally {
      m.stopNetworkWatcher();
    }
    assert.match(managerSource, /let roundClosed: boolean = false;/);
    assert.match(managerSource, /let terminalReason: string = '';/);
    assert.match(managerSource, /const cancelScan = \(\): void => \{[\s\S]{0,120}closeRound\('stopped'\);/);
    assert.match(managerSource, /open = false;\s*closeRound\('finished'\);/);
  });

  await test('handoff rebuilds warm hints without promoting cached or failed samples to live nodes', async () => {
    const m = await manualFixture();
    try {
      m.getLoadedNodes = () => ['exact', 'hint', 'dead'].map(scanNode);
      m.recordMeasuredDelay('exact', 120);
      m.recordMeasuredDelay('dead', -1);
      m.crossNetworkHintDelays.set('hint', 82);
      const hints = m.orderingHintDelays();
      assert.equal(hints.get('hint'), 82, 'ordering hint is available to Wave-1 ordering');
      assert.equal(hints.get('exact'), 120, 'exact live samples win/remain present');
      assert.equal(m.measuredDelays.has('hint'), false, 'hint never leaks into live measuredDelays');
      m.recordMeasuredDelay('hint', 52);
      assert.equal(m.measuredDelays.get('hint'), 52);
      assert.equal(m.crossNetworkHintDelays.has('hint'), false, 'fresh sample clears the stale hint');
      m.crossNetworkHintDelays.set('hint2', 99);
      assert.equal(m.getLiveAliveNodeCount(), 2);
      m.beginNetworkChange(true);
      assert.deepEqual(m.crossNetworkHintDelays, new Map([['exact', 120], ['hint', 52]]));
      assert.equal(m.orderingHintDelays().has('hint2'), false, 'obsolete hint cannot cross another handoff');
      assert.equal(m.measuredDelays.get('dead'), 0, 'confirmed failure remains visible, not a warm hint');
      assert.deepEqual(m.warmNetworkDelayNames, new Set(['exact', 'hint']));
      assert.equal(m.freshDelayEpochs.size, 0);
      assert.equal(m.getLiveAliveNodeCount(), 0);
      assert.equal(m.snapshot.verifiedExitReady, false);
      m.getCurrentNetwork = () => ({ networkKey: 'cellular:new' });
      m.recordMeasuredDelay('hint', 64);
      assert.equal(m.freshDelayEpochs.get('hint'), m.networkHandoffEpoch);
      assert.equal(m.crossNetworkHintDelays.has('hint'), false);
      assert.equal(m.getLiveAliveNodeCount(), 1);
      assert.equal(m.snapshot.verifiedExitReady, false, 'a live sample is not an exit proof');
    } finally {
      m.stopNetworkWatcher();
    }
    assert.match(managerSource, /private readonly crossNetworkHintDelays: Map<string, number> = new Map<string, number>\(\);/);
    assert.match(managerSource, /pool cache restored candidates=/);
  });

  // --- Fix 4: A1 validation wait wiring + network-scoped manual progress ---
  await test('cross-bearer cellular validation wait is bounded, cached and abortable', async () => {
    const m = await managerFixture();
    const originals = {
      currentNetId: NetworkWatcher.currentNetId,
      query: NetworkWatcher.queryCurrentEnvironment,
      wait: NetworkWatcher.waitForDefaultNetworkValidation
    };
    try {
      m.lifecycleGeneration = 7;
      m.networkHandoffEpoch = 3;
      m.poolTasksStopped = false;
      m.snapshot.networkTransitionPending = true;
      m.rememberedVerifiedNetworkKey = 'wifi:old';
      let currentNet = 8;
      let env = { online: true, transport: 'cellular', networkKey: 'cellular:new' };
      const waits = [];
      let abortCheck = null;
      NetworkWatcher.currentNetId = () => currentNet;
      NetworkWatcher.queryCurrentEnvironment = () => env;
      NetworkWatcher.waitForDefaultNetworkValidation = async (timeoutMs, shouldAbort) => {
        waits.push(timeoutMs);
        abortCheck = shouldAbort;
        return true;
      };
      assert.equal(await m.waitForCrossBearerCellularValidation(7, 3, 8), true);
      assert.equal(waits.length, 1);
      assert.equal(waits[0], 500, 'cross-bearer validation uses a 500ms override');
      assert.equal(abortCheck(), false, 'abort closure follows lifecycle generation');
      m.lifecycleGeneration = 8;
      assert.equal(abortCheck(), true);
      m.lifecycleGeneration = 7;
      assert.equal(await m.waitForCrossBearerCellularValidation(7, 3, 8), true);
      assert.equal(waits.length, 1, 'same epoch/generation/key reuses the validation result');
      m.rememberedVerifiedNetworkKey = 'cellular:new';
      m.networkHandoffEpoch = 4;
      assert.equal(await m.waitForCrossBearerCellularValidation(7, 4, 8), false,
        'already-same-network cellular handoff does not wait');
      assert.equal(waits.length, 1);
      m.rememberedVerifiedNetworkKey = 'wifi:old';
      env = { online: true, transport: 'wifi', networkKey: 'wifi:new' };
      m.networkHandoffEpoch = 5;
      assert.equal(await m.waitForCrossBearerCellularValidation(7, 5, 8), false,
        'Wi-Fi handoff does not wait');
      assert.equal(waits.length, 1);
      const pending = [];
      NetworkWatcher.waitForDefaultNetworkValidation = timeout => {
        assert.equal(timeout, 500);
        return new Promise(resolve => pending.push(resolve));
      };
      env = { online: true, transport: 'cellular', networkKey: 'cellular:new' };
      m.networkHandoffEpoch = 6;
      const old = m.waitForCrossBearerCellularValidation(7, 6, 8);
      const duplicate = m.waitForCrossBearerCellularValidation(7, 6, 8);
      assert.equal(pending.length, 1, 'same-epoch requests share an in-flight wait');
      m.networkHandoffEpoch = 7;
      const latest = m.waitForCrossBearerCellularValidation(7, 7, 8);
      assert.equal(pending.length, 2);
      pending[1](false);
      assert.equal(await latest, false);
      pending[0](true);
      assert.deepEqual(await Promise.all([old, duplicate]), [true, true]);
      assert.equal(await m.waitForCrossBearerCellularValidation(7, 7, 8), false,
        'late success cannot replace the new epoch failure');
      assert.equal(pending.length, 2);
    } finally {
      NetworkWatcher.currentNetId = originals.currentNetId;
      NetworkWatcher.queryCurrentEnvironment = originals.query;
      NetworkWatcher.waitForDefaultNetworkValidation = originals.wait;
      m.stopNetworkWatcher();
    }
    assert.match(managerSource,
      /NetworkWatcher\.waitForDefaultNetworkValidation\(500, \(\) => generation !== this\.lifecycleGeneration\)/);
    assert.match(managerSource,
      /await this\.waitForCrossBearerCellularValidation\(generation, networkEpochAtStart, bootNetId\);/);
    assert.match(managerSource,
      /await this\.waitForCrossBearerCellularValidation\(generation, epoch, netId\);/);
  });

  await test('manual probe progress is keyed by the current networkKey', async () => {
    const m = await manualFixture();
    try {
      m.getProbeTargets = async () => ['A', 'B'];
      m.probeDelay = async () => 50;
      m.recordMeasuredDelay = () => {};
      if (m.stickyHealth && typeof m.stickyHealth.recordProbe === 'function') {
        m.stickyHealth.recordProbe = () => {};
      }
      m.persistStickyState = () => {};
      m.persistValidatedPool = () => {};
      m.probeScheduler = {
        cancelBackgroundReserves() {},
        runRound(names, options) {
          return Promise.resolve().then(async () => {
            const name = names[0];
            const delay = await options.probe(name, options.url, 1000, new Set());
            const rows = [{ name: name, delay: delay }];
            options.publish(rows);
            return rows;
          });
        },
        wasBusyRoundDeferred() { return false; },
        cancelRoundOwner() {},
        cancelPriority() {}
      };
      let networkKey = 'wifi:fixture';
      m.getCurrentNetwork = () => ({ networkKey: networkKey });
      const plan = await m.prepareManualProbeScan(() => false, new Set());
      assert.equal(await plan.measure('A'), 50);
      plan.finish();
      const wifiSummary = m.manualProbeResumeText();
      assert.notEqual(wifiSummary, '', 'Wi-Fi progress is visible on Wi-Fi');
      networkKey = 'cellular:fixture';
      assert.equal(m.manualProbeResumeText(), '',
        'Wi-Fi progress must not be reused on Cellular');
    } finally {
      m.stopNetworkWatcher();
    }
    assert.match(managerSource,
      /this\.manualProgress\.summary\(this\.manualProbeSource\(this\.poolViewMode\(\)\),\s*this\.getCurrentNetwork\(\)\.networkKey\)/);
    assert.match(managerSource, /resume\(source, ids, targets\.length, networkKey\)/);
    assert.match(managerSource, /record\(source, targets\.length, key, result, networkKey\)/);
  });

  // --- Fix 5: standby key includes subscription and filter digests ---
  await test('standby settings key invalidates on subscription/filter changes while IDLE', async () => {
    const m = await managerFixture();
    try {
      const filter = defaultFilterConfig();
      const node = { name: 'Node A', type: 'vless', server: '203.0.113.1', port: 443 };
      let rawFilter = '{"enableMultiVerify":false}';
      m.listenerPrefs = { getString: () => rawFilter };
      m.subs = fakeSubscriptions(1, ['s1'], [node], 1000);
      const snap = settingsSnapshot(filter);
      const base = m.standbyConfigSettingsKey(snap);
      assert.equal(m.standbyConfigSettingsKey(settingsSnapshot(Object.assign({}, filter))), base,
        'stable settings produce the same key');

      m.subs = fakeSubscriptions(2, ['s1'], [node], 1000);
      const versionChanged = m.standbyConfigSettingsKey(snap);
      assert.notEqual(versionChanged, base, 'subscription pool version invalidates standby');

      m.subs = fakeSubscriptions(2, ['s1', 's2'], [node], 1000);
      const membershipChanged = m.standbyConfigSettingsKey(snap);
      assert.notEqual(membershipChanged, versionChanged, 'enabled subscription set invalidates standby');

      m.subs = fakeSubscriptions(2, ['s1', 's2'], [node, { name: 'Node B', type: 'trojan', server: '203.0.113.2', port: 443 }], 1000);
      const nodesChanged = m.standbyConfigSettingsKey(snap);
      assert.notEqual(nodesChanged, membershipChanged, 'loaded node membership invalidates standby');

      rawFilter = '{"enableMultiVerify":true}';
      const persistedFilterChanged = m.standbyConfigSettingsKey(snap);
      assert.notEqual(persistedFilterChanged, nodesChanged, 'persisted filter JSON invalidates standby');

      rawFilter = '{"enableMultiVerify":false}';
      assert.equal(m.standbyConfigSettingsKey(snap), nodesChanged, 'restoring filter JSON restores key');
      const changedFilter = Object.assign({}, filter, { enableMultiVerify: true });
      const snapshotFilterChanged = m.standbyConfigSettingsKey(settingsSnapshot(changedFilter));
      assert.notEqual(snapshotFilterChanged, nodesChanged, 'in-memory nodeFilter change invalidates standby');
    } finally {
      m.stopNetworkWatcher();
    }
    assert.match(managerSource, /private standbyFilterDigest\(snap: ProxySettingsSnapshot\): string/);
    assert.match(managerSource, /private standbySubscriptionDigest\(\): string/);
    assert.match(managerSource, /selections, snap\.mixedPort, snap\.controllerPort, filterDigest, subscriptionDigest\]\);/);
  });

  // --- Fix 6: ScreeningPipeline keeps fallback-only nodes in multi-verify ---
  await test('ScreeningPipeline multi-verify reuses the fallback URL that passed Phase 1', async () => {
    const fallbackUrl = 'https://fallback.test/generate_204';
    const config = Object.assign({}, defaultFilterConfig(), { enableMultiVerify: true });
    const calls = [];
    const pipeline = new ScreeningPipeline(config, async (name, url) => {
      calls.push(url);
      return url === fallbackUrl ? 42 : -1;
    }, undefined, undefined, undefined, undefined, 5, DEFAULT_CONCURRENCY, fallbackUrl);
    const report = await pipeline.run([scanNode('Node A')], []);
    assert.equal(report.evaluated.length, 1,
      'fallback-only node must survive multi-verify instead of being eliminated');
    assert.equal(report.evaluated[0].node.name, 'Node A');
    assert.equal(calls[0], PROBE_URL, 'Phase 1 still probes the primary URL first');
    assert.ok(calls.slice(1).every(url => url === fallbackUrl),
      'remaining Phase 1 retry and all Phase 2 samples use the successful fallback URL');
    assert.equal(calls.length, 5, 'one primary + fallback + three fallback verification samples');
  });

  await test('ScreeningPipeline multi-verify keeps primary-URL preference when Phase 1 primary passed', async () => {
    const fallbackUrl = 'https://fallback.test/generate_204';
    const config = Object.assign({}, defaultFilterConfig(), { enableMultiVerify: true });
    const calls = [];
    const pipeline = new ScreeningPipeline(config, async (name, url) => {
      calls.push(url);
      return url === PROBE_URL ? 31 : -1;
    }, undefined, undefined, undefined, undefined, 5, DEFAULT_CONCURRENCY, fallbackUrl);
    const report = await pipeline.run([scanNode('Node B')], []);
    assert.equal(report.evaluated.length, 1);
    assert.deepEqual(calls, [PROBE_URL, PROBE_URL, PROBE_URL, PROBE_URL],
      'primary-passing node verifies on primary URL without paying fallback retries');
    assert.match(screeningSource,
      /return this\.sampleDelay\(nodeName, this\.fallbackProbeUrl, FALLBACK_PROBE_TIMEOUT_MS\);/);
    assert.match(screeningSource,
      /this\.probeWithFallback\(node\.name, this\.probeSuccessUrls\.get\(node\.name\)\)/);
  });

  // --- Fix 7: NetworkWatcher NetCap enum read avoids class-as-object warning ---
  await test('NetworkWatcher reads NetCap enum members without binding the class object', async () => {
    assert.doesNotMatch(watcherSource, /const netCapObject: Object/);
    assert.match(watcherSource, /connection\.NetCap\.NET_CAPABILITY_VALIDATED as number \| undefined/);
    assert.match(watcherSource, /connection\.NetCap\.NET_CAPABILITY_CHECKING_CONNECTIVITY as number \| undefined/);
  });

  console.log(`RESULT passed=${passed} failed=0`);
})().catch((err) => {
  console.error(err);
  process.exitCode = 1;
});
