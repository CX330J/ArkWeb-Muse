// Execute the shipped host callbacks with a fake controller and monotonic clock.
// No network, device, persisted profile or Web page is involved.
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const path = require('node:path');
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const source = name => fs.readFileSync(path.join(__dirname, '../entry/src/main/ets', name + '.ets'), 'utf8');
const host = source('web/MuseWebHost');
const compile = text => ts.transpileModule(text, {
  compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
}).outputText;
function library(name) {
  const ctx = { exports: {} };
  vm.runInNewContext(compile(source(name)), ctx);
  return ctx.exports;
}
const nav = library('web/HandoffNavigation');
const policy = library('web/HandoffGatePolicy');
const config = library('core/constants/AppConfig');
const HOME_URL = 'https://muse.ai';
function method(name) {
  const offset = Math.max(host.indexOf('\n  private ' + name + '('), host.indexOf('\n  ' + name + '('));
  assert.ok(offset >= 0, name);
  const ast = ts.createSourceFile('test.ts', 'class Host {' + host.slice(offset), ts.ScriptTarget.Latest, true);
  return ast.statements[0].members[0].getText(ast);
}
function callback(name) {
  const pos = host.indexOf('.' + name + '((event:');
  assert.ok(pos >= 0, name);
  const start = host.indexOf('=> {', pos) + 4;
  const end = host.indexOf('\n          })', start);
  assert.ok(end > start, name);
  return name + '(event) {' + host.slice(start, end) + '\n}';
}
const members = [
  'clearInitialRetryTimer', 'resetInitialRetryState', 'armInitialRetry',
  'isRetryableDocument', 'handleMainFrameError', 'safeLoadUrl',
  'markLoadStarted', 'targetUrlAfterGateOpen', 'loadGateTarget',
  'isTransientWebError', 'onProxyGateChanged', 'executePendingNavCommand',
  'currentUrlSafe', 'canTouchController', 'performRenderReload',
  'onNativeForegroundChanged', 'onWebSurfaceVisibilityChanged', 'resumeInitialRetry',
  'dismissContinuityRecovery', 'coldTransportAvailable', 'dispatchIconBoostAfterPaint',
  'signalRetainedPageRecovery', 'probeRetainedPageRecovery', 'controlledReloadRetainedPage'
].map(method);
const events = ['onErrorReceive', 'onHttpErrorReceive', 'onPageBegin', 'onPageEnd',
  'onPageVisible', 'onFirstContentfulPaint'].map(callback);
const code = compile('class Host {\n' + members.concat(events).join('\n') + '\n} globalThis.Host = Host;');
const noop = () => {};
const delay = 180;
const errorPage = 'web_error.html';
function request(url, verb = 'GET', main = true) {
  return { getRequestUrl: () => url, isMainFrame: () => main,
    getRequestMethod() { if (verb === 'throw') throw Error('unavailable'); return verb; } };
}
function fixture(verb = 'GET', url = HOME_URL) {
  let now = 0, seq = 0, epoch = 3, open = true, current = url;
  const timers = new Map(), loads = [], network = [];
  const ctx = {
    ...nav, ...policy, ...config, HOME_URL, TAG: 'test', ICON_BOOST_JS: '',
    ERROR_PAGE_RAWFILE: errorPage, $rawfile: name => 'resource://rawfile/' + name,
    INITIAL_GET_RETRY_DELAY_MS: delay, StartupOverlayEvent: {}, WebNavCommand: { RELOAD: 'reload' },
    WEB_BACKGROUND_TIMER_ACTIVITY: { markStreamingUnknown: noop },
    WebEgressGate: { isOpen: () => open, generation: () => epoch, isProtected: () => true, isWaitingForRoute: () => false },
    appLogger: { info: noop, warn: noop }, beginPostGatePrewarmEpoch: () => 1,
    initialStartupLoadState: () => ({ awaitingFirstContent: true }), isControllerCallable: (disposed, attached) => !disposed && attached,
    buildAcceptLanguageHeaders: () => [], clearTimeout: id => timers.delete(id),
    setTimeout(fn, ms) { timers.set(++seq, { fn, due: now + ms }); return seq; }
  };
  vm.runInNewContext(code, ctx);
  const h = new ctx.Host();
  const req = request(url, verb);
  Object.assign(h, {
    nativeForeground: true, webSurfaceVisible: true, disposed: false,
    controllerAttached: true, firstLoadDone: true, firstLoadCompleted: false, awaitingFirstContent: true,
    proxyGateReady: true, initialUrl: HOME_URL, lastRealUrl: url,
    navigation: new nav.HandoffNavigation(), retriedInitialGet: false, initialRetryTimerId: -1,
    pendingInitialRetryTarget: '', pendingInitialRetryEpoch: -1, pendingInitialRetryRevision: -1,
    startupTimeline: null, postGatePrewarmTimerId: -1, reloadTimerId: -1, fingerprint: {},
    perfTracker: { markPageEnd: noop, markPageBegin: noop, markFirstContentfulPaint: noop },
    recoveryPolicy: { onSuccessfulPageEnd: noop, onPageVisible: noop }, scheduleGrantedRenderRecovery: noop,
    controller: { getUrl: () => current, loadUrl(target) { loads.push(target); current = target; },
      stop: noop, setNetworkAvailable(value) { network.push(value); },
      runJavaScript() { return Promise.resolve(''); } },
    markNavigationStarted: noop, dispatchBlanklessLoad(target) { this.safeLoadUrl(target); },
    retireStartupOverlay() { this.awaitingFirstContent = false; }, setLastProgress: noop, logPerf: noop,
    publishState: noop, syncWebViewActive: noop, schedulePostPaintPrewarm: noop,
    armPostPaintPrewarmFallback: noop, clearPostGatePrewarmTimer: noop,
    invalidateBlankless: noop, syncNotificationForeground: noop, frameBooster: { stop: noop },
    trackContinuityRoute: noop, syncWebActivity: noop, cancelContinuityCapture: noop,
    scheduleGatePresentationMark: noop, resumeDeferredRenderRecovery: noop,
    retireContinuityRecoveryAfterPaint: noop, clearContinuitySnapshot: noop,
    onWebImeHeightChanged: noop, onWebSheetChange: noop
  });
  ctx.prewarmMuseOrigins = noop;
  ctx.isMuseOrigin = value => { try { return new URL(value).hostname === 'muse.ai'; } catch { return false; } };
  h.navigation.request(url, epoch, req);
  h.onPageBegin({ url });
  return {
    h, req, url, loads, network, timers,
    changeUrl(value) { current = value; },
    error(code = -100, r = req) { h.onErrorReceive({ request: r, error: { getErrorCode: () => code, getErrorInfo: () => '' } }); },
    close() { open = h.proxyGateReady = false; epoch++; h.onProxyGateChanged(); },
    reopen() { open = h.proxyGateReady = true; h.onProxyGateChanged(); },
    tick(ms) {
      now += ms;
      for (const [id, item] of timers) if (item.due <= now) { timers.delete(id); item.fn(); }
    },
    end() { h.onPageEnd({ url }); }, paint() { h.onFirstContentfulPaint({ firstContentfulPaintMs: 111 }); },
    show() { h.onPageVisible({ url }); }
  };
}
let count = 0;
function test(label, run) { run(); console.log('PASS', label); count++; }

test('a late End, Begin, Visible or FCP cannot cancel a single retry after a main resource failure', () => {
  for (const code of [-100, -101, -21, -118, -324]) {
    const x = fixture();
    x.show(); x.error(code); x.tick(110); x.end(); x.paint(); x.show(); x.error(code);
    x.h.onPageBegin({ url: x.url });
    assert.equal(x.h.firstLoadCompleted, false);
    assert.equal(x.h.navigation.hasContent, false);
    assert.equal(x.timers.size, 1);
    x.tick(delay - 111);
    assert.deepEqual(x.loads, []);
    x.tick(1);
    assert.deepEqual(x.loads, [x.url]);
    x.end(); x.paint();
    assert.equal(x.h.navigation.hasContent, true,
      'a current-gate paint/end callback can retire the overlay after the accepted retry dispatch');
    x.h.onPageBegin({ url: x.url }); x.error(); // prior request object
    x.paint(); x.end(); x.tick(10000);
    assert.equal(x.h.navigation.hasContent, true);
    assert.deepEqual(x.loads, [x.url]);
  }
});
test('only the verified replacement route owns recovery after a cut', () => {
  for (const ms of [0, 90, 110, delay - 1]) {
    const x = fixture('GET', HOME_URL + '/fixture');
    x.error(); x.tick(ms); const stale = [...x.timers.values()][0].fn;
    x.close(); x.end(); x.paint(); x.tick(1000); stale();
    assert.deepEqual(x.loads, []);
    x.reopen(); stale(); x.tick(1000);
    assert.deepEqual(x.loads, [x.url]);
  }
});
test('a hidden or backgrounded host defers its retry and a disposed host cannot retry', () => {

  for (const hideSurface of [true, false]) {
    const x = fixture(); x.error();
    const visibility = visible => {
      if (hideSurface) x.h.onWebSurfaceVisibilityChanged(true, visible ? 1 : 0);
      else { x.h.nativeForeground = visible; x.h.onNativeForegroundChanged(); }
    };
    visibility(false); x.tick(500); assert.deepEqual(x.loads, []);
    visibility(true); x.tick(delay); assert.deepEqual(x.loads, [x.url]);
  }

  const x = fixture(); x.error(); x.h.disposed = true; x.tick(delay);
  assert.deepEqual(x.loads, []);
});
test('unknown verbs, submissions, assets, nonstandard ports and login exchanges cannot be replayed', () => {
  for (const [verb, url] of [['POST'], ['throw'], [''], ['PUT'], ['GET', HOME_URL + '/api/auth/callback'],
    ['GET', HOME_URL + '/?code=fixture'], ['GET', HOME_URL + '/oauth2'], ['GET', HOME_URL + '/logout'],
    ['GET', HOME_URL + '/?access_token=fixture'], ['GET', 'https://assets.muse.ai/'],
    ['GET', 'https://muse.ai:8443/'], ['GET', 'http://muse.ai/'], ['GET', 'https://other.invalid/']]) {
    for (const withError of [false, true]) {
      const x = fixture(verb, url);
      if (withError) x.error(-324);
      x.close(); x.reopen(); x.end(); x.paint(); x.tick(2000);
      assert.equal(x.loads.some(u => u.startsWith('http')), false);
      assert.equal(x.h.navigation.hasContent, false);
      assert.ok(x.h.dispatchFailed || x.loads.some(u => u.endsWith(errorPage)));
      x.h.performRenderReload();
      assert.equal(x.loads.some(u => u.startsWith('http')), false);
    }
  }
  const n = new nav.HandoffNavigation();
  n.request(HOME_URL, 3); n.begin(HOME_URL, 3);
  assert.equal(n.canReplay(), false, 'Begin alone cannot establish GET');
});
test('second failure stays terminal across route changes until manual recovery', () => {
  const x = fixture(); x.error(); x.tick(delay);
  const next = request(x.url);
  x.h.navigation.request(x.url, 3, next);
  x.error(-101, next); x.end(); x.paint(); x.tick(5000);
  assert.deepEqual(x.loads, [x.url, 'resource://rawfile/' + errorPage]);
  assert.equal(x.h.navigation.hasContent, false);
  x.close(); x.reopen(); x.tick(500);
  assert.equal(x.loads.length, 2);
  x.h.pendingNavCommand = 'reload'; x.h.executePendingNavCommand();
  assert.equal(x.loads[2], x.url);
  assert.equal(x.h.retriedInitialGet, false);
});

test('terminal recovery errors and local error pages cannot hide the usable failure surface', () => {
  for (const loadThrows of [false, true]) {
    const x = fixture(); x.h.continuityRecovering = true; x.h.continuityRecoveryPainted = true;
    let cleared = 0; x.h.clearContinuitySnapshot = () => cleared++;
    if (loadThrows) x.h.controller.loadUrl = () => { throw Error('renderer unavailable'); };
    x.error(500);
    assert.equal(x.h.continuityRecovering, false); assert.equal(x.h.continuityRecoveryPainted, false);
    assert.equal(cleared, 1);
    if (loadThrows) assert.equal(x.h.dispatchFailed, true, 'native failed-load retry becomes visible');
    else assert.equal(x.loads.at(-1), 'resource://rawfile/' + errorPage);
    x.h.continuityRecovering = true;
    x.h.onPageEnd({ url: 'resource://rawfile/' + errorPage });
    assert.equal(x.h.continuityRecovering, false, 'a loaded local error page is never covered');
  }
});

test('a synchronous renderer reload rejection exposes the native failed-load retry', () => {
  const x = fixture(); x.h.continuityRecovering = true;
  x.h.controller.loadUrl = () => { throw Error('renderer unavailable'); };
  assert.equal(x.h.safeLoadUrl(x.url), false);
  assert.equal(x.h.dispatchFailed, true); assert.equal(x.h.continuityRecovering, false);
});
test('painted chats survive handoff, aborted redirects and subresource errors', () => {
  const x = fixture(); x.error(-3); x.error(-400); x.error(-324, request(x.url, 'GET', false));
  x.paint(); x.close(); x.reopen(); x.tick(500);
  assert.deepEqual(x.loads, []); assert.deepEqual(x.network, [false, true]);
});
test('an unrelated navigation supersedes a pending retry', () => {
  const x = fixture(); x.error();
  const next = HOME_URL + '/another';
  x.changeUrl(next); x.h.navigation.request(next, 3, request(next));
  x.h.onPageBegin({ url: next }); x.error(); x.tick(500);
  assert.deepEqual(x.loads, []);
  assert.equal(x.h.navigation.requestedUrl(), next);
});
test('a rejected local error page offers a native recovery action', () => {
  const x = fixture(); x.h.controller.loadUrl = () => { throw Error('detached'); };
  x.h.onHttpErrorReceive({ request: x.req, response: { getResponseCode: () => 503 } });
  x.end(); x.paint(); assert.equal(x.h.dispatchFailed, true); assert.equal(x.h.firstLoadCompleted, false);
});
console.log('Main-document recovery:', count, 'groups passed.');
