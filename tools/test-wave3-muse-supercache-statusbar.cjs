'use strict';

// Execute shipped methods with deterministic OS, compositor, native and clock boundaries.
// These checks do not claim handset Present cadence, Web snapshot support or background residence.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = file => fs.readFileSync(path.join(root, file + '.ets'), 'utf8');
const abilitySource = read('entryability/EntryAbility');
const hostSource = read('web/MuseWebHost');
const coordinatorSource = read('app/AppCoordinator');
const noop = () => {};
const logger = { info: noop, warn: noop, error: noop, errorObject: noop };
const ticks = async () => { for (let index = 0; index < 16; index++) await Promise.resolve(); };
function deferred() {
  let resolve, reject;
  const promise = new Promise((yes, no) => { resolve = yes; reject = no; });
  return { promise, resolve, reject };
}
function method(source, name) {
  const match = source.match(new RegExp('^  (?:private )?(?:async )?' + name + '\\(', 'm'));
  assert.ok(match, name + ' exists');
  const ast = ts.createSourceFile('Fixture.ts', 'class Fixture {\n' + source.slice(match.index),
    ts.ScriptTarget.Latest, true);
  return ast.statements[0].members[0].getText(ast);
}
function compile(text, bindings = {}) {
  const sandbox = { exports: {}, console, setTimeout, clearTimeout,
    AppStorage: { get: () => true }, ...bindings };
  vm.runInNewContext(ts.transpileModule(text, { compilerOptions: {
    target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
  } }).outputText, sandbox);
  return sandbox;
}
function harness(source, names, bindings) {
  return compile('class Fixture {\n' + names.map(name => method(source, name)).join('\n') +
    '\n} exports.Fixture=Fixture;', bindings).exports.Fixture;
}
function timerHost() {
  let sequence = 0;
  const timers = new Map();
  return { timers, setTimeout(callback, delay) {
    timers.set(++sequence, { callback, delay }); return sequence;
  }, clearTimeout(id) { timers.delete(id); } };
}
let passed = 0;
async function test(name, body) {
  await body(); passed++; console.log('PASS ' + name);
}

const lifecycle = compile(read('web/WebLifecycle'), {
  require: () => ({ webview: {} })
}).exports;
const blanklessSdk = { setBlanklessLoadingCacheCapacity: value => value };
const blankless = compile(read('web/BlanklessLoadingPolicy'), {
  require: name => name === '@kit.ArkWeb' ? { webview: { WebviewController: blanklessSdk } } : {},
  SuppressWarnings: () => noop, SuppressWarningsType: { SYSCAP: 0 }
}).exports;

function abilityFixture() {
  const time = timerHost(), storage = new Map(), events = [], requests = [], canceled = [];
  let now = 1000;
  const quota = { remainingQuota: 20000, transientTasks: [] };
  const api = { getTransientTaskInfo: async () => quota,
    requestSuspendDelay(reason, callback) {
      requests.push({ reason, callback }); return { requestId: requests.length, actualDelayTime: 10000 };
    },
    getRemainingDelayTime: async () => 8000,
    cancelSuspendDelay: id => canceled.push(id) };
  const coordinator = { pending: true,
    onAbilityForeground() { events.push('coordinator-foreground'); },
    onAbilityBackground() { events.push('coordinator-background'); },
    hasPendingBackgroundTail() { return this.pending; },
    startBackgroundTail(complete) { events.push('tail-start'); this.complete = complete; },
    cancelBackgroundTail() { events.push('tail-cancel'); } };
  const Fixture = harness(abilitySource, ['onConfigurationUpdate', 'applyDarkModeChrome',
    'applySystemBarProperties', 'resolveChromeDark', 'reapplyWindowChrome', 'reapplyForegroundStatusBar',
    'publishWindowMetrics', 'publishAvoidAreaInsets', 'onForeground', 'onBackground',
    'cancelBackgroundTailDelay', 'requestBackgroundTailDelay'], {
    ...time, Date: { now: () => now }, TAG: 'fixture', appLogger: logger,
    TRANSIENT_REMAINING_QUERY_TIMEOUT_MS: 1000,
    ConfigurationConstant: { ColorMode: { COLOR_MODE_DARK: 0, COLOR_MODE_LIGHT: 1 } },
    IS_DARK_MODE: 'dark', APP_FOREGROUND_KEY: 'foreground', PERSONAL_PUSH_MODE: false,
    canIUse: () => true, deviceInfo: { deviceType: 'phone' },
    AppCoordinator: { acquireShared: () => coordinator },
    AppStorage: { get: key => storage.get(key),
      setOrCreate(key, value) { events.push('storage-' + key + '-' + value); storage.set(key, value); } },
    backgroundTaskManager: api
  });
  const value = Object.assign(new Fixture(), { mainWindow: null, contentLoaded: true,
    chromeIsDark: false, systemIsDark: false, chromeSurfaceReady: true, systemBarEpoch: 0, systemBarUpdate: Promise.resolve(), webTheme: null,
    abilityVisible: true, transientEpoch: 0, transientRequestId: -1, transientTimer: -1,
    context: { config: { colorMode: 0 } }, publishedImeHeightVp: 0 });
  value.applyWindowChrome = (target, dark) => {
    target.setWindowBackgroundColor(dark ? '#111317' : '#FFFFFF');
    value.applySystemBarProperties(target, dark, value.systemBarEpoch);
  };
  value.publishWindowMetrics = () => { events.push('window-metrics'); };
  value.publishAvoidAreaInsets = () => { events.push('avoid-area'); };
  return { value, storage, events, api, requests, canceled, quota, coordinator, ...time,
    advance(ms) { now += ms; } };
}

function hostFixture() {
  const time = timerHost(), frames = [], captures = [], activity = [], scripts = [];
  let gateOpen = true, picker = false;
  const Fixture = harness(hostSource, ['releaseContinuityFrame', 'cancelContinuityCapture',
    'clearContinuitySnapshot', 'trackContinuityRoute', 'showContinuityRecovery',
    'retireContinuityRecoveryAfterPaint', 'dismissContinuityRecovery', 'retryContinuityRecovery',
    'onProxyGateChanged',
    'captureContinuityAfterMeaningfulPaint', 'syncWebActivity', 'syncNotificationForeground'], {
    ...lifecycle, ...time, normalizeMuseRoute: blankless.normalizeMuseRoute,
    TAG: 'fixture', appLogger: logger,
    MUSE_BACKGROUND_WEB_MODE_INACTIVE: 'inactive', MUSE_BACKGROUND_WEB_MODE_ACTIVE: 'active-retained', isFilePickerActive: () => picker,
    WebEgressGate: { isOpen: () => gateOpen },
    beginPostGatePrewarmEpoch: () => 1, shouldReloadOnGateReopen: () => false,
    buildNotificationForegroundScript: value => 'foreground=' + value,
    ContinuityFrameCallback: class { constructor(task) { this.task = task; } }
  });
  const value = Object.assign(new Fixture(), {
    disposed: false, nativeForeground: true, proxyGateReady: true, frameBoostSurfaceVisible: true,
    webSurfaceVisible: true,
    profileId: 'p1', isIncognito: false, continuityRoute: '', continuityRouteIdentity: '',
    continuityRouteEpoch: 0, continuityCaptureEpoch: 0, continuityCapturePending: false,
    continuityCaptureTimer: -1, continuityComponentId: 'fixture-web', continuityFrame: undefined,
    continuityScope: { profileId: '', routeEpoch: -1, capturedAtMs: 0 }, continuityRecovering: false,
    continuityRecoveryPainted: false,
    reloadTimerId: -1, deferredRenderRecovery: false, scheduleGatePresentationMark: noop,
    webMarkedInactive: false, backgroundWebMode: 'inactive', notificationForegroundPending: true,
    navigation: { hasContent: true, failedDocument: () => false }, canTouchController: () => true,
    controller: { onActive() { activity.push('active'); }, onInactive() { activity.push('inactive'); },
      runJavaScript(script) { scripts.push(script); return Promise.resolve(''); } },
    getUIContext: () => ({ postFrameCallback(callback) { frames.push(callback.task); },
      getComponentSnapshot: () => ({ get(id, options) {
        assert.equal(id, 'fixture-web'); assert.equal(options.scale, 0.5);
        const pending = deferred(); captures.push(pending); return pending.promise;
      } }) })
  });
  value.trackContinuityRoute('https://muse.ai/thread/a');
  return { value, activity, scripts, frames, captures, ...time,
    gate(open) { gateOpen = open; }, picker(active) { picker = active; },
    frame() { assert.ok(frames.length > 0); frames.shift()(); } };
}
function pixelMap(width = 500, height = 1000) {
  return { releases: 0, getImageInfoSync: () => ({ size: { width, height } }),
    async release() { this.releases++; } };
}

function recoveryFixture() {
  const time = timerHost();
  let now = 1000, gateOpen = true, picker = false, reloads = 0;
  const start = hostSource.indexOf('.onRenderExited(');
  const end = hostSource.indexOf('.onRenderProcessNotResponding(', start);
  assert.ok(start > 0 && end > start);
  const ast = ts.createSourceFile('Exit.ts', 'host' + hostSource.slice(start, end),
    ts.ScriptTarget.Latest, true);
  const callback = ast.statements[0].expression.arguments[0].getText(ast);
  const Fixture = compile('class Fixture {\nonRenderExit = ' + callback + ';\n' +
      ['resumeDeferredRenderRecovery', 'onNativeForegroundChanged', 'onWebSurfaceVisibilityChanged',
      'showContinuityRecovery',
      'retryContinuityRecovery']
      .map(name => method(hostSource, name)).join('\n') + '\n} exports.Fixture=Fixture;', {
    ...time, Date: { now: () => now }, RenderRecoveryPolicy: lifecycle.RenderRecoveryPolicy,
    WebEgressGate: { isOpen: () => gateOpen }, isFilePickerActive: () => picker
  }).exports.Fixture;
  const value = Object.assign(new Fixture(), {
    disposed: false, nativeForeground: false, frameBoostSurfaceVisible: true, webSurfaceVisible: true,
    proxyGateReady: true,
    reloadTimerId: -1, deferredRenderRecovery: false, renderRecoveryNotBeforeMs: 0,
    recoveryPolicy: new lifecycle.RenderRecoveryPolicy(), canTouchController: () => true,
    navigation: { onSuccessfulPageEnd() {}, failedDocument: () => false, awaitingRecovery: () => false },
    showContinuityRecovery: noop, performRenderReload() { reloads++; }, loadGateTarget() { reloads++; },
    frameBooster: { stops: 0, stop() { this.stops++; } },
    cancelContinuityCapture: noop, clearInitialRetryTimer: noop,
    resumeInitialRetry: noop, syncWebActivity: noop, syncNotificationForeground: noop,
    scheduleGatePresentationMark: noop
  });
  return { value, ...time, get reloads() { return reloads; },
    gate(open) { gateOpen = open; }, picker(active) { picker = active; },
    fire() {
      assert.equal(time.timers.size, 1);
      const [id, timer] = [...time.timers][0]; time.timers.delete(id);
      now += timer.delay; timer.callback();
    } };
}

(async () => {
  await test('configuration ink follows the incoming mode while context.config is stale', async () => {
    const f = abilityFixture(), inks = [], surfaces = [], first = deferred();
    let running = 0, peak = 0;
    const win = { setWindowBackgroundColor: color => surfaces.push(color),
      async setWindowSystemBarProperties(properties) {
        peak = Math.max(peak, ++running); inks.push(properties.statusBarContentColor);
        if (inks.length === 1) await first.promise;
        running--;
      } };
    f.value.mainWindow = win;
    f.value.onConfigurationUpdate({ colorMode: 0 }); await ticks();
    f.value.onConfigurationUpdate({ colorMode: 0 });
    f.value.onConfigurationUpdate({ colorMode: 1 });
    f.value.onConfigurationUpdate({ colorMode: -1, fontSizeScale: 1.2 });
    f.value.onConfigurationUpdate({ screenDensity: 480 });
    assert.deepEqual(inks, ['#FFFFFF']);
    first.resolve(); await f.value.systemBarUpdate;
    assert.deepEqual(inks, ['#FFFFFF', '#000000']);
    assert.equal(peak, 1, 'system bar promises never overlap');
    assert.equal(f.storage.get('dark'), false);
    assert.equal(surfaces.at(-1), '#FFFFFF');
  });
  await test('rejected chrome updates do not poison the queue or target a replaced window', async () => {
    const f = abilityFixture(); let calls = 0;
    const win = { setWindowBackgroundColor: noop,
      setWindowSystemBarProperties() { calls++; return Promise.reject(Error('fixture')); } };
    f.value.mainWindow = win;
    f.value.onConfigurationUpdate({ colorMode: 0 }); await f.value.systemBarUpdate;
    f.value.onConfigurationUpdate({ colorMode: 1 }); await f.value.systemBarUpdate;
    assert.equal(calls, 2);
    f.value.applySystemBarProperties(win, false); f.value.mainWindow = {};
    await f.value.systemBarUpdate; assert.equal(calls, 2);
  });
  await test('web theme, native overlay priority and unchanged-mode reapply share one chrome epoch', async () => {
    const f = abilityFixture(), inks = [], surfaces = [];
    const win = { setWindowBackgroundColor: color => surfaces.push(color),
      async setWindowSystemBarProperties(properties) { inks.push(properties.statusBarContentColor); } };
    f.value.mainWindow = win;
    f.value.applyWindowChrome = (target, dark, epoch) => {
      target.setWindowBackgroundColor(dark ? '#111317' : '#FFFFFF');
      f.value.applySystemBarProperties(target, dark, epoch);
    };

    f.storage.set('muse_native_overlay_dark_mode', false);
    f.value.webTheme = { dark: true, source: 'attribute', epoch: 1 };
    f.value.reapplyWindowChrome();
    await f.value.systemBarUpdate;
    assert.equal(inks.at(-1), '#000000', 'native light overlay wins over dark webpage');

    f.storage.delete('muse_native_overlay_dark_mode');
    f.value.reapplyWindowChrome();
    await f.value.systemBarUpdate;
    assert.equal(inks.at(-1), '#FFFFFF', 'webpage theme wins over system light');

    f.value.webTheme = { dark: true, source: 'system', epoch: 2 };
    f.value.reapplyWindowChrome();
    await f.value.systemBarUpdate;
    assert.equal(inks.at(-1), '#000000', 'system-sourced page report falls back to system light');

    const writes = inks.length;
    f.value.reapplyWindowChrome();
    await f.value.systemBarUpdate;
    assert.equal(inks.length, writes + 1, 'unchanged dark bit still rewrites status-bar content color');
    assert.equal(f.value.systemBarEpoch, writes + 1);
    assert.equal(surfaces.at(-1), '#FFFFFF');
  });
  await test('foreground reapplies full chrome and reconciles before publishing visibility', async () => {
    const f = abilityFixture(); let inks = 0;
    const win = { setWindowSystemBarProperties: async () => { inks++; } };
    f.value.mainWindow = f.value.chromeWindow = win;
    f.value.applyWindowChrome = (target, dark, epoch) => f.value.applySystemBarProperties(target, dark, epoch);
    f.value.onForeground(); await f.value.systemBarUpdate;
    assert.equal(inks, 1);
    assert.ok(f.events.indexOf('window-metrics') < f.events.indexOf('coordinator-foreground'));
    assert.ok(f.events.indexOf('avoid-area') < f.events.indexOf('coordinator-foreground'));
    assert.ok(f.events.indexOf('coordinator-foreground') < f.events.indexOf('storage-foreground-true'));
    const index = read('pages/Index');
    assert.doesNotMatch(index, /this\.coordinator\.onPage(?:Show|Hide)\(\)/);
  });
  for (const denied of ['no-tail', 'quota', 'existing']) {
    await test('transient task refuses ' + denied + ' before requesting suspend delay', async () => {
      const f = abilityFixture();
      if (denied === 'no-tail') f.coordinator.pending = false;
      if (denied === 'quota') f.quota.remainingQuota = 0;
      if (denied === 'existing') f.quota.transientTasks = [{ requestId: 99 }];
      f.value.onBackground(); await ticks(); assert.equal(f.requests.length, 0);
    });
  }
  await test('background tail uses the smallest grant and cancels once on completion', async () => {
    const f = abilityFixture(); f.value.onBackground(); await ticks();
    assert.equal(f.requests.length, 1);
    assert.equal([...f.timers.values()][0].delay, 8000);
    assert.ok(f.events.indexOf('coordinator-background') < f.events.indexOf('tail-start'));
    f.value.onBackground(); await ticks(); assert.equal(f.requests.length, 1, 'duplicate hide cannot extend quota');
    f.coordinator.complete(); f.coordinator.complete();
    assert.deepEqual(f.canceled, [1]); assert.equal(f.timers.size, 0);
  });
  await test('foreground invalidates quota queries and promptly cancels a granted pending-time query', async () => {
    for (const boundary of ['quota', 'remaining']) {
      const f = abilityFixture(), pending = deferred();
      if (boundary === 'quota') f.api.getTransientTaskInfo = () => pending.promise;
      else f.api.getRemainingDelayTime = () => pending.promise;
      f.value.onBackground(); await ticks(); f.value.onForeground();
      pending.resolve(boundary === 'quota' ? f.quota : 5000); await ticks();
      assert.equal(f.requests.length, boundary === 'quota' ? 0 : 1);
      assert.deepEqual(f.canceled, boundary === 'quota' ? [] : [1]);
      assert.equal(f.events.includes('tail-start'), false);
    }
  });
  await test('timeout and denied remaining time cancel without renewing or starting work', async () => {
    const f = abilityFixture(); f.value.onBackground(); await ticks();
    f.requests[0].callback(); f.requests[0].callback();
    assert.deepEqual(f.canceled, [1]); assert.equal(f.timers.size, 0);
    const denied = abilityFixture(); denied.api.getRemainingDelayTime = async () => 0;
    denied.value.onBackground(); await ticks(); assert.deepEqual(denied.canceled, [1]);
    assert.equal(denied.events.includes('tail-start'), false);
  });
  await test('hung remaining-time query cannot hang the request or hold the lease after its watchdog', async () => {
    const f = abilityFixture(), pending = deferred();
    f.api.getRemainingDelayTime = () => pending.promise;
    f.value.abilityVisible = false;
    await f.value.requestBackgroundTailDelay(f.coordinator);
    assert.equal(f.requests.length, 1);
    const [id, timer] = [...f.timers][0];
    assert.equal(timer.delay, 1000);
    f.timers.delete(id); f.advance(timer.delay); timer.callback(); timer.callback();
    assert.deepEqual(f.canceled, [1]); assert.equal(f.timers.size, 0);
    pending.resolve(8000); await ticks();
    assert.equal(f.events.includes('tail-start'), false, 'late response cannot revive the lease');
    assert.equal(f.timers.size, 0);
  });
  await test('remaining-time rejection and elapsed grant budget release without starting work', async () => {
    for (const mode of ['reject', 'expired']) {
      const f = abilityFixture(), pending = deferred();
      f.api.getRemainingDelayTime = () => pending.promise;
      f.value.onBackground(); await ticks();
      if (mode === 'reject') pending.reject(Error('unavailable'));
      else { f.advance(10001); pending.resolve(8000); }
      await ticks(); assert.deepEqual(f.canceled, [1]);
      assert.equal(f.events.includes('tail-start'), false); assert.equal(f.timers.size, 0);
    }
  });
  await test('both memory callbacks retain MODERATE frames and evict only at LOW or CRITICAL pressure', () => {
    const MemoryLevel = { MEMORY_LEVEL_MODERATE: 0, MEMORY_LEVEL_LOW: 1, MEMORY_LEVEL_CRITICAL: 2,
      MEMORY_LEVEL_UI_HIDDEN: 3, MEMORY_LEVEL_BACKGROUND_MODERATE: 4,
      MEMORY_LEVEL_BACKGROUND_LOW: 5, MEMORY_LEVEL_BACKGROUND_CRITICAL: 6 };
    for (const source of [abilitySource, read('application/MyAbilityStage')]) {
      const storage = new Map(), dispatched = [];
      const Fixture = harness(source, ['onMemoryLevel'], {
        AbilityConstant: { MemoryLevel },
        AppStorage: { get: key => storage.get(key), setOrCreate: (key, value) => storage.set(key, value) },
        AppCoordinator: { dispatchMemoryLevel: level => dispatched.push(level) }
      });
      const value = new Fixture(), key = 'muse_continuity_snapshot_evict_tick';
      storage.set(key, 10);
      for (const level of [0, 3, 4]) value.onMemoryLevel(level);
      assert.equal(storage.get(key), 10, 'light pressure and UI-hidden retain warm pixels');
      for (const level of [1, 2, 5, 6]) value.onMemoryLevel(level);
      assert.equal(storage.get(key), 14);
      if (source === abilitySource) assert.deepEqual(dispatched, [0, 3, 4, 1, 2, 5, 6]);
    }
  });
  await test('tail eligibility follows accepted draft flushes and handoff work, then releases on completion', () => {
    const time = timerHost(); let complete = 0, queueIdle = true, busy = false;
    const Fixture = harness(coordinatorSource, ['hasPendingBackgroundTail', 'startBackgroundTail',
      'checkBackgroundTailCompletion', 'cancelBackgroundTail'], time);
    const value = Object.assign(new Fixture(), {
      disposed: false, switching: false, filterSaving: false, chainSaving: false,
      autoScheduleSaving: false, automationDraft: null, backgroundTailComplete: null,
      backgroundTailTimer: -1, isAppForeground: () => false, hasPendingLocalReply: () => false,
      lifecycleQueue: { isIdle: () => queueIdle }, proxySnapshot: { networkTransitionPending: false },
      proxyManager: { isBusy: () => busy }, waitForLocalReply: noop, finishLocalReply: noop
    });
    assert.equal(value.hasPendingBackgroundTail(), false, 'an idle running proxy is insufficient');
    for (const field of ['filterSaving', 'chainSaving', 'autoScheduleSaving', 'automationDraft']) {
      value[field] = field === 'automationDraft' ? {} : true;
      assert.equal(value.hasPendingBackgroundTail(), true, field);
      value[field] = field === 'automationDraft' ? null : false;
    }
    queueIdle = false; assert.equal(value.hasPendingBackgroundTail(), true); queueIdle = true;
    value.proxySnapshot.networkTransitionPending = true;
    assert.equal(value.hasPendingBackgroundTail(), false, 'an idle handoff cannot request time');
    busy = true; assert.equal(value.hasPendingBackgroundTail(), true); busy = false;
    value.filterSaving = true; value.startBackgroundTail(() => complete++);
    assert.equal(time.timers.size, 1);
    value.filterSaving = false;
    const [id, timer] = [...time.timers][0]; time.timers.delete(id); timer.callback();
    assert.equal(complete, 1); assert.equal(time.timers.size, 0);
    value.cancelBackgroundTail(); assert.equal(complete, 1);
  });
  await test('background notification state is deferred; both A/B paths are tracked and idempotent', async () => {
    assert.match(hostSource, /private backgroundWebMode: string = MUSE_BACKGROUND_WEB_MODE_INACTIVE/);
    const f = hostFixture(); f.value.nativeForeground = false;
    f.value.syncWebActivity(); f.value.syncNotificationForeground(); assert.equal(f.scripts.length, 0);
    assert.deepEqual(f.activity, ['inactive'], 'default suspends the Web controller');
    const explicit = hostFixture(); explicit.value.nativeForeground = false;
    explicit.value.backgroundWebMode = 'active-retained'; explicit.value.syncWebActivity();
    assert.deepEqual(explicit.activity, [], 'explicit active-retained opt-in remains supported');
    const picker = hostFixture(); picker.value.nativeForeground = false; picker.picker(true);
    picker.value.syncWebActivity(); assert.deepEqual(picker.activity, [], 'file picker keeps its live Web surface');
    f.value.backgroundWebMode = 'unknown'; f.value.syncWebActivity();
    assert.deepEqual(f.activity, ['inactive'], 'unknown A/B values preserve the inactive baseline');
    f.value.backgroundWebMode = 'inactive';
    f.value.syncWebActivity(); f.value.syncWebActivity(); assert.deepEqual(f.activity, ['inactive']);
    f.value.nativeForeground = true;
    f.value.syncWebActivity(); f.value.syncWebActivity();
    f.value.syncNotificationForeground(); f.value.syncNotificationForeground(); await ticks();
    assert.deepEqual(f.activity, ['inactive', 'active']);
    assert.deepEqual(f.scripts, ['foreground=true']);
  });
  await test('neither lifecycle nor picker notification activation bypasses a closed or healing gate', async () => {
    for (const gate of ['projected-closed', 'native-closed']) {
      const f = hostFixture(); f.value.webMarkedInactive = true;
      f.value.proxyGateReady = gate !== 'projected-closed';
      f.gate(gate !== 'native-closed'); f.picker(true);
      f.value.syncWebActivity(); f.value.syncNotificationForeground();
      assert.deepEqual(f.activity, []); assert.deepEqual(f.scripts, []);
      assert.equal(f.value.webMarkedInactive, true);
      assert.equal(f.value.notificationForegroundPending, true);
      f.picker(false); f.value.proxyGateReady = true; f.gate(true);
      f.value.onProxyGateChanged(); await ticks();
      assert.deepEqual(f.activity, ['active']); assert.deepEqual(f.scripts, ['foreground=true']);
      assert.equal(f.value.webMarkedInactive, false);
    }
    const retained = hostFixture(); retained.value.nativeForeground = false;
    retained.value.backgroundWebMode = 'active-retained';
    retained.value.webMarkedInactive = true; retained.gate(false);
    retained.value.syncWebActivity(); assert.deepEqual(retained.activity, []);
    retained.gate(true); retained.value.onProxyGateChanged();
    assert.deepEqual(retained.activity, ['active']); assert.deepEqual(retained.scripts, []);
  });
  await test('recycled hosts reset activity, pending notification delivery and all old recovery work', () => {
    const f = hostFixture(), oldFrame = pixelMap(); let controllers = 0;
    const Fixture = harness(hostSource, ['aboutToAppear'], {
      ...f, TAG: 'fixture', appLogger: logger,
      webview: { WebviewController: class { constructor() { controllers++; } } },
      BlanklessSessionController: class {}, DisplaySync120HzBooster: class {},
      initialStartupLoadState: () => ({ progress: 0, isLoading: true, awaitingFirstContent: true }),
      isMuseOrigin: () => true, beginPostGatePrewarmEpoch: () => 1,
      NotificationHostScope: class {}, MUSE_BACKGROUND_WEB_MODE_INACTIVE: 'inactive'
    });
    Object.assign(f.value, { disposed: true, webMarkedInactive: true, notificationForegroundPending: false,
      continuityRecovering: true, continuityRecoveryPainted: true, deferredRenderRecovery: true,
      continuityFrame: oldFrame, initialUrl: 'https://muse.ai/thread/a', notifyBridge: {},
      renderRecoveryNotBeforeMs: 9000, onHighRefreshRequestsChanged: noop,
      navigation: { clear: noop }, perfTracker: { markColdStart: noop },
      reloadTimerId: f.setTimeout(() => assert.fail('stale reload'), 100),
      continuityCaptureTimer: f.setTimeout(() => assert.fail('stale snapshot'), 100) });
    Fixture.prototype.aboutToAppear.call(f.value);
    assert.equal(controllers, 1); assert.equal(f.value.webMarkedInactive, false);
    assert.equal(f.value.notificationForegroundPending, true);
    assert.equal(f.value.continuityRecovering, false); assert.equal(f.value.continuityRecoveryPainted, false);
    assert.equal(f.value.deferredRenderRecovery, false); assert.equal(f.value.renderRecoveryNotBeforeMs, 0);
    assert.equal(f.timers.size, 0); assert.equal(oldFrame.releases, 1);
  });
  await test('manual recovery remains available after crash exhaustion and cancels a pending automatic reload', () => {
    const f = hostFixture(); let loads = 0, gateRetries = 0;
    f.value.continuityRecovering = true;
    f.value.loadGateTarget = () => loads++;
    f.value.onRetryProxyGate = () => gateRetries++;
    // Exhaustion deliberately leaves no automatic grant; the visible action still reloads.
    f.value.deferredRenderRecovery = false; f.value.retryContinuityRecovery();
    assert.equal(loads, 1);
    f.value.deferredRenderRecovery = true;
    f.value.reloadTimerId = f.setTimeout(() => assert.fail('duplicate auto-reload'), 50);
    f.value.retryContinuityRecovery(); assert.equal(loads, 2);
    assert.equal(f.value.deferredRenderRecovery, false); assert.equal(f.timers.size, 0);
    f.gate(false); f.value.retryContinuityRecovery();
    assert.equal(loads, 2); assert.equal(gateRetries, 1);
    f.value.disposed = true; f.value.retryContinuityRecovery(); assert.equal(gateRetries, 1);
  });
  await test('hidden renderer exit waits for Web visibility and resumes on foreground', () => {
    const f = recoveryFixture();
    f.value.webSurfaceVisible = false;
    f.value.onRenderExit({ renderExitReason: 2 });
    assert.equal(f.timers.size, 0); assert.equal(f.value.deferredRenderRecovery, true);
    f.value.nativeForeground = true; f.value.onNativeForegroundChanged();
    f.value.onWebSurfaceVisibilityChanged(true, 0.5);
    f.value.onNativeForegroundChanged(); assert.equal(f.timers.size, 1);
    f.fire(); assert.equal(f.reloads, 1); assert.equal(f.value.deferredRenderRecovery, false);
    f.value.onNativeForegroundChanged(); assert.equal(f.timers.size, 0);
  });
  await test('renderer recovery rechecks gate, picker and visibility and never reloads in background', () => {
    const f = recoveryFixture(); f.value.nativeForeground = true;
    f.value.onRenderExit({ renderExitReason: 2 });
    f.gate(false); f.fire(); assert.equal(f.reloads, 0);
    assert.equal(f.value.deferredRenderRecovery, true);
    f.gate(true); f.picker(true); f.value.resumeDeferredRenderRecovery();
    assert.equal(f.timers.size, 0);
    f.picker(false); f.value.frameBoostSurfaceVisible = false; f.value.webSurfaceVisible = false;
    f.value.resumeDeferredRenderRecovery(); assert.equal(f.timers.size, 0);
    f.value.onWebSurfaceVisibilityChanged(true, 0.5); assert.equal(f.timers.size, 1);
    f.value.nativeForeground = false; f.value.onNativeForegroundChanged();
    assert.equal(f.value.frameBooster.stops, 1, 'backgrounding releases the frame booster');
    assert.equal(f.timers.size, 0); assert.equal(f.reloads, 0);
    f.value.nativeForeground = true; f.value.onNativeForegroundChanged(); f.fire();
    assert.equal(f.reloads, 1);
  });
  await test('repeated renderer exits replace pending work and stop at the existing crash cap', () => {
    const f = recoveryFixture(); f.value.nativeForeground = true;
    for (let index = 0; index < lifecycle.MAX_CRASH_RELOADS; index++) {
      f.value.onRenderExit({ renderExitReason: 2 });
      assert.equal(f.timers.size, 1);
    }
    f.value.onRenderExit({ renderExitReason: 2 });
    assert.equal(f.timers.size, 0); assert.equal(f.value.deferredRenderRecovery, false);
    f.value.onNativeForegroundChanged(); assert.equal(f.timers.size, 0);
    assert.equal(f.reloads, 0);
    f.value.retryContinuityRecovery(); assert.equal(f.reloads, 1, 'manual recovery survives the crash cap');
  });
  await test('foreground post-FMP captures once and retains only bounded in-memory pixels', async () => {
    const f = hostFixture(), frame = pixelMap();
    f.value.captureContinuityAfterMeaningfulPaint();
    assert.equal(f.captures.length, 0, 'capture waits for the native frame boundary');
    f.frame(); f.captures[0].resolve(frame); await ticks();
    assert.equal(f.value.continuityFrame, frame); assert.equal(f.timers.size, 0);
    f.value.showContinuityRecovery(); assert.equal(f.value.continuityRecovering, true);
    assert.equal(f.value.continuityFrame, frame);
    f.value.captureContinuityAfterMeaningfulPaint();
    assert.equal(f.value.continuityRecovering, true, 'FMP callback alone does not uncover an unpresented frame');
    f.frame(); assert.equal(f.value.continuityRecovering, false); assert.equal(frame.releases, 1);
    f.captures[1].resolve(pixelMap()); await ticks(); f.value.clearContinuitySnapshot();
  });
  await test('memory pressure leaves a neutral recovery cover and FCP/End can retire it without capturing', () => {
    const f = hostFixture(), old = pixelMap();
    f.value.continuityFrame = old;
    f.value.continuityScope = { profileId: 'p1', routeEpoch: f.value.continuityRouteEpoch,
      capturedAtMs: Date.now() };
    f.value.showContinuityRecovery(); f.value.clearContinuitySnapshot();
    assert.equal(old.releases, 1); assert.equal(f.value.continuityFrame, undefined);
    assert.equal(f.value.continuityRecovering, true, 'eviction cannot expose a dead Web surface');
    f.value.retireContinuityRecoveryAfterPaint();
    assert.equal(f.value.continuityRecovering, true);
    f.frame(); assert.equal(f.value.continuityRecovering, false); assert.equal(f.captures.length, 0);
  });
  await test('a recovery painted while hidden waits for a foreground frame and rejects route races', () => {
    const f = hostFixture(); f.value.showContinuityRecovery(); f.value.nativeForeground = false;
    f.value.retireContinuityRecoveryAfterPaint();
    assert.equal(f.value.continuityRecoveryPainted, true); assert.equal(f.frames.length, 0);
    f.value.nativeForeground = true; f.value.retireContinuityRecoveryAfterPaint();
    f.value.trackContinuityRoute('https://muse.ai/thread/b'); f.frame();
    assert.equal(f.value.continuityRecovering, true, 'another route cannot uncover the old frame');
    assert.equal(f.value.continuityRecoveryPainted, false);
    f.value.retireContinuityRecoveryAfterPaint(); f.frame();
    assert.equal(f.value.continuityRecovering, false); assert.equal(f.captures.length, 0);
    assert.match(method(hostSource, 'onNativeForegroundChanged'),
      /if \(this\.continuityRecoveryPainted\) \{ this\.retireContinuityRecoveryAfterPaint\(\); \}/);
  });
  for (const boundary of ['profile', 'route', 'incognito', 'memory', 'timeout', 'renderer-exit']) {
    await test('late snapshot is disposed across ' + boundary, async () => {
      const f = hostFixture(), frame = pixelMap();
      f.value.captureContinuityAfterMeaningfulPaint(); f.frame();
      if (boundary === 'profile') { f.value.profileId = 'p2'; f.value.clearContinuitySnapshot(); }
      if (boundary === 'route') f.value.trackContinuityRoute('https://muse.ai/thread/b');
      if (boundary === 'incognito') { f.value.isIncognito = true; f.value.clearContinuitySnapshot(); }
      if (boundary === 'memory') f.value.clearContinuitySnapshot();
      if (boundary === 'timeout') [...f.timers.values()][0].callback();
      if (boundary === 'renderer-exit') f.value.showContinuityRecovery();
      f.captures[0].resolve(frame); await ticks();
      assert.equal(frame.releases, 1); assert.equal(f.value.continuityFrame, undefined);
      f.value.clearContinuitySnapshot();
    });
  }
  await test('incognito recovers its neutral overlay without taking a snapshot', () => {
    const f = hostFixture(); f.value.isIncognito = true; f.value.showContinuityRecovery();
    f.value.captureContinuityAfterMeaningfulPaint(); f.frame();
    assert.equal(f.value.continuityRecovering, false); assert.equal(f.captures.length, 0);
  });
  await test('oversized snapshots, expired scopes and changed query routes cannot reuse old pixels', async () => {
    const f = hostFixture(), big = pixelMap(10000, 10000);
    f.value.captureContinuityAfterMeaningfulPaint(); f.frame(); f.captures[0].resolve(big); await ticks();
    assert.equal(big.releases, 1); assert.equal(f.value.continuityFrame, undefined);
    const old = pixelMap(); f.value.continuityFrame = old;
    f.value.continuityScope = { profileId: 'p1', routeEpoch: f.value.continuityRouteEpoch,
      capturedAtMs: Date.now() - lifecycle.CONTINUITY_SNAPSHOT_TTL_MS - 1 };
    f.value.showContinuityRecovery(); assert.equal(old.releases, 1);
    const epoch = f.value.continuityRouteEpoch;
    f.value.trackContinuityRoute('https://muse.ai/thread/a?view=other');
    assert.equal(f.value.continuityRouteEpoch, epoch + 1);
  });
  await test('Blankless capacity is invoked in bootstrap and unsafe keys fail closed', () => {
    assert.match(coordinatorSource, /configureBlanklessCacheCapacitySafe\(BLANKLESS_CACHE_CAPACITY_MB\)/);
    for (const route of ['http://muse.ai/', 'https://muse.ai@evil.test/', 'https://muse.ai:443/',
      'https://evil.test/', 'https://muse.ai/a/../b', 'https://muse.ai/%2e%2e/b']) {
      assert.equal(blankless.normalizeMuseRoute(route), '', route);
    }
    assert.equal(blankless.normalizeMuseRoute('https://muse.ai/thread/a?secret=x#private'),
      'https://muse.ai/thread/a');
    assert.equal(blankless.configureBlanklessCacheCapacitySafe(24), 24);
    blanklessSdk.setBlanklessLoadingCacheCapacity = () => 101;
    assert.equal(blankless.configureBlanklessCacheCapacitySafe(24), -1);
    blanklessSdk.setBlanklessLoadingCacheCapacity = () => { throw Error('801'); };
    assert.equal(blankless.configureBlanklessCacheCapacitySafe(24), -1);
  });
  await test('native block runs even without a learned port and keeps the JS projection closed on throw', () => {
    let blocks = 0;
    const api = compile(read('proxy/core/WebEgressGate'), { require: name =>
      name === 'libmihomo.so' ? { default: { webEgressBlock() { blocks++; throw Error('fixture'); } } } :
        name.includes('SafeLogger') ? { appLogger: logger } : {} }).exports.WebEgressGate;
    api.port = 0; api.lastOpenedPort = 1234; api.waiting = true;
    assert.throws(() => api.block()); assert.equal(blocks, 1);
    assert.equal(api.isOpen(), false); assert.equal(api.isWaitingForRoute(), false);
  });
  await test('handoff resumes only the identical verified key and port; changed or unknown routes cut old streams first', () => {
    for (const route of ['same', 'changed', 'missing', 'port', 'direct']) {
      const events = [];
      const api = compile(read('proxy/core/WebEgressGate'), { require: name =>
        name === 'libmihomo.so' ? { default: {
          webEgressBlock(paused) { events.push(paused ? 'pause' : 'block'); },
          webEgressRoute(port) { events.push('route:' + port); return true; }
        } } : name.includes('SafeLogger') ? { appLogger: logger } : {} }).exports.WebEgressGate;
      api.ingressApplied = true; api.port = 32000;
      assert.equal(api.open(true, 31999, 0, 'verified-a'), true);
      api.beginHandoff(); const epoch = api.generation(); api.beginHandoff();
      assert.equal(api.generation(), epoch, 'duplicate handoff preserves the original paused identity');
      const before = events.length;
      const proxy = route !== 'direct', port = route === 'port' ? 31998 : 31999;
      const key = route === 'missing' ? '' : route === 'changed' ? 'verified-b' : 'verified-a';
      assert.equal(api.open(proxy, port, 17, key), true);
      assert.deepEqual(events.slice(before), route === 'same' ? ['route:31999'] :
        ['block', 'route:' + (proxy ? port : 0)]);
      assert.equal(api.isWaitingForRoute(), false); assert.equal(api.pausedRouteKey, '');
      assert.equal(api.pausedPort, -1); assert.equal(api.openedRouteKey, proxy ? key : '');
    }
  });
  await test('same-port verified switches cut old streams and failed native opens erase both route identities', () => {
    const events = []; let failure = '';
    const api = compile(read('proxy/core/WebEgressGate'), { require: name =>
      name === 'libmihomo.so' ? { default: {
        webEgressBlock(paused) { events.push(paused ? 'pause' : 'block'); },
        webEgressRoute() { events.push('route'); if (failure === 'throw') throw Error('fixture');
          return failure !== 'false'; }
      } } : name.includes('SafeLogger') ? { appLogger: logger } : {} }).exports.WebEgressGate;
    api.ingressApplied = true; api.port = 32000;
    api.open(true, 31999, 0, 'a'); events.length = 0;
    api.open(true, 31999, 0, 'a'); assert.deepEqual(events, ['route']); events.length = 0;
    api.open(true, 31999, 0, 'b'); assert.deepEqual(events, ['block', 'route']);
    assert.equal(api.openedRouteKey, 'b');
    for (const mode of ['false', 'throw']) {
      api.beginHandoff(); failure = mode; events.length = 0;
      assert.equal(api.open(true, 31999, 0, 'b'), false);
      assert.deepEqual(events, ['route', 'block']);
      assert.equal(api.isOpen(), false); assert.equal(api.isWaitingForRoute(), false);
      assert.equal(api.openedRouteKey, ''); assert.equal(api.pausedRouteKey, '');
      failure = ''; api.open(true, 31999, 0, 'b');
    }
  });
  await test('system-default stops existing pumps, skips animation hints and allows adaptive reentry', () => {
    const frame = compile(read('core/performance/FrameRateHelper'), { require: name =>
      name.endsWith('FrameRateTokens') ? { FRAME_RATE_120HZ: { min: 60, max: 120, expected: 120 } } : {} }).exports;
    const time = timerHost(); let starts = 0, stops = 0;
    const pump = { setFrameRateRange: noop, onFrame: noop, offFrame: noop,
      start() { starts++; }, stop() { stops++; } };
    const booster = new frame.DisplaySync120HzBooster(undefined,
      { ...time, nowMs: () => 1000, armTimeout: time.setTimeout }, () => pump);
    booster.boostFor(600); assert.equal(starts, 1);
    frame.setHighRefreshRequests('system-default');
    assert.equal(booster.isRunning(), false); assert.equal(time.timers.size, 0);
    booster.boostFor(600); assert.equal(starts, 1);
    let options, updates = 0;
    frame.animateAt120Hz({ animateTo(value, update) { options = value; update(); } },
      200, {}, () => updates++);
    assert.equal(options.expectedFrameRateRange, undefined); assert.equal(updates, 1);
    assert.equal(frame.FRAME_RATE_120HZ.expected, 0);
    frame.setHighRefreshRequests('adaptive'); booster.boostFor(600);
    assert.equal(starts, 2); assert.ok(stops >= 1); booster.dispose();
    assert.equal(time.timers.size, 0);
  });
  await test('Web touch sampling stamps down/up only and drives a coalesced booster window', () => {
    // 5d1e68c: Down arms the idle window, Move re-arms it at most once per
    // coalesce gap, and Up/Cancel extend it into the fling window.
    const frameSource = read('core/performance/FrameRateHelper');
    const constant = (text, name) =>
      Number(new RegExp('export const ' + name + ': number = (\\d+);').exec(text)[1]);
    const kinds = {};
    for (const name of ['TOUCH_KIND_DOWN', 'TOUCH_KIND_UP', 'TOUCH_KIND_MOVE', 'TOUCH_KIND_CANCEL',
      'FRAME_BOOST_FLING_MS', 'FRAME_BOOST_REARM_COALESCE_MS']) kinds[name] = constant(frameSource, name);
    kinds.FRAME_BOOST_IDLE_MS = constant(hostSource, 'FRAME_BOOST_IDLE_MS');
    let now = 1000;
    const Fixture = harness(hostSource, ['onWebTouch'], { Date: { now: () => now }, ...kinds });
    const boosts = [];
    const host = Object.assign(new Fixture(), { disposed: false, lastUserGestureKind: -1,
      lastUserGestureMs: -1, frameBooster: { coalescedBoostFor: (ms, gap) => { boosts.push([ms, gap]); return true; } } });
    host.onWebTouch({ type: kinds.TOUCH_KIND_MOVE });
    assert.equal(host.lastUserGestureMs, -1, 'move samples do not stamp the gesture clock');
    host.onWebTouch({ type: kinds.TOUCH_KIND_DOWN });
    assert.equal(host.lastUserGestureMs, 1000);
    now = 1500; host.onWebTouch({ type: kinds.TOUCH_KIND_DOWN });
    assert.equal(host.lastUserGestureMs, 1000, 'a repeated down does not restamp');
    now = 2000; host.onWebTouch({ type: kinds.TOUCH_KIND_UP });
    assert.equal(host.lastUserGestureMs, 2000);
    now = 2500; host.onWebTouch({ type: kinds.TOUCH_KIND_CANCEL });
    assert.equal(host.lastUserGestureMs, 2000, 'cancel does not stamp the gesture clock');
    assert.deepEqual(boosts, [
      [kinds.FRAME_BOOST_IDLE_MS, kinds.FRAME_BOOST_REARM_COALESCE_MS],
      [kinds.FRAME_BOOST_IDLE_MS, 0], [kinds.FRAME_BOOST_IDLE_MS, 0],
      [kinds.FRAME_BOOST_FLING_MS, 0], [kinds.FRAME_BOOST_FLING_MS, 0]
    ]);
    host.disposed = true; host.onWebTouch({ type: kinds.TOUCH_KIND_DOWN });
    assert.equal(boosts.length, 5, 'a disposed host never arms the booster');
    assert.doesNotMatch(method(hostSource, 'onWebTouch'), /setTimeout|publishState/);
  });
  await test('retained handoff cannot select an opaque startup mask and recovery blocks stale input', () => {
    const buildStart = hostSource.indexOf('build() {');
    const start = hostSource.indexOf('if (!this.proxyGateReady && this.retainedNetworkDocument && this.proxyGateError.length > 0) {', buildStart);
    const end = hostSource.indexOf('Button(\'网络暂停 · 重试\')', start);
    assert.ok(start > 0 && end > start);
    const retryOverlay = hostSource.slice(start, hostSource.indexOf('if (this.continuityRecovering) {', start));
    assert.match(retryOverlay, /Column\(\)[\s\S]*?Button\('网络暂停 · 重试'\)[\s\S]*?FlexAlign\.End[\s\S]*?padding\(\{ bottom: 24 \}\)[\s\S]*?HitTestMode\.Transparent/);
    const webStart = hostSource.indexOf('        Web({', start);
    const flow = hostSource.slice(hostSource.indexOf('build() {'), webStart + '        Web({'.length);
    assert.doesNotMatch(flow, /Column\(\) \{[\s\S]*?网络暂停 · 重试[\s\S]*?Web\(\{/);
    assert.doesNotMatch(hostSource, /if \(!this\.proxyGateReady && this\.retainedNetworkDocument\) \{\s*Button\('网络暂停 · 重试'\)/);
    assert.doesNotMatch(hostSource.slice(hostSource.indexOf('if (this.continuityRecovering) {'),
      hostSource.indexOf('// Thin top progress bar')), /网络暂停 · 重试/);
    const overlay = hostSource.slice(hostSource.indexOf('if (this.continuityRecovering) {'),
      hostSource.indexOf('// Thin top progress bar'));
    assert.match(overlay, /Button\('重试恢复'\)[\s\S]*?\.onClick\(.*?this\.retryContinuityRecovery\(\)/);
    assert.match(overlay, /HitTestMode\.Default/);
    assert.match(overlay, /\.accessibilityGroup\(false\)/);
    assert.match(overlay, /\.accessibilityText\('重试恢复页面'\)/);
    assert.doesNotMatch(overlay, /HitTestMode\.Block|accessibilityGroup\(true\)|暂不可交互/);
    assert.match(method(hostSource, 'handleMainFrameError'), /dismissContinuityRecovery\(\)[\s\S]*?loadUrl/);
    assert.match(hostSource, /@StorageProp\('muse_continuity_snapshot_evict_tick'\).*clearContinuitySnapshot/);
    assert.match(coordinatorSource, /beginCookieJarTransition[\s\S]*?muse_continuity_snapshot_evict_tick/);
    assert.doesNotMatch(hostSource, /(?:packToFile|ImagePacker|writeFile|writeSync)\s*\(/);
  });
  await test('all six proxy phase fields contain only finite numeric observations', () => {
    const source = read('proxy/core/ProxyManager');
    const ast = ts.createSourceFile('Manager.ts', source, ts.ScriptTarget.Latest, true);
    const declaration = ast.statements.find(node => ts.isClassDeclaration(node) &&
      node.name.text === 'ProxyLatencyTelemetry');
    const lines = []; let now = 1000, open = true, epoch = 2;
    const api = compile(declaration.getText(ast), { Date: { now: () => now },
      appLogger: { info(tag, line) { lines.push(line); } },
      WebEgressGate: { generation: () => epoch, isOpen: () => open } }).exports.ProxyLatencyTelemetry;
    api.resume(); api.networkChange(); now += 20;
    api.coreLoaded(1000); api.kernelStarted(1005); api.hotReloaded(1010); api.gate(true);
    now += 16; api.present(epoch); const count = lines.length; api.present(epoch);
    assert.equal(lines.length, count, 'presentation observation is single-shot per gate epoch');
    assert.match(lines.at(-1), /^resumeToGateMs=20 coreLoadMs=20 kernelStartMs=15 hotReloadMs=10 netChangeToGateOpenMs=20 gateOpenToPresentMs=16$/);
    for (const line of lines) assert.match(line, /^(?:[A-Za-z]+Ms=-?\d+ ?){6}$/);
    api.gate(false); now += 10; api.present(++epoch); assert.equal(lines.length, count);
  });
  await test('deferred media lifecycle has one owner without a duplicate hero scanner', () => {
    assert.doesNotMatch(hostSource, /MUSE_HERO_VIDEO_HIBERNATION_JS|museHeroHibernate/);
    assert.match(hostSource, /function buildHostDeferredEnhancementScripts\(\): Array<ScriptItem> \{\s*return buildDeferredEnhancementScripts\(\);/);
    assert.match(read('web/WebEnhancementScripts'), /document\.addEventListener\("visibilitychange",onVisibility/);
    assert.match(read('web/WebEnhancementScripts'), /io\.disconnect\(\);visible=new WeakSet\(\)/);
    assert.match(read('web/WebEnhancementScripts'), /if\(target===v\|\|\(target\.contains&&target\.contains\(v\)\)\)/);
  });
  console.log('PASS ' + passed + ' Wave 3 architecture and race checks');
})().catch(error => { console.error(error); process.exitCode = 1; });
