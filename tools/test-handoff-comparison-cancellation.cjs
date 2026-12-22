'use strict';

// Cold-start remembered boot performs exactly one verified route proof. It
// must not launch background comparison /delay probes or post-boot pool
// sweeps, whether the proof succeeds or fails (P0 probe budget).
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
// Use real timers so any stray background work would still be observable.
global.setTimeout = originalSetTimeout;
global.clearTimeout = originalClearTimeout;

const source = fs.readFileSync(path.join(__dirname,
  '../entry/src/main/ets/proxy/core/ProxyManager.ets'), 'utf8');
const start = source.indexOf('private async tryPipelinedRememberedBoot');
const end = source.indexOf('private async tryHandoffPlan', start);
assert.ok(start >= 0 && end > start, 'remembered boot method is present');
const method = source.slice(start, end);
assert.equal((method.match(/this\.selectVerifiedRoute\(/g) || []).length, 1,
  'the remembered boot owns exactly one verified route proof');
assert.doesNotMatch(method, /compareProbeWindow|comparisonPending|cancelComparison/);
assert.doesNotMatch(method, /this\.probeDelay\(/);
assert.doesNotMatch(method, /schedulePostBootPoolReplenish|schedulePostBootSilentWarmup/);
assert.doesNotMatch(method, /console\.log\(['"]DEBUG/);

function fixture(proofResult) {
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

  let probes = 0, proofs = 0, sweeps = 0;
  const proof = manager.selectVerifiedRoute;
  manager.selectVerifiedRoute = (...args) => { proofs++; return proof(...args); };
  manager.probeDelay = async () => { probes++; return 50; };
  manager.schedulePostBootPoolReplenish = () => { sweeps++; };
  manager.schedulePostBootSilentWarmup = () => { sweeps++; };
  return { manager, counts: () => ({ probes, proofs, sweeps }) };
}

async function verifyFailureStartsNoProbes() {
  const { manager, counts } = fixture(-1);
  const completed = await manager.tryPipelinedRememberedBoot(7);
  assert.equal(completed, false, 'a failed slot-0 proof hands over to the bounded startup fallback');
  await new Promise(resolve => setTimeout(resolve, 50));
  assert.deepEqual(counts(), { probes: 0, proofs: 1, sweeps: 0 },
    'a failed proof starts no comparison probe or pool sweep');
}

async function verifySuccessStartsNoBackgroundComparison() {
  const { manager, counts } = fixture(50);
  const started = Date.now();
  const completed = await manager.tryPipelinedRememberedBoot(7);
  const elapsed = Date.now() - started;
  assert.equal(completed, true, 'the verified remembered route remains eligible');
  assert.ok(elapsed < 200, 'gate eligibility returns right after the single proof');
  assert.equal(manager.lastBootSlot0Hit, true);
  await new Promise(resolve => setTimeout(resolve, 400));
  assert.deepEqual(counts(), { probes: 0, proofs: 1, sweeps: 0 },
    'a successful proof ends cold-start probing');
}

(async () => {
  try {
    await verifyFailureStartsNoProbes();
    await verifySuccessStartsNoBackgroundComparison();
    console.log('Remembered boot: one verified proof, no comparison probes or sweeps on success and failure.');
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
