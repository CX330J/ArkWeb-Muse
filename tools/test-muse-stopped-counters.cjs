'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.ARKWEB_TYPESCRIPT || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript');

const root = path.resolve(__dirname, '..');
const view = fs.readFileSync(path.join(root, 'entry/src/main/ets/ui/proxy/ProxyTabView.ets'), 'utf8').replace(/\r\n/g, '\n');
const models = fs.readFileSync(path.join(root, 'entry/src/main/ets/ui/proxy/ProxyUiModels.ets'), 'utf8').replace(/\r\n/g, '\n');

function functionSource(source, startMarker, endMarker) {
  const start = source.indexOf(startMarker);
  const end = source.indexOf(endMarker, start);
  assert(start >= 0 && end > start, 'expected production function source markers');
  return source.slice(start, end);
}

const formatterSource = functionSource(models, 'export function formatByteSize', '/**\n * Formats a node delay');
const formatterJs = ts.transpileModule(formatterSource, {
  compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
}).outputText;
const formatterExports = {};
Function('exports', formatterJs)(formatterExports);
const formatByteSize = formatterExports.formatByteSize;

const methodSource = functionSource(view, '  private heroCardModel(): HeroCardModel {', '\n  @Builder');
const deps = {
  ProxyRuntimeState: { IDLE: 'idle', STARTING: 'starting', RUNNING: 'running', STOPPING: 'stopping', ERROR: 'error' },
  ProxyMode: { DIRECT: 'direct' },
  hasVerifiedProxyRoute: () => false,
  resolveHeroProxyStateText: () => '',
  heroModeLabel: () => '',
  heroStateColor: () => '',
  heroNodeText: (_mode, node) => node,
  formatDelayText: () => '',
  delayStatusFill: () => '',
  readableForegroundOn: () => '',
  formatByteSize,
  stripInvisibleTwFlag: value => value,
  toUserFacingProxyError: value => value,
  ProxyUiColors: { neutralSurfaceAlt: () => '', neutralText: () => '', danger: () => '' },
  SELECTION_BUSY_ERROR: 'busy'
};
const compiledMethod = ts.transpileModule('class ProxyView {\n' + methodSource + '\n}', {
  compilerOptions: { target: ts.ScriptTarget.ES2021 }
}).outputText;
const View = Function(...Object.keys(deps), compiledMethod + '\nreturn ProxyView;')(...Object.values(deps));

const viewInstance = Object.assign(new View(), {
  snapshot: {
    state: 'idle', mode: 'direct', activeNode: 'selected-node', activeDelayMs: -1,
    lastError: '', traffic: { uploadBytes: 612659, downloadBytes: 2495610, activeConnections: 4 }
  },
  darkMode: false,
  batchTesting: false,
  nodes: [],
  subscriptions: [],
  autoSelecting: false,
  batchResumeText: '',
  batchTestStatusText: '',
  isChainedMode: false,
  chainConfigured: false,
  landingDisplayName: '',
  heroChainedConfigured: () => false,
  progressStatusText: () => ''
});

for (const state of ['idle', 'error']) {
  viewInstance.snapshot.state = state;
  const model = viewInstance.heroCardModel();
  assert.equal(model.trafficText, '↑ 0 B  ↓ 0 B', state + ' clears stale traffic');
  assert.equal(model.connectionsText, '0 连接', state + ' clears stale connections');
  assert.equal(model.nodeText, 'selected-node', state + ' keeps the selected node');
}

for (const state of ['running', 'starting']) {
  viewInstance.snapshot.state = state;
  const model = viewInstance.heroCardModel();
  assert.equal(model.trafficText, '↑ 598.3 KB  ↓ 2.38 MB', state + ' preserves live traffic');
  assert.equal(model.connectionsText, '4 连接', state + ' preserves live connections');
  assert.equal(model.nodeText, 'selected-node', state + ' keeps the selected node');
}

console.log('PASS IDLE/ERROR zero stale hero counters; RUNNING/STARTING retain formatted live counters');
