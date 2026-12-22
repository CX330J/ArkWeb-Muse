'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.argv[2] || path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));

const root = path.join(__dirname, '../entry/src/main/ets');
const coordinatorPath = path.join(root, 'app/AppCoordinator.ets');
const coordinatorSource = fs.readFileSync(coordinatorPath, 'utf8');
const shellSource = fs.readFileSync(path.join(root, 'app/ShellPanels.ets'), 'utf8');
const ast = ts.createSourceFile(coordinatorPath, coordinatorSource, ts.ScriptTarget.Latest, true);
const appClass = ast.statements.find(statement => ts.isClassDeclaration(statement) &&
  statement.name && statement.name.text === 'AppCoordinator');
assert.ok(appClass, 'AppCoordinator exists');
function methodSource(name) {
  const method = appClass.members.find(member => ts.isMethodDeclaration(member) &&
    member.name.getText(ast).replace(/["']/g, '') === name);
  assert.ok(method, 'method exists: ' + name);
  return method.getText(ast);
}

const names = [
  'chainRoutingFilterSignature', 'chainRoutingFilterChanged', 'commitFilterConfigImmediately',
  'scheduleFilterConfigPersist', 'flushFilterConfigPersist', 'enqueueChainedFilterApply',
  'cancelFilterOwnedProbes', 'saveFilterConfig', 'runFilterConfigTransition', 'filterTransitionOutcome'
];
const extracted = names.map(methodSource).join('\n');
const saveSource = methodSource('saveFilterConfig');
assert.doesNotMatch(saveSource, /\bawait\b/, 'the UI save callback returns without waiting for disk or kernel work');
assert.match(shellSource, /onFilterSave:[\s\S]{0,300}this\.coordinator\?\.saveFilterConfig\(committed\)/,
  'the panel forwards the current draft into the synchronous coordinator save');

const ProxyMode = { DIRECT: 'direct', STANDARD: 'standard', CHAINED: 'chained' };
const ProxyRuntimeState = { IDLE: 'idle', RUNNING: 'running', ERROR: 'error' };
const ProxyTransitionOutcome = { DONE: 'done', BUSY: 'busy', FAILED: 'failed', SUPERSEDED: 'superseded' };
const appCore = { prefs: { async putStringDurable() {} } };
const coordinatorHarnessSource = `
class FilterCoordinator {
  disposed = false;
  initialized = true;
  pageVisible = true;
  proxySnapshot = { mode: ProxyMode.CHAINED, state: ProxyRuntimeState.RUNNING };
  filterConfig;
  filterDraft;
  filterSaving = false;
  filterError = '';
  filterSaveRequestSeq = 0;
  filterPersistTimerId = -1;
  filterPersistRevision = 0;
  filterPersistCompletedRevision = 0;
  filterPersistJson = '';
  filterPersistRunning = false;
  screeningActive = true;
  screeningReport = null;
  screeningToken = { cancel() {} };
  publishCount = 0;
  screenCancelCount = 0;
  directCancelCount = 0;
  kernelApplyCount = 0;
  queueCount = 0;
  toasts = [];
  constructor(config, runtime) {
    this.filterConfig = this.cloneFilterConfig(config);
    this.filterDraft = this.cloneFilterConfig(config);
    this.proxyManager = {
      getSnapshot: () => runtime,
      getLoadedNodes: () => [{ name: 'node', type: 'ss', port: 443, server: 'node.invalid' }],
      isBusy: () => false
    };
    this.lifecycleQueue = {
      enqueue: (_lane, _key, work) => {
        this.queueCount++;
        const seq = this.queueCount;
        return Promise.resolve(work(seq)).then(result => ({ seq, result }));
      },
      isSupersededInLane: () => false,
      hasPendingForLane: () => false
    };
  }
  cloneFilterConfig(value) { return JSON.parse(JSON.stringify(value)); }
  clampMinAliveThreshold(value) { return Number.isFinite(value) ? Math.max(1, Math.min(60, value)) : 10; }
  syncSilentScreenPolicy() { this.syncCount = (this.syncCount || 0) + 1; }
  publish() { this.publishCount++; }
  toast(value) { this.toasts.push(value); }
  cancelScreeningProbes() { this.screenCancelCount++; }
  clearScreeningReport() { this.screeningReport = null; }
  cancelDirectPrewarm() { this.directCancelCount++; }
  checkBackgroundTailCompletion() {}
  refreshProxyData() {}
  refreshGateView() {}
  errText(error) { return String(error); }
  async applyKernelConfigChange() { this.kernelApplyCount++; return { busy: false, restarted: true }; }
  ${extracted}
}
return FilterCoordinator;`;
const transpiledHarness = ts.transpileModule(coordinatorHarnessSource, {
  reportDiagnostics: true,
  compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
});
assert.deepEqual(transpiledHarness.diagnostics.map(diagnostic => diagnostic.messageText), []);
const Coordinator = Function('CoreServices', 'ProxyMode', 'ProxyRuntimeState', 'ProxyTransitionOutcome',
  'PROXY_LANE_FILTER',
  'proxyTransitionDone', 'proxyTransitionBusy', 'proxyTransitionFailed', 'formatConfigSavedToast',
  'applyStaticFilters', 'copyProxyNode', transpiledHarness.outputText)(appCore, ProxyMode, ProxyRuntimeState, ProxyTransitionOutcome,
    'filter',
    () => ({ outcome: ProxyTransitionOutcome.DONE }), () => ({ outcome: ProxyTransitionOutcome.BUSY }),
    error => ({ outcome: ProxyTransitionOutcome.FAILED, error }), () => 'saved',
    () => ({ kept: [{}] }), node => node);

function config(overrides = {}) {
  return Object.assign({
    excludeMetadataNodes: true, allowedProtocols: ['ss'], blockedRegions: [], preferredRegions: [],
    dedupeMode: 'name', maxMultiplier: 0, ispFilter: '', nativeOnly: false,
    requireStrictUnknownNotClean: false, weights: { latency: 1 }, minSamples: 3,
    minSuccessRate: 0.8, maxEwmaFail: 0.5, dwellSeconds: 10, replacePointDelta: 1,
    replaceRatio: 1.1, autoSilentScreen: true, minAliveThreshold: 10,
    autoSelectWeights: { latency: 1 }, enableMultiVerify: false, enableScoring: false,
    enableAdvancedRules: false
  }, overrides);
}
const wait = ms => new Promise(resolve => setTimeout(resolve, ms));

(async () => {
  const writes = [];
  appCore.prefs.putStringDurable = async (key, value) => { writes.push([key, value]); };
  const coordinator = new Coordinator(config(), { mode: ProxyMode.CHAINED, state: ProxyRuntimeState.RUNNING });
  const first = config({ enableScoring: true });
  assert.equal(coordinator.saveFilterConfig(first), undefined, 'save is a synchronous UI action');
  assert.equal(coordinator.filterConfig.enableScoring, true, 'committed state updates before returning');
  assert.equal(coordinator.filterDraft.enableScoring, true, 'draft and committed state stay aligned');
  assert.equal(coordinator.queueCount, 0, 'screening preferences do not enter PROXY_LANE_FILTER');
  assert.equal(coordinator.screenCancelCount, 0, 'pure preference save does not cancel an active scan');
  assert.equal(writes.length, 0, 'durable flush is not awaited on the UI path');
  assert.equal(coordinator.filterPersistRevision, 1, 'save schedules one background revision');

  const second = config({ enableScoring: true, enableMultiVerify: true });
  coordinator.saveFilterConfig(second);
  assert.equal(coordinator.filterPersistRevision, 2, 'second save replaces the pending background revision');
  coordinator.filterPersistTimerId = -1;
  await coordinator.flushFilterConfigPersist();
  assert.equal(coordinator.filterPersistCompletedRevision, 2, 'background flush consumes the latest revision');
  assert.equal(coordinator.filterPersistCompletedRevision, 2, 'rapid saves coalesce into one durable revision');
  assert.equal(JSON.parse(coordinator.filterPersistJson).enableMultiVerify, true,
    'the coalesced snapshot stores the latest draft');

  const route = config({ enableScoring: true, enableMultiVerify: true, nativeOnly: true });
  coordinator.saveFilterConfig(route);
  await wait(0);
  assert.equal(coordinator.filterConfig.nativeOnly, true, 'chain routing preference also commits immediately');
  assert.equal(coordinator.queueCount, 1, 'a live chained-pool change is serialized for kernel apply');
  assert.equal(coordinator.screenCancelCount, 1, 'only the actual route change cancels owned probes');
  assert.equal(coordinator.kernelApplyCount, 1, 'a live chain receives one config apply');
  assert.equal(coordinator.filterSaving, false, 'async route apply releases the save state');
  console.log('PASS filter saves publish immediately, coalesce durable writes and apply only chained-route changes');
})().catch(error => { console.error(error.stack); process.exitCode = 1; });
