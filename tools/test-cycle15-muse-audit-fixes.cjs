'use strict';
// Execute production snippets/methods with deterministic DOM, timer and HTTP I/O.
// This suite never connects to a device or network and prints no reply contents.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const Module = require('node:module');
const { fixture, done, root, script } = require('./test-notification-content.cjs');
const ts = require(process.argv[2] || path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));
const source = name => fs.readFileSync(path.join(root, name), 'utf8');
const { ICON_BOOST_JS, ICON_RETRY_SCAN_DELAY_MS, NAV_HOLD_NONNAV_COALESCE_MS,
  NEXT_CHUNK_PREWARM_DELAY_MS, NEXT_CHUNK_PREWARM_STAGGER_MS,
  WEB_NOTIFICATION_DELTA_BUFFER_CHARS, WEB_NOTIFICATION_MAX_ACTIVE_STREAMS } =
  require(path.join(root, 'web/WebEnhancementScripts.ets'));
const cases = [];
const test = (name, body) => cases.push({ name, body });
const ticks = async () => { for (let n = 0; n < 16; n++) await Promise.resolve(); };
function deferred() {
  let resolve, reject;
  const promise = new Promise((yes, no) => { resolve = yes; reject = no; });
  return { promise, resolve, reject };
}
const delta = (text, id = 'reply', session = 's1') => ({ event: 'delta.text_append', payload: {
  session_id: session, message_id: id, text_append: text
} });
const protocol = (frame, seq) => ({ type: 'event', seq, ts_ms: 1000 + seq, ...frame });
function parsePage(f, frame, reviver = '') {
  f.context.wireText = typeof frame === 'string' ? frame : JSON.stringify(frame);
  return vm.runInContext('JSON.parse(wireText' + (reviver ? ',' + reviver : '') + ')', f.context);
}
function streamFixture(options = {}) {
  return fixture({ ...options, scriptOverride:
    'var originalParse=JSON.parse;var parseCalls=0;JSON.parse=function(){parseCalls++;' +
    'return originalParse.apply(this,arguments);};' + script });
}

test('P1 streaming reuses 1000 foreground page parses with no per-token IPC, DOM or timers', () => {
  const f = streamFixture({ hidden: false, foreground: true });
  const baseline = { ...f.reads, timers: f.timers.length, parse: f.context.parseCalls };
  for (let i = 0; i < 1000; i++) {
    const frame = delta('x');
    f.ws.frame(frame);
    parsePage(f, frame);
  }
  assert.equal(f.context.parseCalls - baseline.parse, 1000, 'exactly the page parse, not a second bridge parse');
  assert.equal(f.reads.foreground, baseline.foreground);
  assert.equal(f.reads.dom, baseline.dom);
  assert.equal(f.timers.length, baseline.timers);
  assert.equal(f.emitted.length, 0);
  f.setNativeForeground(false);
  f.ws.frame(done('reply'));
  assert.equal(f.emitted.length, 1);
  assert.equal(f.emitted[0].body, 'x'.repeat(200));
  assert.ok(WEB_NOTIFICATION_DELTA_BUFFER_CHARS >= 200);
});

test('P1 unparsed delta backlog and conversation switches retain ordered prefixes', () => {
  for (const parsed of [false, true]) {
    const f = fixture({ hidden: false, foreground: true });
    f.location.href = 'https://muse.ai/chat/side';
    for (let n = 0; n < 70; n++) {
      const frame = delta(String(n % 10), 'side-reply', 'side');
      f.ws.frame(frame);
      if (parsed) parsePage(f, frame);
    }
    f.location.href = 'https://muse.ai/chat/main';
    f.ws.frame(done('side-reply', { session_id: 'side' }));
    assert.equal(f.emitted.length, 1);
    assert.notEqual(f.emitted[0].cloudReceipt, true);
    assert.equal(f.emitted[0].body, '0123456789'.repeat(7));
  }
});

test('P1 binary followed by text preserves real repeated tokens without duplicate buffering', () => {
  const f = fixture();
  f.ws.onmessage({ data: new ArrayBuffer(2) });
  parsePage(f, protocol(delta('A'), 1));
  for (let seq = 2; seq <= 4; seq++) {
    const frame = protocol(delta('B'), seq);
    f.ws.frame(frame);
    parsePage(f, frame);
  }
  f.ws.frame(done('reply'));
  assert.equal(f.emitted.length, 1);
  assert.equal(f.emitted[0].body, 'ABBB');
  parsePage(f, protocol(done('unobserved', { text: 'not a socket event' }), 100));
  assert.equal(f.emitted.length, 1, 'one binary frame cannot latch unrelated future JSON on');
});

test('P1 multiple pending binary frames and interleaved text are each consumed once', () => {
  const f = fixture();
  f.ws.onmessage({ data: new ArrayBuffer(2) });
  f.ws.onmessage({ data: new ArrayBuffer(2) });
  parsePage(f, protocol(delta('A'), 1));
  const text = protocol(delta('B'), 2);
  f.ws.frame(text); parsePage(f, text);
  parsePage(f, protocol(delta('C'), 3));
  f.ws.frame(done('reply'));
  assert.equal(f.emitted.length, 1);
  assert.equal(f.emitted[0].body, 'ABC');
});

test('P1 text completion while binary decoding is pending is not delivered twice', () => {
  const f = fixture();
  f.ws.onmessage({ data: new ArrayBuffer(2) });
  const end = protocol(done('text', { text: 'text reply' }), 1);
  f.ws.frame(end); parsePage(f, end);
  assert.equal(f.emitted.length, 1);
  parsePage(f, protocol(done('binary', { text: 'binary reply' }), 2));
  assert.equal(f.emitted.length, 2);
  assert.equal(f.emitted[1].messageId, 'binary');
});

test('P1 revivers, parser exceptions and bounded active-stream eviction retain existing semantics', () => {
  const f = fixture();
  const frame = delta('original');
  f.ws.frame(frame);
  assert.equal(parsePage(f, frame, '(key,value)=>key==="text_append"?"changed":value').payload.text_append, 'changed');
  assert.throws(() => parsePage(f, 'invalid'));
  f.ws.frame(done('reply'));
  assert.equal(f.emitted[0].body, 'original', 'reviver changes cannot rewrite the actual socket preview');
  const g = fixture();
  for (let n = 0; n <= WEB_NOTIFICATION_MAX_ACTIVE_STREAMS; n++) g.ws.frame(delta('v' + n, 'm' + n));
  g.ws.frame(done('m0'));
  assert.equal(g.emitted[0].body, '');
  g.ws.frame(done('m' + WEB_NOTIFICATION_MAX_ACTIVE_STREAMS));
  assert.equal(g.emitted[1].body, 'v' + WEB_NOTIFICATION_MAX_ACTIVE_STREAMS);
});

function iconFixture(images = [], options = {}) {
  const timers = new Map(), observers = [], events = [], idleCallbacks = [], fetches = [];
  const documentListeners = new Map();
  const chunkLinks = (options.chunkUrls || []).map(href => ({ href, getAttribute: () => href }));
  const chunkScripts = options.scripts || [];
  let layoutReads = 0, next = 1, now = 0;
  const node = (name, extra = {}) => ({ nodeType: 1, nodeName: name.toUpperCase(), tagName: name.toUpperCase(),
    matches: () => false, closest: () => null, querySelector: () => null, querySelectorAll: () => [], ...extra });
  const nav = node('nav', { getBoundingClientRect: () => { layoutReads++; return { top: 700, width: 390 }; } });
  const document = { readyState: 'complete', hidden: options.hidden || false, documentElement: node('html'), head: {},
    scripts: chunkScripts, images,
    addEventListener(name, callback) {
      const list = documentListeners.get(name) || [];
      list.push(callback); documentListeners.set(name, list);
    },
    getElementById: () => ({}),
    querySelectorAll: selector => selector === 'nav' ? [nav] : selector === 'img' ? images :
      selector.indexOf('link[') === 0 ? chunkLinks : selector === 'script' ? chunkScripts : [] };
  class Observer {
    constructor(callback) { this.callback = callback; }
    observe(target, options) { observers.push({ callback: this.callback, target, options }); }
    disconnect() {}
  }
  const sandbox = { document, location: { hostname: 'muse.ai', origin: options.origin || 'https://muse.ai', href: (options.origin || 'https://muse.ai') + '/' },
    window: { innerWidth: 390, innerHeight: 800, addEventListener() {}, MutationObserver: Observer,
      requestIdleCallback: callback => { idleCallbacks.push(callback); } },
    MutationObserver: Observer, URL, fetch: (url, init) => { fetches.push({ url, init }); return Promise.resolve({}); },
    setTimeout: (callback, delay) => {
      const id = next++, wait = Math.max(0, Number(delay) || 0);
      timers.set(id, { callback, delay: wait, due: now + wait }); return id;
    },
    clearTimeout: id => timers.delete(id), getComputedStyle: () => ({ opacity: '1' }),
    requestAnimationFrame: callback => { idleCallbacks.push(callback); return next++; } };
  vm.runInNewContext(ICON_BOOST_JS, sandbox);
  const observer = observers.find(item => item.options.subtree && item.options.childList);
  assert.ok(observer, 'real nav childList observer is installed');
  function advance(ms) {
    const target = now + ms;
    for (let runs = 0; runs < 10000; runs++) {
      let selectedId = -1, selected = null;
      for (const [id, timer] of timers) {
        if (timer.due <= target && (!selected || timer.due < selected.due ||
          (timer.due === selected.due && id < selectedId))) { selectedId = id; selected = timer; }
      }
      if (!selected) { now = target; return; }
      timers.delete(selectedId); now = selected.due; selected.callback();
    }
    throw new Error('fake timer runaway');
  }
  function setHidden(hidden) {
    document.hidden = hidden;
    for (const callback of documentListeners.get('visibilitychange') || []) callback();
  }
  return { timers, observer: observer.callback, node, nav, events, reads: () => layoutReads,
    fetches, advance, setHidden, idleCallbacks };
}

test('P2 Next.js chunk prewarm defers hidden pages and resumes discovery when foregrounded', () => {
  const urls = Array.from({ length: 4 }, (_, i) => 'https://muse.ai/_next/static/chunks/app/route-' + i + '.js');
  const f = iconFixture([], { hidden: true, chunkUrls: urls });
  f.advance(NEXT_CHUNK_PREWARM_DELAY_MS);
  assert.equal(f.fetches.length, 0, 'hidden page does not begin chunk requests');
  f.setHidden(false);
  assert.equal(f.idleCallbacks.length, 1, 'foreground transition resumes idle discovery');
  f.idleCallbacks.shift()();
  f.advance(0);
  assert.deepEqual(f.fetches.map(item => item.url), [urls[0]]);
  f.advance((urls.length - 1) * NEXT_CHUNK_PREWARM_STAGGER_MS);
  assert.deepEqual(f.fetches.map(item => item.url), urls);
});

test('P2 Next.js chunk prewarm pauses queued requests in background and resumes remaining URLs once', () => {
  const urls = Array.from({ length: 4 }, (_, i) => 'https://muse.ai/_next/static/chunks/pages/route-' + i + '.js');
  const f = iconFixture([], { chunkUrls: urls });
  f.advance(NEXT_CHUNK_PREWARM_DELAY_MS);
  assert.equal(f.idleCallbacks.length, 1);
  f.idleCallbacks.shift()();
  f.advance(0);
  assert.deepEqual(f.fetches.map(item => item.url), [urls[0]]);
  const stalePending = [...f.timers.values()].find(timer => timer.delay === NEXT_CHUNK_PREWARM_STAGGER_MS);
  assert.ok(stalePending, 'one staggered request is waiting before backgrounding');
  f.setHidden(true);
  stalePending.callback();
  assert.deepEqual(f.fetches.map(item => item.url), [urls[0]], 'a delayed callback rechecks visibility before fetch');
  f.advance((urls.length - 1) * NEXT_CHUNK_PREWARM_STAGGER_MS);
  assert.deepEqual(f.fetches.map(item => item.url), [urls[0]], 'pending background timers are canceled');
  f.setHidden(false);
  f.advance((urls.length - 1) * NEXT_CHUNK_PREWARM_STAGGER_MS);
  assert.deepEqual(f.fetches.map(item => item.url), urls, 'every undispatched URL resumes once in order');
  assert.ok(f.fetches.every(item => item.init.priority === 'low' && item.init.credentials === 'same-origin'));
});

test('P2 Next.js chunk prewarm can retry after an invalid origin is rejected', () => {
  const urls = ['https://muse.ai/_next/static/chunks/app/retry.js'];
  const f = iconFixture([], { origin: 'resource://invalid', chunkUrls: urls });
  f.advance(NEXT_CHUNK_PREWARM_DELAY_MS);
  assert.equal(f.idleCallbacks.length, 1);
  f.idleCallbacks.shift()();
  assert.equal(f.fetches.length, 0);
  f.setHidden(false);
  assert.equal(f.idleCallbacks.length, 1, 'a later foreground pass remains available');
});

test('P2 cold-start ordinary paragraph, SVG and streaming text churn performs zero extra layout reads', () => {
  const f = iconFixture();
  const reads = f.reads(), timerCount = f.timers.size;
  assert.ok(reads > 0, 'fixture exercises the live bottom-nav geometry path');
  for (let n = 0; n < 1000; n++) {
    f.observer([{ target: f.node('article'), addedNodes: [f.node(n % 2 ? 'p' : 'svg')], removedNodes: [] }]);
    f.observer([{ target: f.node('p'), addedNodes: [{ nodeType: 3 }], removedNodes: [] }]);
  }
  assert.equal(f.reads(), reads);
  assert.equal(f.timers.size, timerCount);
  assert.equal([...f.timers.values()].filter(item => item.delay === NAV_HOLD_NONNAV_COALESCE_MS).length, 0);
});

test('P2 actual nav mutations are animation-frame batched and stylesheet changes still coalesce', () => {
  const f = iconFixture();
  let before = f.reads();
  const target = f.node('div', { closest: selector => selector === 'nav' ? f.nav : null });
  f.observer([{ target, addedNodes: [f.node('path')], removedNodes: [] }]);
  assert.equal(f.reads(), before, 'nav geometry is deferred to a coalesced animation frame');
  assert.equal(f.idleCallbacks.length, 1, 'one animation frame is queued');
  f.idleCallbacks.shift()();
  assert.ok(f.reads() > before, 'nav subtree update runs in the animation-frame batch');
  before = f.reads();
  f.observer([{ target: f.node('main'), addedNodes: [], removedNodes: [f.node('section', {
    querySelector: selector => selector === 'nav' ? f.nav : null
  })] }]);
  assert.equal(f.reads(), before, 'nav removal is deferred');
  assert.equal(f.idleCallbacks.length, 1, 'nav removal queues one frame');
  f.idleCallbacks.shift()();
  assert.ok(f.reads() > before, 'nav removal is measured in the animation-frame batch');
  const style = f.node('style', { matches: selector => selector === 'style,link[rel=stylesheet]' });
  before = f.reads();
  for (let i = 0; i < 20; i++) f.observer([{ target: f.node('head'), addedNodes: [style], removedNodes: [] }]);
  assert.equal(f.reads(), before);
  assert.equal(f.idleCallbacks.length, 1, 'stylesheet mutations coalesce behind one animation frame');
  f.idleCallbacks.shift()();
  const timers = [...f.timers.values()].filter(item => item.delay === NAV_HOLD_NONNAV_COALESCE_MS);
  assert.equal(timers.length, 1);
  timers[0].callback();
  assert.ok(f.reads() > before);
});

test('P2 image decoding performs all geometry reads before any writes and isolates image failures', () => {
  const order = [], changed = [];
  const img = (id, top, decoding = '', broken = false) => ({ complete: false,
    getAttribute: name => name === 'decoding' ? decoding : '',
    getBoundingClientRect() { order.push('read-' + id); if (broken) throw Error('fixture');
      return { top, bottom: top + 50, left: 0, right: 50 }; },
    set decoding(value) { order.push('write-' + id); changed.push(id); assert.equal(value, 'async'); }
  });
  const f = iconFixture([img('off-1', 900), img('visible', 100), img('explicit', 900, 'sync'),
    img('broken', 900, '', true), img('off-2', -100)]);
  const timer = [...f.timers.values()].find(item => item.delay === ICON_RETRY_SCAN_DELAY_MS);
  assert.ok(timer); timer.callback();
  while (f.idleCallbacks.length > 0) f.idleCallbacks.shift()();
  assert.deepEqual(order, ['write-off-1', 'write-visible', 'write-broken', 'write-off-2']);
  assert.deepEqual(changed, ['off-1', 'visible', 'broken', 'off-2']);
});

test('P2 render recovery cancels timer zero and positive IDs, including disposed hosts', () => {
  const text = source('web/MuseWebHost.ets');
  const match = text.match(/\.onRenderProcessResponding\(\(\) => \{([\s\S]*?)\n\s*\}\)/);
  assert.ok(match);
  for (const disposed of [false, true]) for (const id of [-1, 0, 23]) {
    const order = [], host = { disposed, anrTimerId: id, anrPolicy: {
      onResponding: () => { assert.equal(host.anrTimerId, -1); order.push('policy'); }
    } };
    const callback = vm.runInNewContext('(function(){' + match[1] + '})', {
      clearTimeout: timer => { assert.equal(timer, id); order.push('clear'); }
    });
    callback.call(host); callback.call(host);
    assert.equal(host.anrTimerId, -1);
    assert.deepEqual(order, [...(id >= 0 ? ['clear'] : []), ...(disposed ? [] : ['policy', 'policy'])]);
  }
});

function presenceFixture() {
  const text = source('app/AppCoordinator.ets');
  const ast = ts.createSourceFile('Coordinator.ts', text, ts.ScriptTarget.Latest, true);
  const declaration = ast.statements.find(node => ts.isClassDeclaration(node) && node.name?.text === 'AppCoordinator');
  const names = ['stopLocalPushPresence', 'pollLocalPushReceiver', 'updateLocalPushReceiver',
    'refreshCloudPushStatus', 'disableCloudPush', 'enableCloudPush', 'revokeCloudPushForSession', 'refreshCloudPush',
    'ensureCloudPushConfigured', 'hasPersistedCloudPushBinding'];
  const methods = names.map(name => {
    const member = declaration.members.find(item => item.name?.getText(ast) === name);
    assert.ok(member, name); return member.getText(ast);
  });
  const timers = new Map(), leases = [], tracked = [];
  let next = 0;
  const sandbox = { module: { exports: {} }, PERSONAL_PUSH_MODE: false, Promise, Error, TAG: 'fixture', PUSH_PRESENCE_INTERVAL_MS: 30000,
    PUSH_RECEIVER_PROBE_TIMEOUT_MS: 1500, CoreServices: { logger: { warn() {} } },
    localChatNotificationsEnabled: () => true,
    directPushOwnsChat: () => false,
    setInterval: (callback, delay) => { const id = next++; timers.set(id, { callback, delay, interval: true }); return id; },
    setTimeout: (callback, delay) => { const id = next++; timers.set(id, { callback, delay }); return id; },
    clearInterval: id => timers.delete(id), clearTimeout: id => timers.delete(id) };
  vm.runInNewContext(ts.transpileModule('class Coordinator {' + methods.join('\n') +
    '} module.exports=Coordinator;', { compilerOptions: { target: ts.ScriptTarget.ES2021 } }).outputText, sandbox);
  const state = { configured: true, registered: true, state: 'active', replyEnabled: true };
  let configured = true;
  const value = new sandbox.module.exports();
  Object.assign(value, { disposed: false, initialized: true, switching: false, pushPresenceRevision: 0,
    cloudPushConfigured: true, profiles: [],
    pushPresenceTimerId: -1, pushPresenceProbeInFlight: false, activeProfile: { id: 'p1', isIncognito: false },
    isAppForeground: () => true,
    context: {}, webMountKey: 'mount', controller: { runJavaScript: async () => '1' }, proxyGateReady: true,
    pushReceiverWebReady: true, getLiveNotificationHost: () => ({}), currentUrl: 'https://muse.ai/',
    notificationService: { isPermissionEnabled: () => true }, hasPendingNotificationOpen: () => false, toast() {},
    cloudPush: { isConfigured: () => configured, refreshStatus: async () => ({ ...state }),
      refreshNotifyStatus: async () => ({ registered: true, paired: false, enabled: true, showBody: true }),
      setLocalReceiver: async (...args) => { leases.push(args); }, trackConversation: async (...args) => { tracked.push(args); },
      disable: async () => { state.state = 'off'; }, enable: async () => { state.state = 'active'; state.registered = true; },
      restoreProfile: async () => {}, clearMuseSdkToken: async () => {} }
  });
  return { value, state, timers, leases, tracked, setConfigured: flag => { configured = flag; },
    intervals: () => [...timers.values()].filter(timer => timer.interval) };
}

test('P2 active and testing push retain exactly one 30s presence interval', async () => {
  for (const state of ['active', 'testing']) {
    const f = presenceFixture(); f.state.state = state; f.state.replyEnabled = false;
    f.value.pollLocalPushReceiver(); await ticks();
    assert.equal(f.intervals().length, 1); assert.equal(f.intervals()[0].delay, 30000);
    for (let i = 0; i < 5; i++) f.value.pollLocalPushReceiver();
    await ticks(); assert.equal(f.intervals().length, 1);
    assert.deepEqual(f.leases[0], ['p1', true]);
    assert.equal(f.tracked.length, 2);
  }
});

test('P2 unconfigured push clears interval even during a probe and cannot publish stale presence', async () => {
  const f = presenceFixture();
  f.value.pollLocalPushReceiver(); await ticks();
  const gate = deferred(); f.value.controller.runJavaScript = () => gate.promise;
  f.value.pollLocalPushReceiver(); await ticks();
  const before = f.leases.length;
  f.setConfigured(false); f.value.pollLocalPushReceiver();
  assert.equal(f.value.pushPresenceTimerId, -1); assert.equal(f.intervals().length, 0);
  assert.equal(f.leases.length, before + 1, 'an active stale presence lease is released immediately');
  assert.deepEqual(f.leases.at(-1), ['', false]);
  gate.resolve('1'); await ticks();
  assert.equal(f.leases.length, before + 1, 'the stale probe cannot renew after release');
});

test('P2 disabled/unregistered status removes interval and enabling restores it', async () => {
  for (const reason of ['off', 'unregistered', 'unconfigured']) {
    const f = presenceFixture(); f.value.pollLocalPushReceiver(); await ticks();
    if (reason === 'off') f.state.state = 'off';
    if (reason === 'unregistered') f.state.registered = false;
    if (reason === 'unconfigured') f.state.configured = false;
    await f.value.refreshCloudPushStatus('p1');
    assert.equal(f.intervals().length, 0);
    f.value.pollLocalPushReceiver(); await ticks(); assert.equal(f.intervals().length, 0);
    f.state.configured = true; await f.value.enableCloudPush('p1', 'fixture-code', false); await ticks();
    assert.equal(f.intervals().length, 1);
  }
});

test('P2 explicit disable and session revocation invalidate pending refresh and stop immediately', async () => {
  for (const method of ['disableCloudPush', 'revokeCloudPushForSession']) {
    const f = presenceFixture(); f.value.pollLocalPushReceiver(); await ticks();
    const gate = deferred(); f.value.cloudPush.refreshStatus = () => gate.promise;
    f.value.pollLocalPushReceiver(); await ticks();
    const before = f.leases.length;
    const pending = f.value[method]('p1'); assert.equal(f.intervals().length, 0);
    await pending; gate.resolve({ configured: true, registered: true, state: 'active' }); await ticks();
    assert.equal(f.intervals().length, 0); assert.equal(f.leases.length, before + 1);
    assert.deepEqual(f.leases.at(-1), ['', false], 'disable releases the active local presence lease');
  }
});

test('P2 failed disable checks actual persisted state and does not leak or lose active polling', async () => {
  for (const persistedOff of [false, true]) {
    const f = presenceFixture(); f.value.pollLocalPushReceiver(); await ticks();
    f.value.cloudPush.disable = async () => { if (persistedOff) f.state.state = 'off'; throw Error('fixture'); };
    await assert.rejects(() => f.value.disableCloudPush('p1'));
    await ticks(); assert.equal(f.intervals().length, persistedOff ? 0 : 1);
  }
});

test('P2 stale controller/profile/disposal probes never renew another receiver lease', async () => {
  for (const change of ['controller', 'profile', 'disposed']) {
    const f = presenceFixture(); const gate = deferred();
    f.value.controller.runJavaScript = () => gate.promise;
    f.value.pollLocalPushReceiver(); await ticks();
    if (change === 'controller') f.value.controller = {};
    if (change === 'profile') f.value.activeProfile = { id: 'p2', isIncognito: false };
    if (change === 'disposed') f.value.disposed = true;
    gate.resolve('1'); await ticks();
    assert.equal(f.leases.length, 0); assert.equal(f.tracked.length, 0);
  }
});

let destroyed = 0, requests = [], nativeCalls = 0;
const validYaml = 'proxies:\n  - name: n\n    type: ss\n    server: public.example\n    port: 443';
let response = async () => ({ responseCode: 200, result: validYaml, header: { 'profile-update-interval': '24' } });
let normalize = () => ({ ok: true, yaml: validYaml, providers: [] });
const originalLoad = Module._load;
Module._load = function (name, parent, main) {
  if (name === '@kit.NetworkKit') return { http: { HttpDataType: { STRING: 1 }, RequestMethod: { GET: 'GET' },
    createHttp: () => ({ request: async (url, options) => { requests.push({ url, options }); return response(url); },
      destroy: () => { destroyed++; } }) } };
  if (name === '@kit.ArkWeb') return { webview: {} };
  if (name === 'libmihomo.so') return { default: { webEgressPort: () => 31999 } };
  if (name === '../core/WebEgressGate' || name.endsWith('/core/WebEgressGate')) return { WebEgressGate: {
    isProtected: () => true, isOpen: () => true, isWaitingForRoute: () => false, generation: () => 1
  } };
  if (name.endsWith('/core/MihomoCore')) return { MihomoCore: { normalizeSubscription: raw => {
    nativeCalls++; return JSON.stringify(normalize(JSON.parse(raw)));
  } } };
  if (name.endsWith('/filter/RegionDict')) return { classifyNodeRegion: () => ({ code: 'XX', label: '', tier: 0 }) };
  if (name.endsWith('/config/ConfigBuilder')) {
    return { q: value => JSON.stringify(String(value)), isInfoOrJunkText: () => false };
  }
  return originalLoad.call(this, name, parent, main);
};
const loader = require(path.join(root, 'proxy/subscription/SubscriptionLoader.ets'));
const { SubscriptionLoader: Loader, MAX_SUBSCRIPTION_BODY_BYTES: limit } = loader;
const node = i => `  - name: n${i}\n    type: ss\n    server: public${i}.example\n    port: 443`;

test('P1 subscriptions preserve ordinary YAML, stable group members, rules and rule providers', () => {
  const yaml = 'proxies:\n' + Array.from({ length: 220 }, (_, n) => node(n)).join('\n') +
    '\nproxy-groups:\n  - name: block\n    type: select\n    proxies:\n      - n1\n      - n1\n      - n2' +
    '\n  - name: inline\n    type: select\n    proxies: [n2, n1, n2, n1]' +
    '\nrule-providers:\n  fixture:\n    type: http\n    url: https://rules.example.test/list\nrules:\n  - MATCH,block';
  const parsed = Loader.parseYaml(yaml);
  assert.equal(parsed.proxies.length, 220);
  assert.deepEqual(parsed.groups.map(group => group.members), [['n1', 'n2'], ['n2', 'n1']]);
  assert.ok(parsed.ruleProviders.length >= 1); assert.deepEqual(parsed.rules, ['MATCH,block']);
  assert.equal(loader.parseSubscriptionTextFallback(yaml).ok, true);
});

test('P1 YAML and URI normalization have safe node and group ceilings', () => {
  const parsed = Loader.parseYaml('proxies:\n' +
    Array.from({ length: loader.MAX_PARSED_PROXY_NODES + 20 }, (_, i) => node(i)).join('\n') +
    '\nproxy-groups:\n' + Array.from({ length: loader.MAX_PARSED_PROXY_GROUPS + 2 }, (_, i) =>
      `  - name: g${i}\n    type: select\n    proxies: [n1]`).join('\n'));
  assert.equal(parsed.proxies.length, loader.MAX_PARSED_PROXY_NODES);
  assert.equal(parsed.groups.length, loader.MAX_PARSED_PROXY_GROUPS);
  const uri = 'trojan://password@public.example:443#';
  const normalized = loader.parseSubscriptionTextFallback(Array.from({ length: 5020 }, (_, i) => uri + i).join('\n'));
  assert.equal(normalized.ok, true); assert.equal(normalized.data.proxies.length, loader.MAX_PARSED_PROXY_NODES);
});

test('P1 multibyte and surrogate UTF-8 limits reject before native parsing and public YAML allocation', async () => {
  for (const glyph of ['x', '\u4e2d', '\ud83d\ude00']) {
    const wide = glyph.repeat(Math.floor(limit / Buffer.byteLength(glyph)) + 1);
    const calls = nativeCalls;
    assert.equal((await Loader.parsePasted(wide)).ok, false);
    assert.equal(nativeCalls, calls);
    assert.equal(loader.normalizeSubscriptionFallback(wide).ok, false);
    assert.equal(loader.parseSubscriptionTextFallback(wide).ok, false);
    assert.equal(Loader.parseYaml(wide).proxies.length, 0);
    for (const method of ['parseProxies', 'parseGroups', 'parseRules', 'parseRuleProviders']) {
      assert.deepEqual(Loader[method](wide), []);
    }
  }
  const boundary = validYaml + '\n#' + 'x'.repeat(limit - validYaml.length - 2);
  assert.equal(Buffer.byteLength(boundary), limit);
  assert.equal((await Loader.parsePasted(boundary)).ok, true, 'the existing 8 MiB boundary remains inclusive');
});

test('P1 oversized normalized native output is rejected before YAML parsing', async () => {
  const saved = normalize;
  try {
    normalize = () => ({ ok: true, yaml: '\u4e2d'.repeat(Math.floor(limit / 3) + 1), providers: [] });
    const result = await Loader.parsePasted(validYaml);
    assert.equal(result.ok, false); assert.match(result.error, /normalized.*8 MB/);
  } finally { normalize = saved; }
});

test('P1 HTTP success, rejection and non-200 paths destroy each request and apply transport cap', async () => {
  const saved = response;
  try {
    for (const mode of ['success', 'throw', 'status', 'oversize']) {
      const before = destroyed;
      response = async () => {
        if (mode === 'throw') throw Error('fixture transport error');
        return { responseCode: mode === 'status' ? 503 : 200,
          result: mode === 'oversize' ? 'x'.repeat(limit + 1) : validYaml,
          header: { 'profile-update-interval': '24' } };
      };
      const result = await Loader.fetchAndParse('https://subscription.example.test/list', false);
      assert.equal(result.ok, mode === 'success'); assert.equal(destroyed, before + 1);
      assert.equal(requests.at(-1).options.maxLimit, limit);
      if (result.ok) assert.equal(result.updateIntervalHours, 24);
    }
  } finally { response = saved; }
});

test('P1 provider bytes and count are bounded and all provider requests are destroyed', async () => {
  const savedNormalize = normalize, savedResponse = response;
  const providers = Array.from({ length: 3 }, (_, i) => ({ name: 'p' + i, url: 'https://provider.example.test/' + i }));
  try {
    normalize = input => input.providers.length ? { ok: true, yaml: validYaml, providers: [] } :
      { ok: true, yaml: '', providers };
    response = async () => ({ responseCode: 200, result: 'x'.repeat(limit), header: {} });
    let before = destroyed;
    const aggregate = await Loader.parsePasted(validYaml, false);
    assert.equal(aggregate.ok, false); assert.match(aggregate.error, /16 MB aggregate/);
    assert.equal(destroyed, before + 3);
    response = async () => ({ responseCode: 200, result: '\u4e2d'.repeat(Math.floor(limit / 3) + 1), header: {} });
    before = destroyed;
    const wide = await Loader.parsePasted(validYaml, false);
    assert.equal(wide.ok, false); assert.match(wide.error, /provider body.*8 MB/); assert.equal(destroyed, before + 1);
    normalize = () => ({ ok: true, yaml: '', providers: Array.from({ length: 17 }, () => providers[0]) });
    before = destroyed;
    assert.equal((await Loader.parsePasted(validYaml, false)).ok, false); assert.equal(destroyed, before);
    normalize = savedNormalize;
    normalize = input => input.providers.length ? { ok: true, yaml: validYaml, providers: [] } :
      { ok: true, yaml: '', providers: [providers[0]] };
    response = savedResponse;
    assert.equal((await Loader.parsePasted(validYaml, false)).ok, true, 'valid two-pass providers remain supported');
  } finally { normalize = savedNormalize; response = savedResponse; }
});

(async () => {
  for (const item of cases) { await item.body(); console.log('PASS ' + item.name); }
  console.log(`Cycle 15 audit fixes: ${cases.length} behavioral tests passed.`);
})().catch(error => { console.error(error); process.exitCode = 1; }).finally(() => { Module._load = originalLoad; });
