'use strict';
// Wave A1 item 1: bounded default-network validation wait.
// Runs the real ArkTS NetworkWatcher against a deterministic OS boundary.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.env.ARKWEB_TYPESCRIPT ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

require.extensions['.ets'] = (module, filename) => {
  module._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};

const callbacks = {};
const timers = new Map();
let timerSeq = 0;
let now = 1000;
Date.now = () => now;
global.setTimeout = (callback, delay) => { timers.set(++timerSeq, { callback, delay, at: now + delay }); return timerSeq; };
global.clearTimeout = id => timers.delete(id);

const environment = { netId: 1, bearer: 1, ssid: 'fixture-wifi', networkCap: undefined };
const connection = {
  NetBearType: { BEARER_WIFI: 1, BEARER_CELLULAR: 2, BEARER_ETHERNET: 3 },
  NetCap: { NET_CAPABILITY_VALIDATED: 16, NET_CAPABILITY_CHECKING_CONNECTIVITY: 31 },
  getDefaultNetSync: () => ({ netId: environment.netId }),
  getNetCapabilitiesSync: () => ({ bearerTypes: [environment.bearer], networkCap: environment.networkCap }),
  createNetConnection: () => ({
    on(name, callback) { callbacks[name] = callback; },
    register(callback) { callback(null); },
    unregister(callback) { callback(null); }
  })
};
const log = { info() {}, debug() {}, warn() {}, error() {}, fatal() {} };
const kit = {
  '@kit.NetworkKit': { connection, http: { RequestMethod: { GET: 'GET' } } },
  '@kit.ConnectivityKit': { wifiManager: {
    getLinkedInfoSync: () => ({ ssid: environment.ssid }),
    on(name, callback) { callbacks[name] = callback; }, off() {}
  } },
  '@kit.PerformanceAnalysisKit': { hilog: log },
  '@kit.CoreFileKit': { fileIo: { OpenMode: {} } },
  '@kit.ArkTS': { util: { generateRandomUUID: () => 'fixture-random', TextEncoder, TextDecoder } }
};
const originalLoad = Module._load;
Module._load = function (name, parent, main) {
  return Object.prototype.hasOwnProperty.call(kit, name) ? kit[name] : originalLoad.call(this, name, parent, main);
};
const root = path.resolve(__dirname, '../entry/src/main/ets');
const { NetworkWatcher } = require(path.join(root, 'proxy/core/NetworkWatcher.ets'));

const settleMicrotasks = async () => { for (let i = 0; i < 16; i++) await Promise.resolve(); };
async function advance(ms) {
  const end = now + ms;
  for (let guard = 0; guard < 40; guard++) {
    const next = [...timers].filter(([, t]) => t.at <= end).sort((a, b) => a[1].at - b[1].at)[0];
    if (next === undefined) break;
    timers.delete(next[0]);
    now = next[1].at;
    next[1].callback();
    await settleMicrotasks();
  }
  now = end;
  await settleMicrotasks();
}

function resetWatcher(next) {
  NetworkWatcher.stop();
  timers.clear();
  Object.assign(environment, { netId: 1, bearer: 1, ssid: 'fixture-wifi', networkCap: undefined }, next || {});
  NetworkWatcher.start(() => {}, () => {});
}

(async () => {
  // 1. A brief settle is required when the live capability turns valid only now.
  resetWatcher({ netId: 2, bearer: 2, ssid: '', networkCap: undefined });
  await settleMicrotasks();
  environment.networkCap = [16];
  const settle = NetworkWatcher.waitForDefaultNetworkValidation(1200);
  let settleReady = false;
  const settled = settle.then(v => { settleReady = v; return v; });
  await settleMicrotasks();
  assert.equal(settleReady, false, 'a single valid frame is not instantly trusted (settle gate)');
  await advance(100);
  assert.equal(await settled, true, 'stays validated for the settle window then completes');
  assert.equal(timers.size, 0, 'completion clears its timer');
  console.log('PASS live-validated network completes after a brief settle window');

  // 1b. A network whose validation was already observed completes immediately.
  resetWatcher({ netId: 21, bearer: 2, ssid: '', networkCap: [16] });
  await settleMicrotasks();
  const immediate = await NetworkWatcher.waitForDefaultNetworkValidation(1200);
  assert.equal(immediate, true, 'already-settled validation answers immediately');
  console.log('PASS already-settled validation answers immediately');

  // 2. Event wake via netCapabilitiesChange.
  resetWatcher({ netId: 3, bearer: 2, ssid: '', networkCap: undefined });
  await settleMicrotasks();
  const eventWait = NetworkWatcher.waitForDefaultNetworkValidation(1200);
  let eventReady = false;
  const eventResult = eventWait.then(v => { eventReady = v; return v; });
  await settleMicrotasks();
  assert.equal(eventReady, false, 'unvalidated network is not ready');
  environment.networkCap = [16];
  callbacks.netCapabilitiesChange({ netHandle: { netId: 3 }, netCap: { bearerTypes: [2], networkCap: [16] } });
  await advance(150);
  assert.equal(await eventResult, true, 'netCapabilitiesChange wakes the waiter to validated');
  console.log('PASS netCapabilitiesChange wakes and completes the validation wait');

  // 3. netConnectionPropertiesChange also wakes (safe subscription present).
  resetWatcher({ netId: 4, bearer: 1, ssid: 'fixture-wifi', networkCap: undefined });
  await settleMicrotasks();
  assert.equal(typeof callbacks.netConnectionPropertiesChange, 'function',
    'netConnectionPropertiesChange is subscribed when available');
  const propWait = NetworkWatcher.waitForDefaultNetworkValidation(1200);
  const propResult = propWait.then(v => v);
  await settleMicrotasks();
  environment.networkCap = [16];
  callbacks.netConnectionPropertiesChange({ netHandle: { netId: 4 } });
  await advance(150);
  assert.equal(await propResult, true, 'netConnectionPropertiesChange wakes the waiter');
  console.log('PASS netConnectionPropertiesChange wakes the validation wait');

  // 4. CHECKING_CONNECTIVITY defeats VALIDATED.
  resetWatcher({ netId: 5, bearer: 2, ssid: '', networkCap: [16, 31] });
  await settleMicrotasks();
  assert.equal(NetworkWatcher.isDefaultNetworkValidated(), false,
    'VALIDATED with CHECKING_CONNECTIVITY is not accepted');
  const checking = NetworkWatcher.waitForDefaultNetworkValidation(300);
  await advance(300);
  assert.equal(await checking, false, 'checking network times out closed');
  console.log('PASS a checking-connectivity network never reports validated');

  // 5. Timeout returns false cleanly with no live timers.
  resetWatcher({ netId: 6, bearer: 2, ssid: '', networkCap: undefined });
  await settleMicrotasks();
  const timeoutWait = NetworkWatcher.waitForDefaultNetworkValidation(400);
  await advance(400);
  assert.equal(await timeoutWait, false, 'no validation -> bounded timeout false');
  assert.equal(timers.size, 0, 'timeout clears its own timer');
  console.log('PASS validation wait times out cleanly');

  // 6. shouldAbort short-circuits false.
  resetWatcher({ netId: 7, bearer: 2, ssid: '', networkCap: [16] });
  await settleMicrotasks();
  const aborted = NetworkWatcher.waitForDefaultNetworkValidation(1000, () => true);
  await settleMicrotasks();
  assert.equal(await aborted, false, 'shouldAbort returns false immediately');
  assert.equal(timers.size, 0);
  console.log('PASS shouldAbort cancels the wait without leaving timers');

  // 7. watcher stop cancels a pending wait.
  resetWatcher({ netId: 8, bearer: 2, ssid: '', networkCap: undefined });
  await settleMicrotasks();
  const stopped = NetworkWatcher.waitForDefaultNetworkValidation(1500);
  await settleMicrotasks();
  NetworkWatcher.stop();
  assert.equal(await stopped, false, 'watcher stop resolves pending wait false');
  assert.equal(timers.size, 0, 'stop leaves no readiness timers behind');
  console.log('PASS watcher stop cancels the validation wait');

  console.log('PASS Wave A1 network validation contract');
})().catch(error => {
  console.error(error.stack || error);
  process.exitCode = 1;
}).finally(() => { NetworkWatcher.stop(); });
