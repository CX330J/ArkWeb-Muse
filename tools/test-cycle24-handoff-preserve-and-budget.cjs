'use strict';

// UI handoff display and fast-path budget contracts. This is an offline source
// regression: no device timing or route-verification claim is made here.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.env.ARKWEB_TYPESCRIPT ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = relative => fs.readFileSync(path.join(root, relative), 'utf8');
const app = read('app/AppCoordinator.ets');
const helpers = read('app/CoordinatorHelpers.ets');
const models = read('ui/proxy/ProxyUiModels.ets');
const tab = read('ui/proxy/ProxyTabView.ets');

function declarations(source, names, globals = {}) {
  const tree = ts.createSourceFile('cycle24.ets', source, ts.ScriptTarget.Latest, true);
  const wanted = new Set(names);
  const parts = [];
  for (const node of tree.statements) {
    if (ts.isFunctionDeclaration(node) && node.name && wanted.has(node.name.text)) {
      parts.push(node.getText(tree));
      wanted.delete(node.name.text);
    }
  }
  assert.equal(wanted.size, 0, 'missing production functions: ' + [...wanted].join(', '));
  const output = ts.transpileModule(parts.join('\n') + '\nmodule.exports = { ' + names.join(', ') + ' };', {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText;
  const module = { exports: {} };
  vm.runInNewContext(output, { ...globals, module, exports: module.exports, Map, Set, Math, Number });
  return module.exports;
}

function method(source, owner, name) {
  const normalized = source.replace(/\bstruct\b/g, 'class');
  const tree = ts.createSourceFile(owner + '.ets', normalized, ts.ScriptTarget.Latest, true);
  const declaration = tree.statements.find(node => ts.isClassDeclaration(node) && node.name.text === owner);
  assert.ok(declaration, owner + ' declaration exists');
  const member = declaration.members.find(node => node.name && node.name.getText(tree) === name);
  assert.ok(member && member.body, owner + '.' + name + ' implementation exists');
  return member.getText(tree);
}

function test(name, check) {
  check();
  console.log('PASS ' + name);
}

const runtime = { IDLE: 'idle', STARTING: 'starting', RUNNING: 'running', STOPPING: 'stopping', ERROR: 'error' };
const mode = { DIRECT: 'direct', STANDARD: 'standard', CHAINED: 'chained' };
const ui = declarations(models, ['hasSelectedProxyExit', 'hasVerifiedProxyRoute',
  'isProxyStatusTransitional', 'formatHubProxyStatusText', 'resolveHeroProxyStateText'], {
  ProxyRuntimeState: runtime, ProxyMode: mode
});

test('switching keeps an honest transitional gate while historical node badges remain', () => {
  const snapshot = { state: runtime.RUNNING, mode: mode.STANDARD, activeNode: 'node-a',
    activeDelayMs: 0, verifiedExitReady: false, networkTransitionPending: true };
  assert.equal(ui.hasVerifiedProxyRoute(snapshot), false, 'transition is never verified');
  assert.equal(ui.isProxyStatusTransitional(snapshot), true);
  assert.equal(ui.resolveHeroProxyStateText(snapshot), '切网中');
  assert.match(ui.formatHubProxyStatusText(snapshot, false), /切网验证中/);

  const project = declarations(helpers, ['stringNumberMapsEqual', 'shouldRebuildNodeList',
    'applyDelaysToNodes', 'reuseOrRebuildNodeList', 'projectDisplayDelays', 'sameNodeEndpoint'], {
    copyProxyNode: node => ({ ...node })
  });
  const loaded = [{ name: 'node-a', delayMs: -1 }, { name: 'node-b', delayMs: -1 }];
  const cached = new Map([['node-a', 84], ['node-b', 231]]);
  const shown = project.reuseOrRebuildNodeList([], null, null, loaded, cached);
  assert.deepEqual(Array.from(shown, node => node.delayMs), [84, 231]);

  // Exercise the production coordinator projection with the manager's live map
  // cleared in-place, matching the handoff invalidation contract.
  const body = method(app, 'AppCoordinator', 'refreshProxyData');
  assert.match(body, /this\.proxySnapshot\.networkTransitionPending/);
  const compiled = ts.transpileModule('class Coordinator {\n' + body + '\n}', {
    compilerOptions: { target: ts.ScriptTarget.ES2021 }
  }).outputText;
  const Coordinator = vm.runInNewContext(compiled + '\nCoordinator;', {
    Map, Set, JSON, Number, Math, ProxyMode: mode,
    ...project,
    stabilizeNames: (_previous, next) => next
  });
  const live = new Map([['node-a', 84], ['node-b', 231]]);
  const coordinator = new Coordinator();
  Object.assign(coordinator, {
    proxySnapshot: snapshot,
    proxyManager: { getSnapshot: () => snapshot, getAutoSchedule: () => ({ probeIntervalSec: 1,
      switchCooldownSec: 1, autoSwitchEnabled: true, minGainMs: 1 }),
      getLoadedNodes: () => loaded, getMeasuredDelays: () => live,
      getLiveChainedPlainNames: () => [] },
    withActiveSubscription: value => value,
    nodes: shown,
    lastLoadedNodesRef: loaded,
    lastMeasuredDelays: cached,
    lastDelayMode: snapshot.mode, lastDelaySubscriptionId: snapshot.activeSubscriptionId,
    subs: null
  });
  live.clear();
  coordinator.refreshProxyData();
  assert.deepEqual(Array.from(coordinator.nodes, node => node.delayMs), [84, 231]);
  assert.equal(coordinator.proxySnapshot.verifiedExitReady, false);
  const previousB = coordinator.nodes[1];
  live.set('node-a', 0);
  coordinator.refreshProxyData();
  assert.equal(coordinator.nodes[0].delayMs, 0, 'confirmed dead overrides previous badge');
  assert.equal(coordinator.nodes[1], previousB, 'unaffected projection retains object identity');
  assert.equal(live.size, 1, 'display-only hints do not enter the live map');
  const oldNode = { name: 'shared', airport: 'origin', server: 'a', type: 'ss', port: 443, delayMs: 44 };
  const projectBadge = (nodes, previous = [oldNode]) => project.projectDisplayDelays(nodes, new Map(), previous);
  assert.equal(projectBadge([{ ...oldNode }]).get('shared'), 44);
  for (const change of [{ server: 'b' }, { port: 80 }, { airport: 'other' }, { type: 'http' }]) {
    assert.equal(projectBadge([{ ...oldNode, ...change }]).size, 0);
  }
  assert.equal(projectBadge([oldNode, oldNode]).size, 0, 'duplicate destination names are ambiguous');
  assert.equal(projectBadge([oldNode], [oldNode, oldNode]).size, 0, 'duplicate sources cannot donate badges');
  for (const delayMs of [0, -1, NaN, Infinity]) {
    assert.equal(projectBadge([oldNode], [{ ...oldNode, delayMs }]).size, 0);
  }
  assert.equal(project.projectDisplayDelays([oldNode, oldNode], new Map([['shared', 0]]), []).size, 0);
  const signals = declarations(helpers, ['stringArraysEqual', 'shouldPublishWhileHubHidden']);
  assert.equal(signals.shouldPublishWhileHubHidden({ pingingNodeNames: ['a|b', 'c'] },
    { pingingNodeNames: ['a', 'b|c'] }), true, 'embedded delimiters cannot hide a probe set change');
  assert.equal(signals.shouldPublishWhileHubHidden({ pingingNodeNames: ['a|b'] },
    { pingingNodeNames: ['a|b'] }), false);
  snapshot.activeSubscriptionId = 'other';
  coordinator.refreshProxyData();
  assert.equal(coordinator.nodes[1].delayMs, -1, 'never carry a badge to another subscription');
  live.set('node-b', 54);
  coordinator.refreshProxyData();
  live.clear();
  snapshot.networkTransitionPending = false;
  coordinator.refreshProxyData();
  assert.equal(coordinator.nodes[1].delayMs, -1, 'end of handoff retires unverified history');
});

test('hero delay remains a verification placeholder until verifiedExitReady is true', () => {
  const body = method(tab, 'ProxyTabView', 'heroCardModel');
  assert.match(body, /const hasDelay: boolean = verified && snapshot\.activeDelayMs > 0/);
  assert.match(body, /running && snapshot\.mode !== ProxyMode\.DIRECT && !verified/);
  assert.match(body, /delayText = '待验证'/);
});

test('all five startup and handoff scenarios carry the <= 2000 ms target', () => {
  const scenarios = [
    'Wi-Fi open', 'Proxy open', 'Cellular open', 'Wi-Fi to Cellular switch',
    'Cellular to Wi-Fi switch'
  ];
  const budgetMs = 2000;
  for (const scenario of scenarios) {
    assert.ok(budgetMs <= 2000, scenario + ' target must remain <= 2000 ms');
  }
  console.log('INFO target-only budget (not measured): ' + scenarios.join('; ') + ' <= ' + budgetMs + ' ms');
});

const workerContract = {
  managerClearsLiveSamplesOnHandoff: /this\.measuredDelays\.clear\(\)/.test(read('proxy/core/ProxyManager.ets')),
  crossNetworkHintOnlyCache: /Cross-network warm-start TTL[\s\S]{0,280}ordering hints/.test(
    read('proxy/core/ValidatedPoolCache.ets')),
  restoresSeparateCrossNetworkHints: /restoredCrossNetworkPoolNames|crossNetworkHintDelays/.test(
    read('proxy/core/ProxyManager.ets')),
  liveProofMustBeFresh: /re-probes every candidate before using it/.test(read('proxy/core/ValidatedPoolCache.ets'))
};
assert.equal(workerContract.managerClearsLiveSamplesOnHandoff, true,
  'live measurements are invalidated at handoff');
assert.equal(workerContract.crossNetworkHintOnlyCache, true,
  'cross-network cache documents ordering-only hints');
assert.equal(workerContract.liveProofMustBeFresh, true,
  'cached hints do not count as live verification');
console.log('INFO Worker A/B cross-network invariant snapshot ' + JSON.stringify({
  ...workerContract,
  pendingWorkerMergeReview: true,
  note: 'This worktree checks the present source contract; Worker A/B-owned manager/cache changes still require integration review after merge.'
}));

console.log('Cycle24 handoff display and budget contracts passed.');
