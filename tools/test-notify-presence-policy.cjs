'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const root = path.resolve(__dirname, '..');
const source = fs.readFileSync(
  path.join(root, 'entry/src/main/ets/core/notifications/NotifyPresencePolicy.ets'), 'utf8');
const compilerCandidates = [
  process.argv[2],
  process.env.DEVECO_HOME
    ? path.join(process.env.DEVECO_HOME, 'tools/ohpm/node_modules/typescript/lib/typescript.js')
    : '',
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js',
  path.join(root, 'cloud/push-worker/node_modules/typescript/lib/typescript.js')
].filter(Boolean);
const compilerPath = compilerCandidates.find(candidate => fs.existsSync(candidate));
assert.ok(compilerPath, 'TypeScript compiler not found');
const ts = require(compilerPath);

function load(sourceText) {
  const exports = {};
  const compiled = ts.transpileModule(sourceText, { compilerOptions: {
    target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
  } }).outputText;
  new Function('exports', compiled)(exports);
  return exports;
}

function loadModule(sourceText, imports = {}, globals = {}) {
  const exports = {};
  const compiled = ts.transpileModule(sourceText, { compilerOptions: {
    target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
  } }).outputText;
  vm.runInNewContext(compiled, {
    exports,
    module: { exports },
    require: name => imports[name] || {},
    ...globals
  });
  return exports;
}

const policy = load(source);
const { NotifyPresenceState, buildNotifyPresencePatch } = policy;
const FOREGROUND_TTL = 299;
const LOCAL_READY_TTL = 119;
let passed = 0;
function test(name, run) {
  run();
  passed++;
  console.log('PASS ' + name);
}

test('policy is zero-dependency and timer-free', () => {
  assert.doesNotMatch(source, /^\s*import\s/m);
  assert.doesNotMatch(source, /\bsetInterval\s*\(|\bsetTimeout\s*\(/);
  assert.equal(policy.NOTIFY_FOREGROUND_TTL_SECONDS, FOREGROUND_TTL);
  assert.equal(policy.NOTIFY_LOCAL_READY_TTL_SECONDS, LOCAL_READY_TTL);
  assert.equal(policy.NOTIFY_PRESENCE_RENEWAL_MARGIN_SECONDS, 30);
});

test('initial background state stays quiet and foreground syncs once', () => {
  const empty = new NotifyPresenceState();
  assert.equal(buildNotifyPresencePatch(empty, false, false, 0), null);
  assert.equal(buildNotifyPresencePatch(empty, false, false, 30_000), null);

  const state = new NotifyPresenceState();
  assert.deepEqual(buildNotifyPresencePatch(state, true, false, 1_000_000),
    { foregroundTtlSeconds: FOREGROUND_TTL, localReadyTtlSeconds: 0 });
  assert.equal(buildNotifyPresencePatch(state, true, false, 1_001_000), null);
  assert.equal(state.update(true, false, 1_060_000), null);
});

test('foreground renews only when less than 30 seconds remain', () => {
  const state = new NotifyPresenceState();
  const start = 2_000_000;
  assert.deepEqual(buildNotifyPresencePatch(state, true, false, start),
    { foregroundTtlSeconds: FOREGROUND_TTL, localReadyTtlSeconds: 0 });
  assert.equal(buildNotifyPresencePatch(state, true, false, start + 268_999), null);
  assert.equal(buildNotifyPresencePatch(state, true, false, start + 269_000), null,
    'exactly 30 seconds remaining is still covered');
  assert.deepEqual(buildNotifyPresencePatch(state, true, false, start + 269_001),
    { foregroundTtlSeconds: FOREGROUND_TTL, localReadyTtlSeconds: 0 });
  assert.equal(buildNotifyPresencePatch(state, true, false, start + 538_001), null,
    'exactly 30 seconds remaining before the second renewal is still covered');
  assert.deepEqual(buildNotifyPresencePatch(state, true, false, start + 538_002),
    { foregroundTtlSeconds: FOREGROUND_TTL, localReadyTtlSeconds: 0 });
  assert.deepEqual(buildNotifyPresencePatch(state, true, false, start + 900_000),
    { foregroundTtlSeconds: FOREGROUND_TTL, localReadyTtlSeconds: 0 },
    'an already-expired foreground lease still renews');
});

test('background local delivery renews at 90 seconds and clears immediately when disabled', () => {
  const state = new NotifyPresenceState();
  const start = 3_000_000;
  assert.deepEqual(buildNotifyPresencePatch(state, false, true, start),
    { foregroundTtlSeconds: 0, localReadyTtlSeconds: LOCAL_READY_TTL });
  assert.equal(buildNotifyPresencePatch(state, false, true, start + 88_999), null);
  assert.equal(buildNotifyPresencePatch(state, false, true, start + 89_000), null,
    'exactly 30 seconds remaining is still covered');
  assert.deepEqual(buildNotifyPresencePatch(state, false, true, start + 89_001),
    { foregroundTtlSeconds: 0, localReadyTtlSeconds: LOCAL_READY_TTL });
  assert.equal(buildNotifyPresencePatch(state, false, true, start + 178_001), null,
    'exactly 30 seconds remaining before the second renewal is still covered');
  assert.deepEqual(buildNotifyPresencePatch(state, false, true, start + 178_002),
    { foregroundTtlSeconds: 0, localReadyTtlSeconds: LOCAL_READY_TTL });
  assert.deepEqual(buildNotifyPresencePatch(state, false, false, start + 179_000),
    { foregroundTtlSeconds: 0, localReadyTtlSeconds: 0 });
  assert.equal(buildNotifyPresencePatch(state, false, false, start + 180_000), null);
});

test('an already-expired local lease renews from now', () => {
  const state = new NotifyPresenceState();
  const start = 3_500_000;
  assert.deepEqual(buildNotifyPresencePatch(state, false, true, start),
    { foregroundTtlSeconds: 0, localReadyTtlSeconds: LOCAL_READY_TTL });
  assert.deepEqual(buildNotifyPresencePatch(state, false, true, start + 119_001),
    { foregroundTtlSeconds: 0, localReadyTtlSeconds: LOCAL_READY_TTL });
  assert.equal(buildNotifyPresencePatch(state, false, true, start + 119_002), null);
});

test('a 30-second heartbeat renews inside the 30-second margin', () => {
  const foreground = new NotifyPresenceState();
  const fgStart = 7_000_000;
  assert.deepEqual(foreground.next(true, false, fgStart),
    { foregroundTtlSeconds: FOREGROUND_TTL, localReadyTtlSeconds: 0 });
  for (const offset of [30_000, 60_000, 90_000, 120_000, 150_000, 180_000, 210_000, 240_000]) {
    assert.equal(foreground.next(true, false, fgStart + offset), null, `foreground +${offset}ms`);
  }
  assert.deepEqual(foreground.next(true, false, fgStart + 270_000),
    { foregroundTtlSeconds: FOREGROUND_TTL, localReadyTtlSeconds: 0 });
  assert.equal(foreground.next(true, false, fgStart + 300_000), null);

  const local = new NotifyPresenceState();
  const localStart = 8_000_000;
  assert.deepEqual(local.next(false, true, localStart),
    { foregroundTtlSeconds: 0, localReadyTtlSeconds: LOCAL_READY_TTL });
  assert.equal(local.next(false, true, localStart + 30_000), null);
  assert.equal(local.next(false, true, localStart + 60_000), null);
  assert.deepEqual(local.next(false, true, localStart + 90_000),
    { foregroundTtlSeconds: 0, localReadyTtlSeconds: LOCAL_READY_TTL });
  assert.equal(local.next(false, true, localStart + 120_000), null);
  assert.equal(local.next(false, true, localStart + 150_000), null);
  assert.deepEqual(local.next(false, true, localStart + 180_000),
    { foregroundTtlSeconds: 0, localReadyTtlSeconds: LOCAL_READY_TTL });
});

test('foreground and background transitions compute both leases and ignore redundant local flips', () => {
  const state = new NotifyPresenceState();
  assert.deepEqual(state.update(true, false, 0),
    { foregroundTtlSeconds: FOREGROUND_TTL, localReadyTtlSeconds: 0 });
  assert.equal(state.update(true, true, 1_000), null,
    'local readiness does not create a redundant patch while foreground covers delivery');
  assert.deepEqual(state.update(false, true, 2_000),
    { foregroundTtlSeconds: 0, localReadyTtlSeconds: LOCAL_READY_TTL });
  assert.deepEqual(state.update(false, false, 3_000),
    { foregroundTtlSeconds: 0, localReadyTtlSeconds: 0 });
  assert.equal(state.update(false, false, 4_000), null);
  assert.deepEqual(state.update(false, true, 5_000),
    { foregroundTtlSeconds: 0, localReadyTtlSeconds: LOCAL_READY_TTL });
  assert.deepEqual(state.update(true, true, 6_000),
    { foregroundTtlSeconds: FOREGROUND_TTL, localReadyTtlSeconds: 0 });
  assert.equal(state.update(true, false, 7_000), null);
});

test('reset forces a clearing sync even back into background/no-local', () => {
  const state = new NotifyPresenceState();
  assert.deepEqual(state.update(true, false, 10_000),
    { foregroundTtlSeconds: FOREGROUND_TTL, localReadyTtlSeconds: 0 });
  assert.equal(state.update(true, false, 11_000), null);
  state.reset();
  assert.deepEqual(buildNotifyPresencePatch(state, false, false, 12_000),
    { foregroundTtlSeconds: 0, localReadyTtlSeconds: 0 });
  assert.equal(buildNotifyPresencePatch(state, false, false, 13_000), null);
  assert.deepEqual(state.update(true, false, 14_000),
    { foregroundTtlSeconds: FOREGROUND_TTL, localReadyTtlSeconds: 0 });
  state.reset();
  assert.deepEqual(buildNotifyPresencePatch(state, true, false, 15_000),
    { foregroundTtlSeconds: FOREGROUND_TTL, localReadyTtlSeconds: 0 });
  state.reset();
  assert.deepEqual(buildNotifyPresencePatch(state, false, true, 16_000),
    { foregroundTtlSeconds: 0, localReadyTtlSeconds: LOCAL_READY_TTL });
});

test('markUnsynced re-emits current desired leases after a failed PATCH', () => {
  const state = new NotifyPresenceState();
  const start = 6_000_000;
  assert.deepEqual(state.next(false, true, start),
    { foregroundTtlSeconds: 0, localReadyTtlSeconds: LOCAL_READY_TTL });
  assert.equal(state.next(false, true, start + 1_000), null);
  state.markUnsynced();
  assert.deepEqual(state.next(false, true, start + 1_001),
    { foregroundTtlSeconds: 0, localReadyTtlSeconds: LOCAL_READY_TTL });
  assert.equal(state.next(false, true, start + 1_002), null);
  assert.deepEqual(state.next(false, false, start + 2_000),
    { foregroundTtlSeconds: 0, localReadyTtlSeconds: 0 });
  state.markUnsynced();
  assert.deepEqual(state.next(false, false, start + 2_001),
    { foregroundTtlSeconds: 0, localReadyTtlSeconds: 0 });
  assert.equal(state.next(false, false, start + 2_002), null);
});

async function wiringTests() {
  const serviceSource = fs.readFileSync(
    path.join(root, 'entry/src/main/ets/core/notifications/CloudPushService.ets'), 'utf8');
  const core = { CoreServices: { logger: { warn() {} }, prefs: { getString: () => '' } } };
  const serviceModule = loadModule(serviceSource, {
    '@kit.AbilityKit': {},
    '@kit.ArkTS': { util: { generateRandomUUID: () => 'f'.repeat(32) } },
    '@kit.NetworkKit': {
      connection: {},
      http: { RequestMethod: { GET: 'GET', POST: 'POST', PUT: 'PUT', PATCH: 'PATCH', DELETE: 'DELETE' } }
    },
    'libmihomo.so': {},
    '../../proxy/core/WebEgressGate': { WebEgressGate: {} },
    '@kit.NotificationKit': { notificationManager: { isNotificationEnabled: async () => true } },
    '@kit.PushKit': { pushCommon: {}, pushService: { getToken: async () => '' } },
    '../CoreServices': core,
    '../constants/AppConfig': { CLOUD_SERVICES_ENABLED: true },
    './NotificationModels': { sanitizeNotificationTargetUrl: () => '' },
    './NotifyPresencePolicy': policy,
    './PushTokenStore': { readDevicePushToken: async () => '' },
    './PushPresenceModels': {}
  }, { canIUse: () => true });

  const INSTALLATION = 'b'.repeat(32);
  const CREDENTIAL = 'a'.repeat(64);
  let credential = CREDENTIAL;
  let failCredential = false;
  let failRequest = false;
  const requests = [];
  const service = new serviceModule.CloudPushService();
  service.isConfigured = () => true;
  service.notifyInstallCredential = async () => {
    if (failCredential) { failCredential = false; throw new Error('vault unavailable'); }
    return credential;
  };
  service.notifyInstallationId = async () => INSTALLATION;
  service.request = async (requestPath, method, auth, body) => {
    requests.push({ path: requestPath, method, auth, body: body.length > 0 ? JSON.parse(body) : null });
    if (failRequest) { failRequest = false; throw new Error('offline'); }
    return {};
  };
  const patch = body => ({
    path: '/v1/notify-devices/' + INSTALLATION, method: 'PATCH', auth: CREDENTIAL, body
  });

  const realNow = Date.now;
  let now = 1_000_000;
  Date.now = () => now;
  let wiringPassed = 0;
  async function wiringTest(name, run) {
    await run();
    wiringPassed++;
    console.log('PASS ' + name);
  }
  try {
    await wiringTest('CloudPushService stays quiet without an install credential or change', async () => {
      credential = '';
      await service.syncNotifyPresence(true, false);
      assert.equal(requests.length, 0, 'no install credential sends nothing');
      credential = CREDENTIAL;
      await service.syncNotifyPresence(false, false);
      assert.equal(requests.length, 0, 'initial background state is already synced');
    });

    await wiringTest('CloudPushService PATCHes foreground and local leases through NotifyPresencePolicy', async () => {
      await service.syncNotifyPresence(true, false);
      assert.equal(requests.length, 1);
      assert.deepEqual(requests[0], patch({ foregroundTtlSeconds: 299, localReadyTtlSeconds: 0 }));
      await service.syncNotifyPresence(true, true);
      assert.equal(requests.length, 1, 'foreground covers the local receiver without another patch');

      now += 269_001;
      await service.syncNotifyPresence(true, false);
      assert.equal(requests.length, 2, 'renewal inside the 30s margin emits another patch');
      assert.deepEqual(requests[1], patch({ foregroundTtlSeconds: 299, localReadyTtlSeconds: 0 }));

      await service.syncNotifyPresence(false, true);
      assert.equal(requests.length, 3);
      assert.deepEqual(requests[2], patch({ foregroundTtlSeconds: 0, localReadyTtlSeconds: 119 }));
      await service.syncNotifyPresence(false, true);
      assert.equal(requests.length, 3);
      await service.syncNotifyPresence(false, false);
      assert.equal(requests.length, 4);
      assert.deepEqual(requests[3], patch({ foregroundTtlSeconds: 0, localReadyTtlSeconds: 0 }));
    });

    await wiringTest('CloudPushService marks the policy unsynced after a failed PATCH and never rejects', async () => {
      await service.syncNotifyPresence(false, true);
      assert.equal(requests.length, 5);
      failRequest = true;
      await service.syncNotifyPresence(false, false);
      assert.equal(requests.length, 6, 'the failed clearing patch was attempted');
      await service.syncNotifyPresence(false, false);
      assert.equal(requests.length, 7, 'markUnsynced re-emits the clearing patch');
      assert.deepEqual(requests[6], patch({ foregroundTtlSeconds: 0, localReadyTtlSeconds: 0 }));
      await service.syncNotifyPresence(false, false);
      assert.equal(requests.length, 7);
    });

    await wiringTest('CloudPushService force and credential failures preserve retry semantics', async () => {
      await service.syncNotifyPresence(true, false);
      assert.equal(requests.length, 8);
      await service.syncNotifyPresence(true, false, true);
      assert.equal(requests.length, 9, 'force re-emits an unchanged foreground lease');
      assert.deepEqual(requests[8], patch({ foregroundTtlSeconds: 299, localReadyTtlSeconds: 0 }));

      now += 269_001;
      failCredential = true;
      await service.syncNotifyPresence(true, false);
      assert.equal(requests.length, 9, 'credential lookup failure sends nothing and does not reject');
      await service.syncNotifyPresence(true, false);
      assert.equal(requests.length, 10, 'the pending renewal is retried on the next call');
      assert.deepEqual(requests[9], patch({ foregroundTtlSeconds: 299, localReadyTtlSeconds: 0 }));
    });

    console.log('CloudPushService presence wiring: ' + wiringPassed + ' tests passed.');
  } finally {
    Date.now = realNow;
  }
}

wiringTests().then(() => {
  console.log('NotifyPresencePolicy: ' + passed + ' tests passed.');
}).catch(error => { console.error(error); process.exitCode = 1; });
