'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

const source = fs.readFileSync(path.resolve(__dirname,
  '../entry/src/main/ets/app/AppCoordinator.ets'), 'utf8').replace(/\r/g, '');
const ast = ts.createSourceFile('AppCoordinator.ts', source, ts.ScriptTarget.Latest, true);
const declaration = ast.statements.find(node => ts.isClassDeclaration(node) && node.name?.text === 'AppCoordinator');
const helperNames = new Set(['createBfCacheRelaxSchedule', 'resolveBfCacheRelaxDelay']);
const helpers = ast.statements
  .filter(node => ts.isFunctionDeclaration(node) && node.name !== undefined &&
    helperNames.has(node.name.text))
  .map(node => node.getText(ast));
function method(name) {
  const member = declaration.members.find(item => item.name?.getText(ast) === name);
  assert.ok(member, name + ' exists');
  return member.getText(ast);
}
function fixture(names, bindings = {}) {
  const output = ts.transpileModule(helpers.join('\n') + '\nclass Fixture { ' + names.map(method).join('\n') +
    ' } exports.Fixture = Fixture;', { compilerOptions: {
      target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
    } }).outputText;
  const sandbox = { exports: {}, ...bindings };
  vm.runInNewContext(output, sandbox);
  return sandbox.exports.Fixture;
}
function timerHost() {
  let nextId = 0;
  const timers = new Map();
  return { timers,
    setTimeout(callback, delay) { const id = ++nextId; timers.set(id, { callback, delay }); return id; },
    clearTimeout(id) { timers.delete(id); },
    setInterval(callback, delay) { const id = ++nextId; timers.set(id, { callback, delay }); return id; },
    clearInterval(id) { timers.delete(id); }
  };
}

let passed = 0;
function test(name, run) { run(); passed++; console.log('PASS ' + name); }

test('cloneChainConfig preserves true, false and undefined landing TLS', () => {
  const Fixture = fixture(['cloneChainConfig']);
  const value = new Fixture();
  for (const [tls, expected] of [[true, true], [false, false], [undefined, false]]) {
    const config = { enabled: true, landing: { enabled: true, name: 'landing', protocol: 'http',
      server: 'fixture.invalid', port: 443, username: '', passwordEncrypted: '',
      uuidOrSecretEncrypted: '', sni: '', skipCertVerify: false, tls },
      transitMode: 'auto', pinnedTransitNode: '', probeTransitSeparately: false,
      consecutiveFailThreshold: 3, switchCooldownSeconds: 30, fallbackPoolSize: 3,
      maxSlotsPerSharedHost: 1, strictProtocolGate: false };
    assert.equal(value.cloneChainConfig(config).landing.tls, expected);
  }
});

test('background tail backs off to 2000 ms and completes as soon as reply settles', () => {
  const clock = timerHost();
  const Fixture = fixture(['checkBackgroundTailCompletion', 'cancelBackgroundTail', 'finishLocalReply'], clock);
  const value = Object.assign(new Fixture(), { backgroundTailComplete: () => {}, backgroundTailTimer: -1,
    backgroundTailDelayMs: 200, localReplyTick: -1, localReplyLimit: -1, pending: true,
    hasPendingBackgroundTail() { return this.pending; } });
  const delays = [];
  for (let index = 0; index < 5; index++) {
    value.checkBackgroundTailCompletion();
    const [id, timer] = [...clock.timers][0];
    delays.push(timer.delay);
    clock.timers.delete(id);
    value.backgroundTailTimer = -1;
    timer.callback();
  }
  assert.deepEqual(delays, [200, 500, 1000, 2000, 2000]);
  let completed = 0;
  value.backgroundTailComplete = () => { completed++; };
  value.pending = false;
  value.finishLocalReply();
  assert.equal(completed, 1, 'reply settlement completes without another backoff wake');
  assert.equal(value.backgroundTailDelayMs, 200, 'completion resets the next tail ladder');
  assert.match(source, /this\.filterSaving = false;\s*this\.checkBackgroundTailCompletion\(\)/);
  assert.match(source, /this\.chainSaving = false;\s*this\.checkBackgroundTailCompletion\(\)/);
  assert.match(source, /this\.autoScheduleSaving = false;\s*this\.checkBackgroundTailCompletion\(\)/);
});

test('BFCache relax requires a visible page and page hide cancels its timer', () => {
  const clock = timerHost();
  let relaxed = 0;
  const Fixture = fixture([
    'armBfCacheRelax', 'scheduleBfCacheRelax', 'pauseBfCacheRelax',
    'resumeBfCacheRelax', 'clearBfCacheRelax', 'cancelCloudPushWarmup', 'onPageHide'
  ], {
    ...clock, BF_CACHE_RELAX_DELAY_MS: 500,
    configureControllerPerformance() { relaxed++; },
    CoreServices: { logger: { warn() {} } }, TAG: 'fixture'
  });
  const value = Object.assign(new Fixture(), { disposed: false, pageVisible: false, bfCacheRelaxTimerId: -1, cloudPushWarmupTimerId: -1,
    controller: {}, backgroundTailComplete: null, pushPresenceTimerId: -1,
    proxyManager: { setAppForeground() {} }, cloudPush: { setLocalReceiver: async () => {} },
    cancelBatchScan() {}, cancelSmartScreening() {}, clearUpdateCheckTimer() {}, flushPendingReplies() {},
    stopLocalPushPresence() {}, cancelDirectPrewarm() {}, stopTrafficRefresh() {}, syncBackgroundKeeper() {} });
  value.armBfCacheRelax();
  assert.equal(clock.timers.size, 0, 'hidden page never arms relaxation');
  value.pageVisible = true;
  value.armBfCacheRelax();
  assert.equal(clock.timers.size, 1);
  value.onPageHide();
  assert.equal(clock.timers.size, 0, 'hide clears the pending one-shot timer');
  assert.equal(value.bfCacheRelaxTimerId, -1);
  assert.equal(relaxed, 0);
});

test('page hide releases an active cloud presence lease only once', () => {
  const clock = timerHost(), releases = [];
  const Fixture = fixture(['stopLocalPushPresence', 'pauseBfCacheRelax', 'cancelCloudPushWarmup', 'onPageHide'], {
    ...clock, CoreServices: { logger: { warn() {} } }, TAG: 'fixture'
  });
  const value = Object.assign(new Fixture(), { disposed: false, foregroundLifecycleStarted: false,
    pageVisible: true, pushPresenceRevision: 0, pushPresenceProbeInFlight: true,
    pushPresenceTimerId: -1, localPushPresenceActive: true, updateCheckTimerId: -1,
    notificationReadGeneration: 0, notificationRetryAttempt: 0, bfCacheRelaxTimerId: -1, cloudPushWarmupTimerId: -1,
    cloudPush: { setLocalReceiver: (profile, enabled) => { releases.push([profile, enabled]); return Promise.resolve(); } },
    proxyManager: { setAppForeground() {} }, cancelBatchScan() {}, cancelSmartScreening() {},
    clearUpdateCheckTimer() {}, flushPendingReplies() {}, clearBfCacheRelax() {}, cancelDirectPrewarm() {},
    stopTrafficRefresh() {}, syncBackgroundKeeper() {} });
  value.onPageHide();
  value.stopLocalPushPresence();
  assert.deepEqual(releases, [['', false]]);
  assert.equal(value.localPushPresenceActive, false);
});

console.log('PASS total=' + passed);
