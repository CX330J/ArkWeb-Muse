// Exercises the injected scripts without network or account state.
const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2] || path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));

const Module = require('node:module');
require.extensions['.ets'] = (module, filename) => {
  const result = ts.transpileModule(readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  });
  module._compile(result.outputText, filename);
};
const originalLoad = Module._load;
Module._load = function (name, parent, isMain) {
  if (name === '@kit.ArkWeb') return { webview: {} };
  return originalLoad.call(this, name, parent, isMain);
};
const scripts = require('../entry/src/main/ets/web/WebEnhancementScripts.ets');
const sheetScript = scripts.buildDefaultEnhancementScripts()
  .find(entry => entry.script.includes('__museSheetReplacementObserved')).script;
assert.ok(scripts.HOVER_FIX_JS.includes('.w-full.transition-transform.duration-300{transition-duration:1ms!important;transition-delay:0ms!important}'));
assert.ok(scripts.HOVER_FIX_JS.includes('.translate-x-full,'));
assert.ok(scripts.HOVER_FIX_JS.includes('.-translate-x-full{visibility:hidden!important}'));
const replacement = 'data-muse-sheet-replacement';
const retiring = 'data-muse-sheet-retiring';

function mountFixture() {
  const body = { children: [] };
  const observed = new Map();
  const changes = [];
  let callback;
  class FakeMutationObserver {
    constructor(handle) { callback = handle; }
    observe(node, options) { observed.set(node, options); }
    disconnect() { observed.clear(); }
  }
  vm.runInNewContext(sheetScript, { window: {}, document: { body }, MutationObserver: FakeMutationObserver });

  function slot(name, initialState) {
    const attributes = new Map([['data-state', initialState]]);
    return {
      nodeType: 1, parentNode: null,
      matches: selector => selector === '[data-slot="' + name + '"]',
      getAttribute: key => attributes.get(key),
      setAttribute(key, value) {
        attributes.set(key, value);
        if (observed.get(this)?.attributeFilter?.includes(key)) changes.push({ type: 'attributes' });
      },
      removeAttribute: key => attributes.delete(key),
      get previousElementSibling() { return body.children[body.children.indexOf(this) - 1]; }
    };
  }
  function mount() {
    const pair = [slot('sheet-overlay', 'open'), slot('sheet-content', 'open')];
    for (const node of pair) node.parentNode = body;
    body.children.push(...pair);
    changes.push({ type: 'childList', addedNodes: pair, removedNodes: [] });
    return pair;
  }
  function state(pair, value) {
    for (const node of pair) node.setAttribute('data-state', value);
  }
  function detach(pair) {
    for (const node of pair) {
      node.parentNode = null;
      body.children.splice(body.children.indexOf(node), 1);
    }
    changes.push({ type: 'childList', addedNodes: [], removedNodes: pair });
  }
  return { mount, state, detach, flush: () => { if (changes.length) callback(changes.splice(0)); } };
}

function expectMarker(pair, name, present) {
  for (const node of pair) assert.equal(node.getAttribute(name) === '', present, name);
}

for (const split of [false, true]) {
  const fixture = mountFixture();
  const first = fixture.mount();
  fixture.flush();
  fixture.state(first, 'closed');
  if (split) fixture.flush();
  const next = fixture.mount();
  fixture.flush();
  expectMarker(first, retiring, true);
  expectMarker(next, replacement, true);
  fixture.detach(first);
  fixture.flush();
  expectMarker(next, replacement, true);
  fixture.state(next, 'closed');
  fixture.flush();
  expectMarker(next, replacement, false);
  console.log('PASS sheet replacement ' + (split ? 'across two commits' : 'in one commit'));
}

{
  const fixture = mountFixture();
  const first = fixture.mount();
  fixture.flush();
  const stacked = fixture.mount();
  fixture.flush();
  expectMarker(stacked, replacement, false);
  fixture.state(stacked, 'closed');
  fixture.flush();
  expectMarker(first, replacement, false);
  expectMarker(stacked, retiring, false);
  fixture.state(first, 'closed');
  fixture.detach(first);
  fixture.flush();
  const later = fixture.mount();
  fixture.flush();
  expectMarker(later, replacement, false);
  console.log('PASS stacked sheets and fresh opens preserve normal motion');
}

{
  const fixture = mountFixture();
  const first = fixture.mount();
  fixture.flush();
  fixture.state(first, 'closed');
  fixture.flush();
  fixture.state(first, 'open');
  fixture.flush();
  expectMarker(first, replacement, false);
  expectMarker(first, retiring, false);
  console.log('PASS reopening a closing sheet clears stale replacement state');
}

for (const useIdle of [true, false]) {
  const raf = [], reports = [], callbacks = [], timers = [];
  let time = 100;
  let pointerup;
  const window = { PointerEvent() {}, addEventListener() {} };
  if (useIdle) window.requestIdleCallback = callback => callbacks.push(callback);
  const document = { readyState: 'loading', addEventListener: (name, callback) => {
    if (name === 'pointerup') pointerup = callback;
  } };
  vm.runInNewContext(scripts.WEB_PERF_PROBE_JS, {
    window, document, location: { hostname: 'muse.ai' }, performance: { now: () => time },
    console: { info: line => reports.push(line) }, requestAnimationFrame: callback => raf.push(callback),
    setTimeout: callback => timers.push(callback)
  });
  pointerup();
  time += 17;
  raf.shift()();
  assert.deepEqual(reports, []);
  pointerup();
  time += 12;
  raf.shift()();
  const deferred = useIdle ? callbacks : timers;
  assert.equal(deferred.length, 1);
  deferred.shift()();
  assert.deepEqual(reports, ['[MUSE_PERF] tap=12 maxTap=17 taps=2']);
  pointerup();
  raf.shift()();
  assert.equal(deferred.length, 0);
  time += 3000;
  pointerup();
  raf.shift()();
  assert.equal(deferred.length, 1);
  console.log('PASS tap logging skips the render frame with ' + (useIdle ? 'idle' : 'timer') + ' scheduling');
}
