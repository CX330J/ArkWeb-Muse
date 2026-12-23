'use strict';
// Wave C2 — close Post-Wave-A P1/P2 findings in the egress gate, coordinator,
// IME bottom-nav guard and the retained-page live safety re-check.
//
//   1. Native 15 s handoff watchdog cannot be re-armed across its expiry, and
//      the ArkTS gate latches the spent window + reapplies a restarted ingress.
//   2. AppCoordinator treats STICKY_PROBE_BUDGET_EXHAUSTED (-3) as a non-verdict
//      (never a 0 ms timeout) and passes explicit isChained to both batches.
//   3. IME_BOTTOM_NAV_GUARD_JS only hides a genuine bottom nav signature and
//      restores it on visual-viewport-only keyboard dismissal.
//   4. MuseWebHost re-reads live draft/stream/edit safety before a controlled
//      retained-page reload instead of hardcoding false flags.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.env.ARKWEB_TYPESCRIPT ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = rel => fs.readFileSync(path.join(root, rel), 'utf8');
const readRaw = rel => fs.readFileSync(path.resolve(__dirname, '..', rel), 'utf8');

function compileEts(rel, bindings = {}, mocks = {}) {
  const module = { exports: {} };
  const output = ts.transpileModule(read(rel), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText;
  new Function('require', 'module', 'exports', ...Object.keys(bindings), output)(
    name => (Object.prototype.hasOwnProperty.call(mocks, name) ? mocks[name] : {}),
    module, module.exports, ...Object.values(bindings));
  return module.exports;
}

// ---------------------------------------------------------------------------
// Shared fixture: a fresh WebEgressGate module per scenario.
// ---------------------------------------------------------------------------
function loadGate() {
  let seq = 0;
  const timers = new Map();
  const state = { failApply: false, lastRule: '', applyCalls: 0 };
  const native = {
    port: 17890,
    blockCalls: [],
    routeCalls: [],
    routeOk: true,
    webEgressPort() { return this.port; },
    webEgressBlock(handoff) { this.blockCalls.push(!!handoff); },
    webEgressRoute(port, networkId) { this.routeCalls.push([port, networkId]); return this.routeOk; }
  };
  const ProxyConfig = class { clearImplicitRules() {} insertProxyRule(rule) { this.rule = rule; } };
  const ProxyController = {
    applyProxyOverride(config, callback) {
      state.applyCalls++;
      if (state.failApply) {
        if (callback) { callback({ message: 'denied' }); }
        return;
      }
      state.lastRule = config.rule;
      if (callback) { callback(); }
    }
  };
  const AppStorage = { get: key => key === 'muse_advanced_security_udp_disabled' ? true : undefined };
  const module = { exports: {} };
  const output = ts.transpileModule(read('proxy/core/WebEgressGate.ets'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText;
  const mocks = {
    '@kit.ArkWeb': { webview: { ProxyConfig, ProxyController } },
    '@kit.BasicServicesKit': {},
    'libmihomo.so': { default: native },
    '../../core/logging/SafeLogger': { appLogger: { info() {}, warn() {}, error() {} } }
  };
  new Function('require', 'module', 'exports', 'AppStorage', 'setTimeout', 'clearTimeout', 'Date', output)(
    name => mocks[name] || {},
    module, module.exports, AppStorage,
    (callback) => { timers.set(++seq, callback); return seq; },
    id => { timers.delete(id); },
    Date);
  return { ...module.exports, native, state };
}

// ---------------------------------------------------------------------------
// 1. Gate: handoff expiry latch, no re-arm, port drift reapply, fail closed.
// ---------------------------------------------------------------------------
(async () => {
  {
    const { WebEgressGate: gate, native } = loadGate();
    await gate.initialize();
    assert.equal(gate.isProtected(), true, 'ingress applies');
    assert.equal(gate.open(true, 17890, 3, 'route-key'), true, 'verified route opens');

    gate.beginHandoff();
    assert.equal(gate.isWaitingForRoute(), true, 'live handoff pauses');
    gate.handoffWaitDeadlineAt = Date.now() - 1;
    assert.equal(gate.isWaitingForRoute(), false, 'the bounded 15 s wait expires');
    assert.ok(gate.handoffExpiredEpoch >= 0, 'the spent window is latched for this epoch');

    native.blockCalls.length = 0;
    gate.beginHandoff();
    gate.beginHandoff();
    gate.beginHandoff();
    assert.ok(native.blockCalls.length >= 1, 'repeated expired handoffs hard-block');
    assert.deepEqual(native.blockCalls, native.blockCalls.map(() => false),
      'an expired handoff may only issue hard blocks, never a re-armed pause');

    // A verified route still opens, clears the latch, and a NEW handoff can arm
    // (the previous transition is over).
    assert.equal(gate.open(true, 17890, 3, 'route-key'), true, 'verified route opens after expiry');
    native.blockCalls.length = 0;
    gate.beginHandoff();
    assert.deepEqual(native.blockCalls, [true], 'a fresh handoff arms exactly one new pause');
  }
  {
    const { WebEgressGate: gate, native, state } = loadGate();
    await gate.initialize();
    assert.equal(state.lastRule, 'http://127.0.0.1:17890');
    // Native ingress restarted on a new ephemeral port.
    native.port = 32001;
    assert.equal(gate.open(true, 32001, 3, 'route-key-2'), false,
      'open fails closed while the ArkWeb override points at the old port');
    await Promise.resolve();
    await Promise.resolve();
    await Promise.resolve();
    assert.equal(state.lastRule, 'http://127.0.0.1:32001',
      'reapplyProxyOverride re-reads webEgressPort() after an ingress restart');
    assert.equal(gate.isProtected(), true, 'the override is re-established');
    assert.equal(gate.open(true, 32001, 3, 'route-key-2'), true, 'routing resumes on the new port');
  }
  {
    const { WebEgressGate: gate, native, state } = loadGate();
    await gate.initialize();
    state.failApply = true;
    native.port = 33000;
    let rejected = false;
    try {
      await gate.reapplyProxyOverride();
    } catch (err) {
      rejected = true;
    }
    assert.equal(rejected, true, 'applyProxyOverride failure rejects');
    assert.equal(gate.isProtected(), false, 'a failed override keeps ingress unready');
    assert.ok(native.blockCalls.includes(false), 'a failed override explicitly hard-blocks the native gate');
  }

  // Native contract: the paused-proxy re-entry branch never slides resumeBy.
  const cpp = readRaw('entry/src/main/cpp/web_egress_gate.cpp');
  const blockBody = cpp.slice(cpp.indexOf('void BlockWebEgressGate(bool handoff)'));
  assert.match(blockBody,
    /if \(handoff && gate\.pausedProxyPort > 0\) \{[\s\S]*?if \(gate\.resumeBy <= 0 \|\| now >= gate\.resumeBy\) \{[\s\S]*?BlockLocked\(gate\);/,
    'native re-entry hard-blocks once the original deadline elapsed');
  const pausedBranch = blockBody.slice(blockBody.indexOf('gate.pausedProxyPort > 0'),
    blockBody.indexOf('gate.route.upstreamPort > 0'));
  assert.doesNotMatch(pausedBranch, /resumeBy = now \+ HANDOFF_WAIT_MS/,
    'native re-entry never extends resumeBy for the paused proxy window');
  console.log('PASS C2-1 handoff expiry latch, no re-arm, ingress reapply and fail-closed override');

  // -------------------------------------------------------------------------
  // 2. AppCoordinator: -3 budget sentinel and explicit isChained.
  // -------------------------------------------------------------------------
  const appSrc = read('app/AppCoordinator.ets');
  assert.match(appSrc, /import \{ STICKY_PROBE_BUDGET_EXHAUSTED \} from '\.\.\/proxy\/chain\/StickyHealthController'/);
  assert.match(appSrc,
    /if \(delay === STICKY_PROBE_BUDGET_EXHAUSTED\) \{[\s\S]{0,260}this\.publish\(\);[\s\S]{0,120}this\.toast\('测速预算不足，请稍后重试'\);/,
    'single-node ping handles budget exhaustion distinctly from offline');
  assert.match(appSrc,
    /if \(delayMs === PROBE_OFFLINE \|\| delayMs === STICKY_PROBE_BUDGET_EXHAUSTED\) \{\s*return;/,
    'applyNodeDelay never paints a -3 as a 0 ms timeout');
  assert.match(appSrc,
    /else if \(delay === STICKY_PROBE_BUDGET_EXHAUSTED\) \{[\s\S]{0,160}budgetExhausted\+\+;/,
    'batch scan counts budget exhaustion without recording a dead delay');
  assert.match(appSrc,
    /runBoundedBatch<string>\(scanRemaining[\s\S]{0,4000}this\.proxySnapshot\.mode === ProxyMode\.CHAINED\)/,
    'the main batch scan passes explicit isChained');
  assert.match(appSrc,
    /runBoundedBatch<string>\(unseen[\s\S]{0,300}this\.proxySnapshot\.mode === ProxyMode\.CHAINED\)/,
    'the replenish batch scan passes explicit isChained');

  const offset = appSrc.indexOf('\n  private applyNodeDelay(');
  assert.ok(offset > 0, 'applyNodeDelay exists');
  const ast = ts.createSourceFile('test.ts', 'class C {' + appSrc.slice(offset),
    ts.ScriptTarget.Latest, true);
  const methodText = ast.statements[0].members[0].getText(ast);
  const cls = { exports: {} };
  const applyOut = ts.transpileModule('class C {' + methodText + '\n} exports.C = C;', {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText;
  new Function('require', 'module', 'exports', 'PROBE_OFFLINE', 'STICKY_PROBE_BUDGET_EXHAUSTED',
    'applyDelaysToNodes', applyOut)(
    () => ({}), cls, cls.exports, -2, -3,
    (nodes, delays) => nodes.map(node => ({ name: node.name, delay: delays.has(node.name) ? delays.get(node.name) : node.delay })));
  const coordinator = new cls.exports.C();
  coordinator.nodes = [{ name: 'a', delay: -1 }];
  coordinator.applyNodeDelay('a', -3);
  assert.equal(coordinator.nodes[0].delay, -1, 'budget exhaustion (-3) is not written as 0');
  coordinator.applyNodeDelay('a', -2);
  assert.equal(coordinator.nodes[0].delay, -1, 'offline (-2) is not written as 0');
  coordinator.applyNodeDelay('a', -1);
  assert.equal(coordinator.nodes[0].delay, 0, 'a real timeout (-1) still paints 0 ms');
  coordinator.applyNodeDelay('a', 123);
  assert.equal(coordinator.nodes[0].delay, 123, 'a positive sample is stored');
  console.log('PASS C2-2 budget sentinel (-3) handling and explicit isChained wiring');

  // -------------------------------------------------------------------------
  // 3. IME bottom-nav guard: genuine signature only + visual dismissal.
  // -------------------------------------------------------------------------
  const scripts = compileEts('web/WebEnhancementScripts.ets', {}, {
    '../core/notifications/NotificationModels': {
      SESSION_COOLDOWN_MS: 1000, TAG_COOLDOWN_MS: 1000, TITLE_STARTUP_GRACE_MS: 1000
    },
    './WebLifecycle': {},
    './WebNotificationKeyboard': { NOTIFICATION_KEYBOARD_INTENT_JS: '' },
    './WebNotificationReceivers': {},
    './WebNotificationContent': {}
  });
  const GUARD_SEL = 'nav,[role=tablist],footer,[role=navigation],[role=toolbar]';

  function makeImeEnv(innerHeight, visualHeight) {
    let vh = innerHeight;
    let vvh = visualHeight;
    const listeners = new Map();
    const navs = [];
    const bars = [];
    let observer = null;
    let observerReady = false;
    const add = (key, cb) => { if (!listeners.has(key)) listeners.set(key, []); listeners.get(key).push(cb); };
    const fire = (key, event) => { for (const cb of listeners.get(key) || []) cb(event); };
    const makeStyle = () => {
      const values = new Map([['visibility', '']]);
      const priorities = new Map();
      return {
        getPropertyValue: key => values.get(key) || '',
        getPropertyPriority: key => priorities.get(key) || '',
        setProperty: (key, value, priority) => {
          values.set(key, value);
          if (priority) priorities.set(key, priority); else priorities.delete(key);
        },
        removeProperty: key => { values.delete(key); priorities.delete(key); }
      };
    };
    const makeNav = (role, top) => {
      const nav = {
        nodeType: 1, isConnected: true, top, width: 390, role, style: makeStyle(),
        matches: selector => selector.split(',').map(part => part.trim()).includes(role),
        contains: () => false, closest: () => null, getAttribute: () => null,
        getBoundingClientRect: () => ({ top: nav.top, width: nav.width }),
        querySelectorAll: () => []
      };
      navs.push(nav);
      return nav;
    };
    const makeBar = (buttons, top) => {
      const bar = {
        nodeType: 1, isConnected: true, top, width: 390, style: makeStyle(),
        matches: () => false, contains: () => false, closest: () => null,
        getAttribute: name => name === 'style' ? 'position: fixed; bottom: 0;' : null,
        getBoundingClientRect: () => ({ top: bar.top, width: bar.width }),
        querySelectorAll: selector => selector.indexOf('button') >= 0 ?
          Array.from({ length: buttons }, (_, i) => ({ nodeType: 1, i })) : []
      };
      bars.push(bar);
      return bar;
    };
    const document = {
      documentElement: {}, activeElement: null,
      addEventListener: (type, cb) => add('document:' + type, cb),
      querySelectorAll: selector => {
        if (selector === GUARD_SEL) return navs.filter(nav => nav.isConnected !== false);
        if (selector === 'div,header,section,ul,aside') return bars.filter(bar => bar.isConnected !== false);
        return [];
      }
    };
    const visualViewport = {
      get height() { return vvh; },
      addEventListener: (type, cb) => add('vv:' + type, cb)
    };
    const window = {
      get innerWidth() { return 390; },
      get innerHeight() { return vh; },
      visualViewport,
      addEventListener: (type, cb) => add('window:' + type, cb),
      getComputedStyle: el => ({ position: el && el.position ? el.position : 'static' })
    };
    const context = {
      window, document,
      MutationObserver: class { constructor(cb) { observer = cb; observerReady = true; } observe() {} disconnect() {} },
      setTimeout(cb) { cb(); return 1; }, clearTimeout() {}
    };
    window.MutationObserver = context.MutationObserver;
    const editor = { closest: selector => selector.includes('textarea') ? editor : null, contains: () => false };
    return {
      window, document, context, editor, navs, bars,
      makeNav, makeBar, fire,
      setViewport(nextVh, nextVvh) { vh = nextVh; vvh = nextVvh; },
      run() { vm.runInNewContext(scripts.IME_BOTTOM_NAV_GUARD_JS, context); }
    };
  }

  {
    const env = makeImeEnv(844, 844);
    const nav = env.makeNav('nav', 760);
    env.run();
    env.document.activeElement = env.editor;
    env.fire('document:focusin', { target: env.editor });
    assert.equal(nav.style.getPropertyValue('visibility'), 'hidden', 'explicit nav hides while editing');
    env.setViewport(814, 455);
    env.fire('vv:resize');
    assert.equal(nav.style.getPropertyValue('visibility'), 'hidden', 'nav stays hidden while keyboard is up');
    env.setViewport(814, 810);
    env.fire('vv:resize');
    assert.equal(nav.style.getPropertyValue('visibility'), '',
      'visual-viewport-only dismissal restores the nav while focus stays in the editor');
    assert.equal(env.document.activeElement, env.editor, 'focus is untouched');
  }
  {
    const env = makeImeEnv(814, 455);
    const toolbar = env.makeBar(3, 435);
    env.run();
    env.window.__museSetImeActive(true);
    assert.equal(toolbar.style.getPropertyValue('visibility'), '',
      'a 3-control fixed toolbar is not a bottom navigation signature');
    env.window.__museSetImeActive(false);
  }
  {
    const env = makeImeEnv(814, 455);
    const bar = env.makeBar(4, 435);
    env.run();
    env.window.__museSetImeActive(true);
    assert.equal(bar.style.getPropertyValue('visibility'), 'hidden',
      'a fixed bar with >=4 nav controls qualifies and is hidden');
    env.window.__museSetImeActive(false);
    assert.equal(bar.style.getPropertyValue('visibility'), '', 'structural bar restores');
  }
  {
    const env = makeImeEnv(814, 455);
    const sheet = env.makeBar(4, 435);
    sheet.closest = selector => selector && selector.indexOf('dialog') >= 0 ? sheet : null;
    env.run();
    env.window.__museSetImeActive(true);
    assert.equal(sheet.style.getPropertyValue('visibility'), '',
      'dialogs/sheets are excluded even with a full nav signature');
    env.window.__museSetImeActive(false);
  }
  assert.match(scripts.IME_BOTTOM_NAV_GUARD_JS, /navButtonCount\(el\)>=4/,
    'the generic fallback requires >=4 interactive nav controls');
  assert.match(scripts.IME_BOTTOM_NAV_GUARD_JS, /inOverlay\(b\)/,
    'the generic fallback excludes dialogs/sheets');
  assert.match(scripts.IME_BOTTOM_NAV_GUARD_JS, /keyboardDismissed/,
    'visual-viewport-only dismissal is tracked');
  console.log('PASS C2-3 IME bottom-nav signature narrowing and visual-viewport dismissal');

  // -------------------------------------------------------------------------
  // 4. MuseWebHost retained-page live safety re-check.
  // -------------------------------------------------------------------------
  const policy = compileEts('web/HandoffGatePolicy.ets');
  const navMod = compileEts('web/HandoffNavigation.ets');
  const hostSrc = read('web/MuseWebHost.ets');
  assert.match(hostSrc, /hasDraftInput/);
  assert.match(hostSrc, /hasActiveStream/);
  assert.match(hostSrc, /isEditing/);
  assert.match(hostSrc,
    /shouldControlledReloadRetainedPage\(true, WebEgressGate\.isOpen\(\), true, safeGetUrl,\s*unsavedInput \|\| editing, activeStream, epoch, this\.controlledReloadEpoch\)/,
    'the live safety flags gate the controlled reload');
  assert.match(hostSrc, /this\.recheckRetainedPageLiveSafety\(epoch\)/,
    'the async probe re-reads live safety before reloading');
  assert.doesNotMatch(hostSrc,
    /shouldControlledReloadRetainedPage\(true, WebEgressGate\.isOpen\(\), true, safeGetUrl,\s*false, false, epoch/,
    'safety flags are never hardcoded false');

  const methodOffset = hostSrc.indexOf('\n  private controlledReloadRetainedPage(');
  assert.ok(methodOffset > 0);
  const hostAst = ts.createSourceFile('test.ts', 'class Host {' + hostSrc.slice(methodOffset),
    ts.ScriptTarget.Latest, true);
  const controlledText = hostAst.statements[0].members[0].getText(hostAst);
  const helper = { exports: {} };
  const noop = () => {};
  const bindings = {
    ...policy, ...navMod, TAG: 'test',
    WebEgressGate: { isOpen: () => true, generation: () => 5 },
    appLogger: { info: noop, warn: noop, debug: noop },
    isMuseOrigin: url => url.startsWith('https://muse.ai/'),
    isFilePickerActive: () => false
  };
  const helperOut = ts.transpileModule('class Host {' + controlledText + '\n} exports.Host = Host;', {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText;
  new Function('require', 'module', 'exports', ...Object.keys(bindings), helperOut)(
    () => ({}), helper, helper.exports, ...Object.values(bindings));
  const Host = helper.exports.Host;
  function makeHost() {
    const h = new Host();
    h.loads = [];
    h.disposed = false;
    h.nativeForeground = true;
    h.webSurfaceVisible = true;
    h.proxyGateReady = true;
    h.controlledReloadEpoch = -1;
    h.lastRealUrl = '';
    h.firstLoadCompleted = true;
    h.needsReloadOnGateOpen = true;
    h.canTouchController = () => true;
    h.controller = { getUrl: () => 'https://muse.ai/chat/1' };
    h.currentUrlSafe = () => h.controller.getUrl();
    h.navigation = { hasSafeReloadMethod: () => true };
    h.isRetryableDocument = () => true;
    h.invalidateBlankless = noop;
    h.markLoadStarted = noop;
    h.dispatchBlanklessLoad = target => { h.loads.push(target); };
    return h;
  }
  const clean = { hasDraftInput: false, hasActiveStream: false, isEditing: false };
  const safeHost = makeHost();
  safeHost.controlledReloadRetainedPage(5, clean);
  assert.deepEqual(safeHost.loads, ['https://muse.ai/chat/1'], 'clean live safety allows one reload');
  safeHost.controlledReloadRetainedPage(5, clean);
  assert.equal(safeHost.loads.length, 1, 'one reload per gate epoch');
  const draftHost = makeHost();
  draftHost.controlledReloadRetainedPage(5, { hasDraftInput: true, hasActiveStream: false, isEditing: false });
  assert.equal(draftHost.loads.length, 0, 'a live unsent draft blocks the reload');
  const streamHost = makeHost();
  streamHost.controlledReloadRetainedPage(5, { hasDraftInput: false, hasActiveStream: true, isEditing: false });
  assert.equal(streamHost.loads.length, 0, 'a live stream blocks the reload');
  const editHost = makeHost();
  editHost.controlledReloadRetainedPage(5, { hasDraftInput: false, hasActiveStream: false, isEditing: true });
  assert.equal(editHost.loads.length, 0, 'an actively edited field blocks the reload');

  // The live-safety page script itself returns clean/dirty flags.
  const scriptMatch = hostSrc.match(
    /export const RETAINED_PAGE_LIVE_SAFETY_PROBE_SCRIPT\s*:\s*string\s*=\s*(\[[\s\S]*?\]\.join\(''\));/);
  assert.ok(scriptMatch, 'live safety probe script is present');
  const safetyScript = new Function('return ' + scriptMatch[1])();
  const runSafety = opts => {
    const document = {
      activeElement: opts.editing ? { isContentEditable: true, closest: () => null } : null,
      querySelector: selector => opts.stream ? {} : null,
      querySelectorAll: selector => opts.inputs || []
    };
    return vm.runInNewContext(safetyScript, { document, String, JSON });
  };
  assert.equal(runSafety({}), '0,0,0', 'clean page reads no draft/stream/edit');
  assert.equal(runSafety({ inputs: [{ tagName: 'TEXTAREA', value: 'hi' }] }), '1,0,0',
    'unsent text reads hasDraftInput=1');
  assert.equal(runSafety({ stream: true }), '0,1,0', 'active stream reads hasActiveStream=1');
  assert.equal(runSafety({ editing: true }), '0,0,1', 'focused editor reads isEditing=1');
  console.log('PASS C2-4 retained-page live safety re-check before controlled reload');

  console.log('PASS Wave C2 gate / coordinator / IME / retained-reload fixes');
})().catch(error => { console.error(error.stack || error); process.exitCode = 1; });
