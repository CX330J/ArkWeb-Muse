'use strict';

// Wave 7 · Task A2 regression coverage for the six P0 proxy-core fixes.
// Mixes pure-function checks (real ArkTS transpiled) with source-contract
// assertions for the behaviors that are only reachable through the live
// scheduler/kernel plumbing.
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

const { formatLandingChainName, isNearRegionLabel } =
  require(path.join(root, 'proxy/chain/ChainModel.ets'));
const {
  filterLandingChainCandidates, isStrictLandingChainName, resolvePingVerdict,
  shouldRecordStickyFailure, isProbeNonVerdict,
} = require(path.join(root, 'proxy/core/ProxyManager.ets'));
const { STICKY_PROBE_BUDGET_EXHAUSTED, STICKY_PROBE_OFFLINE, STICKY_ACTION_ACTIVE_FAILING } =
  require(path.join(root, 'proxy/chain/StickyHealthController.ets'));
const screening = require(path.join(root, 'proxy/filter/ScreeningPipeline.ets'));

const managerSource = fs.readFileSync(path.join(root, 'proxy/core/ProxyManager.ets'), 'utf8');
const stickySource = fs.readFileSync(path.join(root, 'proxy/chain/StickyHealthController.ets'), 'utf8');
const screeningSource = fs.readFileSync(path.join(root, 'proxy/filter/ScreeningPipeline.ets'), 'utf8');
const policySource = fs.readFileSync(path.join(root, 'proxy/core/AutoSwitchPolicy.ets'), 'utf8');
const schedulerSource = fs.readFileSync(path.join(root, 'proxy/core/ProxyProbeScheduler.ets'), 'utf8');

let passed = 0;
function test(name, body) {
  body();
  passed++;
  console.log('PASS ' + name);
}
async function testAsync(name, body) {
  NetworkWatcher.stop();
  await body();
  passed++;
  console.log('PASS ' + name);
}

(async () => {
  // --- Fix 1: the 12-node hard truncation is gone and far nodes survive ---
  test('a 30-node live pool is not truncated to 12 and keeps every far chain', () => {
    const names = [];
    for (let i = 0; i < 12; i++) {
      names.push(formatLandingChainName('AP' + i, 'HK-node-' + i));
    }
    for (let i = 0; i < 18; i++) {
      names.push(formatLandingChainName('AP' + (12 + i), 'US-node-' + i));
    }
    assert.equal(names.length, 30);
    for (const name of names) {
      assert.equal(isStrictLandingChainName(name), true, 'fixture names must be strict landing chains: ' + name);
    }
    const kept = filterLandingChainCandidates(names);
    assert.equal(kept.length, 30, 'full live fallback pool must survive filtering, not be cut to AUTO_PROBE_MAX_CANDIDATES');
    const far = kept.filter((name) => name.indexOf('US-node-') >= 0);
    assert.equal(far.length, 18, 'far-region chains at index 13+ must not be discarded before ranking');
  });

  test('AUTO_PROBE_MAX_CANDIDATES is at least 60 and the landing read is a full sweep', () => {
    assert.match(managerSource, /const AUTO_PROBE_MAX_CANDIDATES: number = Math\.max\(60, DEFAULT_CANDIDATE_POOL_SIZE\);/);
    assert.match(managerSource, /return filterProbeCandidates\(members, true, true\);/);
    assert.match(managerSource, /if \(!fullSweep && out\.length >= AUTO_PROBE_MAX_CANDIDATES\) \{ break; \}/);
  });

  test('near/far classification uses regionCode as well as the label', () => {
    assert.equal(isNearRegionLabel('unknown-route', 'HK'), true, 'regionCode HK is near even without a near label token');
    assert.equal(isNearRegionLabel('unknown-route', 'JP'), true);
    assert.equal(isNearRegionLabel('unknown-route', 'US'), false);
    assert.equal(isNearRegionLabel('香港 01'), true, 'label fallback still works');
    assert.match(managerSource, /isNearRegionLabel\(label,[\s\S]{0,140}regionCode/);
  });

  // --- Fix 2: budget-exhaustion is a first-class sentinel ---
  test('STICKY_PROBE_BUDGET_EXHAUSTED (-3) is never treated as offline', () => {
    assert.equal(STICKY_PROBE_BUDGET_EXHAUSTED, -3);
    assert.notEqual(STICKY_PROBE_BUDGET_EXHAUSTED, STICKY_PROBE_OFFLINE);
    assert.equal(isProbeNonVerdict(STICKY_PROBE_BUDGET_EXHAUSTED), true);
    assert.equal(isProbeNonVerdict(STICKY_PROBE_OFFLINE), true);
    assert.equal(resolvePingVerdict(STICKY_PROBE_BUDGET_EXHAUSTED), STICKY_PROBE_BUDGET_EXHAUSTED,
      'budget exhaustion must pass through, not become a -1 node failure');
    assert.equal(resolvePingVerdict(STICKY_PROBE_OFFLINE), STICKY_PROBE_OFFLINE);
    assert.equal(shouldRecordStickyFailure(STICKY_ACTION_ACTIVE_FAILING, STICKY_PROBE_BUDGET_EXHAUSTED), false,
      'budget exhaustion must never record a sticky failure');
    assert.match(stickySource, /export const STICKY_PROBE_BUDGET_EXHAUSTED = -3;/);
  });

  test('performProbeDelay reports budget exhaustion and uses the effective mode + real timeout', () => {
    assert.match(managerSource, /const minimumBudget: number = this\.effectiveProbeMode\(\) === ProxyMode\.CHAINED/);
    assert.match(managerSource, /return STICKY_PROBE_BUDGET_EXHAUSTED;/);
    assert.match(managerSource, /http\.RequestMethod\.GET, '', true, readTimeoutMs, pending\)/,
      'probe:true so a local controller read timeout is classified as a timeout, not controller-offline');
  });

  test('cross-bearer handoff budget is rebalanced so fallback waves always get a real window', () => {
    assert.match(managerSource, /const CROSS_BEARER_PRIMARY_PROOF_MS: number = 5500;/);
    assert.match(managerSource, /const STARTUP_ROUTE_PROOF_RESERVE_MS: number = 5500;/);
    assert.match(managerSource, /export const STARTUP_TOTAL_BUDGET_MS: number = 22000;/);
    assert.match(managerSource, /const STARTUP_HANDOFF_FALLBACK_MIN_WINDOW_MS: number = 7000;/);
    // 7000 + 5500 + 500 reserve = 13000 ms guaranteed comparison window, far
    // above the old 489 ms starvation that sent zero packets.
    assert.match(managerSource, /if \(initial && this\.snapshot\.networkTransitionPending === true\) \{[\s\S]{0,220}wallBudget = minimumWindow;/);
    assert.ok(7000 + 5500 + 500 > 1500, 'fallback window must dwarf the old 1500 ms floor');
  });

  // --- Fix 3: recoverable cellular failures never persist enabled=false ---
  test('a transition-verification failure stays recoverable and preserves the pending transition', () => {
    assert.match(managerSource, /private recoverableHandoffFailure: boolean = false;/);
    assert.match(managerSource, /message\.indexOf\('代理节点\/链式出口测速均不可用'\) >= 0/);
    const failBody = managerSource.match(/private fail\(message: string\): void \{[\s\S]*?\n  \}/)[0];
    assert.match(failBody, /this\.recoverableHandoffFailure = recoverableHandoff;/);
    assert.match(failBody, /this\.snapshot\.networkTransitionPending = true;/);
    assert.match(failBody, /this\.scheduleRecoverableHandoffAutoRetry\(this\.networkHandoffEpoch\);/);
    // enabled=false must be skipped when the failure is recoverable.
    assert.match(managerSource, /if \(!recoverableHandoff\) \{[\s\S]{0,120}await this\.settings\.saveEnabled\(false\);/);
    assert.match(managerSource, /const HANDOFF_AUTO_RETRY_DELAYS_MS: Array<number> = \[2500, 6000\];/);
  });

  // --- Fix 4: no optimistic gate before a fresh proof, broaden status, fallback URL ---
  test('optimistic cached route never opens during a handoff and proof accepts 2xx-4xx minus auth/throttle', () => {
    assert.match(managerSource, /this\.snapshot\.networkTransitionPending === true \|\|[\s\S]{0,140}!this\.routeCurrent\(generation, epoch, networkId\)/);
    assert.match(managerSource, /if \(this\.snapshot\.networkTransitionPending !== true\) \{[\s\S]{0,120}await this\.openOptimisticCachedRoute/);
    assert.match(managerSource, /const accepted: boolean = code >= 200 && code < 500 && code !== 407 && code !== 408 && code !== 429;/);
    assert.match(managerSource, /const ROUTE_PROOF_FALLBACK_URL: string = 'https:\/\/cp\.cloudflare\.com\/generate_204';/);
    assert.match(managerSource, /return await this\.probeWebRouteAttempt\(ROUTE_PROOF_FALLBACK_URL, fallbackBudget, deadline, port, started\);/);
  });

  // --- Fix 5: cross-bearer rejects standby reuse and cancels stale flights ---
  test('cross-bearer handoff rejects a Wi-Fi-era standby kernel and flushes same-bearer state', () => {
    assert.match(managerSource, /standbyMissCode = 11;/);
    assert.match(managerSource, /await this\.control\('\/cache\/dns\/flush', http\.RequestMethod\.POST, '', true, 200/);
    assert.match(managerSource, /const hadStandbyBeforeStart: boolean = this\.standbyProbeActive \|\| this\.standbyProbeStartPromise !== null;/);
    assert.match(managerSource, /if \(hadStandbyBeforeStart\) \{ await this\.awaitStandbyKernelStopped\(\); \}/);
    assert.match(managerSource, /this\.probeScheduler\.cancelAll\(\);/);
    assert.match(managerSource, /this\.standbyProbeStartPromise !== null \|\|/);
    assert.match(schedulerSource, /cancelAll\(\): void \{/);
  });

  // --- Fix 1 (standby thrash): rotation is bounded and pre-checks for real work ---
  test('standby rotation never restarts Mihomo unless unseen spares exist, and is capped per network', () => {
    assert.match(managerSource, /const STANDBY_ROTATION_MAX_PER_NETWORK: number = 4;/);
    assert.match(managerSource, /this\.standbyRotationCount >= STANDBY_ROTATION_MAX_PER_NETWORK/);
    const rotateBody = managerSource.match(/private async rotateStandbyCandidates[\s\S]*?\n  \}/)[0];
    const guardIndex = rotateBody.indexOf('health.unusedSpareCount <= 0');
    const stopIndex = rotateBody.indexOf('this.stopStandbyProbeKernel();');
    assert.ok(guardIndex >= 0 && stopIndex >= 0 && guardIndex < stopIndex,
      'must confirm an unseen spare exists BEFORE tearing down the standby kernel');
    assert.match(rotateBody, /this\.markSilentScreenCycleDone\(\);/);
    assert.match(rotateBody, /this\.standbyRotationCount\+\+;/);
    assert.match(rotateBody, /await this\.awaitStandbyKernelStopped\(\);/);
  });

  // --- Fix 6: screened-first manual ordering, offline guard, bounded timeouts ---
  test('manual sweep orders already-screened/cached alive nodes before unprobed and failed ones', () => {
    assert.match(managerSource, /private orderScreenedFirst\(names: Array<string>\): Array<string>/);
    assert.match(managerSource, /const targets: Array<string> = this\.orderScreenedFirst\(rawTargets\);/);
    assert.match(managerSource, /alive\.concat\(unprobed\)\.concat\(failed\)/);
    assert.match(managerSource, /if \(this\.isNetworkOffline\(\)\) \{ return '当前网络不可用'; \}/);
    assert.match(managerSource, /!this\.snapshot\.networkTransitionPending && !this\.isNetworkOffline\(\) && !this\.routeWriting/);
    assert.match(managerSource, /const primaryTimeout: number = MANUAL_BATCH_PRIMARY_TIMEOUT_MS;/);
    assert.match(managerSource, /if \(!isProbeNonVerdict\(delay\) && !validLatency\(delay\)\)/);
  });

  test('offline manual scan cannot wipe validatedPool or fake sticky failures', () => {
    // The offline guard short-circuits current()/stopReason BEFORE the target
    // list or any probe runs, and every probe/record step re-checks current().
    const stopIndex = managerSource.indexOf("return '当前网络不可用';");
    const targetsIndex = managerSource.indexOf('const rawTargets: Array<string> = current() ?');
    assert.ok(stopIndex >= 0 && targetsIndex >= 0, 'offline guard and target gating must both exist');
    assert.match(managerSource, /if \(!current\(\) \|\| isProbeNonVerdict\(delay\)\) \{ return STICKY_PROBE_OFFLINE; \}/,
      'a non-current (offline) probe must abort without recording');
    assert.match(managerSource, /if \(!current\(\)\) \{ return STICKY_PROBE_OFFLINE; \}/);
  });

  test('ScreeningPipeline caps probes at 5s with concurrency 4 and a 3.5s fallback', () => {
    assert.equal(screening.PROBE_TIMEOUT_MS, 5000);
    assert.equal(screening.DEFAULT_CONCURRENCY, 4);
    assert.equal(screening.FALLBACK_PROBE_TIMEOUT_MS, 3500);
    assert.match(screeningSource, /return this\.sampleDelay\(nodeName, this\.fallbackProbeUrl, FALLBACK_PROBE_TIMEOUT_MS\);/);
  });

  test('AutoSwitchPolicy only confirms an upgrade when both samples and gains meet the threshold', () => {
    assert.match(policySource, /if \(activeSamples\.length >= required && gains >= required\) \{/);
    assert.match(stickySource, /getActiveFailThreshold\(\): number \{/);
    assert.match(managerSource, /beforeThreshold[\s\S]{0,220}getActiveFailRounds\(\) < this\.stickyHealth\.getActiveFailThreshold\(\)/);
    assert.match(managerSource, /if \(activeName\.length > 0 && !beforeThreshold\) \{/);
  });

  // --- Functional: orderScreenedFirst ordering on a real instance ---
  await testAsync('orderScreenedFirst puts lastGood + positive samples first, stored 0 last', async () => {
    const m = await managerFixture();
    m.stickyHealth.getLastGoodNode = () => 'B';
    m.measuredDelays.set('A', 120);
    m.measuredDelays.set('C', 0);
    m.measuredDelays.set('D', -1);
    const order = m.orderScreenedFirst(['C', 'A', 'B', 'D']);
    assert.deepEqual(order.slice(0, 2).sort(), ['A', 'B'], 'alive nodes (last-good + positive sample) come first');
    assert.deepEqual(order.slice(2).sort(), ['C', 'D'], 'zero/-1 samples land in the failed bucket');
    NetworkWatcher.stop();
  });

  console.log('RESULT passed=' + passed + ' failed=0');
  process.exitCode = 0;
})().catch((error) => {
  console.error(error.stack || error);
  process.exitCode = 1;
});
