'use strict';

// Controlled contract + probe-count comparison for the icon navigation observer.
// The old source is loaded from HEAD so the count compares the exact prior
// implementation with the current production payload under the same fixture.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const cp = require('node:child_process');
const vm = require('node:vm');
const ts = require(process.argv[2] ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.resolve(__dirname, '../entry/src/main/ets');
const imports = {
  '../core/notifications/NotificationModels': {
    SESSION_COOLDOWN_MS: 1000, TAG_COOLDOWN_MS: 1000, TITLE_STARTUP_GRACE_MS: 1000
  },
  './WebLifecycle': {},
  './WebNotificationKeyboard': { NOTIFICATION_KEYBOARD_INTENT_JS: '' },
  './WebNotificationReceivers': {},
  './WebNotificationContent': {}
};
function compile(source) {
  const module = { exports: {} };
  const js = ts.transpileModule(source, {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText;
  new Function('require', 'module', 'exports', js)(name => {
    assert.ok(Object.hasOwn(imports, name), 'unexpected dependency: ' + name);
    return imports[name];
  }, module, module.exports);
  return module.exports;
}
function currentScripts() {
  return compile(fs.readFileSync(path.join(root, 'web/WebEnhancementScripts.ets'), 'utf8'));
}
// The probe cache shipped in 0273025, so HEAD is no longer an uncached
// baseline. Compare against the last revision before that commit.
const UNCACHED_BASELINE = '0273025^';
function baselineScripts() {
  const source = cp.execFileSync('git', [
    'show', UNCACHED_BASELINE + ':entry/src/main/ets/web/WebEnhancementScripts.ets'
  ], { cwd: path.resolve(__dirname, '..'), encoding: 'utf8' });
  return compile(source);
}
function fixture() {
  const listeners = new Set();
  const tasks = new Map();
  const frames = new Map();
  const observers = [];
  let seq = 0;
  let probeCalls = 0;
  let closestCalls = 0;
  function target(extra = {}) {
    const owner = {
      addEventListener(type, fn, opts) {
        listeners.add({ owner, type, fn, once: opts?.once === true });
      },
      removeEventListener(type, fn) {
        for (const item of [...listeners]) {
          if (item.owner === owner && item.type === type && item.fn === fn) listeners.delete(item);
        }
      },
      ...extra
    };
    return owner;
  }
  const node = tag => ({
    nodeType: 1,
    nodeName: tag.toUpperCase(),
    tagName: tag.toUpperCase(),
    isConnected: true,
    style: {},
    matches: () => false,
    closest: () => null,
    querySelector: () => null,
    querySelectorAll: () => []
  });
  const nav = {
    ...node('nav'),
    getBoundingClientRect: () => ({ top: 700, width: 390 })
  };
  const html = {
    ...node('html'),
    querySelectorAll: selector => selector === 'video' ? [] : []
  };
  const document = target({
    documentElement: html,
    head: node('head'),
    readyState: 'complete',
    hidden: false,
    images: [],
    scripts: [],
    activeElement: null,
    querySelectorAll: selector => selector === 'nav' ? [nav] : [],
    querySelector: () => null,
    closest: selector => {
      if (selector === 'nav') closestCalls++;
      return null;
    },
    getElementById: () => ({}),
    getSelection: () => ({ isCollapsed: true })
  });
  class Observer {
    constructor(callback, options) {
      this.callback = callback;
      this.options = options;
      this.targets = new Map();
      observers.push(this);
    }
    observe(targetNode, options) { this.targets.set(targetNode, options); }
    unobserve(targetNode) { this.targets.delete(targetNode); }
    disconnect() { this.targets.clear(); }
  }
  const window = target({
    innerWidth: 390,
    innerHeight: 800,
    MutationObserver: Observer,
    IntersectionObserver: Observer,
    requestIdleCallback(fn) { const id = ++seq; tasks.set(id, fn); return id; },
    cancelIdleCallback(id) { tasks.delete(id); }
  });
  const context = vm.createContext({
    window,
    document,
    location: { hostname: 'muse.ai', origin: 'https://muse.ai', href: 'https://muse.ai/chat/test' },
    MutationObserver: Observer,
    IntersectionObserver: Observer,
    setTimeout(fn) { const id = ++seq; tasks.set(id, fn); return id; },
    clearTimeout(id) { tasks.delete(id); },
    requestAnimationFrame(fn) { const id = ++seq; frames.set(id, fn); return id; },
    cancelAnimationFrame(id) { frames.delete(id); },
    getComputedStyle: () => ({ opacity: '1' }),
    URL,
    console
  });
  function changedNode() {
    const changed = node('div');
    changed.querySelector = selector => {
      if (selector === 'nav') probeCalls++;
      return nav;
    };
    changed.querySelectorAll = () => [];
    return changed;
  }
  return {
    context,
    observers,
    changedNode,
    probeCalls: () => probeCalls,
    closestCalls: () => closestCalls,
    flushFrames() {
      const pending = [...frames.values()];
      frames.clear();
      for (const fn of pending) fn();
    }
  };
}
function run(script, records) {
  const f = fixture();
  vm.runInContext(script.ICON_BOOST_JS, f.context);
  const observer = f.observers.find(item => [...item.targets.values()].some(value => value?.subtree && value.childList));
  assert.ok(observer, 'navigation observer must be installed');
  for (const record of records(f)) observer.callback([record]);
  const beforeFrame = f.probeCalls();
  f.flushFrames();
  return { beforeFrame, afterFrame: f.probeCalls() };
}
const recordCount = 24;
const records = f => Array.from({ length: recordCount }, () => ({
  target: f.context.document,
  addedNodes: [f.changedNode(), f.changedNode()],
  removedNodes: []
}));
const baseline = run(baselineScripts(), records);
const current = run(currentScripts(), records);
assert.equal(baseline.beforeFrame, recordCount, 'baseline callback stops at first hit');
assert.equal(current.beforeFrame, recordCount * 2, 'current callback caches every changed node once');
assert.ok(baseline.afterFrame > current.afterFrame, 'frame phase must avoid duplicate probes');
assert.equal(baseline.afterFrame - current.afterFrame, recordCount,
  'one duplicate probe per record is removed in the frame phase');
const textFixture = fixture();
vm.runInContext(currentScripts().ICON_BOOST_JS, textFixture.context);
const textObserver = textFixture.observers.find(item =>
  [...item.targets.values()].some(value => value?.subtree && value.childList));
assert.ok(textObserver, 'navigation observer must be installed for text churn');
const textClosestBefore = textFixture.closestCalls();
textObserver.callback([{ target: textFixture.context.document,
  addedNodes: [{ nodeType: 3 }], removedNodes: [] }]);
textFixture.flushFrames();
assert.equal(textFixture.closestCalls(), textClosestBefore,
  'text-only churn must not perform a nav closest walk');
console.log(JSON.stringify({
  records: recordCount,
  baselineProbeCalls: baseline.afterFrame,
  currentProbeCalls: current.afterFrame,
  reducedProbeCalls: baseline.afterFrame - current.afterFrame,
  reductionPercent: Number(((baseline.afterFrame - current.afterFrame) / baseline.afterFrame * 100).toFixed(1))
}));
console.log('PASS nav mutation probe cache contract');
