// Exercise production lifecycle methods; only OS/native/service I/O is replaced.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const Module = require('node:module');
const ts = require('D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const harnessFile = path.join(__dirname, 'test-network-handoff.cjs');
const harness = new Module(harnessFile, module);
harness.filename = harnessFile;
harness.paths = module.paths;
harness._compile(fs.readFileSync(harnessFile, 'utf8').split('(async () => {')[0] +
  '\nmodule.exports = { ProxyManagerImpl, ProxyMode, ProxyRuntimeState, timers, ticks };', harnessFile);
const { ProxyManagerImpl, ProxyMode, ProxyRuntimeState, timers, ticks } = harness.exports;
const root = path.resolve(__dirname, '../entry/src/main/ets');
const log = { info() {}, debug() {}, warn() {}, error() {} };
const { MihomoCore } = require(path.join(root, 'proxy/core/MihomoCore.ets'));
const { WebEgressGate } = require(path.join(root, 'proxy/core/WebEgressGate.ets'));
const { createDefaultAutomationConfig } = require(path.join(root, 'proxy/core/NetworkAutoRuleEngine.ets'));
const { NetworkAutoAction } = require(path.join(root, 'contracts/NetworkAutomationContracts.ets'));
function deferred() {
  let resolve, reject;
  const promise = new Promise((yes, no) => { resolve = yes; reject = no; });
  return { promise, resolve, reject };
}
let starts = 0, stops = 0, beginTransfer;
const load = Module._load;
Module._load = function (name, parent, main) {
  if (name === '@kit.AbilityKit') return { wantAgent: {
    OperationType: { START_ABILITY: 1 }, WantAgentFlags: { UPDATE_PRESENT_FLAG: 1 },
    getWantAgent: async () => ({})
  } };
  if (name === '@kit.BackgroundTasksKit') return { backgroundTaskManager: {
    BackgroundMode: { DATA_TRANSFER: 1 }, on() {},
    startBackgroundRunning: async () => { starts++; if (beginTransfer) await beginTransfer.promise; },
    stopBackgroundRunning: async () => { stops++; }, getAllContinuousTasks: async () => []
  } };
  return load.call(this, name, parent, main);
};
global.setInterval = (callback, delay) => { const id = Date.now() + timers.size; timers.set(id, { callback, delay }); return id; };
global.clearInterval = id => timers.delete(id);
const { BackgroundKeeper } = require(path.join(root, 'proxy/core/BackgroundKeeper.ets'));
const source = fs.readFileSync(path.join(root, 'app/AppCoordinator.ets'), 'utf8');
const ast = ts.createSourceFile('Coordinator.ts', source, ts.ScriptTarget.Latest, true);
const declaration = ast.statements.find(node => ts.isClassDeclaration(node) && node.name?.text === 'AppCoordinator');
const names = ['runInit', 'initRuntimeBranch', 'beginStartupCoreLoad', 'startProxyEarlyIfReady', 'initProfileBranch',
  'scheduleInstalledVersionLookup', 'shouldUseDirectWifiStartupFastLane',
  'loadStartupSubscriptionCacheInBackground', 'loadStartupSubscriptionCache',
  'cancelBackgroundTail', 'checkBackgroundTailCompletion',
  'finishLocalReply', 'waitForLocalReply', 'dispose', 'syncBackgroundKeeper', 'syncDownloadKeeper', 'releaseKeeperIfIdle', 'onPageShow', 'onPageHide',
  'scheduleCloudPushWarmup', 'cancelCloudPushWarmup', 'onAbilityForeground', 'onAbilityBackground',
  'beginNotificationTap', 'isCurrentNotificationTap', 'queueNotificationRoute', 'queueCloudDelivery', 'releaseNotificationRoute',
  'scheduleNotificationRouteRetry', 'clearNotificationRouteRetry'];
const methods = names.map(name => {
  const found = declaration.members.find(member => member.name?.getText(ast) === name);
  assert.ok(found, name + ' exists');
  return found.getText(ast);
});
const durationKey = 'muse_background_duration_ms';
let storedDuration, durationResets = 0;
const sandbox = { module: { exports: {} }, PERSONAL_PUSH_MODE: false, Promise, Date, Map, TAG: 'fixture',
  CoreServices: { logger: log }, BackgroundKeeper, ProxyRuntimeState, AppStorage: {
    get(key) { return key === durationKey ? storedDuration : undefined; },
    setOrCreate(key, value) {
      if (key === durationKey) {
        assert.equal(value, 0, 'foreground consumes the numeric Ability duration');
        storedDuration = value;
        durationResets++;
        return;
      }
      assert.ok(['PILL_FADE_KEY', 'highRefreshRequests'].includes(key));
      assert.equal(typeof value, 'string');
    }
  },
  STAGE_STARTED_AT_MS: 'stage', resolveStartupAnchorMs: () => 0,
  DEFAULT_APP_VERSION: '1.0.0',
  UpdateCheckStatus: { IDLE: 'idle' }, LastProxyMode: { DIRECT: 'direct', UNKNOWN: 'unknown' },
  shouldPreloadProxyCore: () => false,
  parseNotificationRoute: require(path.join(root, 'core/notifications/NotificationModels.ets')).parseNotificationRoute,
  buildDefaultAppUiSnapshot: () => ({}),
  NOTIFICATION_ROUTE_RETRY_DELAYS_MS: [16, 64, 128, 256, 512, 1000], setTimeout,
  CLOUD_PUSH_WARMUP_DELAY_MS: Number(/const CLOUD_PUSH_WARMUP_DELAY_MS: number = (\d+);/.exec(source)[1]),
  BACKGROUND_SOCKET_RECOVERY_MS: Number(/const BACKGROUND_SOCKET_RECOVERY_MS: number = (\d+);/.exec(source)[1]),
  BACKGROUND_SOCKET_HARD_FREEZE_MS: Number(/const BACKGROUND_SOCKET_HARD_FREEZE_MS: number = (\d+);/.exec(source)[1]),
  StartupPhase: {}, redactSensitiveText: String, emitter: { off() {} },
  clearTimeout, clearInterval };
const compiled = ts.transpileModule('class AppCoordinator {' + methods.join('\n') +
  '} module.exports = AppCoordinator;', { compilerOptions: { target: ts.ScriptTarget.ES2021,
    module: ts.ModuleKind.CommonJS } });
vm.runInNewContext(compiled.outputText, sandbox);
const Coordinator = sandbox.module.exports;
function coordinator() {
  const value = new Coordinator();
  Object.assign(value, { activeProfile: { id: 'p1' }, disposed: false, context: { filesDir: '/fixture', bundleCodeDir: '/fixture',
    abilityInfo: { name: 'EntryAbility', bundleName: 'fixture.app' } },
    pageVisible: true, initialized: false, lastExitMode: 'unknown',
    pageHiddenAtMs: 0, backgroundHiddenAtMs: 0, foregroundLifecycleStarted: false,
    proxySnapshot: { state: ProxyRuntimeState.RUNNING },
    cloudPushWarmupTimerId: -1, cloudPushWarmupDone: false,
    backgroundTailComplete: null, backgroundTailTimer: -1,
    pendingCloudDeliveryId: '',
    notificationTapSequence: 0,
    downloadState: {}, notificationRetryTimer: -1, pushPresenceTimerId: -1,
    notificationRouteRetryTimerId: -1, notificationRouteRetryAttempt: 0, pendingNotificationRoute: null,
    conversationReplies: new Map(), cloudPush: { setLocalReceiver: async () => {} },
    proxyUnsubscribe: null, lifecycleQueue: { dispose() {} }, listeners: [],
    downloadProgressListener: null, downloadStateListener: null, downloadNameListener: null,
    downloadCoordinator: null,
    startupTimeline: { reset() {}, markLaunch() {}, mark() {} },
    proxyManager: { shutdown() {} } });
  value.errText = error => String(error);
  for (const name of ['clearCloudLinkRetry', 'clearUpdateCheckTimer', 'cancelDirectPrewarm',
    'clearBfCacheRelax', 'pauseBfCacheRelax', 'resumeBfCacheRelax',
    'clearIdlePrefetch', 'stopLocalPushPresence',
    'scheduleSilentUpdateCheck', 'rearmDeferredSilentUpdateCheck',
    'stopTrafficRefresh', 'handleMemoryLevel']) value[name] = () => {};
  return value;
}
let checks = 0;
async function test(name, run) { await run(); checks++; console.log('PASS ' + name); }
(async () => {
  const route = session => ({ profileId: 'p1', sessionId: session,
    url: 'https://muse.ai/thread/' + session, notificationId: 1, action: 'open' });
  await test('personal, normal and cloud entries share a monotonic notification tap generation', () => {
    timers.clear();
    const value = coordinator();
    value.prepareNotificationPresentation = () => {};
    value.resumeWebNavigation = () => {};
    const personalTicket = value.beginNotificationTap();
    assert.equal(value.isCurrentNotificationTap(personalTicket), true);
    value.queueCloudDelivery('cloud-delivery');
    assert.equal(value.isCurrentNotificationTap(personalTicket), false,
      'cloud tap invalidates an earlier asynchronous personal decrypt');
    value.queueNotificationRoute(JSON.stringify(route('stale-personal')), false, personalTicket);
    assert.equal(value.pendingNotificationRoute, null, 'stale personal route cannot replace cloud delivery');
    const cloudTicket = value.notificationTapSequence;
    value.queueNotificationRoute(JSON.stringify(route('normal')));
    assert.equal(value.notificationTapSequence, cloudTicket + 1, 'normal route entry advances the same sequence');
    assert.equal(value.pendingNotificationRoute.url, 'https://muse.ai/thread/normal');
    value.dispose();
  });
  await test('route replacement gets a fresh retry ladder and cancels the earlier timer', () => {
    timers.clear();
    const value = coordinator(); let resumed = 0;
    value.prepareNotificationPresentation = () => {};
    value.resumeWebNavigation = () => { resumed++; };
    value.queueNotificationRoute(JSON.stringify(route('first')));
    const first = value.pendingNotificationRoute;
    value.scheduleNotificationRouteRetry(first);
    const oldTimer = value.notificationRouteRetryTimerId;
    value.notificationRouteRetryAttempt = sandbox.NOTIFICATION_ROUTE_RETRY_DELAYS_MS.length;
    value.queueNotificationRoute(JSON.stringify(route('second')));
    assert.equal(timers.has(oldTimer), false);
    assert.equal(value.notificationRouteRetryAttempt, 0);
    value.scheduleNotificationRouteRetry(value.pendingNotificationRoute);
    const activeTimer = value.notificationRouteRetryTimerId;
    assert.equal(timers.get(activeTimer).delay, 16);
    const stale = { ...first };
    value.scheduleNotificationRouteRetry(stale);
    assert.equal(value.notificationRouteRetryTimerId, activeTimer);
    assert.equal(resumed, 2);
    value.dispose();
    assert.equal(timers.has(activeTimer), false);
  });
  await test('duplicate taps retain the active bounded retry budget', () => {
    timers.clear();
    const value = coordinator(); value.prepareNotificationPresentation = () => {};
    value.resumeWebNavigation = () => {};
    value.queueNotificationRoute(JSON.stringify(route('same')));
    value.scheduleNotificationRouteRetry(value.pendingNotificationRoute);
    const id = value.notificationRouteRetryTimerId;
    for (let n = 0; n < 5; n++) value.queueNotificationRoute(JSON.stringify(route('same')));
    assert.equal(value.notificationRouteRetryTimerId, id);
    assert.equal(value.notificationRouteRetryAttempt, 1);
    value.dispose();
  });
  await test('cloud-route replacement and disposal release notification route timers', () => {
    for (const boundary of ['cloud', 'dispose']) {
      timers.clear(); const value = coordinator(); let resumed = 0;
      value.prepareNotificationPresentation = () => {};
      value.resumeWebNavigation = () => { resumed++; };
      value.pendingNotificationRoute = route('side');
      value.scheduleNotificationRouteRetry(value.pendingNotificationRoute);
      const id = value.notificationRouteRetryTimerId;
      const lateCallback = timers.get(id).callback;
      if (boundary === 'cloud') value.queueCloudDelivery('cloud-id');
      else value.dispose();
      assert.equal(timers.has(id), false, boundary + ' must cancel the timer');
      assert.equal(value.notificationRouteRetryAttempt, 0);
      const before = resumed; lateCallback();
      assert.equal(resumed, before, 'a stale callback cannot navigate');
      value.dispose();
    }
  });
  await test('route retries remain bounded and successful release cancels the timer', () => {
    timers.clear(); const value = coordinator(); let resumed = 0;
    value.pendingNotificationRoute = route('side');
    value.resumeWebNavigation = () => { resumed++; value.scheduleNotificationRouteRetry(value.pendingNotificationRoute); };
    value.scheduleNotificationRouteRetry(value.pendingNotificationRoute);
    for (const delay of sandbox.NOTIFICATION_ROUTE_RETRY_DELAYS_MS) {
      const id = value.notificationRouteRetryTimerId, timer = timers.get(id);
      assert.equal(timer.delay, delay); timers.delete(id); timer.callback();
    }
    assert.equal(resumed, 6); assert.equal(timers.size, 0);
    value.clearNotificationRouteRetry();
    value.scheduleNotificationRouteRetry(value.pendingNotificationRoute);
    value.releaseNotificationRoute(value.pendingNotificationRoute, false);
    assert.equal(timers.size, 0); assert.equal(value.pendingNotificationRoute, null);
    value.dispose();
  });
  for (const boundary of ['core', 'restore']) await test('init cannot revive after ' + boundary, async () => {
    const gate = deferred(), value = coordinator(); let configured = 0;
    sandbox.CoreServices.init = () => boundary === 'core' ? gate.promise : Promise.resolve();
    sandbox.applyPendingCapsuleRestore = () => gate.promise;
    value.cloudPush.configure = () => { configured++; };
    const pending = value.runInit(value.context, 0);
    await ticks(); value.dispose(); gate.resolve(); await pending;
    assert.equal(value.initialized, false);
    assert.equal(configured, 0, 'disposed init must not configure cloud service');
  });
  await test('rejected stale init does not publish or rearm retry', async () => {
    const gate = deferred(), value = coordinator();
    sandbox.CoreServices.init = () => gate.promise;
    value.publish = () => assert.fail('stale rejection published');
    const pending = value.runInit(value.context, 0);
    value.dispose(); gate.reject(Error('fixture late failure')); await pending;
  });
  await test('parallel bootstrap settlement cannot reattach a destroyed coordinator', async () => {
    const value = coordinator(), gate = deferred(); let branches = 0, projected = 0;
    sandbox.CoreServices.init = async () => {};
    sandbox.CoreServices.prefs = { getString: (key, fallback) => fallback, getNumber: (key, fallback) => fallback };
    sandbox.applyPendingCapsuleRestore = async () => {};
    sandbox.buildDefaultAppUpdateState = () => ({});
    sandbox.configureBlanklessCacheCapacitySafe = () => 0;
    sandbox.HIGH_REFRESH_REQUESTS_KEY = 'highRefreshRequests';
    sandbox.setHighRefreshRequests = mode => assert.equal(mode, 'adaptive');
    sandbox.ProfileRepository = class {}; sandbox.SessionIsolator = class {};
    sandbox.ProxySettingsStore = class {}; sandbox.ColdStartBranchOutcome = class { error = null; };
    for (const name of ['UPDATE_DISMISSED_TAG', 'UPDATE_LAST_CHECKED_AT', 'EDGE_PILL_SIDE',
      'EDGE_PILL_Y_RATIO', 'PILL_FADE_KEY', 'BLANKLESS_CACHE_CAPACITY_MB']) sandbox[name] = name;
    Coordinator.settleColdStartBranch = async branch => { await branch; };
    value.cloudPush.configure = () => {}; value.loadLastExitMemory = () => {};
    value.readInstalledVersionName = () => '1.0.0'; value.clampEdgePillYRatio = ratio => ratio;
    value.initProfileBranch = async () => { branches++; await gate.promise; };
    value.initRuntimeBranch = async () => { branches++; await gate.promise; };
    value.rebuildDocumentStartScripts = () => { projected++; };
    const pending = value.runInit(value.context, 0); await ticks();
    assert.equal(branches, 2); value.dispose(); gate.resolve(); await pending;
    assert.equal(value.settings, undefined); assert.equal(projected, 0);
    assert.equal(value.initialized, false);
  });
  for (const boundary of ['settings', 'manager', 'subscriptions', 'provider', 'core']) {
    await test('runtime bootstrap stops at disposed ' + boundary + ' boundary', async () => {
      const value = coordinator(), gate = deferred(), reached = [];
      const step = name => { reached.push(name); return name === boundary ? gate.promise : Promise.resolve(); };
      sandbox.shouldPreloadProxyCore = () => ['subscriptions', 'provider', 'core'].includes(boundary);
      const subscriptions = { init: () => step('subscriptions'), getActiveData: () => step('provider'), list: () => [] };
      value.proxyManager = { init: () => step('manager'), shutdown() {}, wireDependencies() {},
        setChainInjectionBuilder() {}, getSubscriptions: () => subscriptions,
        ensureCoreLoadedAsync: () => step('core') };
      value.startProxyEarlyIfReady = () => assert.fail('disposed runtime boot enabled proxy');
      const pending = value.initRuntimeBranch(value.context, { loadAll: () => step('settings'),
        getCached: () => ({ chainAdvanced: { enabled: false } }) }, {}, {}, log);
      await ticks();
      const atDispose = reached.slice();
      assert.ok(atDispose.includes(boundary));
      if (boundary === 'settings' || boundary === 'manager') assert.deepEqual(atDispose, ['settings', 'manager']);
      if (boundary === 'subscriptions') assert.deepEqual(atDispose, ['settings', 'manager', 'core', 'subscriptions']);
      value.dispose(); gate.resolve(); await pending;
      assert.deepEqual(reached, atDispose, 'no later initialization I/O');
    });
  }
  await test('active runtime bootstrap still finishes', async () => {
    const value = coordinator(); let enabled = 0;
    value.proxyManager = { init: async () => {}, wireDependencies() {}, setChainInjectionBuilder() {},
      getSubscriptions: () => ({ init: async () => {}, getActiveData: async () => {}, list: () => [] }),
      ensureCoreLoadedAsync: async () => {} };
    value.startProxyEarlyIfReady = async () => { enabled++; };
    await value.initRuntimeBranch(value.context, { loadAll: async () => {}, getCached: () => ({ chainAdvanced: { enabled: false } }) }, {}, {}, log);
    assert.equal(enabled, 1);
  });
  await test('profile restore cannot mutate disposed identity', async () => {
    const value = coordinator(), gate = deferred();
    value.refreshProfiles = () => assert.fail('dead identity refreshed');
    const pending = value.initProfileBranch(value.context, { init: () => gate.promise }, {});
    value.dispose(); gate.resolve(); await pending; assert.equal(value.repo, undefined);
  });
  await test('early startup cannot enqueue after automation settings settle', async () => {
    const value = coordinator(), gate = deferred(); let unsubscribed = 0;
    value.cloneFilterConfig = x => x; value.loadFilterConfig = () => ({});
    value.syncSilentScreenPolicy = () => {};
    value.enqueueStartupEnable = () => assert.fail('dead coordinator enqueued startup');
    value.proxyManager = { subscribe: () => () => { unsubscribed++; },
      getAutomationConfig: () => gate.promise, shutdown() {} };
    const pending = value.startProxyEarlyIfReady({ getCached: () => ({}) });
    value.dispose(); gate.resolve({}); await pending;
    assert.equal(unsubscribed, 1); assert.equal(value.proxySubscribed, false);
  });
  await test('final destruction releases RUNNING keeper behind pending acquire', async () => {
    const value = coordinator(); beginTransfer = deferred();
    const acquired = BackgroundKeeper.acquire(value.context); await ticks();
    assert.equal(starts, 1); value.dispose(); value.dispose();
    assert.equal(stops, 0, 'release waits for the pending system acquire');
    beginTransfer.resolve(); await acquired; await BackgroundKeeper.pending;
    assert.equal(stops, 1); assert.equal(BackgroundKeeper.isActive(), false);
    assert.equal(BackgroundKeeper.renewTimer, 0); beginTransfer = null;
    value.onPageHide(); value.onPageShow(); value.syncBackgroundKeeper();
    value.syncDownloadKeeper(true); await ticks(); assert.equal(starts, 1);
  });
  await test('normal lifecycle is idempotent and an idle RUNNING tunnel owns no transfer task', async () => {
    const value = coordinator(), visibility = []; value.initialized = false;
    value.proxyManager = { setAppForeground: foreground => visibility.push(foreground) };
    for (const name of ['flushPendingReplies', 'pollLocalPushReceiver', 'refreshCloudPush',
      'refreshProxyData', 'refreshGateView', 'syncTrafficRefresh', 'markVisibleConversationRead',
      'publish', 'healKernelOnForeground', 'maybeAutoUpdateSubscriptions']) value[name] = () => {};
    const acquiredBefore = starts;
    const resetsBefore = durationResets;
    value.onAbilityBackground(); value.onPageHide(); await BackgroundKeeper.pending;
    assert.equal(BackgroundKeeper.isActive(), false);
    storedDuration = 12000;
    value.onAbilityForeground(storedDuration); value.onPageShow(); await ticks();
    assert.deepEqual(visibility, [false, true]);
    assert.equal(durationResets, resetsBefore + 1, 'duplicate page show cannot consume twice');
    assert.equal(storedDuration, 0);
    assert.equal(value.pageHiddenAtMs, 0);
    assert.equal(value.backgroundHiddenAtMs, 0);
    value.onPageHide(); value.onPageHide(); await BackgroundKeeper.pending;
    value.onPageShow(); value.onPageShow(); await ticks();
    assert.deepEqual(visibility, [false, true, false, true]);
    assert.equal(durationResets, resetsBefore + 2);
    assert.equal(starts, acquiredBefore); assert.equal(BackgroundKeeper.isActive(), false);
    await BackgroundKeeper.release(value.context);
  });
  const ordering = []; let nativeStops = 0;
  const originalBlock = WebEgressGate.block;
  WebEgressGate.block = () => { ordering.push('block'); originalBlock(); };
  MihomoCore.testHooks = { start: async () => ({ ok: true }), stop() { nativeStops++; ordering.push('stop'); } };
  function manager() {
    const value = new ProxyManagerImpl(log);
    value.persistValidatedPool = () => {}; value.stopStandbyProbeKernel = () => {};
    value.stopNetworkWatcher = () => {};
    return value;
  }
  await test('shutdown blocks first, invalidates work, and is terminal/idempotent', async () => {
    const value = manager(); let drained = 0;
    value.pendingAutomationEval = true; value.pendingPoolChanged = true;
    value.handleNetworkChange = async () => { drained++; };
    value.notifyPoolChanged = async () => { drained++; };
    const generation = value.lifecycleGeneration, stopped = nativeStops;
    await value.shutdown(); assert.deepEqual(ordering.slice(-2), ['block', 'stop']);
    await value.shutdown(); assert.equal(nativeStops, stopped + 1);
    assert.equal(value.lifecycleGeneration, generation + 1);
    value.pendingAutomationEval = true; value.pendingPoolChanged = true;
    value.drainPendingLifecycleWork(); await ticks(); assert.equal(drained, 0);
    await value.init({}, '/late', '/late'); value.startNetworkWatcher();
    value.startStickyHeartbeat(); value.subscribe(() => {});
    assert.equal(value.poolTasksStopped, true); assert.equal(value.watcherStarted, false);
    assert.equal(value.stickyHeartbeatActive, false); assert.equal(value.listeners.length, 0);
    assert.equal(await value.enableForStartup(), false);
  });
  for (const boundary of ['settings', 'native-load', 'start', 'save']) {
    await test('shutdown cancels enable across ' + boundary, async () => {
      const value = manager(), gate = deferred(), writes = [], published = [];
      value.mode = ProxyMode.STANDARD;
      const snap = { mode: ProxyMode.STANDARD, chainAdvanced: { enabled: false } };
      value.settings = { loadAll: () => boundary === 'settings' ? gate.promise : Promise.resolve(snap),
        getCached: () => snap,
        saveEnabled: async enabled => { writes.push(enabled); if (boundary === 'save') await gate.promise; } };
      value.subs = {}; value.publish = state => published.push(state);
      if (boundary === 'native-load') {
        value.ensureCoreLoadedAsync = () => gate.promise;
        value.buildActiveConfig = () => assert.fail('dead boot generated config');
      } else value.startCore = () => boundary === 'start' ? gate.promise : Promise.resolve({ ok: true });
      const pending = value.enableForStartup(); await ticks(); await value.shutdown();
      gate.resolve(boundary === 'settings' ? snap : { ok: true });
      assert.equal(await pending, false); await ticks();
      assert.equal(published.includes(ProxyRuntimeState.RUNNING), false);
      assert.deepEqual(writes, boundary === 'save' ? [true] : [], 'stale boot must not rewrite saved enabled intent');
    });
  }
  await test('queued automation cannot revive a discarded manager', async () => {
    const value = manager(), gate = deferred(), config = createDefaultAutomationConfig();
    config.enabled = true; config.defaultWifiAction = NetworkAutoAction.ENABLE_STANDARD; config.ssidRules = [];
    value.getAutomationConfig = () => gate.promise;
    value.setModeInternal = () => assert.fail('dead automation changed mode');
    const pending = value.applyAutomationNow(); await ticks(); await value.shutdown(); gate.resolve(config);
    await pending;
  });
  await test('late disable cannot stop a recreated Ability kernel', async () => {
    const value = manager(), gate = deferred(); value.state = ProxyRuntimeState.RUNNING;
    value.settings = { saveEnabled: () => gate.promise };
    const pending = value.disable(); await value.shutdown(); const stopped = nativeStops;
    gate.resolve(); await pending; assert.equal(nativeStops, stopped);
    await value.disable(); assert.equal(await value.restartIfRunning(), false);
    assert.equal(await value.ensureStandbyProbeKernelReady(), false);
    assert.equal(await value.setModeInternal(ProxyMode.CHAINED, false), false);
    assert.equal(nativeStops, stopped);
  });
  await test('late restart cannot publish RUNNING after destruction', async () => {
    const value = manager(), gate = deferred(), published = [];
    value.state = ProxyRuntimeState.RUNNING; value.publish = state => published.push(state);
    value.startCore = () => gate.promise;
    const pending = value.restartIfRunning(); await value.shutdown(); gate.resolve({ ok: true });
    assert.equal(await pending, false);
    assert.equal(published.includes(ProxyRuntimeState.RUNNING), false);
  });
  WebEgressGate.block = originalBlock; MihomoCore.testHooks = null;
  console.log('PASS ' + checks + ' ability teardown and initialization race checks');
})().catch(error => { console.error(error); process.exitCode = 1; });
