// Wave 2 regression tests:
// 1) A late shutdown from a disposed ProxyManager must not unlink the
//    mihomo_active.yaml written by its replacement instance.
// 2) A Wi-Fi <-> cellular handoff must immediately destroy an in-flight
//    SubscriptionLoader HTTP request instead of waiting out its 20 s timeout.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const realSetTimeout = global.setTimeout;
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
require.extensions['.ets'] = (module, filename) => {
  module._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};

global.AppStorage = {
  get: key => key === 'muse_advanced_security_udp_disabled' ? true : undefined,
  setOrCreate() {}
};
const log = { info() {}, debug() {}, warn() {}, error() {}, fatal() {} };
const native = {
  webEgressPort: () => 31999,
  webEgressBlock: () => {},
  webEgressRoute: (port) => port >= 0 && port <= 65535
};
const kit = {
  '@kit.ArkWeb': {
    webview: {
      ProxyConfig: class {
        clearImplicitRules() { this.implicitCleared = true; }
        insertProxyRule(rule) { this.rule = rule; }
      },
      ProxyController: {
        applyProxyOverride(config, callback) { callback(); }
      }
    }
  },
  '@kit.NetworkKit': {
    connection: {
      NetBearType: { BEARER_WIFI: 1, BEARER_CELLULAR: 2, BEARER_ETHERNET: 3 },
      getDefaultNetSync: () => ({ netId: 1 }),
      getNetCapabilitiesSync: () => ({ bearerTypes: [1] }),
      createNetConnection: () => ({
        on() {}, register(callback) { callback(null); }, unregister(callback) { callback(null); }
      })
    },
    http: {
      RequestMethod: { GET: 'GET' },
      HttpDataType: { STRING: 'STRING' }
    }
  },
  '@kit.ConnectivityKit': {
    wifiManager: {
      getLinkedInfoSync: () => ({ ssid: 'fixture-wifi' }),
      on() {}, off() {}
    }
  },
  '@kit.PerformanceAnalysisKit': { hilog: log },
  '@kit.CoreFileKit': { fileIo: { OpenMode: {} } },
  '@kit.ArkTS': {
    util: { generateRandomUUID: () => 'fixture-random', TextEncoder, TextDecoder }
  },
  'libmihomo.so': { default: native }
};
const originalLoad = Module._load;
Module._load = function (name, parent, main) {
  return Object.hasOwn(kit, name) ? kit[name] : originalLoad.call(this, name, parent, main);
};

const root = path.resolve(__dirname, '../entry/src/main/ets');
const files = new Map();
const fds = new Map();
let nextFd = 1;
const fileIo = kit['@kit.CoreFileKit'].fileIo;
fileIo.OpenMode = { CREATE: 1, READ_WRITE: 2, TRUNC: 4 };
fileIo.readText = async (p) => {
  if (!files.has(p)) { throw new Error('ENOENT'); }
  return files.get(p);
};
fileIo.unlink = async (p) => {
  if (!files.delete(p)) { throw new Error('ENOENT'); }
};
fileIo.rename = async (source, destination) => {
  if (!files.has(source)) { throw new Error('ENOENT'); }
  files.set(destination, files.get(source));
  files.delete(source);
};
fileIo.open = async (p) => {
  const fd = nextFd++;
  fds.set(fd, p);
  files.set(p, '');
  return { fd, path: p };
};
fileIo.write = async (fd, content) => {
  files.set(fds.get(fd), content);
  return content.length;
};
fileIo.fsync = async () => {};
fileIo.close = async (file) => { fds.delete(file.fd); };

const httpRequests = [];
const http = kit['@kit.NetworkKit'].http;
http.createHttp = () => {
  const record = {
    destroyed: 0,
    started: false,
    url: '',
    options: null,
    resolveResponse: null,
    request(url, options) {
      record.started = true;
      record.url = url;
      record.options = options;
      return new Promise((resolve) => { record.resolveResponse = resolve; });
    },
    destroy() { record.destroyed++; }
  };
  httpRequests.push(record);
  return record;
};

const { WebEgressGate } = require(path.join(root, 'proxy/core/WebEgressGate.ets'));
const { ProxyManagerImpl, writeActiveConfigFileAtomically, removeActiveConfigFile } =
  require(path.join(root, 'proxy/core/ProxyManager.ets'));
const { MihomoCore } = require(path.join(root, 'proxy/core/MihomoCore.ets'));
const { SubscriptionLoader, cancelActiveSubscriptionRequests } =
  require(path.join(root, 'proxy/subscription/SubscriptionLoader.ets'));

const validYaml = [
  'proxies:',
  '  - name: Fixture',
  '    type: ss',
  '    server: fixture-node.net',
  '    port: 443',
  '    cipher: aes-128-gcm',
  '    password: fixture-secret',
  'proxy-groups:',
  '  - name: PROXY',
  '    type: select',
  '    proxies:',
  '      - Fixture',
  ''
].join('\n');
native.normalizeSubscriptionAsync = async (payload) => {
  const input = JSON.parse(payload);
  if (!input || typeof input.body !== 'string' || input.body.length === 0) {
    return JSON.stringify({ ok: false, error: 'empty body', yaml: '', providers: [] });
  }
  return JSON.stringify({ ok: true, yaml: validYaml, providers: [] });
};

const activePath = '/fixture-files/mihomo_active.yaml';
const realImmediate = () => new Promise((resolve) => setImmediate(resolve));
const withRealTimeout = (promise, ms, label) => Promise.race([
  promise.then((value) => ({ done: true, value }), (error) => ({ done: true, error })),
  new Promise((resolve) => realSetTimeout(() => resolve({ done: false, label }), ms))
]);
async function waitFor(predicate, label) {
  for (let i = 0; i < 200; i++) {
    if (predicate()) { return; }
    await realImmediate();
  }
  throw new Error('timed out waiting for ' + label);
}
let count = 0;
async function test(name, body) {
  await body();
  count++;
  console.log('PASS ' + name);
}

(async () => {
  await test('late old shutdown never deletes replacement mihomo_active.yaml', async () => {
    files.clear();
    fds.clear();
    MihomoCore.testHooks = { start: async () => ({ ok: true }), stop: () => {} };

    const oldManager = new ProxyManagerImpl(log);
    oldManager.filesDir = '/fixture-files';
    oldManager.persistValidatedPool = () => {};
    let releasePersist;
    oldManager.poolPersistTail = new Promise((resolve) => { releasePersist = resolve; });
    await writeActiveConfigFileAtomically(activePath, 'old-config', oldManager.activeConfigOwner);
    assert.equal(files.get(activePath), 'old-config');

    const oldShutdown = oldManager.shutdown();
    await Promise.resolve();
    await Promise.resolve();

    const newManager = new ProxyManagerImpl(log);
    newManager.filesDir = '/fixture-files';
    await writeActiveConfigFileAtomically(activePath, 'new-config', newManager.activeConfigOwner);
    assert.equal(files.get(activePath), 'new-config');

    releasePersist();
    const shutdownOutcome = await withRealTimeout(oldShutdown, 1000, 'old shutdown');
    assert.equal(shutdownOutcome.done, true, 'old shutdown should settle');
    assert.equal(shutdownOutcome.error, undefined);
    assert.equal(files.get(activePath), 'new-config',
      'old shutdown cleanup must not delete the replacement config');

    await assert.rejects(
      () => writeActiveConfigFileAtomically(activePath, 'stale-config', oldManager.activeConfigOwner),
      /stale active config owner/);
    assert.equal(files.get(activePath), 'new-config');

    await removeActiveConfigFile(activePath, newManager.activeConfigOwner);
    assert.equal(files.has(activePath), false);

    // When no newer owner exists, the owning manager's shutdown still removes
    // its own active config (P0-2 secret-at-rest cleanup preserved).
    const soloManager = new ProxyManagerImpl(log);
    soloManager.filesDir = '/fixture-files';
    soloManager.persistValidatedPool = () => {};
    await writeActiveConfigFileAtomically(activePath, 'solo-config', soloManager.activeConfigOwner);
    assert.equal(files.get(activePath), 'solo-config');
    await soloManager.shutdown();
    assert.equal(files.has(activePath), false,
      'owning manager shutdown must still delete its own active config');
  });

  await test('network handoff immediately destroys in-flight subscription HTTP request', async () => {
    httpRequests.length = 0;
    assert.equal(cancelActiveSubscriptionRequests(), 0);
    await WebEgressGate.initialize();
    assert.equal(WebEgressGate.open(true, 31999, 0, 'route:fixture'), true);
    const manager = new ProxyManagerImpl(log);

    let firstSettled = false;
    const firstFetch = SubscriptionLoader.fetchAndParse('https://sub.example.net/list.yaml');
    firstFetch.then(() => { firstSettled = true; }, () => { firstSettled = true; });
    await waitFor(() => httpRequests.length === 1 && httpRequests[0].started,
      'first subscription request');
    assert.equal(firstSettled, false, 'request should still be pending before handoff');
    const firstRequest = httpRequests[0];
    assert.equal(firstRequest.options.connectTimeout, 15000);
    assert.equal(firstRequest.options.readTimeout, 20000);
    assert.equal(firstRequest.options.usingProxy.port, 31999);

    const generationBefore = WebEgressGate.generation();
    manager.beginNetworkChange(false);
    assert.ok(WebEgressGate.generation() > generationBefore,
      'handoff must advance the egress epoch');
    assert.equal(firstRequest.destroyed, 1,
      'handoff must destroy the active HTTP client synchronously');
    assert.equal(WebEgressGate.isWaitingForRoute(), true);

    const firstOutcome = await withRealTimeout(firstFetch, 1000, 'first fetch cancellation');
    assert.equal(firstOutcome.done, true,
      'subscription fetch must settle immediately on handoff, not wait for timeouts');
    assert.equal(firstOutcome.error, undefined);
    assert.equal(firstOutcome.value.ok, false);
    assert.match(firstOutcome.value.error, /canceled by network handoff/);
    assert.equal(firstRequest.destroyed, 1, 'client destroy must stay idempotent');

    // A late response from the old socket cannot resurrect the canceled fetch.
    firstRequest.resolveResponse({ responseCode: 200, result: validYaml, header: {} });
    await realImmediate();
    assert.equal(firstSettled, true);

    // Reopening the same paused route starts a fresh generation; a new fetch
    // must succeed rather than inherit the old cancellation.
    assert.equal(WebEgressGate.open(true, 31999, 0, 'route:fixture'), true);
    assert.equal(WebEgressGate.isWaitingForRoute(), false);
    const secondFetch = SubscriptionLoader.fetchAndParse('https://sub.example.net/list.yaml');
    await waitFor(() => httpRequests.length === 2 && httpRequests[1].started,
      'second subscription request');
    const secondRequest = httpRequests[1];
    secondRequest.resolveResponse({
      responseCode: 200,
      result: validYaml,
      header: { 'profile-update-interval': '12' }
    });
    const secondOutcome = await withRealTimeout(secondFetch, 1000, 'second fetch');
    assert.equal(secondOutcome.done, true);
    assert.equal(secondOutcome.error, undefined);
    assert.equal(secondOutcome.value.ok, true, secondOutcome.value.error || 'second fetch failed');
    assert.equal(secondOutcome.value.updateIntervalHours, 12);
    assert.equal(secondRequest.destroyed, 1);
    assert.equal(cancelActiveSubscriptionRequests(), 0);
  });

  console.log(count + ' wave2 regression tests PASS');
})().catch((err) => {
  console.error(err);
  process.exitCode = 1;
});
