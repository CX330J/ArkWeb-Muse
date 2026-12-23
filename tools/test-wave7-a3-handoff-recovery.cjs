'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2] ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.resolve(__dirname, '../entry/src/main/ets');
const source = name => fs.readFileSync(path.join(root, name + '.ets'), 'utf8');
const compileEts = (text, bindings = {}) => {
  const module = { exports: {} };
  const output = ts.transpileModule(text, { compilerOptions: {
    target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
  } }).outputText;
  new Function('require', 'module', 'exports', ...Object.keys(bindings), output)(
    () => ({}), module, module.exports, ...Object.values(bindings));
  return module.exports;
};
const policy = compileEts(source('web/HandoffGatePolicy'));
const nav = compileEts(source('web/HandoffNavigation'));
const enhancementSource = source('web/WebEnhancementScripts');
const enhancementModule = { exports: {} };
const enhancementOutput = ts.transpileModule(enhancementSource, { compilerOptions: {
  target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
} }).outputText;
new Function('require', 'module', 'exports', enhancementOutput)(name => ({
  '../core/notifications/NotificationModels': {
    SESSION_COOLDOWN_MS: 1000, TAG_COOLDOWN_MS: 1000, TITLE_STARTUP_GRACE_MS: 1000
  },
  './WebLifecycle': {},
  './WebNotificationKeyboard': { NOTIFICATION_KEYBOARD_INTENT_JS: '' },
  './WebNotificationReceivers': {},
  './WebNotificationContent': {}
})[name] || {}, enhancementModule, enhancementModule.exports);
const enhancement = enhancementModule.exports;
const host = source('web/MuseWebHost');

// ---- Pure policy -----------------------------------------------------------
assert.equal(policy.isValidRecoveryEpoch(0), true);
assert.equal(policy.isValidRecoveryEpoch(7), true);
assert.equal(policy.isValidRecoveryEpoch(-1), false);
assert.equal(policy.isValidRecoveryEpoch(1.5), false);
assert.equal(policy.shouldSignalRetainedPageRecovery(true, true, 4, 3), true);
assert.equal(policy.shouldSignalRetainedPageRecovery(true, true, 3, 3), false);
assert.equal(policy.shouldSignalRetainedPageRecovery(false, true, 4, 3), false);
assert.equal(policy.shouldSignalRetainedPageRecovery(true, false, 4, 3), false);
assert.equal(policy.shouldControlledReloadRetainedPage(true, true, true, true, false, false, 5, 4), true);
assert.equal(policy.shouldControlledReloadRetainedPage(true, true, true, true, true, false, 5, 4), false,
  'unsaved input blocks a controlled reload');
assert.equal(policy.shouldControlledReloadRetainedPage(true, true, true, true, false, true, 5, 4), false,
  'active stream blocks a controlled reload');
assert.equal(policy.shouldControlledReloadRetainedPage(true, true, true, true, false, false, 5, 5), false,
  'one controlled reload per epoch');
assert.equal(policy.shouldControlledReloadRetainedPage(true, true, false, true, false, false, 5, 4), false,
  'only a fatal page error may reload');
assert.equal(policy.shouldControlledReloadRetainedPage(true, true, true, false, false, false, 5, 4), false,
  'only a safe GET URL may reload');

// ---- HandoffNavigation epoch refresh / GET proof ---------------------------
{
  const n = new nav.HandoffNavigation();
  const request = { getRequestMethod: () => 'GET' };
  n.request('https://muse.ai/chat/1', 5, request);
  assert.equal(n.begin('https://muse.ai/chat/1', 5), true);
  assert.equal(n.hasSafeReloadMethod(), true, 'GET navigation is safe to reload');
  assert.equal(n.refreshForGateOpen(7, true), true, 'gate reopen refreshes the retained epoch');
  assert.equal(n.refreshForGateOpen(6, true), false, 'an older epoch cannot move backwards');
  assert.equal(n.refreshForGateOpen(8, false), false, 'a closed gate cannot refresh');

  const post = new nav.HandoffNavigation();
  post.request('https://muse.ai/chat/1', 5, { getRequestMethod: () => 'POST' });
  post.begin('https://muse.ai/chat/1', 5);
  assert.equal(post.hasSafeReloadMethod(), false, 'POST is never reloaded');

  const failed = new nav.HandoffNavigation();
  failed.request('https://muse.ai/chat/1', 5, request);
  failed.begin('https://muse.ai/chat/1', 5);
  failed.failDocument(false, false);
  assert.equal(failed.refreshForGateOpen(6, true), false, 'a failed document is not revived');
}

// ---- Signal script ---------------------------------------------------------
{
  const dispatched = [];
  const hints = [];
  const window = {
    dispatchEvent(event) { dispatched.push('window:' + event.type); return true; },
    __museReconnectHint(epoch) { hints.push(epoch); }
  };
  const document = { dispatchEvent(event) { dispatched.push('document:' + event.type); return true; } };
  class Event { constructor(type) { this.type = type; } }
  class CustomEvent { constructor(type, init) { this.type = type; this.detail = init && init.detail; } }
  const context = { window, document, Event, CustomEvent };
  const first = vm.runInNewContext(policy.buildRetainedPageRecoverySignalScript(9), context);
  assert.equal(first, '1');
  assert.equal(dispatched.filter(item => item.endsWith(':online')).length, 2,
    'online dispatched on window and document');
  assert.ok(dispatched.includes('window:muse:gate-open'));
  assert.deepEqual(hints, [9]);
  const second = vm.runInNewContext(policy.buildRetainedPageRecoverySignalScript(9), context);
  assert.equal(second, '0', 'recovery signal is idempotent per epoch');
  assert.equal(vm.runInNewContext(policy.buildRetainedPageRecoverySignalScript(-1), context), '0',
    'an invalid epoch never signals');
}

// ---- Probe script ----------------------------------------------------------
function probe(location, options = {}) {
  const inputs = options.inputs || [];
  const stream = options.stream || false;
  const document = {
    querySelector(selector) {
      return stream && selector.indexOf('aria-busy') >= 0 ? {} : null;
    },
    querySelectorAll(selector) {
      return selector.indexOf('textarea') >= 0 ? inputs : [];
    }
  };
  const window = { location, __museHandoffFatal: options.fatal ? 1 : 0 };
  return vm.runInNewContext(policy.buildRetainedPageRecoveryProbeScript(), { window, document });
}
const safeLocation = { protocol: 'https:', hostname: 'muse.ai', port: '',
  pathname: '/chat/1', search: '', hash: '' };
assert.equal(probe(safeLocation, { fatal: false }), '0');
assert.equal(probe(safeLocation, { fatal: true }), '2');
assert.equal(probe({ ...safeLocation, hostname: 'evil.example' }, { fatal: true }), '1');
assert.equal(probe({ ...safeLocation, protocol: 'http:' }, { fatal: true }), '1');
assert.equal(probe({ ...safeLocation, pathname: '/api/auth/callback' }, { fatal: true }), '1');
assert.equal(probe({ ...safeLocation, search: '?access_token=abc' }, { fatal: true }), '1');
assert.equal(probe(safeLocation, { fatal: true, stream: true }), '1',
  'an active stream blocks the controlled reload');
assert.equal(probe(safeLocation, { fatal: true,
  inputs: [{ tagName: 'TEXTAREA', value: 'unsent draft' }] }), '1',
  'unsaved text blocks the controlled reload');
assert.equal(probe(safeLocation, { fatal: true,
  inputs: [{ tagName: 'INPUT', type: 'checkbox', value: 'on' }] }), '2',
  'non-text input controls are ignored');
assert.equal(probe(safeLocation, { fatal: true,
  inputs: [{ tagName: 'INPUT', type: 'text', value: '   ' }] }), '2',
  'whitespace-only text is not unsaved input');

// ---- Document-start fatal chunk watcher ------------------------------------
{
  const listeners = new Map();
  const window = {
    __museHandoffFatal: undefined,
    addEventListener(type, callback) { listeners.set(type, callback); }
  };
  const document = { addEventListener() {} };
  const location = { hostname: 'muse.ai' };
  vm.runInNewContext(enhancement.HANDOFF_PAGE_WATCH_JS, { window, document, location });
  assert.equal(window.__museHandoffFatal, 0);
  listeners.get('error')({ target: { tagName: 'SCRIPT', src: 'https://muse.ai/_next/static/chunks/a.js' } });
  assert.equal(window.__museHandoffFatal, 1, 'a failed Next.js chunk marks the page fatal');
  window.__museHandoffFatal = 0;
  listeners.get('unhandledrejection')({ reason: { name: 'ChunkLoadError', message: 'Loading chunk 9 failed' } });
  assert.equal(window.__museHandoffFatal, 1, 'a ChunkLoadError rejection marks the page fatal');
  assert.equal(enhancement.buildDefaultEnhancementScripts()
    .some(item => item.script === enhancement.HANDOFF_PAGE_WATCH_JS), true,
  'the fatal chunk watcher is injected at document start');
}

// ---- Host helper wiring ----------------------------------------------------
function hostMethod(name) {
  const offset = host.indexOf('\n  private ' + name + '(');
  assert.ok(offset >= 0, name);
  const ast = ts.createSourceFile('test.ts', 'class Host {' + host.slice(offset),
    ts.ScriptTarget.Latest, true);
  return ast.statements[0].members[0].getText(ast);
}
const helperSource = 'class Host {\n' + [
  'signalRetainedPageRecovery', 'probeRetainedPageRecovery', 'controlledReloadRetainedPage',
  'currentUrlSafe'
].map(hostMethod).join('\n') + '\n} exports.Host = Host;';
const noop = () => {};
const helperModule = { exports: {} };
const helperBindings = {
  ...policy, ...nav, TAG: 'test', WebEgressGate: { isOpen: () => true, generation: () => 5 },
  appLogger: { info: noop, warn: noop, debug: noop }, isMuseOrigin: url => url.startsWith('https://muse.ai/'),
  isFilePickerActive: () => false
};
const helperOutput = ts.transpileModule(helperSource, { compilerOptions: {
  target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
} }).outputText;
new Function('require', 'module', 'exports', ...Object.keys(helperBindings), helperOutput)(
  () => ({}), helperModule, helperModule.exports, ...Object.values(helperBindings));
const Host = helperModule.exports.Host;

(async () => {
  {
    const scripts = [];
    const reloads = [];
    const h = new Host();
    Object.assign(h, {
      disposed: false, lastRetainedRecoverySignalEpoch: -1, retainedRecoveryProbeEpoch: -1,
      controlledReloadEpoch: -1, canTouchController: () => true,
      controller: { runJavaScript(script) {
        scripts.push(script);
        return Promise.resolve(script.indexOf('__museHandoffFatal') >= 0 ? '"2"' : '1');
      } },
      // The live safety re-read is a separate second probe; this harness only
      // exercises the first probe → reload handoff, so promote directly.
      recheckRetainedPageLiveSafety(epoch) { this.controlledReloadRetainedPage(epoch); },
      controlledReloadRetainedPage(epoch) { reloads.push(epoch); }
    });
    h.signalRetainedPageRecovery(true, 5);
    h.signalRetainedPageRecovery(true, 5);
    assert.equal(scripts.filter(script => script.indexOf('__museHandoffRecoveryEpoch') >= 0).length, 1,
      'one recovery signal per epoch');
    h.probeRetainedPageRecovery(true, 5);
    h.probeRetainedPageRecovery(true, 5);
    await Promise.resolve();
    await Promise.resolve();
    assert.deepEqual(reloads, [5], 'probe result "2" triggers exactly one controlled reload');
    assert.equal(h.lastRetainedRecoverySignalEpoch, 5);
    assert.equal(h.retainedRecoveryProbeEpoch, 5);
  }
  {
    const loads = [];
    const invalidations = [];
    const h = new Host();
    Object.assign(h, {
      disposed: false, nativeForeground: true, webSurfaceVisible: true, proxyGateReady: true,
      controlledReloadEpoch: -1, lastRealUrl: '', firstLoadCompleted: true, needsReloadOnGateOpen: true,
      canTouchController: () => true,
      controller: { getUrl: () => 'https://muse.ai/chat/1' },
      navigation: { hasSafeReloadMethod: () => true },
      isRetryableDocument: () => true,
      invalidateBlankless(reason) { invalidations.push(reason); },
      markLoadStarted: noop,
      dispatchBlanklessLoad(target) { loads.push(target); }
    });
    h.controlledReloadRetainedPage(5);
    h.controlledReloadRetainedPage(5);
    assert.deepEqual(loads, ['https://muse.ai/chat/1'], 'one controlled reload per gate epoch');
    assert.deepEqual(invalidations, ['retained_reload']);
    assert.equal(h.firstLoadDone, true);
    assert.equal(h.lastRealUrl, 'https://muse.ai/chat/1');

    const unsafe = new Host();
    Object.assign(unsafe, {
      disposed: false, nativeForeground: true, webSurfaceVisible: true, proxyGateReady: true,
      controlledReloadEpoch: -1, lastRealUrl: '', firstLoadCompleted: true, needsReloadOnGateOpen: true,
      canTouchController: () => true,
      controller: { getUrl: () => 'https://muse.ai/auth/callback' },
      navigation: { hasSafeReloadMethod: () => true },
      isRetryableDocument: () => false,
      invalidateBlankless: noop, markLoadStarted: noop,
      dispatchBlanklessLoad(target) { loads.push(target); }
    });
    unsafe.controlledReloadRetainedPage(5);
    assert.deepEqual(loads, ['https://muse.ai/chat/1'], 'unsafe auth URLs never reload');
  }

  // Wiring + superseded abort separation.
  assert.match(host, /this\.navigation\.refreshForGateOpen\(gateEpoch, WebEgressGate\.isOpen\(\)\)/);
  assert.match(host, /this\.signalRetainedPageRecovery\(retained, gateEpoch\)/);
  assert.match(host, /this\.probeRetainedPageRecovery\(retained, gateEpoch\)/);
  assert.match(host, /code === -3 && this\.navigationSuperseded && event\.request\.isMainFrame\(\)/,
    'account-switch ERR_ABORTED is classified before transient handling');
  assert.match(host, /host superseded end ignored/,
    'a superseded onPageEnd never looks like a healthy load');
  assert.match(host, /navigationSuperseded = true/);
  assert.match(host, /this\.navigationSuperseded = false;[\s\S]{0,40}this\.supersededAborted = false;[\s\S]{0,40}this\.trackContinuityRoute\(event\.url\)/,
    'a real new navigation clears superseded markers');
  console.log('PASS wave7 A3 handoff: epoch refresh, page signal, controlled GET reload and superseded abort separation');
})().catch(error => { console.error(error); process.exit(1); });
