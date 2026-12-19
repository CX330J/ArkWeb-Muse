const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

require.extensions['.ets'] = (module, filename) => {
  module._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};

const callbacks = {};
const timers = new Map();
let timerId = 0;
let environment = { netId: 1, bearer: 1, ssid: 'fixture-wifi' };
const connection = {
  NetBearType: { BEARER_WIFI: 1, BEARER_CELLULAR: 2, BEARER_ETHERNET: 3 },
  getDefaultNetSync: () => ({ netId: environment.netId }),
  getNetCapabilitiesSync: () => ({ bearerTypes: [environment.bearer] }),
  createNetConnection: () => ({
    on(name, callback) { callbacks[name] = callback; },
    register(callback) { callback(null); },
    unregister(callback) { callback(null); }
  })
};
const log = { info() {}, debug() {}, warn() {}, error() {}, fatal() {} };
const kit = {
  '@kit.NetworkKit': { connection },
  '@kit.ConnectivityKit': { wifiManager: {
    getLinkedInfoSync: () => ({ ssid: environment.ssid }),
    on(name, callback) { callbacks[name] = callback; },
    off() {}
  } },
  '@kit.PerformanceAnalysisKit': { hilog: log }
};
const originalLoad = Module._load;
Module._load = function (name, parent, main) {
  return Object.hasOwn(kit, name) ? kit[name] : originalLoad.call(this, name, parent, main);
};
const root = path.resolve(__dirname, '../entry/src/main/ets');
const { NetworkWatcher } = require(path.join(root, 'proxy/core/NetworkWatcher.ets'));
Date.now = () => 100000;

global.setTimeout = (callback, delay) => {
  const id = ++timerId;
  timers.set(id, { callback, delay });
  return id;
};
global.clearTimeout = id => timers.delete(id);

function reset() {
  NetworkWatcher.stop();
  timers.clear();
  for (const name of Object.keys(callbacks)) delete callbacks[name];
  environment = { netId: 1, bearer: 1, ssid: 'fixture-wifi' };
}

function fireDelay(delay) {
  const entry = [...timers.entries()].find(([, timer]) => timer.delay === delay);
  assert.ok(entry, 'expected a timer at ' + delay + ' ms');
  timers.delete(entry[0]);
  entry[1].callback();
}

function pendingDelays() {
  return [...timers.values()].map(timer => timer.delay).sort((a, b) => a - b);
}

function test(name, body) {
  reset();
  body();
  console.log('PASS ' + name);
}

test('lost -> capability-confirmed cellular preempts offline grace after synchronous barrier', () => {
  const events = [];
  NetworkWatcher.start(env => events.push('online:' + env.transport), () => events.push('barrier'));

  environment = { netId: 0, bearer: 2, ssid: '' };
  callbacks.netLost({ netId: 1 });
  assert.deepEqual(events, ['barrier']);
  assert.deepEqual(pendingDelays(), [1200]);

  // netAvailable arrives while the default handle is still unusable; the
  // capability callback is the first proof of the replacement bearer.
  callbacks.netAvailable({ netId: 2 });
  assert.deepEqual(pendingDelays(), [1200]);
  environment = { netId: 2, bearer: 2, ssid: '' };
  callbacks.netCapabilitiesChange({});
  assert.deepEqual(events, ['barrier', 'online:cellular']);
  assert.deepEqual(pendingDelays(), []);
});

test('lost with no replacement keeps the full offline grace', () => {
  const events = [];
  NetworkWatcher.start(env => events.push(env.online ? 'online' : 'offline'), () => events.push('barrier'));
  environment = { netId: 0, bearer: 2, ssid: '' };
  callbacks.netLost({ netId: 1 });
  assert.deepEqual(events, ['barrier']);
  assert.deepEqual(pendingDelays(), [1200]);
  fireDelay(1200);
  assert.deepEqual(events, ['barrier', 'offline']);
});

test('same-bearer capability noise stays on the 80 ms debounce', () => {
  const events = [];
  NetworkWatcher.start(env => events.push(env.networkKey), () => events.push('barrier'));
  callbacks.netCapabilitiesChange({});
  assert.deepEqual(events, []);
  assert.ok(pendingDelays().includes(80));
  fireDelay(80);
  assert.deepEqual(events, []);
});

test('unknown Wi-Fi identity cannot prematurely confirm direct mode', () => {
  const events = [];
  NetworkWatcher.start(env => events.push(env.networkKey), () => events.push('barrier'));
  environment = { netId: 0, bearer: 2, ssid: '' };
  callbacks.netLost({ netId: 1 });
  environment = { netId: 3, bearer: 1, ssid: '' };
  callbacks.netCapabilitiesChange({});
  assert.deepEqual(events, ['barrier']);
  assert.deepEqual(pendingDelays(), [80]);
  fireDelay(80);
  assert.equal(events.length, 1);
  assert.ok(pendingDelays().includes(80));
  environment.ssid = 'settled-wifi';
  fireDelay(80);
  assert.deepEqual(events, ['barrier', 'wifi:settled-wifi'],
    'the changed handle plus a readable new SSID confirms the new identity');
  assert.equal(pendingDelays().length, 0);
});

reset();
console.log('ALL PASS 4');
