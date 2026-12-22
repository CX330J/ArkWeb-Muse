'use strict';

// Exercise the real coordinator methods with controlled Promise batches. Only
// the controller requests and supporting application services are simulated.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.ARKWEB_TYPESCRIPT ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

const repoRoot = path.resolve(__dirname, '..');
const sourcePath = path.join(repoRoot, 'entry/src/main/ets/app/AppCoordinator.ets');
const source = fs.readFileSync(sourcePath, 'utf8');
const ast = ts.createSourceFile(sourcePath, source, ts.ScriptTarget.Latest, true);
const appClass = ast.statements.find(statement => ts.isClassDeclaration(statement) &&
  statement.name?.text === 'AppCoordinator');
assert.ok(appClass, 'AppCoordinator class exists');
const members = [...appClass.members];
const method = name => {
  const found = members.find(member => member.name?.getText(ast) === name);
  assert.ok(found, name + ' method exists');
  return found.getText(ast);
};

const runtimeNames = [
  'CancellationToken', 'ScreeningPipeline', 'ScreeningPhase', 'ProxyRuntimeState', 'ProxyMode',
  'buildIdleScreeningProgress', 'copyProxyNode', 'mapPurityNamesToPlain', 'buildNodeLookupIndexes',
  'resolveFrontNodeForCandidate', 'PROBE_OFFLINE', 'DEFAULT_CONCURRENCY', 'SCREENING_SLOTS',
  'PRIMARY_PROBE_URL', 'DIRECT_PREWARM_TRANSITION_DELAY_MS', 'DIRECT_PREWARM_BATCH_GAP_MS'
];
const compile = names => {
  const contents = names.map(name => method(name));
  const output = ts.transpileModule('class Coordinator {\n' + contents.join('\n') + '\n}', {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText;
  const bindings = runtimeNames.map(name => name + ' = env.' + name).join(', ');
  return new Function('env', 'const { ' + bindings + ' } = env;\n' + output + '\nreturn Coordinator;');
};

const cancelledReport = () => ({ phase: 'idle', evaluated: [], preservedPrevious: false, cancelled: true });
class ControlledPipeline {
  constructor(_config, probeDelay, token) {
    this.probeDelay = probeDelay;
    this.token = token;
    this.batchStarts = 0;
  }

  async run(nodes) {
    this.batchStarts++;
    await Promise.all(nodes.slice(0, 2).map(node => this.probeDelay(node.name, 'probe', 1000)));
    if (this.token.isCancelled()) return cancelledReport();
    if (nodes.length > 2) {
      this.batchStarts++;
      await Promise.all(nodes.slice(2, 4).map(node => this.probeDelay(node.name, 'probe', 1000)));
    }
    return cancelledReport();
  }
}

const env = {
  CancellationToken: class {
    constructor() { this.cancelled = false; }
    cancel() { this.cancelled = true; }
    isCancelled() { return this.cancelled; }
  },
  ScreeningPipeline: ControlledPipeline,
  ScreeningPhase: { SCREEN: 'screen', NETWORK: 'network', EVALUATED: 'evaluated' },
  ProxyRuntimeState: { RUNNING: 'running', IDLE: 'idle', ERROR: 'error' },
  ProxyMode: { STANDARD: 'standard', CHAINED: 'chained' },
  buildIdleScreeningProgress: () => ({ phase: 'idle', completed: 0, total: 0, qualifiedCount: 0, message: '' }),
  copyProxyNode: node => ({ ...node }),
  mapPurityNamesToPlain: names => names,
  buildNodeLookupIndexes: () => ({ byName: new Map(), byAirportLabel: new Map(), byLabel: new Map() }),
  resolveFrontNodeForCandidate: () => undefined,
  PROBE_OFFLINE: -2,
  DEFAULT_CONCURRENCY: 2,
  SCREENING_SLOTS: 1,
  PRIMARY_PROBE_URL: 'https://probe.invalid/',
  DIRECT_PREWARM_TRANSITION_DELAY_MS: 10,
  DIRECT_PREWARM_BATCH_GAP_MS: 10
};
const Coordinator = compile([
  'runSmartAutoSelect', 'batchPingVisibleNodes', 'startSmartScreening', 'collectPreviouslyVettedNodes',
  'cancelSmartScreening', 'cancelCloudPushWarmup', 'onPageHide',
  'cancelScreeningProbes', 'clearScreeningReport', 'selectNode'
])(env);

const createCoordinator = (overrides = {}) => {
  const events = [];
  const probes = [];
  const proxyManager = {
    screeningMode: () => env.ProxyMode.STANDARD,
    isAutoSelecting: () => false,
    screeningRunKey: () => 'run-key',
    screeningSourceKey: () => 'source-key',
    getLoadedNodes: () => [
      { name: 'node-1', delayMs: -1, regionLabel: '', regionCode: '', alive: false },
      { name: 'node-2', delayMs: -1, regionLabel: '', regionCode: '', alive: false },
      { name: 'node-3', delayMs: -1, regionLabel: '', regionCode: '', alive: false }
    ],
    probeDelay: (_name, _url, _timeout, _cache, pending) => {
      const item = deferred();
      probes.push(item);
      pending.add(() => events.push('screen-probe-cancel'));
      return item.promise;
    },
    commitScreeningMeasurements: () => { events.push('commit'); return true; },
    selectNode: () => { events.push('select'); return Promise.resolve(true); }
  };
  const instance = Object.assign(new Coordinator(), {
    proxyManager,
    proxySnapshot: { state: env.ProxyRuntimeState.RUNNING, activeNode: '', activeDelayMs: -1 },
    disposed: false,
    pageVisible: true,
    filterSaving: false,
    applyingScreeningResult: false,
    filterDraft: { minAliveThreshold: 1, preferredRegions: [], autoSilentScreen: true },
    settings: null,
    nodes: [],
    screeningProgress: env.buildIdleScreeningProgress(),
    screeningToken: null,
    screeningProbeCancels: new Set(),
    screeningActive: false,
    screeningDraining: false,
    screeningGeneration: 0,
    screeningPrewarmSuppressed: false,
    batchTesting: false,
    autoSelecting: false,
    batchStopRequested: false,
    cancelBatchScan: null,
    directPrewarmRunning: false,
    directPrewarmQueued: false,
    directPrewarmTimerId: -1,
    directPrewarmGeneration: 0,
    screenPrewarmCalls: 0,
    cloneFilterConfig: config => ({ ...config }),
    clampMinAliveThreshold: value => value,
    ensureProbeAdmission: async () => true,
    cancelDirectPrewarm: () => events.push('prewarm-cancel'),
    scheduleDirectPrewarm: () => { instance.screenPrewarmCalls++; events.push('prewarm-start'); },
    shouldStartDirectPrewarm: () => true,
    refreshProxyData: () => {},
    publish: () => {},
    toast: () => {},
    publishScreeningNotification: () => {},
    clearScreeningReport: Coordinator.prototype.clearScreeningReport,
    ...overrides
  });
  return { instance, events, probes };
};

function deferred() {
  let resolve;
  const promise = new Promise(done => { resolve = done; });
  return { promise, resolve };
}

async function waitFor(predicate, message) {
  for (let i = 0; i < 50 && !predicate(); i++) await new Promise(resolve => setImmediate(resolve));
  assert.ok(predicate(), message);
}

async function testPairwiseAdmission() {
  for (const conflict of ['screeningActive', 'screeningDraining', 'batchTesting']) {
    const { instance } = createCoordinator({ [conflict]: true });
    let autoRuns = 0;
    instance.proxyManager.runAutoSelect = async () => { autoRuns++; return true; };
    await instance.runSmartAutoSelect();
    assert.equal(autoRuns, 0, 'auto-select refuses while ' + conflict);
  }
  for (const conflict of ['autoSelecting', 'batchTesting', 'screeningDraining']) {
    const { instance, probes } = createCoordinator({ [conflict]: true });
    await instance.startSmartScreening();
    assert.equal(instance.screeningToken, null, 'screening refuses while ' + conflict);
    assert.equal(probes.length, 0);
  }
  {
    const { instance, probes } = createCoordinator({ proxyManager: {
      screeningMode: () => env.ProxyMode.STANDARD,
      isAutoSelecting: () => true
    } });
    await instance.startSmartScreening();
    assert.equal(instance.screeningToken, null, 'screening refuses while ProxyManager auto-select is active');
    assert.equal(probes.length, 0);
  }
  for (const conflict of ['autoSelecting', 'screeningActive', 'screeningDraining']) {
    const { instance } = createCoordinator({ [conflict]: true });
    let admissions = 0;
    instance.ensureProbeAdmission = async () => { admissions++; return true; };
    await instance.batchPingVisibleNodes();
    assert.equal(admissions, 0, 'batch scan refuses while ' + conflict);
    assert.equal(instance.batchTesting, false);
  }
  console.log('PASS all pairwise background-scan admission conflicts (including screening drain)');
}

async function testCancellationConvergesAfterBatch() {
  const { instance, probes } = createCoordinator();
  const running = instance.startSmartScreening();
  await waitFor(() => probes.length === 2, 'screening dispatches its first two requests');
  instance.cancelSmartScreening();
  assert.equal(instance.screeningActive, true, 'cancelled pass retains its active ownership');
  assert.equal(instance.screeningDraining, true);
  assert.equal(instance.screenPrewarmCalls, 0, 'prewarm cannot start before the batch settles');
  await instance.startSmartScreening();
  assert.equal(probes.length, 2, 'a new screening cannot overlap the draining batch');
  probes.forEach(item => item.resolve(42));
  await running;
  assert.equal(instance.screeningActive, false);
  assert.equal(instance.screeningDraining, false);
  assert.equal(instance.screeningToken, null);
  assert.equal(instance.screenPrewarmCalls, 1, 'prewarm is admitted only after cancellation converges');
  console.log('PASS cancelled screening retains ownership through Promise.all and starts prewarm only after settlement');
}

async function testOldGenerationCannotClearNewState() {
  const { instance, probes } = createCoordinator();
  const running = instance.startSmartScreening();
  await waitFor(() => probes.length === 2, 'old screening batch is in flight');
  instance.cancelSmartScreening();
  const newToken = { generation: 'new' };
  const newProbeSet = new Set([() => {}]);
  const newProgress = { phase: 'new-generation' };
  instance.screeningGeneration++;
  instance.screeningToken = newToken;
  instance.screeningProbeCancels = newProbeSet;
  instance.screeningActive = true;
  instance.screeningDraining = false;
  instance.screeningProgress = newProgress;
  probes.forEach(item => item.resolve(42));
  await running;
  assert.equal(instance.screeningToken, newToken);
  assert.equal(instance.screeningProbeCancels, newProbeSet);
  assert.equal(instance.screeningActive, true);
  assert.equal(instance.screeningDraining, false);
  assert.equal(instance.screeningProgress, newProgress);
  assert.equal(instance.screenPrewarmCalls, 0, 'stale finally cannot start prewarm over a newer generation');
  console.log('PASS stale screening finally cannot clear a newer generation or start premature prewarm');
}

async function testPageHideAndManualPreemption() {
  const hideMethod = method('onPageHide');
  assert.ok(hideMethod.indexOf('this.pageVisible = false;') < hideMethod.indexOf('this.cancelSmartScreening?.(true)'));
  const screeningMethod = method('startSmartScreening');
  assert.match(screeningMethod, /!this\.pageVisible/);
  const networkMethod = method('handleProxySnapshot');
  assert.match(networkMethod, /this\.cancelSmartScreening\(true\)/,
    'network transitions drain screening and suppress prewarm until the route settles');
  assert.doesNotMatch(networkMethod, /this\.screeningToken\?\.cancel\(\)/,
    'network transitions use the shared screening cancellation state');

  const hidden = createCoordinator();
  hidden.instance.waitForLocalReply = () => {};
  hidden.instance.flushPendingReplies = () => {};
  hidden.instance.clearUpdateCheckTimer = () => {};
  hidden.instance.stopLocalPushPresence = () => {};
  hidden.instance.clearBfCacheRelax = () => {};
  hidden.instance.pauseBfCacheRelax = () => {};
  hidden.instance.cloudPushWarmupTimerId = -1;
  hidden.instance.cancelDirectPrewarm = () => {};
  hidden.instance.pollLocalPushReceiver = () => {};
  hidden.instance.proxyManager.setAppForeground = () => {};
  hidden.instance.stopTrafficRefresh = () => {};
  hidden.instance.syncBackgroundKeeper = () => {};
  const hiddenRun = hidden.instance.startSmartScreening();
  await waitFor(() => hidden.probes.length === 2, 'hidden-case screening batch is in flight');
  hidden.instance.onPageHide();
  assert.equal(hidden.instance.pageVisible, false, 'onPageHide marks the page hidden');
  assert.equal(hidden.instance.screeningDraining, true, 'onPageHide cancels and drains the active batch');
  hidden.probes.forEach(item => item.resolve(42));
  await hiddenRun;
  assert.equal(hidden.probes.length, 2, 'hidden screening never starts another batch');
  assert.equal(hidden.events.includes('commit'), false, 'hidden screening cannot commit stale results');
  assert.equal(hidden.instance.screenPrewarmCalls, 0);

  const manual = createCoordinator();
  const manualRun = manual.instance.startSmartScreening();
  await waitFor(() => manual.probes.length === 2, 'manual-case screening batch is in flight');
  manual.instance.cancelBatchScan = () => manual.events.push('batch-cancel');
  const selection = manual.instance.selectNode('group', 'manual-node');
  await selection;
  assert.ok(manual.events.indexOf('batch-cancel') < manual.events.indexOf('select'));
  assert.ok(manual.events.indexOf('screen-probe-cancel') < manual.events.indexOf('select'));
  assert.ok(manual.events.indexOf('prewarm-cancel') < manual.events.indexOf('select'));
  assert.equal(manual.events.includes('select'), true, 'manual route selection starts before scan requests settle');
  assert.equal(manual.instance.screeningDraining, true);
  const manualMethod = method('selectNode');
  assert.doesNotMatch(manualMethod, /screeningProbeCancels|pendingProbes/,
    'manual route-write and egress-proof path is not registered in screening cancellation ownership');
  const managerSource = fs.readFileSync(path.join(repoRoot, 'entry/src/main/ets/proxy/core/ProxyManager.ets'), 'utf8');
  const managerAst = ts.createSourceFile('ProxyManager.ets', managerSource, ts.ScriptTarget.Latest, true);
  const managerClass = managerAst.statements.find(statement => ts.isClassDeclaration(statement) &&
    statement.name?.text === 'ProxyManagerImpl');
  const managerSelect = managerClass.members.find(member => member.name?.getText(managerAst) === 'selectNode').getText(managerAst);
  assert.doesNotMatch(managerSelect, /pendingProbes|screeningProbeCancels/,
    'ProxyManager route writes and egress-proof probes have no screening cancellation set');
  manual.probes.forEach(item => item.resolve(42));
  await manualRun;
  assert.equal(manual.instance.screenPrewarmCalls, 0, 'manual preemption suppresses stale post-screening prewarm');
  console.log('PASS page-hide cancellation blocks next batch/commit; manual node selection preempts without waiting');
}

(async () => {
  await testPairwiseAdmission();
  await testCancellationConvergesAfterBatch();
  await testOldGenerationCannotClearNewState();
  await testPageHideAndManualPreemption();
})().catch(error => {
  console.error(error.stack);
  process.exitCode = 1;
});
