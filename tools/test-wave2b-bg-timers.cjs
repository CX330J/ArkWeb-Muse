'use strict';

// Exercise the real Muse coordinator methods with deterministic timers and
// service stubs; no network, ArkWeb controller, or ability is required.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2] || path.join(
  process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));

const root = path.resolve(__dirname, '../entry/src/main/ets');
const source = fs.readFileSync(path.join(root, 'app/AppCoordinator.ets'), 'utf8');
const ast = ts.createSourceFile('AppCoordinator.ts', source, ts.ScriptTarget.Latest, true);
const declaration = ast.statements.find(node =>
  ts.isClassDeclaration(node) && node.name?.text === 'AppCoordinator');
assert.ok(declaration, 'AppCoordinator class exists');
const names = [
  'stopLocalPushPresence', 'pollLocalPushReceiver', 'updateLocalPushReceiver',
  'isAppForeground', 'clearUpdateCheckTimer', 'scheduleSilentUpdateCheck',
  'rearmDeferredSilentUpdateCheck', 'pauseBfCacheRelax', 'clearBfCacheRelax', 'onPageHide'
];
const methods = names.map(name => {
  const member = declaration.members.find(item => item.name?.getText(ast) === name);
  assert.ok(member, name + ' exists');
  return member.getText(ast);
});

let nextTimerId = 1;
let autoCheckAllowed = true;
const intervals = new Map();
const timeouts = new Map();
const sandbox = {
  module: { exports: {} },
  AppStorage: { get: () => undefined },
  APP_FOREGROUND_KEY: 'foreground',
  clearInterval: id => intervals.delete(id),
  clearTimeout: id => timeouts.delete(id),
  setInterval: (callback, delay) => {
    const id = nextTimerId++;
    intervals.set(id, { callback, delay });
    return id;
  },
  setTimeout: (callback, delay) => {
    const id = nextTimerId++;
    timeouts.set(id, { callback, delay });
    return id;
  },
  CoreServices: { logger: { warn() {} } },
  localChatNotificationsEnabled: () => true,
  TAG: 'fixture',
  PUSH_PRESENCE_INTERVAL_MS: 30000,
  UPDATE_SILENT_CHECK_DELAY_MS: 3000,
  UPDATE_GATE_RETRY_DELAY_MS: 30000,
  UPDATE_GATE_MAX_RETRIES: 3,
  UPDATE_FAILURE_COOLDOWN_MS: 300000,
  UPDATE_CHECK_COOLDOWN_MS: 86400000,
  shouldAutoCheckUpdate: () => autoCheckAllowed,
  WebEgressGate: { isOpen: () => true },
  PERSONAL_PUSH_MODE: false,
  ProxyRuntimeState: { RUNNING: 'RUNNING' }
};
const compiled = ts.transpileModule(
  'class AppCoordinator {' + methods.join('\n') + '}\nmodule.exports = AppCoordinator;',
  { compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS } }
).outputText;
vm.runInNewContext(compiled, sandbox);
const Coordinator = sandbox.module.exports;

function makeCoordinator() {
  const instance = new Coordinator();
  let refreshCalls = 0;
  let updateCalls = 0;
  Object.assign(instance, {
    disposed: false,
    pageVisible: true,
    pushPresenceTimerId: -1,
    pushPresenceRevision: 0,
    pushPresenceProbeInFlight: false,
    updateCheckTimerId: -1,
    updateCheckTimerDelayMs: 0,
    updateCheckDeferredForForeground: false,
    updateCheckDeferredDelayMs: 3000,
    updateGateRetryCount: 0,
    updateLastFailedAt: 0,
    notificationReadGeneration: 0,
    notificationRetryAttempt: 0,
    proxySnapshot: { state: 'RUNNING' },
    activeProfile: { id: 'profile', isIncognito: false },
    proxyManager: { setAppForeground() {} },
    cloudPush: {
      isConfigured: () => true,
      refreshStatus: async () => { refreshCalls++; return {}; }
    }
  });
  for (const name of [
    'cancelBatchScan', 'cancelSmartScreening', 'waitForLocalReply', 'flushPendingReplies',
    'cancelDirectPrewarm', 'syncBackgroundKeeper', 'stopTrafficRefresh'
  ]) instance[name] = () => {};
  instance.checkForAppUpdate = () => { updateCalls++; };
  instance.updateLastCheckedAt = 0;
  instance.updateChecking = false;
  instance.proxyRequired = false;
  return { instance, refreshCalls: () => refreshCalls, updateCalls: () => updateCalls };
}

const pollMethod = methods[names.indexOf('pollLocalPushReceiver')];
assert.equal((pollMethod.match(/this\.cloudPush\.isConfigured\(\)/g) || []).length, 1,
  'pollLocalPushReceiver performs its synchronous stop check only once');

function runTimeout(id) {
  const timer = timeouts.get(id);
  assert.ok(timer, 'timeout ' + id + ' is pending');
  timeouts.delete(id);
  timer.callback();
  return timer;
}

const { instance, refreshCalls } = makeCoordinator();
const presenceTimerId = nextTimerId++;
intervals.set(presenceTimerId, { callback: () => {}, delay: 30000 });
instance.pushPresenceTimerId = presenceTimerId;
const updateTimerId = nextTimerId++;
timeouts.set(updateTimerId, { callback: () => {}, delay: 3000 });
instance.updateCheckTimerId = updateTimerId;
instance.updateCheckTimerDelayMs = 3000;

instance.onPageHide();
assert.equal(instance.pageVisible, false, 'page hide marks app backgrounded');
assert.equal(instance.pushPresenceTimerId, -1, 'presence interval id is cleared');
assert.equal(intervals.has(presenceTimerId), false, '30 s interval is canceled');
assert.equal(instance.updateCheckTimerId, -1, 'silent update timeout id is cleared');
assert.equal(timeouts.has(updateTimerId), false, 'update timeout is canceled');
assert.equal(instance.updateCheckDeferredForForeground, true,
  'a pending startup check is marked for foreground resumption');
assert.equal(instance.updateCheckDeferredDelayMs, 3000,
  'the canceled startup delay is retained');

instance.pollLocalPushReceiver();
assert.equal(refreshCalls(), 0, 'background polling never refreshes cloud status');
assert.equal(intervals.size, 0, 'background polling never creates a replacement interval');

{
  const { instance: resumed, updateCalls } = makeCoordinator();
  resumed.pageVisible = false;
  resumed.scheduleSilentUpdateCheck();
  const pendingId = resumed.updateCheckTimerId;
  const pending = timeouts.get(pendingId);
  assert.ok(pending, 'startup schedules a pending check');
  assert.equal(pending.delay, 3000, 'the initial silent check waits 3000 ms');
  timeouts.delete(pendingId);
  pending.callback();
  assert.equal(updateCalls(), 0, 'a timer callback racing page hide never starts an update request');
  assert.equal(resumed.updateCheckTimerId, -1);
  assert.equal(resumed.updateCheckDeferredForForeground, true,
    'a callback that loses the foreground race is deferred');
  resumed.pageVisible = true;
  resumed.rearmDeferredSilentUpdateCheck();
  const resumedTimer = timeouts.get(resumed.updateCheckTimerId);
  assert.ok(resumedTimer, 'the canceled, never-run startup check is re-armed');
  assert.equal(resumedTimer.delay, 3000, 'foreground re-arm preserves the startup delay');
  runTimeout(resumed.updateCheckTimerId);
  assert.equal(updateCalls(), 1, 'the resumed foreground check runs once');
  resumed.rearmDeferredSilentUpdateCheck();
  assert.equal(timeouts.size, 0, 'an already-run check is not re-armed on another foreground pass');
}

{
  timeouts.clear();
  const { instance: gated, updateCalls } = makeCoordinator();
  gated.proxyRequired = true;
  gated.proxySnapshot = { state: 'RUNNING' };
  sandbox.WebEgressGate.isOpen = () => false;
  gated.scheduleSilentUpdateCheck();
  let timer = timeouts.get(gated.updateCheckTimerId);
  assert.ok(timer, 'required-proxy startup check is scheduled');
  assert.equal(timer.delay, 3000, 'required-proxy check keeps its initial delay');
  runTimeout(gated.updateCheckTimerId);
  assert.equal(updateCalls(), 0, 'closed egress gate defers without starting an update request');
  timer = timeouts.get(gated.updateCheckTimerId);
  assert.ok(timer, 'closed gate schedules one bounded retry');
  assert.equal(timer.delay, 30000, 'gate retry waits 30000 ms');
  assert.equal(gated.updateGateRetryCount, 1);

  gated.onPageHide();
  assert.equal(gated.updateCheckTimerId, -1, 'backgrounding cancels the pending gate retry');
  assert.equal(timeouts.size, 0);
  gated.pageVisible = true;
  gated.rearmDeferredSilentUpdateCheck();
  timer = timeouts.get(gated.updateCheckTimerId);
  assert.ok(timer, 'foreground restores only the canceled gate retry');
  assert.equal(timer.delay, 30000, 'foreground restoration preserves the gate retry delay');
  assert.equal(gated.updateGateRetryCount, 1, 'foreground restoration preserves the retry budget');

  let gateAttempts = 1;
  while (gated.updateCheckTimerId !== -1) {
    timer = timeouts.get(gated.updateCheckTimerId);
    assert.ok(timer);
    assert.equal(timer.delay, 30000);
    runTimeout(gated.updateCheckTimerId);
    gateAttempts++;
    assert.equal(updateCalls(), 0, 'closed gate never falls through to a direct update');
  }
  assert.equal(gateAttempts, 4, 'one initial gate check plus three retries are the hard limit');
  assert.equal(gated.updateGateRetryCount, 3);
  gated.rearmDeferredSilentUpdateCheck();
  assert.equal(timeouts.size, 0, 'an exhausted gate retry budget does not restart on page show');
  sandbox.WebEgressGate.isOpen = () => true;
}

{
  timeouts.clear();
  const { instance: cooldown } = makeCoordinator();
  cooldown.updateLastFailedAt = Date.now();
  cooldown.scheduleSilentUpdateCheck();
  const timer = timeouts.get(cooldown.updateCheckTimerId);
  assert.ok(timer, 'a later eligible silent attempt may be scheduled');
  assert.ok(timer.delay >= 299000 && timer.delay <= 300000,
    'recent silent failure observes the five-minute retry cooldown');
}

{
  timeouts.clear();
  const { instance: cooldown, updateCalls } = makeCoordinator();
  cooldown.scheduleSilentUpdateCheck();
  cooldown.updateLastFailedAt = Date.now();
  runTimeout(cooldown.updateCheckTimerId);
  assert.equal(updateCalls(), 0, 'a failure recorded after scheduling is rechecked at timer fire');
  const retry = timeouts.get(cooldown.updateCheckTimerId);
  assert.ok(retry);
  assert.ok(retry.delay >= 299000 && retry.delay <= 300000,
    'a pending timer is pushed out to the failure cooldown deadline');
}

{
  timeouts.clear();
  const { instance: policy, updateCalls } = makeCoordinator();
  policy.scheduleSilentUpdateCheck();
  autoCheckAllowed = false;
  runTimeout(policy.updateCheckTimerId);
  assert.equal(updateCalls(), 0, 'the persisted once-per-day policy is checked again at fire time');
  assert.equal(timeouts.size, 0);
  autoCheckAllowed = true;
}

const postAwaitPresenceCheck = async () => {
  timeouts.clear();
  intervals.clear();
  const { instance: presence } = makeCoordinator();
  let resolveStatus;
  presence.webMountKey = 'mount';
  presence.controller = null;
  presence.cloudPush.refreshStatus = () => new Promise(resolve => { resolveStatus = resolve; });
  const update = presence.updateLocalPushReceiver();
  presence.onPageHide();
  resolveStatus({});
  await update;
  assert.equal(presence.pushPresenceTimerId, -1,
    'backgrounding during refresh prevents the post-await interval from starting');
  assert.equal(intervals.size, 0);
};

postAwaitPresenceCheck().then(() => {
  assert.match(source,
    /refreshGateView\(\);\s*\/\/ Resume only a startup check whose timer was canceled before it ran\.\s*this\.rearmDeferredSilentUpdateCheck\(\);/,
    'onPageShow resumes only a deferred, never-run startup check');
  console.log('PASS Wave 2b background push-presence and update timer lifecycle');
}).catch(error => {
  console.error(error);
  process.exitCode = 1;
});
