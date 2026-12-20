'use strict';

// Execute the production policies and injection payloads with hostile inputs.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2] ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = file => fs.readFileSync(path.join(root, file + '.ets'), 'utf8');
function compile(source, imports = {}) {
  const module = { exports: {} };
  const js = ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
  } }).outputText;
  new Function('require', 'module', 'exports', js)(name => {
    assert.ok(Object.hasOwn(imports, name), 'unexpected dependency: ' + name);
    return imports[name];
  }, module, module.exports);
  return module.exports;
}
const router = compile(read('web/WebSchemeRouter'), {
  '@kit.AbilityKit': {}, '@kit.BasicServicesKit': {
    SuppressWarnings: () => () => {}, SuppressWarningsType: {}, deviceInfo: {}
  }, '@kit.TelephonyKit': {}
});
const logger = compile(read('core/logging/SafeLogger'), {
  '@kit.PerformanceAnalysisKit': {}, '../../contracts/CoreContracts': {},
  '../constants/AppConfig': { APP_LOG_DOMAIN: 0 }
});
const scripts = compile(read('web/WebEnhancementScripts'), {
  '../core/notifications/NotificationModels': { SESSION_COOLDOWN_MS: 1000, TAG_COOLDOWN_MS: 1000, TITLE_STARTUP_GRACE_MS: 1000 }, './WebLifecycle': {},
  './WebNotificationKeyboard': { NOTIFICATION_KEYBOARD_INTENT_JS: '' }, './WebNotificationReceivers': {}, './WebNotificationContent': {}
});
const fast = compile(read('web/WebTurnScrollFastPath'));
let count = 0;
async function test(name, run) { await run(); count++; console.log('PASS ' + name); }

function domFixture(videos = []) {
  const listeners = new Set(), tasks = new Map(), frames = new Map(), idles = new Map();
  const observers = [];
  let seq = 0, reads = 0;
  function target(extra = {}) {
    const captureFlag = opts => opts === true || opts?.capture === true;
    const findListener = (type, fn, capture) => [...listeners].find(l =>
      l.owner === owner && l.type === type && l.fn === fn && l.capture === capture);
    const owner = { addEventListener(type, fn, opts) {
      const capture = captureFlag(opts);
      if (!findListener(type, fn, capture)) listeners.add({ owner, type, fn, capture, once: opts?.once === true });
    }, removeEventListener(type, fn, opts) {
      listeners.delete(findListener(type, fn, captureFlag(opts)));
    }, ...extra };
    return owner;
  }
  const node = tag => ({ nodeType: 1, nodeName: tag.toUpperCase(), tagName: tag.toUpperCase(),
    isConnected: true, matches: () => false, closest: () => null,
    querySelector: () => null, querySelectorAll: () => [] });
  const nav = { ...node('nav'), getBoundingClientRect() { reads++; return { top: 700, width: 390 }; } };
  const html = { ...node('html'), querySelectorAll: s => s === 'video' ? videos : [] };
  const document = target({ documentElement: html, head: node('head'), readyState: 'complete',
    hidden: false, images: [], scripts: [], activeElement: null,
    getElementById: () => ({}), querySelectorAll: s => s === 'nav' ? [nav] : [],
    querySelector: () => null, getSelection: () => ({ isCollapsed: true }) });
  class Observer {
    constructor(callback, options) { this.callback = callback; this.options = options; this.targets = new Map(); observers.push(this); }
    observe(t, opts) { this.targets.set(t, opts); }
    unobserve(t) { this.targets.delete(t); }
    disconnect() { this.targets.clear(); }
  }
  const window = target({ innerWidth: 390, innerHeight: 800, MutationObserver: Observer,
    IntersectionObserver: Observer, requestIdleCallback(fn) { const id = ++seq; idles.set(id, fn); return id; },
    cancelIdleCallback(id) { idles.delete(id); } });
  const context = vm.createContext({ window, document,
    location: { hostname: 'muse.ai', origin: 'https://muse.ai', href: 'https://muse.ai/chat/test' },
    MutationObserver: Observer, IntersectionObserver: Observer,
    setTimeout(fn) { const id = ++seq; tasks.set(id, fn); return id; },
    clearTimeout(id) { tasks.delete(id); },
    requestAnimationFrame(fn) { const id = ++seq; frames.set(id, fn); return id; },
    cancelAnimationFrame(id) { frames.delete(id); },
    getComputedStyle: () => ({ opacity: '1' }), URL, console
  });
  function emit(owner, type, event = {}) {
    for (const l of [...listeners]) {
      if (!listeners.has(l) || l.owner !== owner || l.type !== type) continue;
      if (l.once) listeners.delete(l);
      l.fn.call(owner, event);
    }
  }
  return { context, window, document, observers, tasks, frames, idles, listeners, node, nav,
    reads: () => reads, emit,
    flushTasks() { const pending = [...tasks.values()]; tasks.clear(); for (const fn of pending) fn(); },
    flushFrames() { const pending = [...frames.values()]; frames.clear(); for (const fn of pending) fn(); },
    pending: () => tasks.size + frames.size + idles.size };
}

function video(extra = {}) {
  return { nodeType: 1, tagName: 'VIDEO', paused: false, ended: false,
    isConnected: true, muted: true, autoplay: true, loop: true, controls: false, duration: 30,
    closest: () => null, pause() { this.paused = true; }, play() { this.paused = false; return Promise.resolve(); },
    ...extra };
}

(async () => {
  await test('strict routing rejects authority confusion, control characters and invalid ports', () => {
    const bad = ['https://evil.test\\.muse.ai/chat', 'https://muse.ai\\@evil.test/',
      'https://user@muse.ai/', 'https://muse.ai./', 'https://sub..muse.ai/',
      'https://-bad.muse.ai/', 'https://muse.ai:0/', 'https://muse.ai:65536/',
      'https://muse.ai:/', 'https://muse.ai:443:80/', 'https://muse.ai%2f.evil/',
      'https://muse.ai\t.evil/', 'https://muse.ai/%0aLocation:evil',
      'https://[::1]/', 'https:///muse.ai'];
    for (const value of bad) {
      assert.equal(router.extractWebUrlHost(value), '', value);
      assert.equal(router.evaluateUrlNavigation(value, []).action, router.SchemeActionKind.BLOCK_UNSAFE, value);
      assert.equal(router.evaluateWebViewLoadIntercept(value).action, router.SchemeActionKind.BLOCK_UNSAFE, value);
      assert.equal(router.isAllowedExternalDispatchUrl(value), false, value);
    }
    assert.equal(router.extractWebUrlHost(' HTTPS://APP.MUSE.AI:443/chat?x=1#top '), 'app.muse.ai');
    assert.equal(router.extractWebUrlHost('https://evil.test#@muse.ai/'), 'evil.test');
    assert.equal(router.evaluateUrlNavigation('https://muse.ai.evil.test/', []).action,
      router.SchemeActionKind.OPEN_EXTERNAL_WANT);
  });

  await test('logger removes short/encoded/fragment credentials, JSON cookies, long cookies and PII', () => {
    const cases = [
      ['https://muse.ai/#access_token=short-secret', 'short-secret'],
      ['https://muse.ai/?%61ccess_token=encoded-secret', 'encoded-secret'],
      ['https://muse.ai/sub/short-key', 'short-key'],
      ['https://muse.ai/img/abc-def_0123456789.png', 'abc-def_0123456789'],
      ['Bearer x', 'Bearer x'],
      ['Authorization: SDK-HMAC-SHA256 Access=fixture-private, Signature=private-signature', 'fixture-private'],
      ['Cookie=a=one; b=two', 'b=two'],
      ['contact 13912345678', '13912345678'], ['access-token=xYz', 'xYz'],
      ['{"refresh_token":"short","cookie":"a=one; b=two"}', 'a=one'],
      ['Cookie: ' + 'a'.repeat(3000) + '; tail=private', 'tail=private'],
      ['email=person@example.test phone=13812345678', '13812345678'],
      ['contact person@example.test', 'person@example.test'],
      ['https://person@example.test/path', 'person@'],
      ['sk-' + 'aB9_'.repeat(10), 'aB9_'.repeat(10)]
    ];
    for (const [input, secret] of cases) {
      const out = logger.redactSensitiveText(input);
      assert.equal(out.includes(secret), false, input);
      assert.equal(logger.redactSensitiveText(out), out, 'redaction is idempotent');
    }
    assert.ok(logger.redactSensitiveText('Authorization: Basic dXNlcjpwYXNz').includes('Basic'));
    const benign = 'GET https://muse.ai/api/v1/chats?page=2 status=200';
    assert.equal(logger.redactSensitiveText(benign), benign);
  });

  await test('passive default applies only to root scroll and preserves explicit capture/options', () => {
    const calls = [];
    class Target { addEventListener(...args) { calls.push(args); } }
    const document = new Target(); document.documentElement = new Target(); document.body = new Target();
    const window = new Target();
    vm.runInNewContext(scripts.SCROLL_PERF_JS, { EventTarget: Target, window, document });
    for (const type of ['touchstart', 'touchmove', 'wheel']) {
      document.addEventListener(type, () => {});
      assert.equal(calls.at(-1)[2], undefined);
    }
    document.addEventListener('scroll', () => {});
    assert.equal(calls.at(-1)[2].passive, true);
    const opts = { passive: false, capture: true };
    document.addEventListener('scroll', () => {}, opts);
    assert.equal(calls.at(-1)[2], opts);
    document.addEventListener('scroll', () => {}, true);
    assert.equal(calls.at(-1)[2], true);
    new Target().addEventListener('scroll', () => {});
    assert.equal(calls.at(-1)[2], undefined);
  });

  await test('icon mutation callback performs zero layout reads and pagehide cancels all owned tasks', () => {
    const f = domFixture(); vm.runInContext(scripts.ICON_BOOST_JS, f.context);
    const navObserver = f.observers.find(o => [...o.targets.values()].some(v => v?.subtree && v.childList));
    assert.ok(navObserver);
    const before = f.reads();
    navObserver.callback([{ target: f.nav, addedNodes: [f.nav], removedNodes: [] }]);
    navObserver.callback([{ target: f.nav, addedNodes: [f.nav], removedNodes: [] }]);
    assert.equal(f.reads(), before);
    assert.equal(f.frames.size, 1, 'one coalesced mutation frame');
    f.flushFrames(); assert.ok(f.reads() > before);
    assert.ok(f.pending() > 0);
    f.emit(f.window, 'pagehide');
    f.flushTasks();
    assert.equal(f.pending(), 0);
    assert.ok(f.observers.every(o => o.targets.size === 0));
    assert.equal(f.listeners.size, 0);
  });

  await test('BFCache suspends and resumes tasks and observers without stacking listeners', () => {
    const f = domFixture(); vm.runInContext(scripts.ICON_BOOST_JS, f.context);
    const pending = f.pending();
    const listeners = [...f.listeners].filter(l => !(l.owner === f.window && l.type === 'pagehide' && l.once));
    f.emit(f.window, 'pagehide', { persisted: true }); assert.equal(f.pending(), 0);
    assert.ok(f.observers.every(o => o.targets.size === 0));
    f.emit(f.window, 'pageshow', { persisted: true }); assert.ok(f.pending() > 0 && f.pending() <= pending);
    assert.deepEqual([...f.listeners], listeners);
    assert.ok(f.observers.some(o => o.targets.size > 0));
    f.emit(f.window, 'pagehide'); f.flushTasks(); assert.equal(f.pending(), 0);
  });

  await test('offscreen media pauser preserves visible, audible, streaming and user-controlled video', () => {
    const videos = [video(), video({ muted: false }), video({ srcObject: {} }),
      video({ closest: () => ({ streaming: true }) }), video({ controls: true }), video()];
    const f = domFixture(videos); vm.runInContext(scripts.OFFSCREEN_MEDIA_PAUSER_JS, f.context);
    const io = f.observers.find(o => o.targets.has(videos[0])); assert.ok(io);
    assert.equal(io.options.rootMargin, '240px');
    assert.equal(io.options.threshold, 0, 'owned IntersectionObserver preserves constructor options');
    io.callback(videos.map((target, i) => ({ target, isIntersecting: i === 5 })));
    assert.deepEqual(videos.map(v => v.paused), [true, false, false, false, false, false]);
    io.callback([{ target: videos[0], isIntersecting: true }]); assert.equal(videos[0].paused, false);
    io.callback([{ target: videos[0], isIntersecting: false }]); assert.equal(videos[0].paused, true);
    f.emit(f.window, 'pagehide'); assert.equal(videos[0].paused, false, 'restore only media paused by us');
    assert.ok(f.observers.every(o => o.targets.size === 0));
  });

  await test('offscreen media rebinds both observers across two BFCache visits and cleans up on unload', () => {
    const initial = video(), alreadyPaused = video({ paused: true });
    const videos = [initial, alreadyPaused];
    const f = domFixture(videos);
    const inject = () => vm.runInContext(scripts.OFFSCREEN_MEDIA_PAUSER_JS, f.context);
    inject();
    const root = f.document.documentElement;
    const io = f.observers.find(o => o.targets.has(initial));
    const mo = f.observers.find(o => o.targets.has(root));
    assert.ok(io && mo && io !== mo);
    const observers = [...f.observers], listeners = [...f.listeners];
    const intersection = (target, isIntersecting) => io.callback([{ target, isIntersecting }]);

    function restoreFromCache() {
      intersection(initial, false);
      assert.equal(initial.paused, true, 'offscreen playback is paused before hiding');
      f.emit(f.window, 'pagehide', { persisted: true });
      assert.ok(observers.every(o => o.targets.size === 0), 'cached page stops observing');
      f.emit(f.window, 'pageshow', { persisted: true });
      assert.ok(videos.every(v => io.targets.has(v)), 'the same IO watches each video again');
      assert.ok(mo.targets.has(root), 'the same MO watches later additions');
      inject();
      assert.deepEqual(f.observers, observers, 'reinjection does not create observers');
      assert.deepEqual([...f.listeners], listeners, 'reinjection does not add or consume listeners');
      intersection(initial, true);
      assert.equal(initial.paused, false, 'owned playback resumes when visible again');
      intersection(alreadyPaused, true);
      assert.equal(alreadyPaused.paused, true, 'preexisting pauses are preserved');
    }

    restoreFromCache();
    const added = video();
    videos.push(added);
    mo.callback([{ type: 'childList', target: root, addedNodes: [added], removedNodes: [] }]);
    assert.ok(io.targets.has(added), 'new video is enrolled after restoration');
    intersection(added, false);
    assert.equal(added.paused, true, 'new offscreen video is paused');
    restoreFromCache();

    intersection(initial, false);
    intersection(added, false);
    f.emit(f.window, 'pagehide', { persisted: false });
    assert.equal(initial.paused, false, 'normal unload releases the first owned pause');
    assert.equal(added.paused, false, 'normal unload releases the later owned pause');
    assert.equal(alreadyPaused.paused, true, 'normal unload leaves preexisting pauses alone');
    f.flushTasks();
    f.emit(f.window, 'pageshow', { persisted: true });
    assert.equal(f.pending(), 0);
    assert.equal(f.listeners.size, 0);
    assert.ok(observers.every(o => o.targets.size === 0), 'unloaded page stays disconnected');
  });

  await test('standalone turn fast path is default-off and absent from production injection lists', () => {
    assert.equal(fast.ENABLE_OFFSCREEN_TURN_POINTER_FASTPATH, false);
    vm.runInNewContext(fast.WEB_TURN_SCROLL_FASTPATH_INJECTION_JS, {});
    new vm.Script(fast.buildWebTurnScrollFastPathScript(true));
    const fixture = { window: { IntersectionObserver() {}, MutationObserver() {} }, document: {}, location: { hostname: 'evil.test' } };
    vm.runInNewContext(fast.buildWebTurnScrollFastPathScript(true), fixture);
    assert.equal(fixture.window.__museTurnScrollFastPath, undefined);
    const enabled = domFixture();
    vm.runInContext(fast.buildWebTurnScrollFastPathScript(true), enabled.context);
    assert.equal(enabled.tasks.size, 1, 'bounded registration watchdog');
    enabled.emit(enabled.window, 'pagehide');
    assert.equal(enabled.pending(), 0);
    assert.equal(enabled.listeners.size, 0);
    assert.ok(enabled.observers.every(o => o.targets.size === 0));
    assert.equal(enabled.window.__museTurnScrollFastPath, 0);
    for (const item of [...scripts.buildDefaultEnhancementScripts(), ...scripts.buildDeferredEnhancementScripts()]) {
      assert.equal(item.script.includes('__museTurnScrollFastPath'), false);
    }
  });

  const sheetSource = read('web/WebOAuthSheet');
  function sheetMethod(name) {
    let start = sheetSource.indexOf('  private ' + name + '(');
    if (start < 0) start = sheetSource.indexOf('  ' + name + '(');
    assert.ok(start >= 0, 'missing method ' + name);
    return sheetSource.slice(start, sheetSource.indexOf('\n  }', start) + 4);
  }
  function sheetCallback(name) {
    const start = sheetSource.indexOf('.' + name + '((');
    const body = sheetSource.indexOf('=> {', start) + 4;
    const end = sheetSource.indexOf('\n          })', body);
    assert.ok(start >= 0 && end > body);
    return name + '(event) {' + sheetSource.slice(body, end) + '\n}';
  }
  let nativeOpen = true;
  const sheetImports = {
    ...router,
    WebEgressGate: { isProtected: () => true, isOpen: () => nativeOpen, isWaitingForRoute: () => false },
    shouldBlockUrlForProxyGate: (url, ready) => !ready && /^https?:/i.test(url),
    buildAcceptLanguageHeaders: value => [{ headerKey: 'Accept-Language', headerValue: value }],
    buildProxyGateBlockedResponse: () => 'blocked', continueResourceRequest: () => 'continue',
    dispatchExternalScheme: (_context, decision) => sheetDispatches.push(decision),
    appLogger: { error() {}, warn() {} }, describeCatchError: () => 'fixture', TAG: 'fixture'
  };
  const sheetDispatches = [];
  const { Popup } = compile(`
    import { WebEgressGate, shouldBlockUrlForProxyGate, evaluateWebViewLoadIntercept,
      SchemeActionKind, extractWebUrlHost, dispatchExternalScheme, buildAcceptLanguageHeaders,
      buildProxyGateBlockedResponse, continueResourceRequest, appLogger, describeCatchError, TAG } from 'fixture';
    export class Popup {
      ${['popupNetworkReady', 'recentUserGesture', 'displayHost', 'handleLoadIntercept',
        'reload', 'goBack'].map(sheetMethod).join('\n')}
      ${sheetCallback('onWindowNew')}
      ${sheetCallback('onInterceptRequest')}
    }`, { fixture: sheetImports });
  await test('OAuth uses native gate, canonical host and gesture/main-frame checks for popup dispatch', () => {
    const page = new Popup(), loads = [];
    Object.assign(page, { disposed: false, proxyGateReady: true, isIncognito: false, stayInApp: false,
      popupUrl: 'https://accounts.example.test/path', currentUrl: '', pageTitle: 'muse.ai',
      popupTitle: 'muse.ai', lastUserGestureMs: Date.now(), acceptLanguage: 'en-US',
      resolveHostContext: () => ({}), setLoadError() {},
      popupController: { loadUrl: (...args) => loads.push(args), refresh: () => loads.push('refresh'),
        accessStep: () => true, backward: () => loads.push('back') } });
    assert.equal(page.displayHost(), 'accounts.example.test', 'ignore page-controlled title');
    page.currentUrl = 'https://evil.test#@muse.ai/'; assert.equal(page.displayHost(), 'evil.test');
    page.currentUrl = 'https://user@muse.ai/'; assert.equal(page.displayHost(), '登录');
    let released = 0;
    function popup(targetUrl) {
      page.onWindowNew({ targetUrl, handler: { setWebController(value) { assert.equal(value, null); released++; } } });
    }
    for (const url of ['javascript:alert(1)', 'data:text/html,x', 'file:///etc/passwd',
      'mailto:person@example.test', 'weixin://launch', 'https://evil.test\\.muse.ai/']) popup(url);
    assert.equal(loads.length, 0); assert.equal(released, 6);
    nativeOpen = false;
    popup('https://accounts.example.test/'); page.reload(); page.goBack();
    assert.equal(page.handleLoadIntercept('https://accounts.example.test/', true), true);
    assert.equal(page.onInterceptRequest({ request: { getRequestUrl: () => 'https://cdn.example.test/' } }), 'blocked');
    assert.equal(loads.length, 0, 'stale ready prop cannot bypass native block');
    nativeOpen = true;
    assert.equal(page.onInterceptRequest({ request: { getRequestUrl() { throw Error('bad request'); } } }), 'blocked');
    page.lastUserGestureMs = 0; popup('https://accounts.example.test/'); assert.equal(loads.length, 0);
    page.lastUserGestureMs = Date.now(); popup('https://accounts.example.test/');
    assert.equal(loads.length, 1); assert.equal(loads[0][0], 'https://accounts.example.test/');
    assert.equal(loads[0][1][0].headerValue, 'en-US');
    popup('https://accounts.example.test/again'); assert.equal(loads.length, 1, 'consume gesture once');
    for (const [incognito, mainFrame, gesture] of [[true, true, true], [false, false, true], [false, true, false]]) {
      page.isIncognito = incognito; page.lastUserGestureMs = gesture ? Date.now() : 0;
      assert.equal(page.handleLoadIntercept('mailto:person@example.test', mainFrame), true);
      assert.equal(sheetDispatches.length, 0);
    }
    page.isIncognito = false; page.lastUserGestureMs = Date.now();
    page.handleLoadIntercept('mailto:person@example.test', true); assert.equal(sheetDispatches.length, 1);
    assert.match(sheetSource, /incognitoMode: this\.isIncognito/);
    assert.match(sheetSource, /cacheMode\(this\.isIncognito \? CacheMode\.None : CacheMode\.Default\)/);
    assert.match(sheetSource, /this\.isIncognito \? 0 : POPUP_BF_CACHE_SIZE/);
  });

  // Exercise the actual timer invocation, stubbing only signing and platform transport.
  const timer = read('core/notifications/MuseTimer');
  const invocation = timer.slice(timer.indexOf('async function invoke('), timer.indexOf('\nfunction remember('));
  let open = true, protectedGate = true, waiting = false, port = 12345, generation = 0;
  let created = 0, destroyed = 0, requested = 0, responseHook = () => {}, lastOptions;
  const gate = { isOpen: () => open, isProtected: () => protectedGate,
    isWaitingForRoute: () => waiting, generation: () => generation };
  const proxySource = timer.slice(timer.indexOf('function notificationProxy('), timer.indexOf('\nconst HOST:'));
  // Inject platform bindings into the compiled function's scope rather than modifying production exports.
  const timerJs = ts.transpileModule(`
    ${proxySource}
    const HOST = 'functiongraph.example.test', SIGNED = 'fixture', ALG = 'fixture';
    const makeDeposit = async () => '', sha = async () => 'hash', mac = async () => 'signature';
    ${invocation}
    export { invoke };`, { compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS } }).outputText;
  const nativeHttp = { RequestMethod: { POST: 'POST' }, HttpDataType: { STRING: 1 }, createHttp() {
    created++; return { destroy() { destroyed++; }, async request(url, options) {
      requested++; lastOptions = options; responseHook();
      return { responseCode: 200, result: JSON.stringify({ state: 'confirmed', enabled: true,
        scheduled: true, clean: false, revision: 'a'.repeat(24) }) };
    } };
  } };
  const timerExports = {};
  new Function('exports', 'WebEgressGate', 'mihomoNative', 'http', timerJs)(timerExports,
    gate, { webEgressPort: () => port }, nativeHttp);
  await test('signed timer fails closed before HTTP creation and never falls back to direct', async () => {
    for (const state of [{ open: false }, { protectedGate: false }, { waiting: true }, { port: 0 }, { port: 65536 }]) {
      open = state.open ?? true; protectedGate = state.protectedGate ?? true;
      waiting = state.waiting ?? false; port = state.port ?? 12345;
      const before = created;
      await assert.rejects(timerExports.invoke({}, 'status')); assert.equal(created, before);
    }
    open = protectedGate = true; waiting = false; port = 12345;
    await timerExports.invoke({}, 'status');
    assert.deepEqual(lastOptions.usingProxy, { host: '127.0.0.1', port, exclusionList: [] });
    assert.equal(lastOptions.maxRedirects, 0);
    assert.equal(lastOptions.usingCache, false); assert.equal(lastOptions.reuseConnections, false);
    assert.equal(created, destroyed); assert.equal(requested, 1);
    responseHook = () => generation++;
    await assert.rejects(timerExports.invoke({}, 'status')); assert.equal(created, destroyed);
    responseHook = () => { open = false; };
    await assert.rejects(timerExports.invoke({}, 'status')); assert.equal(created, destroyed);
  });
  console.log('OK ' + count + ' Wave 3b behavioral checks');
})().catch(error => { console.error(error); process.exitCode = 1; });
