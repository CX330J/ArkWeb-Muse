'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));

const root = path.resolve(__dirname, '..');
const read = file => fs.readFileSync(path.join(root, file), 'utf8');
const moduleText = read('entry/src/main/module.json5');

assert.match(moduleText, /"scheme": "musearkweb",\s*"host": "thread"/);
assert.match(moduleText, /"scheme": "musearkweb",\s*"host": "main"/);
assert.doesNotMatch(moduleText, /"host": "thread"[\s\S]*?"pathStartWith"/);
assert.doesNotMatch(moduleText, /"host": "push"[\s\S]*?"pathStartWith"/);
assert.doesNotMatch(moduleText, /"host": "conversation"[\s\S]*?"pathStartWith"/);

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

async function testNotificationSync() {
  const preferences = new Map([
    ['cloud_push_notify_install_credential', 'encrypted:' + 'a'.repeat(64)],
    ['cloud_push_installation', 'b'.repeat(32)]
  ]);
  let generatedId = 0;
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
  const source = read('entry/src/main/ets/core/notifications/CloudPushService.ets')
    .replace('class CloudPushHttpError', 'export class CloudPushHttpError');
  const serviceModule = load(source, {
    '@kit.AbilityKit': {},
    '@kit.ArkTS': { util: { generateRandomUUID: () => {
      generatedId++;
      return (generatedId.toString(16).padStart(8, '0') + 'c'.repeat(24));
    } } },
    '@kit.NetworkKit': { connection: {}, http: { RequestMethod: { GET: 'GET', POST: 'POST', PUT: 'PUT' } } },
    'libmihomo.so': {},
    '../../proxy/core/WebEgressGate': { WebEgressGate: {} },
    '@kit.NotificationKit': { notificationManager: { isNotificationEnabled: async () => true } },
    '@kit.PushKit': { pushCommon: {}, pushService: { getToken: async () => 'fixture-token-abcdefghijklmnop' } },
    '../CoreServices': core,
    '../constants/AppConfig': { CLOUD_SERVICES_ENABLED: true },
    './NotificationModels': { sanitizeNotificationTargetUrl: () => '' },
    './PushTokenStore': { readDevicePushToken: async () => 'fixture-token-abcdefghijklmnop' },
    './PushPresenceModels': {}
  }, { canIUse: () => true });

  const service = new serviceModule.CloudPushService();
  service.isConfigured = () => true;
  assert.equal(service.hasSavedSystemBinding(), true,
    'an MCP notify credential enables the existing cold-start push configuration check');

  const statusStarted = deferred();
  const statusReply = deferred();
  let statusRequests = 0;
  service.request = async () => {
    statusRequests++;
    statusStarted.resolve();
    return await statusReply.promise;
  };
  const queuedWork = deferred();
  service.pending = queuedWork.promise;
  const firstStatus = service.refreshNotifyStatus();
  const secondStatus = service.refreshNotifyStatus();
  await statusStarted.promise;
  assert.equal(statusRequests, 1, 'concurrent status reads share one request');
  service.notifyStateGeneration++;
  service.cacheNotifyStatus({ registered: true, paired: true, enabled: true,
    showBody: true, lastNotificationAt: 7 });
  statusReply.resolve({ registered: true, paired: false, enabled: true, showBody: true });
  const statuses = await Promise.all([firstStatus, secondStatus]);
  assert.equal(statuses[0].paired, true, 'an older in-flight GET cannot overwrite fresh binding state');
  assert.equal(statuses[1].paired, true);
  queuedWork.resolve();

  const staleStatus = new serviceModule.CloudPushService();
  staleStatus.isConfigured = () => true;
  staleStatus.notifyRegisterFlight = new Promise(() => {});
  staleStatus.request = async () => { throw new serviceModule.CloudPushHttpError(404); };
  await staleStatus.refreshNotifyStatus();
  assert.equal(preferences.get('cloud_push_notify_install_credential'), 'encrypted:' + 'a'.repeat(64),
    'a stale 404 does not erase credentials while a re-registration is active');

  const staleReset = new serviceModule.CloudPushService();
  staleReset.isConfigured = () => true;
  staleReset.request = async () => { throw new serviceModule.CloudPushHttpError(404); };
  const priorNotifyInstallation = preferences.get('cloud_push_notify_installation');
  await staleReset.refreshNotifyStatus();
  assert.notEqual(preferences.get('cloud_push_notify_installation'), priorNotifyInstallation,
    'a confirmed stale device registration rotates only the notify installation id');
  assert.match(preferences.get('cloud_push_notify_install_credential'), /^encrypted:[0-9a-f]{64}$/,
    'stale registration recovery retains a durable marker for proactive foreground sync');

  let registrations = 0;
  service.lastNotifyToken = 'fixture-token-abcdefghijklmnop';
  service.lastNotifySyncAt = Date.now() - 10000;
  service.registerNotifyDevice = async () => { registrations++; };
  await service.registerNotifyDeviceIfNeeded(true);
  assert.equal(registrations, 0, 'a repeated foreground force sync is skipped inside the 60-second window');
  service.lastNotifySyncAt = Date.now() - 61000;
  await service.registerNotifyDeviceIfNeeded(true);
  assert.equal(registrations, 1, 'a forced sync is retried when its short dedupe window expires');

  const recovery = new serviceModule.CloudPushService();
  recovery.isConfigured = () => true;
  const originalInstallation = 'd'.repeat(32);
  preferences.set('cloud_push_installation', originalInstallation);
  preferences.set('cloud_push_notify_install_credential', 'encrypted:' + 'e'.repeat(64));
  let recoveryAttempts = 0;
  let recoveredInstallation = '';
  recovery.registerNotifyDevice = async () => {
    recoveryAttempts++;
    if (recoveryAttempts === 1) { throw new serviceModule.CloudPushHttpError(401); }
    recoveredInstallation = await recovery.notifyInstallationId();
  };
  await recovery.registerNotifyDeviceIfNeeded(true);
  assert.equal(recoveryAttempts, 2, '401 rotates credentials and retries registration once');
  assert.notEqual(recoveredInstallation, originalInstallation, '401 recovery rotates the stale installation id');
  assert.equal(preferences.get('cloud_push_installation'), originalInstallation,
    'notify recovery does not rotate the legacy push installation id');
  assert.equal(preferences.get('cloud_push_notify_installation'), recoveredInstallation,
    'notify uses a dedicated installation id after recovery');
  assert.match(preferences.get('cloud_push_notify_install_credential'), /^encrypted:[0-9a-f]{64}$/);

  let badDecryptions = 0;
  core.CoreServices.vault.decryptString = async () => {
    badDecryptions++;
    throw new Error('fixture decrypt failure');
  };
  const invalidCredential = await recovery.notifyInstallCredential(false);
  assert.match(invalidCredential, /^[0-9a-f]{64}$/, 'a corrupt stored credential is replaced');
  assert.equal(badDecryptions, 1);
  assert.match(preferences.get('cloud_push_notify_install_credential'), /^encrypted:[0-9a-f]{64}$/,
    'a corrupt credential marker is replaced instead of leaving a stale binding');
}

testNotificationSync().then(() => {
  console.log('PASS deep-link matching, proactive notify setup, status races, sync dedupe and stale registration recovery');
}).catch(error => {
  console.error(error);
  process.exitCode = 1;
});
