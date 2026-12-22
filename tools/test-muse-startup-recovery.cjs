'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.argv[2] || path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));

require.extensions['.ets'] = (loadedModule, filename) => {
  const sourceText = fs.readFileSync(filename, 'utf8').replace(/^import lazy\s+/gm, 'import ');
  loadedModule._compile(ts.transpileModule(sourceText, { compilerOptions: {
    target: ts.ScriptTarget.ES2021,
    module: ts.ModuleKind.CommonJS
  } }).outputText, filename);
};

const root = path.resolve(__dirname, '../entry/src/main/ets');
const capsulePath = path.join(root, 'core/backup/CapsuleBackupService.ets');
let restoreBytes = Buffer.from('{', 'utf8');
let renameFails = false;
let unlinkFails = false;
let statFails = false;
const fileActions = [];
const warningLogs = [];
const fileIo = {
  OpenMode: { READ_ONLY: 0, WRITE_ONLY: 1, TRUNC: 2, CREATE: 4 },
  access: async () => true,
  stat: async () => {
    if (statFails) throw new Error('transient stat failure');
    return { size: restoreBytes.length };
  },
  open: async () => ({ fd: 7 }),
  read: async (fd, target, options) => {
    const count = Math.min(options.length, restoreBytes.length);
    new Uint8Array(target).set(restoreBytes.subarray(0, count));
    return count;
  },
  close: async () => {},
  rename: async (from, to) => {
    fileActions.push(['rename', from, to]);
    if (renameFails) throw new Error('rename unavailable');
  },
  unlink: async filePath => {
    fileActions.push(['unlink', filePath]);
    if (unlinkFails) throw new Error('unlink unavailable');
  }
};
const capsuleMocks = {
  '@kit.AbilityKit': { common: {}, bundleManager: {}, Want: class {} },
  '@kit.ArkData': { preferences: {} },
  '@kit.ArkTS': { util: { TextDecoder: { create: (encoding, options) => ({
    decodeToString: bytes => new TextDecoder(encoding, options).decode(bytes)
  }) } } },
  '@kit.CryptoArchitectureKit': { cryptoFramework: {} },
  '@kit.CoreFileKit': { fileIo, picker: {} },
  '../CoreServices': { CoreServices: { logger: {
    warn: (...args) => warningLogs.push(args), info() {}, error() {}
  } } },
  '../security/HuksVault': { HUKS_PAYLOAD_PREFIX: '' },
  '../storage/PreferencesStore': { PREFS_FILE_NAME: '' },
  '../../contracts/ProxyContracts': {},
  '../../proxy/core/ProxySettings': {
    DEFAULT_AUTO_GAIN_MS: 0, KEY_AUTO_SCHEDULE: '', readAutoSchedule() { return null; },
    resolveListenerPorts() { return { mixedPort: 0, controllerPort: 0 }; }
  },
  '../../proxy/subscription/Subscriptions': {
    KEY_ACTIVE_ID: '', KEY_REGISTRY: '', SUB_DIR: '', redactUrlSecrets: value => value
  },
  './CapsuleBackupCodec': {
    CAPSULE_FIELDS: [], CAPSULE_FORMAT: '', CAPSULE_VERSION: 1, LEGACY_PLAINTEXT_CAPSULE_VERSION: 0,
    ENCRYPTED_CAPSULE_VERSION: 2, CAPSULE_EXTENSION: '.capsule', CHAIN_SETTING: '',
    MAX_CAPSULE_BYTES: 64 * 1024 * 1024, isCapsuleSubscriptionId: () => false,
    invalidCapsule: () => null, readCapsuleSnapshot: () => { throw new Error('unexpected snapshot read'); },
    capsuleTextByteLength: value => Buffer.byteLength(value)
  },
  './CapsuleAppPolicy': { capsuleApp: () => '' },
  './PortableCapsule': { PORTABLE_VERSION: 1, openPortableCapsule() {}, sealPortableCapsule() {},
    validCapsulePassword: () => false },
  './PortableAccounts': { decodePortableAccounts() {} },
  './CapsuleMergePolicy': { planCapsuleMerge() {} }
};

function requireWithMocks(targetPath, mocks) {
  const resolvedPath = path.resolve(targetPath);
  const originalLoad = Module._load;
  delete require.cache[resolvedPath];
  Module._load = function (request, parent, isMain) {
    if (parent && path.resolve(parent.filename) === resolvedPath && Object.prototype.hasOwnProperty.call(mocks, request)) {
      return mocks[request];
    }
    return originalLoad.call(this, request, parent, isMain);
  };
  try {
    return require(resolvedPath);
  } finally {
    Module._load = originalLoad;
    delete require.cache[resolvedPath];
  }
}

const capsuleService = requireWithMocks(capsulePath, capsuleMocks);
let checks = 0;
async function test(name, run) {
  await run();
  checks++;
  console.log('PASS ' + name);
}

async function testCapsuleRecovery() {
  assert.equal(capsuleService.parsePendingRestoreText('{'), null,
    'invalid JSON is classified as an invalid pending restore');
  await test('corrupt JSON restore is quarantined and startup continues', async () => {
    restoreBytes = Buffer.from('{', 'utf8');
    fileActions.length = 0;
    await capsuleService.applyPendingCapsuleRestore({ filesDir: 'sandbox' });
    assert.deepEqual(fileActions, [['rename', 'sandbox/arkweb-capsule-restore-v1.json',
      'sandbox/arkweb-capsule-restore-v1.json.rejected']]);
  });
  await test('invalid UTF-8 restore is quarantined and startup continues', async () => {
    restoreBytes = Buffer.from([0xc3, 0x28]);
    fileActions.length = 0;
    await capsuleService.applyPendingCapsuleRestore({ filesDir: 'sandbox' });
    assert.equal(fileActions[0][0], 'rename');
    assert.match(fileActions[0][2], /\.rejected$/);
  });
  await test('failed quarantine rename falls back to deleting the original journal', async () => {
    restoreBytes = Buffer.from('{', 'utf8');
    fileActions.length = 0;
    renameFails = true;
    await capsuleService.applyPendingCapsuleRestore({ filesDir: 'sandbox' });
    assert.equal(fileActions[1][0], 'unlink');
    renameFails = false;
  });
  await test('failed quarantine and delete are logged without blocking startup', async () => {
    restoreBytes = Buffer.from('{', 'utf8');
    fileActions.length = 0;
    renameFails = true;
    unlinkFails = true;
    const warningsBefore = warningLogs.length;
    await capsuleService.applyPendingCapsuleRestore({ filesDir: 'sandbox' });
    assert.ok(warningLogs.length > warningsBefore);
    renameFails = false;
    unlinkFails = false;
  });
  await test('transient restore I/O failure remains visible instead of being mislabeled corrupt', async () => {
    statFails = true;
    await assert.rejects(capsuleService.applyPendingCapsuleRestore({ filesDir: 'sandbox' }));
    statFails = false;
  });
}

async function testLoadContentRecovery() {
  let terminateCalls = 0;
  class FakeUIAbility {
    constructor() {
      this.context = { terminateSelf: () => {
        terminateCalls++;
        return Promise.resolve();
      } };
    }
  }
  const entryMocks = {
    '@kit.AbilityKit': { UIAbility: FakeUIAbility, AbilityConstant: {}, ConfigurationConstant: {}, Want: class {} },
    '@kit.ArkUI': { display: {}, KeyboardAvoidMode: {}, window: {} },
    '@kit.BasicServicesKit': { BusinessError: class {}, deviceInfo: {}, emitter: { on() {}, off() {} } },
    '@kit.LocalizationKit': { i18n: {} },
    '@kit.PushKit': { pushService: { on() {}, off() {} } },
    '@kit.BackgroundTasksKit': { backgroundTaskManager: {} },
    '../core/notifications/PushTokenStore': {
      initializeDevicePushToken() {}, releaseDevicePushTokenContext() {}, saveDevicePushToken() {}
    },
    '../core/notifications/PushTokenPolicy': {
      PushTokenFrameCallback: class {}, shouldStartPushTokenRequest: () => false
    },
    '../core/CoreServices': { CoreServices: {} },
    '../app/AppCoordinator': { AppCoordinator: {} },
    '../core/logging/SafeLogger': { appLogger: {
      info() {}, warn() {}, error() {}, errorObject() {}
    } },
    '../core/constants/AppConfig': { extractStrictMuseHttpsUrl: () => '' },
    '../core/notifications/CloudPushService': { getCloudPushDeliveryId: () => '' },
    '../core/constants/StorageKeys': new Proxy({}, { get: (target, property) => String(property) }),
    '../core/notifications/NotificationModels': {
      APP_FOREGROUND_KEY: '', MAX_NOTIFICATION_ROUTE_FIELD_LENGTH: 0, serializeNotificationRoute: () => ''
    }
  };
  const entryAbilityModulePath = path.join(root, 'entryability/EntryAbility.ets');
  const EntryAbility = requireWithMocks(entryAbilityModulePath, entryMocks).default;
  const savedSetTimeout = global.setTimeout;
  const savedClearTimeout = global.clearTimeout;
  const timerJobs = new Map();
  let nextTimerId = 1;
  global.setTimeout = (handler, delay) => {
    const timerId = nextTimerId++;
    timerJobs.set(timerId, { handler, delay });
    return timerId;
  };
  global.clearTimeout = timerId => timerJobs.delete(timerId);
  function fireTimer(expectedDelay) {
    const next = timerJobs.entries().next().value;
    assert.ok(next, 'expected a scheduled retry');
    const [timerId, job] = next;
    timerJobs.delete(timerId);
    assert.equal(job.delay, expectedDelay);
    job.handler();
  }
  try {
    await test('loadContent retries at 100 ms and 400 ms, then terminates the failed ability', async () => {
      const ability = new EntryAbility();
      const callbacks = [];
      let loadCalls = 0;
      const stage = {
        getMainWindowSync: () => null,
        loadContent: (page, callback) => { loadCalls++; callbacks.push(callback); }
      };
      ability.onWindowStageCreate(stage);
      callbacks[0]({ code: 1 });
      fireTimer(100);
      callbacks[1]({ code: 1 });
      fireTimer(400);
      callbacks[2]({ code: 1 });
      assert.equal(loadCalls, 3);
      assert.equal(terminateCalls, 1);
      assert.equal(timerJobs.size, 0);
    });
    await test('successful retry stops the schedule without terminating the ability', async () => {
      const ability = new EntryAbility();
      const callbacks = [];
      const stage = {
        getMainWindowSync: () => null,
        loadContent: (page, callback) => callbacks.push(callback)
      };
      ability.onWindowStageCreate(stage);
      callbacks[0]({ code: 1 });
      fireTimer(100);
      callbacks[1](null);
      assert.equal(timerJobs.size, 0);
      assert.equal(terminateCalls, 1);
    });
  } finally {
    global.setTimeout = savedSetTimeout;
    global.clearTimeout = savedClearTimeout;
  }
}

(async () => {
  await testCapsuleRecovery();
  await testLoadContentRecovery();
  console.log('Passed ' + checks + ' Muse startup recovery checks.');
})().catch(error => {
  console.error(error.stack);
  process.exitCode = 1;
});
