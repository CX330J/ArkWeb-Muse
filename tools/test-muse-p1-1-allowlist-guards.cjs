'use strict';

// Execute production parsers, navigation methods and Web callbacks with fake
// controllers/gates. No device, credentials, network or rewritten policy code.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = name => fs.readFileSync(path.join(root, name + '.ets'), 'utf8');
const transpile = source => ts.transpileModule(source, { compilerOptions: {
  target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
} }).outputText;
function compile(source, imports = {}) {
  const module = { exports: {} };
  new Function('require', 'module', 'exports', transpile(source))(name => {
    assert.ok(Object.hasOwn(imports, name), 'unexpected dependency ' + name);
    return imports[name];
  }, module, module.exports);
  return module.exports;
}
function method(source, name) {
  const start = Math.max(source.indexOf('\n  private ' + name + '('), source.indexOf('\n  ' + name + '('));
  const end = source.indexOf('\n  }', start);
  assert.ok(start >= 0 && end > start, 'missing method ' + name);
  return source.slice(start, end + 4);
}
function callback(source, name) {
  const pos = source.indexOf('.' + name + '((event:');
  const start = source.indexOf('=> {', pos) + 4;
  const end = source.indexOf('\n          })', start);
  assert.ok(pos >= 0 && end > start, 'missing callback ' + name);
  return name + '(event) {' + source.slice(start, end) + '\n}';
}
function harness(source, methods, callbacks, bindings) {
  const body = methods.map(name => method(source, name))
    .concat(callbacks.map(name => callback(source, name))).join('\n');
  return new Function(...Object.keys(bindings), transpile('class Harness {' + body + '\n}') +
    '\nreturn Harness;')(...Object.values(bindings));
}
const config = compile(read('core/constants/AppConfig'));
const models = compile(read('core/notifications/NotificationModels'), { '../constants/AppConfig': config });
const router = compile(read('web/WebSchemeRouter'), {
  '@kit.AbilityKit': {}, '@kit.BasicServicesKit': {
    SuppressWarnings: () => () => {}, SuppressWarningsType: {}, deviceInfo: {}
  }, '@kit.TelephonyKit': {}
});
const frame = compile(read('core/performance/FrameRateHelper'), { '@kit.ArkGraphics2D': {},
  './FrameRateTokens': compile(read('core/performance/FrameRateTokens')),
  '../notifications/NotificationModels': models });
const hostSource = read('web/MuseWebHost');
const coordinatorSource = read('app/AppCoordinator');
const abilitySource = read('entryability/EntryAbility');
const lifecycleSource = read('web/WebLifecycle');
const internalStart = lifecycleSource.indexOf('const PROXY_GATE_INTERNAL_SCHEMES:');
const internalEnd = lifecycleSource.indexOf('];', internalStart) + 2;
const gateStart = lifecycleSource.indexOf('export function shouldBlockUrlForProxyGate(');
const gateEnd = lifecycleSource.indexOf('\n}', gateStart) + 2;
const { shouldBlockUrlForProxyGate } = compile(lifecycleSource.slice(internalStart, internalEnd) + '\n' +
  lifecycleSource.slice(gateStart, gateEnd));
const noop = () => {};
let count = 0;
function test(name, run) { run(); count++; console.log('PASS ' + name); }

const rejected = [
  'https://evil.com\\.muse.ai/x', 'https://evil.com\\@muse.ai/x',
  'https://evil.com%5c.muse.ai/x', 'https://evil.com%5C@muse.ai/x',
  'https://muse.ai./', 'https://[::1]/', 'https://[::1.muse.ai/x', 'https://::1.muse.ai/',
  'https://user@muse.ai/', 'https://user:pass@muse.ai/', 'https://muse.ai@evil.example/',
  'https://muse.ai:80/', 'https://muse.ai:8443/', 'https://muse.ai:443:80/',
  'https://muse.ai:abc/', 'https://muse.ai:/', 'https://muse.ai:0443/',
  'https://muse.ai:0/', 'https://muse.ai:65536/', 'https://muse.ai:+443/',
  'javascript:alert(1)', 'http://muse.ai/', 'HTTP://muse.ai/', 'HTTPS://muse.ai/', 'hTtPs://muse.ai/',
  'https://evil.example/', 'https://muse.ai.evil.example/', 'https://evilmuse.ai/',
  'https://%6duse.ai/', 'https://app..muse.ai/', 'https://-app.muse.ai/',
  'https://app-.muse.ai/', 'https://a_b.muse.ai/', 'https://muse.ai /',
  ' https://muse.ai/', 'https://muse.ai/ ', 'https://muse.ai/\u00a0',
  'https://muse.ai/path\\x', 'https://muse.ai/path%5cx', 'https://muse.ai/?thread=%5C',
  'https://muse.ai/#/chat/%5c', 'https://muse.ai/%0a', 'https://muse.ai/%7f',
  'https://muse.ai/%1F', '', '//muse.ai/', 'https:///muse.ai/'
];
for (let code = 0; code < 32; code++) {
  rejected.push('https://muse.ai/' + String.fromCharCode(code));
  rejected.push('https://muse.ai/%' + code.toString(16).padStart(2, '0'));
}
rejected.push('https://muse.ai/\x7f');
const accepted = [
  ['https://muse.ai/', 'https://muse.ai/'],
  ['https://app.muse.ai/chat/123?a=1', 'https://app.muse.ai/chat/123?a=1'],
  ['https://APP.MUSE.AI/x', 'https://app.muse.ai/x'],
  ['https://APP.MUSE.AI:443/x', 'https://app.muse.ai/x'],
  ['https://sub.app.muse.ai/chat/123?thread=123#/chat/123',
    'https://sub.app.muse.ai/chat/123?thread=123#/chat/123'],
  ['https://muse.ai?thread=123', 'https://muse.ai/?thread=123']
];

test('P1-1 strict parser rejects ambiguous authorities, schemes and every C0/DEL byte', () => {
  for (const url of rejected) {
    assert.equal(config.isAllowedMuseHost(url), false, url);
    assert.equal(config.extractStrictMuseHttpsUrl(url), '', url);
  }
  for (const url of [undefined, null, 42, {}]) assert.equal(config.extractStrictMuseHttpsUrl(url), '');
});
test('P1-1 legitimate Muse URLs retain routing and canonicalize host/default port', () => {
  for (const [url, expected] of accepted) {
    assert.equal(config.isAllowedMuseHost(url), true, url);
    assert.equal(config.extractStrictMuseHttpsUrl(url), expected);
    assert.equal(config.extractStrictMuseHttpsUrl(expected), expected, 'idempotent');
    assert.match(new URL(expected).hostname, /^(?:[a-z0-9-]+\.)*muse\.ai$/);
    assert.equal(config.extractStrictHttpsHostname(url), new URL(expected).hostname);
  }
});
test('P1-1 notification sanitizers and route parsing reject the complete hostile corpus', () => {
  for (const url of rejected.filter(Boolean)) {
    assert.equal(models.sanitizeNotificationUrl(url), '', url);
    assert.equal(models.sanitizeNotificationTargetUrl(url), '', url);
    assert.equal(models.parseNotificationRoute(JSON.stringify({ profileId: 'p1', url })), null, url);
  }
});
test('P1-1 reconstructed notification URLs stay validated while secrets are removed', () => {
  const url = 'https://APP.MUSE.AI:443/chat/123?thread=123&token=secret#/chat/123';
  const expected = 'https://app.muse.ai/chat/123?thread=123#/chat/123';
  assert.equal(models.sanitizeNotificationTargetUrl(url), expected);
  assert.equal(models.sanitizeNotificationUrl(url), 'https://app.muse.ai/chat/123');
  const route = models.parseNotificationRoute(JSON.stringify({ profileId: 'p1', url }));
  assert.equal(route.url, expected);
  assert.equal(config.extractStrictMuseHttpsUrl(route.url), route.url);
  assert.equal(models.parseNotificationRoute(models.serializeNotificationRoute(route)).url, expected);
});

const Ability = harness(abilitySource, ['extractAllowedDeepLink', 'extractNotificationRoute',
  'readWantString', 'hasOversizedWantField'], [], { ...config, ...models,
  appLogger: { warn: noop }, TAG: 'fixture',
  MAX_WANT_NUMBER: 2147483647, MAX_WANT_NONCE: Number.MAX_SAFE_INTEGER });
test('P1-1 Ability deep links and notification Want URLs never return a raw target', () => {
  const ability = new Ability();
  ability.readWantNumber = () => 0;
  for (const url of rejected) {
    assert.equal(ability.extractAllowedDeepLink({ uri: url }), '', url);
    assert.equal(ability.extractNotificationRoute({ parameters: { 'muse.url': url } }), '', url);
  }
  const raw = 'https://APP.MUSE.AI:443/chat/123?thread=123';
  const expected = 'https://app.muse.ai/chat/123?thread=123';
  assert.equal(ability.extractAllowedDeepLink({ uri: raw }), expected);
  const encoded = ability.extractNotificationRoute({ parameters: { 'muse.url': raw } });
  assert.equal(models.parseNotificationRoute(encoded).url, expected);
});

function coordinatorFixture() {
  const state = { open: true, waiting: false }, loads = [], navigations = [];
  const Coordinator = harness(coordinatorSource, ['loadUrl', 'resumeWebNavigation', 'attachController'], [], {
    ...config, ...models,
    WebEgressGate: { isOpen: () => state.open, isWaitingForRoute: () => state.waiting },
    StartupPhase: { ATTACH: 1 }, CoreServices: { logger: { warn: noop } }, TAG: 'fixture'
  });
  const value = new Coordinator();
  Object.assign(value, { initialized: true, disposed: false, switching: false, switchingForNotification: false,
    proxyGateReady: true, pendingUrl: '', pendingGateUrl: '', pendingRouteUrl: '', pendingNotificationRoute: null,
    pendingCloudDeliveryId: '', activeProfile: { fingerprint: { acceptLanguage: 'en-US' } },
    controller: { loadUrl: (...args) => loads.push(args) }, notificationNavigationHost: null, webMountKey: 'mount',
    downloadCoordinator: null, context: null, startupTimeline: { mark: noop },
    getLiveNotificationHost: () => ({ navigate: url => { navigations.push(url); return true; } }),
    hasPendingNotificationOpen: () => false,
    hasReservedWebNavigation() { return this.pendingGateUrl.length > 0; } });
  return { value, state, loads, navigations };
}
test('NEW-11 closed gate drops rejected targets without controller loads or raw pending state', () => {
  for (const attached of [true, false]) {
    for (const switching of [true, false]) {
      const f = coordinatorFixture();
      f.value.proxyGateReady = f.state.open = false;
      if (!attached) f.value.controller = null;
      f.value.switching = switching;
      for (const url of rejected) f.value.loadUrl(url);
      assert.equal(f.loads.length, 0);
      for (const key of ['pendingUrl', 'pendingRouteUrl', 'pendingGateUrl']) assert.equal(f.value[key], '');
    }
  }
});
test('P1-1 coordinator stores only canonical targets and consults the live gate', () => {
  const f = coordinatorFixture(), raw = 'https://APP.MUSE.AI:443/chat/123?thread=123';
  const expected = 'https://app.muse.ai/chat/123?thread=123';
  f.state.open = false; // projected ready is deliberately stale.
  f.value.loadUrl(raw);
  assert.equal(f.value.pendingGateUrl, expected); assert.equal(f.loads.length, 0);
  f.value.resumeWebNavigation(); assert.equal(f.navigations.length, 0);
  f.state.open = true; f.state.waiting = true;
  f.value.resumeWebNavigation(); assert.equal(f.navigations.length, 0);
  f.state.waiting = false;
  f.value.resumeWebNavigation(); assert.deepEqual(f.navigations, [expected]);
  assert.equal(f.value.pendingGateUrl, '');
  f.value.switching = true; f.value.loadUrl(raw); assert.equal(f.value.pendingRouteUrl, expected);
});
test('P1-1 coordinator revalidates pending gate state and attach replays before use', () => {
  for (const url of rejected) {
    const f = coordinatorFixture();
    f.value.pendingGateUrl = url; f.value.resumeWebNavigation();
    assert.equal(f.value.pendingGateUrl, ''); assert.equal(f.navigations.length, 0);
    for (const key of ['pendingUrl', 'pendingRouteUrl']) {
      f.value[key] = url;
      f.value.attachController(f.value.controller, 'mount', noop, noop, noop);
      assert.equal(f.value[key], ''); assert.equal(f.loads.length, 0, key + ': ' + url);
      assert.equal(f.navigations.length, 0, key + ' via live host: ' + url);
    }
  }
  // 7c079b9 reuses the live webview host first and only falls back to a raw
  // controller load when that host declines; both see the normalized target.
  const reused = coordinatorFixture();
  reused.value.pendingUrl = 'https://APP.MUSE.AI:443/chat/123';
  reused.value.attachController(reused.value.controller, 'mount', noop, noop, noop);
  assert.deepEqual(reused.navigations, ['https://app.muse.ai/chat/123']);
  assert.equal(reused.loads.length, 0);
  const fallback = coordinatorFixture();
  fallback.value.getLiveNotificationHost = () => ({ navigate: () => false });
  fallback.value.pendingUrl = 'https://APP.MUSE.AI:443/chat/123';
  fallback.value.attachController(fallback.value.controller, 'mount', noop, noop, noop);
  assert.equal(fallback.loads[0][0], 'https://app.muse.ai/chat/123');
});

function hostFixture() {
  const state = { open: true, waiting: false, now: 5000 }, loads = [], dispatches = [], requests = [];
  const Host = harness(hostSource, ['safeLoadUrl', 'navigateNotificationTarget', 'handleSchemeDecision',
    'recentUserGesture', 'onWebTouch'], ['onLoadIntercept', 'onTouch'], {
    ...config, ...router, ...frame, ...models, shouldBlockUrlForProxyGate,
    WebEgressGate: { isOpen: () => state.open, isWaitingForRoute: () => state.waiting, generation: () => 1 },
    Date: { now: () => state.now }, appLogger: { info: noop, warn: noop }, TAG: 'fixture',
    FRAME_BOOST_IDLE_MS: Number(hostSource.match(/const FRAME_BOOST_IDLE_MS: number = (\d+);/)[1]),
    buildAcceptLanguageHeaders: () => [],
    dispatchExternalScheme: (_ctx, decision) => dispatches.push(decision),
  });
  const value = new Host();
  Object.assign(value, { disposed: false, proxyGateReady: true, lastUserGestureMs: 0,
    firstLoadDone: true, deferredRenderRecovery: false, reloadTimerId: -1, fingerprint: {},
    navigation: { request: (...args) => requests.push(args), requestedUrl: () => '', hasContent: false },
    controller: { loadUrl: (...args) => loads.push(args) }, canTouchController: () => true,
    resolveContext: () => ({}), currentUrlSafe: () => '', trackContinuityRoute: noop,
    // 5d1e68c boosts every touch through the shared booster and only stamps a
    // gesture when its kind changes (field default -1).
    resetInitialRetryState: noop, lastUserGestureKind: -1, frameBooster: { coalescedBoostFor: noop } });
  return { value, state, loads, dispatches, requests };
}
const requestEvent = (url, main = true) => ({ data: { getRequestUrl: () => url, isMainFrame: () => main } });
test('P1-1 host native and notification navigation reject all unsafe targets before side effects', () => {
  for (const firstLoad of [true, false]) {
    const f = hostFixture();
    f.value.firstLoadDone = !firstLoad;
    f.value.dispatchBlanklessLoad = () => assert.fail('unsafe first load');
    for (const url of rejected) {
      assert.equal(f.value.safeLoadUrl(url), false, url);
      assert.equal(f.value.navigateNotificationTarget(url), false, url);
    }
    assert.equal(f.loads.length, 0); assert.equal(f.requests.length, 0);
  }
});
test('P1-1 both first and subsequent notification loads pass only canonical Muse URLs', () => {
  const raw = 'https://APP.MUSE.AI:443/chat/123?thread=123', expected = 'https://app.muse.ai/chat/123?thread=123';
  for (const firstLoad of [true, false]) {
    const f = hostFixture(); f.value.firstLoadDone = !firstLoad;
    f.value.markLoadStarted = noop;
    f.value.dispatchBlanklessLoad = url => f.value.safeLoadUrl(url);
    assert.equal(f.value.navigateNotificationTarget(raw), true);
    assert.equal(f.loads[0][0], expected); assert.equal(f.requests[0][0], expected);
  }
});
test('P2-4 external schemes require main frame and a recent native gesture, consumed once', () => {
  for (const url of ['weixin://launch', 'tel:123456789', 'mailto:person@example.test']) {
    const f = hostFixture();
    for (const [main, gesture] of [[false, false], [false, true], [true, false]]) {
      f.value.lastUserGestureMs = gesture ? f.state.now : 0;
      assert.equal(f.value.onLoadIntercept(requestEvent(url, main)), true);
      assert.equal(f.dispatches.length, 0, url);
    }
    for (const stamp of [f.state.now - 1001, f.state.now + 1]) {
      f.value.lastUserGestureMs = stamp;
      f.value.onLoadIntercept(requestEvent(url)); assert.equal(f.dispatches.length, 0);
    }
    f.value.onTouch({ type: frame.TOUCH_KIND_UP, touches: [] });
    f.state.now += 1000;
    assert.equal(f.value.onLoadIntercept(requestEvent(url)), true);
    assert.equal(f.dispatches.length, 1, url);
    assert.equal(f.value.lastUserGestureMs, 0);
    f.value.onLoadIntercept(requestEvent(url)); assert.equal(f.dispatches.length, 1);
  }
});
test('P2-4 only native touch Down/Up refresh authorization, never Move/Cancel', () => {
  const f = hostFixture();
  for (const kind of [frame.TOUCH_KIND_DOWN, frame.TOUCH_KIND_UP]) {
    f.value.lastUserGestureMs = 0;
    f.value.onTouch({ type: kind, touches: [] });
    assert.equal(f.value.lastUserGestureMs, f.state.now);
  }
  for (const kind of [frame.TOUCH_KIND_MOVE, frame.TOUCH_KIND_CANCEL]) {
    f.value.lastUserGestureMs = 0;
    f.value.onTouch({ type: kind, touches: [] }); assert.equal(f.value.lastUserGestureMs, 0);
  }
});
test('P2-5 stale ready snapshot blocks every top-level navigation before side effects', () => {
  assert.doesNotMatch(hostSource, /\.onInterceptRequest\s*\(/,
    'MuseWebHost no longer round-trips subresources through the UI thread');
  const f = hostFixture(); f.state.open = false;
  for (const url of ['https://muse.ai/chat/123', 'https://cdn.example.test/a.js', 'HTTP://muse.ai/x']) {
    for (const main of [true, false]) assert.equal(f.value.onLoadIntercept(requestEvent(url, main)), true);
  }
  assert.equal(f.requests.length, 0);
  assert.equal(f.value.onLoadIntercept({ data: { getRequestUrl() { throw Error('fixture'); } } }), true);
});
test('P2-5 live open gate permits top-level Muse navigation while closed gate fails closed', () => {
  const f = hostFixture(), url = 'https://muse.ai/chat/123';
  assert.equal(f.value.onLoadIntercept(requestEvent(url)), false);
  f.value.proxyGateReady = false;
  assert.equal(f.value.onLoadIntercept(requestEvent(url)), true);
  f.state.open = false; f.state.waiting = true;
  assert.equal(f.value.onLoadIntercept(requestEvent(url)), true);
  f.state.waiting = false;
  f.value.proxyGateReady = true;
  assert.equal(f.value.onLoadIntercept(requestEvent('resource://rawfile/web_error.html')), true);
});
console.log('OK ' + count + ' Muse allowlist/gesture/live-gate regression checks; ' + rejected.length + ' hostile URL cases');
