'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));

const root = path.resolve(__dirname, '..');
const servicePath = 'entry/src/main/ets/core/notifications/CloudPushService.ets';
const read = file => fs.readFileSync(path.join(root, file), 'utf8');

function load(source, imports, globals = {}) {
  const exports = {};
  const compiled = ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
  } }).outputText;
  vm.runInNewContext(compiled, { exports, require: name => imports[name] || {}, ...globals });
  return exports;
}

function fixture(options = {}) {
  const preferences = new Map([
    ['cloud_push_notify_install_credential', 'encrypted:' + 'a'.repeat(64)],
    ['cloud_push_notify_installation', 'b'.repeat(32)]
  ]);
  let generatedId = 0;
  const calls = [];
  const liveToken = options.liveToken || 'live-token-abcdefghijklmnopqrst';
  const storedToken = options.storedToken || 'stored-token-abcdefghijklmnopqr';
  const core = { CoreServices: {
    prefs: {
      getString: (key, fallback = '') => preferences.has(key) ? preferences.get(key) : fallback,
      putStringDurable: async (key, value) => { preferences.set(key, value); }
    },
    vault: {
      decryptString: async value => value.slice('encrypted:'.length),
      encryptString: async value => 'encrypted:' + value
    },
    logger: { warn() {} }
  } };
  const source = read(servicePath).replace('class CloudPushHttpError', 'export class CloudPushHttpError');
  const module = load(source, {
    '@kit.AbilityKit': {},
    '@kit.ArkTS': { util: { generateRandomUUID: () => {
      generatedId++;
      return generatedId.toString(16).padStart(8, '0') + 'c'.repeat(24);
    } } },
    '@kit.NetworkKit': { connection: {}, http: { RequestMethod: { GET: 'GET', POST: 'POST', PUT: 'PUT' } } },
    'libmihomo.so': {},
    '../../proxy/core/WebEgressGate': { WebEgressGate: {} },
    '@kit.NotificationKit': { notificationManager: { isNotificationEnabled: async () => true } },
    '@kit.PushKit': { pushCommon: {}, pushService: { getToken: async () => liveToken } },
    '../CoreServices': core,
    '../constants/AppConfig': { CLOUD_SERVICES_ENABLED: true },
    './NotificationModels': { sanitizeNotificationTargetUrl: () => '' },
    './PushTokenStore': { readDevicePushToken: async () => storedToken },
    './PushPresenceModels': {}
  }, { canIUse: () => true });
  const service = new module.CloudPushService();
  service.isConfigured = () => true;
  return { module, service, calls, preferences, core };
}

async function testSingleRoundTripUsesLiveToken() {
  const { service, calls } = fixture();
  let syncCalls = 0;
  service.syncNotifyDevice = async () => { syncCalls++; };
  service.request = async (requestPath, method, credential, body) => {
    calls.push({ requestPath, method, credential, body });
    return { code: 'ABCD-EFGH', expiresAt: Date.now() / 1000 + 600 };
  };

  const pairing = await service.createNotifyPairing({});
  assert.equal(syncCalls, 0, 'pairing does not serialize through a registration PUT first');
  assert.equal(calls.length, 1, 'pairing uses one gateway request on the optimized worker');
  assert.equal(calls[0].requestPath, '/v1/pairings');
  assert.equal(calls[0].method, 'POST');
  assert.equal(JSON.parse(calls[0].body).pushToken, 'live-token-abcdefghijklmnopqrst');
  assert.equal(pairing.code, 'ABCD-EFGH');
}

async function testOlderWorkerFallsBackAfterUnauthorizedPairing() {
  const { service, module, calls } = fixture();
  let pairingAttempts = 0;
  let registrationCalls = 0;
  service.request = async (requestPath, method, credential, body) => {
    calls.push({ requestPath, method, credential, body });
    pairingAttempts++;
    if (pairingAttempts === 1) {
      throw new module.CloudPushHttpError(401, 'invalid_credential');
    }
    return { code: 'JKLM-NPQR', expiresAt: Date.now() / 1000 + 600 };
  };
  service.registerNotifyDevice = async (credential, token) => {
    registrationCalls++;
    assert.equal(token, 'live-token-abcdefghijklmnopqrst');
    assert.equal(credential, 'a'.repeat(64));
  };

  await service.createNotifyPairing({});
  assert.equal(registrationCalls, 1, 'legacy workers receive the registration fallback only after 401');
  assert.equal(calls.length, 2);
  assert.equal(JSON.parse(calls[1].body).pushToken, 'live-token-abcdefghijklmnopqrst');
}

async function testStatusTokenInvalidForcesRecovery() {
  const { service } = fixture();
  const recoveryCalls = [];
  service.request = async () => ({
    registered: true, paired: true, enabled: true, showBody: true,
    tokenValid: false, lastFailureCode: '80300007'
  });
  service.syncNotifyDevice = async force => {
    recoveryCalls.push(force);
    service.cacheNotifyStatus({ registered: true, paired: true, enabled: true,
      showBody: true, lastNotificationAt: 9 });
  };

  const status = await service.refreshNotifyStatus();
  assert.deepEqual(recoveryCalls, [true], 'an invalid status token triggers a forced token PUT');
  assert.equal(status.paired, true);
}

async function test410TokenInvalidForcesRecovery() {
  const { service, module } = fixture();
  const recoveryCalls = [];
  service.request = async () => { throw new module.CloudPushHttpError(410, 'device_token_invalid'); };
  service.syncNotifyDevice = async force => {
    recoveryCalls.push(force);
    service.cacheNotifyStatus({ registered: true, paired: true, enabled: true,
      showBody: true, lastNotificationAt: 10 });
  };

  const status = await service.refreshNotifyStatus();
  assert.deepEqual(recoveryCalls, [true], 'HTTP 410 device_token_invalid triggers a forced token PUT');
  assert.equal(status.paired, true);
}

async function main() {
  await testSingleRoundTripUsesLiveToken();
  await testOlderWorkerFallsBackAfterUnauthorizedPairing();
  await testStatusTokenInvalidForcesRecovery();
  await test410TokenInvalidForcesRecovery();
  const source = read(servicePath);
  assert.match(source, /connectTimeout: 2500/);
  assert.match(source, /readTimeout: 5000/);
  assert.match(source, /reuseConnections: false/);
  assert.doesNotMatch(source, /throw new CloudPushHttpError\(result\.responseCode, result\.result/);
  console.log('PASS Muse cloud push single-roundtrip, legacy fallback, 410 recovery, and safe timeout/error checks');
}

main().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
