'use strict';

// The comparison workers must be cancelled when slot-0 proof fails and after
// the background comparison window completes, without delaying gate opening.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const networkHarnessPath = path.join(__dirname, 'test-network-handoff.cjs');
const originalSetTimeout = global.setTimeout;
const originalClearTimeout = global.clearTimeout;
const originalLoad = Module._load;
const harness = new Module(networkHarnessPath, module);
harness.filename = networkHarnessPath;
harness.paths = Module._nodeModulePaths(__dirname);
harness._compile(fs.readFileSync(networkHarnessPath, 'utf8').split('(async () => {')[0] +
  '\nmodule.exports = { ProxyManagerImpl, ProxyRuntimeState, ProxyMode, NetworkWatcher, log };',
networkHarnessPath);
const { ProxyManagerImpl, ProxyRuntimeState: State, ProxyMode: Mode, NetworkWatcher, log } = harness.exports;
// Use real timers for compareProbeWindow's bounded 350 ms success grace.
global.setTimeout = originalSetTimeout;
global.clearTimeout = originalClearTimeout;

const source = fs.readFileSync(path.join(__dirname,
  '../entry/src/main/ets/proxy/core/ProxyManager.ets'), 'utf8');
const start = source.indexOf('private async tryPipelinedRememberedBoot');
const end = source.indexOf('private async tryHandoffPlan', start);
assert.ok(start >= 0 && end > start, 'remembered boot method is present');
const method = source.slice(start, end);
assert.match(method, /const comparisonPending: Set<\(\) => void> = new Set/);
assert.match(method, /this\.probeDelay\(name, PRIMARY_PROBE_URL, remaining, false, comparisonPending\)/);
assert.match(method, /comparing = false;\s*cancelComparison\(\);/);
assert.match(method, /comparison\.then\(async \(rows: Array<RouteSample>\)/);
assert.doesNotMatch(method, /await comparison/);
assert.match(method, /comparing = false;\s*cancelComparison\(\);\s*\}\)\.catch/);
assert.match(method, /if \(!current\(\)\) \{\s*comparing = false;\s*cancelComparison\(\);\s*return;/);
assert.doesNotMatch(method, /console\.log\(['"]DEBUG/);

function fixture(proofResult, holdRememberedProbe) {
  const manager = new ProxyManagerImpl(log);
  manager.state = State.RUNNING;
  manager.mode = Mode.STANDARD;
  manager.lifecycleGeneration = 7;
  manager.networkHandoffEpoch = 3;
  manager.networkObservationSettled = true;
  manager.autoSwitchEnabled = true;
  manager.snapshot.networkTransitionPending = false;
  manager.snapshot.activeNode = '';
  manager.routeCurrent = () => true;
  manager.bootPlanCache = { targetGroup: 'G', candidates: ['Remembered', 'Other'] };
  manager.stickyHealth.getLastGoodNode = () => 'Remembered';
  manager.stickyHealth.observeActive = () => {};
  manager.stickyHealth.recordProbe = () => {};
  manager.preferredBootPlainNode = () => '';
  manager.raceOrder = () => ['Remembered', 'Other'];
  manager.selectVerifiedRoute = async () => {
    if (proofResult > 0) {
      await new Promise(resolve => setTimeout(resolve, 5));
    }
    return proofResult;
  };
  manager.bestLiveSample = rows => rows.find(row => row.name === 'Remembered') || null;
  manager.tierForName = () => 0;
  manager.updateActiveSnapshot = () => {};
  manager.clearSelectionErrors = () => {};
  manager.persistStickyState = () => {};

  let released = 0;
  manager.probeDelay = (name, url, timeout, cacheResult, pending) => {
    if (!holdRememberedProbe && name === 'Remembered') return Promise.resolve(50);
    let resolveProbe;
    let active = true;
    const operation = new Promise(resolve => { resolveProbe = resolve; });
    const cancel = () => {
      if (!active) return;
      active = false;
      released++;
      pending.delete(cancel);
      resolveProbe(-2);
    };
    pending.add(cancel);
    return operation;
  };
  return { manager, released: () => released };
}

async function verifyFailureReleasesPendingProbes() {
  const { manager, released } = fixture(-1, true);
  const completed = await manager.tryPipelinedRememberedBoot(7);
  assert.equal(completed, false, 'a failed slot-0 proof must stop the comparison');
  assert.equal(released(), 2, 'all active comparison probes are cancelled on proof failure');
}

async function verifyCompletedComparisonReleasesLingeringProbe() {
  const { manager, released } = fixture(50, false);
  const started = Date.now();
  const completed = await manager.tryPipelinedRememberedBoot(7);
  const elapsed = Date.now() - started;
  assert.equal(completed, true, 'the verified remembered route remains eligible');
  assert.ok(elapsed < 200, 'gate eligibility returns before the bounded background comparison grace');
  assert.equal(released(), 0, 'the candidate comparison remains safely in the background');
  await new Promise(resolve => setTimeout(resolve, 2300));
  assert.equal(released(), 1, 'the unfinished candidate probe is cancelled when comparison completes');
}

(async () => {
  try {
    await verifyFailureReleasesPendingProbes();
    await verifyCompletedComparisonReleasesLingeringProbe();
    console.log('Handoff comparison cancellation: failure and completed-window behavior passed.');
  } finally {
    NetworkWatcher.stop();
    global.setTimeout = originalSetTimeout;
    global.clearTimeout = originalClearTimeout;
    Module._load = originalLoad;
  }
})().catch(error => {
  console.error(error.stack);
  process.exitCode = 1;
});
