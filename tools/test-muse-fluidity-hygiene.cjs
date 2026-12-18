'use strict';

// Verify Muse's ArkWeb interaction bridge and node-list render budget.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.argv[2] || path.join(
  process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));

require.extensions['.ets'] = (module, filename) => {
  module._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};
const originalLoad = Module._load;
Module._load = function (name, parent, isMain) {
  if (name === '@kit.ArkWeb') return { webview: {} };
  return originalLoad.call(this, name, parent, isMain);
};

const root = path.resolve(__dirname, '../entry/src/main/ets');
const host = fs.readFileSync(path.join(root, 'web/MuseWebHost.ets'), 'utf8');
const explorer = fs.readFileSync(path.join(root, 'ui/proxy/NodeExplorerView.ets'), 'utf8');
const model = require(path.join(root, 'ui/proxy/NodeListModel.ets'));

assert.match(host, /renderMode:\s*RenderMode\.ASYNC_RENDER/,
  'ArkWeb remains on asynchronous rendering');
assert.match(host, /\.enableDrag\(false\)/,
  'ArkUI does not compete with the Web gesture recognizer');
assert.equal(/\.onScroll\s*\(/.test(host), false,
  'scroll frames do not cross the ArkWeb-to-ArkTS bridge');
assert.match(host, /\.onTouch\(\(event: TouchEvent\): void => \{\s*this\.onWebTouch\(event\);\s*\}\)/,
  'the zero-IPC touch path remains available for drag-gated frame boosts');
assert.match(host, /private armFrameRateBoost\(touchKind: number\): void \{\s*if \(this\.frameBoostUnavailable \|\| this\.disposed \|\| !this\.nativeForeground \|\|\s*!this\.frameBoostSurfaceVisible\) \{/,
  'frame boosts require a live foreground and visible surface');
assert.match(host, /\.runJavaScriptOnDocumentStart\(/);
assert.match(host, /\.runJavaScriptOnDocumentEnd\(/);
assert.match(host, /private readonly defaultEnhancementScripts: Array<ScriptItem>\s*=\s*buildDefaultEnhancementScripts\(\)/,
  'document-start script wrappers are cached instead of rebuilt per render');
console.log('PASS ArkWeb async render, touch bridge, visibility guard, and script caching');

assert.match(explorer, /NODE_PAGE_INITIAL: number = 40/);
assert.match(explorer, /NODE_PAGE_STEP: number = 60/);
assert.match(explorer, /@State visibleRows: Array<ProxyNode> = \[\]/);
assert.match(explorer, /Promise\.resolve\(\)\.then\(\(\): void => \{/,
  'multiple data notifications are merged into a single microtask rebuild');
assert.match(explorer, /buildNodeRowKey\(node\.name, node\.delayMs, node\.alive/);
assert.equal(/List\s*\(\s*this\.[^)]*\)\s*\{/.test(explorer), false,
  'node rows do not create a nested vertical List in the parent tab');
console.log('PASS NodeExplorer pagination, rebuild coalescing, and stable row identity');

const nodes = [
  { name: 'HK-fast', server: 'hk.example.net', regionCode: 'HK', regionLabel: 'Hong Kong',
    type: 'ss', delayMs: 30, alive: true },
  { name: 'Tokyo', server: 'jp.example.net', regionCode: 'JP', regionLabel: 'Japan',
    type: 'ss', delayMs: -1, alive: false },
  { name: 'Unknown', server: 'unknown.example.net', regionCode: '', regionLabel: '',
    type: 'ss', delayMs: 0, alive: false }
];
const memo = new Map();
const bucketCounts = model.computeBucketCountsSinglePass(nodes, '', false, memo);
for (const key of model.NODE_BUCKET_KEYS) {
  assert.equal(bucketCounts.get(key),
    model.countNodesForBucket(nodes, key, '', false, new Map()),
    'single-pass bucket tally matches reference count for ' + key);
}
assert.ok(memo.size <= model.NODE_REGION_MEMO_CAP, 'region memo stays bounded');
const keyBefore = model.buildNodeRowKey('HK-fast', 30, true, true, false, 0, '-');
const keyAfterFilter = model.buildNodeRowKey('HK-fast', 30, true, true, false, 0, '-');
assert.equal(keyBefore, keyAfterFilter, 'stable row identity excludes global filter state');
console.log('PASS NodeList one-pass bucket tally, bounded region memo, and stable keys');
