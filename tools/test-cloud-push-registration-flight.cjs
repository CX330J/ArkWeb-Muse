'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));

const root = path.resolve(__dirname, '..');
const read = file => fs.readFileSync(path.join(root, file), 'utf8');
function load(source, imports, globals = {}) {
  const exports = {};
  const compiled = ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
  } }).outputText;
  vm.runInNewContext(compiled, { exports, require: name => imports[name] || {}, ...globals });
  return exports;
}
function deferred() {
  let resolve;
  let reject;
  const promise = new Promise((yes, no) => { resolve = yes; reject = no; });
  return { promise, resolve, reject };
}
const turn = () => new Promise(resolve => setImmediate(resolve));

async function main() {
  const stored = { value: 'encrypted:fixture-old-token-abcdefghijklmnop', failWrite: false };
  const storage = new Map();
  let liveTokenReads = 0;
  const freshToken = 'fixture-fresh-token-abcdefghijklmnop';
  const core = { CoreServices: {
    init: async () => {},
    vault: {
      encryptString: async token => 'encrypted:' + token,
      decryptString: async value => value.slice('encrypted:'.length)
    },
    prefs: {
      putStringDurable: async (_key, value) => {
        if (stored.failWrite) throw Error('synthetic preference failure');
        stored.value = value;
      },
      getString: () => stored.value
    }
  } };
  const tokenStore = load(read('entry/src/main/ets/core/notifications/PushTokenStore.ets'), {
    '@kit.BasicServicesKit': { pasteboard: {} },
    '@kit.NotificationKit': { notificationManager: { isNotificationEnabled: async () => true } },
    '@kit.PushKit': { pushService: { getToken: async () => { liveTokenReads++; return freshToken; } } },
    '../CoreServices': core,
    './PushTokenPolicy': { maskPushToken: token => token.slice(-4) }
  }, { AppStorage: { setOrCreate: (key, value) => storage.set(key, value) } });

  stored.failWrite = true;
  await assert.rejects(tokenStore.saveDevicePushToken({}, freshToken), /synthetic preference failure/);
  await assert.rejects(tokenStore.readDevicePushToken(), /persistence failed/,
    'a failed current-generation write must not return the previous persisted token');
  stored.failWrite = false;

  const serviceImports = {
    '@kit.AbilityKit': {},
    '@kit.ArkTS': { util: { generateRandomUUID: () => 'fixture-uuid' } },
    '@kit.NetworkKit': { connection: {}, http: { RequestMethod: { GET: 'GET', PUT: 'PUT' } } },
    'libmihomo.so': {},
    '../../proxy/core/WebEgressGate': { WebEgressGate: {} },
    '@kit.NotificationKit': { notificationManager: { isNotificationEnabled: async () => true } },
    '@kit.PushKit': { pushCommon: {}, pushService: { getToken: async () => { liveTokenReads++; return freshToken; } } },
    '../CoreServices': core,
    '../constants/AppConfig': { CLOUD_SERVICES_ENABLED: true },
    './NotificationModels': { sanitizeNotificationTargetUrl: () => '' },
    './PushTokenStore': { readDevicePushToken: tokenStore.readDevicePushToken },
    './PushPresenceModels': {}
  };
  const serviceModule = load(read('entry/src/main/ets/core/notifications/CloudPushService.ets'), serviceImports,
    { canIUse: () => true });
  const service = new serviceModule.CloudPushService();
  service.isConfigured = () => true;
  service.notifyInstallCredential = async () => 'fixture-credential';
  let registeredToken = '';
  service.registerNotifyDevice = async (_credential, token) => { registeredToken = token; };
  await service.registerNotifyDeviceIfNeeded(true);
  assert.equal(registeredToken, freshToken, 'registration falls back to the live Push Kit token');
  assert.equal(liveTokenReads, 1);

  async function concurrentForceCase(firstRejects) {
    const instance = new serviceModule.CloudPushService();
    instance.isConfigured = () => true;
    const started = deferred();
    const release = deferred();
    const attempts = [];
    instance.registerNotifyDeviceIfNeeded = async force => {
      attempts.push(force);
      if (attempts.length === 1) {
        started.resolve();
        await release.promise;
        if (firstRejects) throw Error('synthetic first registration failure');
      }
    };
    const initial = instance.syncNotifyDevice(false);
    await started.promise;
    const forcedA = instance.syncNotifyDevice(true);
    const forcedB = instance.syncNotifyDevice(true);
    release.resolve();
    const initialResult = await Promise.allSettled([initial]);
    await Promise.all([forcedA, forcedB]);
    assert.deepEqual(attempts, [false, true], 'concurrent forced refreshes coalesce into one follow-up');
    assert.equal(initialResult[0].status, firstRejects ? 'rejected' : 'fulfilled');
  }
  await concurrentForceCase(false);
  await concurrentForceCase(true);

  console.log('PASS token-write failure fallback and coalesced forced registration after success or failure');
}

main().catch(error => { console.error(error); process.exitCode = 1; });
