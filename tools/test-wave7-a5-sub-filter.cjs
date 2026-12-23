'use strict';
// Execute production ETS logic with synthetic platform boundaries only.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
let ts;
for (const candidate of [process.env.TYPESCRIPT_PATH, 'typescript',
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js'].filter(Boolean)) {
  try { ts = require(candidate); break; } catch (error) {
    if (candidate === process.env.TYPESCRIPT_PATH) throw error;
  }
}
if (!ts) throw Error('TypeScript is required; set TYPESCRIPT_PATH.');
const previousEtsLoader = require.extensions['.ets'];
require.extensions['.ets'] = (loadedModule, filename) => {
  const result = ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS },
    reportDiagnostics: true
  });
  assert.equal((result.diagnostics || []).length, 0, filename);
  loadedModule._compile(result.outputText, filename);
};
const root = path.resolve(__dirname, '../entry/src/main/ets');
const load = name => require(path.join(root, 'proxy', name + '.ets'));
const { PurityCache, CACHE_TTL_SEC, CACHE_MAX_IPS, BACKOFF_RATE_LIMIT_SEC,
  IPURE_MAX_REPORT_AGE_SEC, IPCECE_MAX_REPORT_AGE_SEC,
  parseIPureResponse, parseIpceceResponse } = load('filter/PurityClient');
const cases = [];
const test = (name, run) => cases.push({ name, run });
const ip = '203.0.113.7';
const cacheEntry = (address = ip, cachedAtSec = 1000) => ({
  ip: address, cachedAtSec, notBeforeSec: 0, lastError: '',
  ipure: { purity: 95, complete: true, estimated: false }
});

const previousModuleLoad = Module._load;
let epoch = 1;
const epochListeners = new Set();
const gate = {
  generation: () => epoch, isProtected: () => true, isOpen: () => true,
  isWaitingForRoute: () => false,
  onEpochChange(callback) { epochListeners.add(callback); return () => epochListeners.delete(callback); }
};
function handoff() {
  epoch++;
  for (const callback of [...epochListeners]) callback(epoch);
}
const requests = [];
const responses = [];
let createHook;
let normalizeHook;
let normalizeCalls = 0;
const http = {
  RequestMethod: { GET: 'GET' }, HttpDataType: { STRING: 'string' },
  createHttp() {
    const record = {
      destroyed: 0, calls: 0,
      request(url, options) {
        assert.equal(record.destroyed, 0, 'never request on a destroyed client (401)');
        assert.equal(++record.calls, 1, 'each platform client owns exactly one task');
        record.url = url;
        record.options = options;
        const response = responses.shift();
        if (response === undefined) throw Error('No synthetic HTTP response');
        return Promise.resolve(typeof response === 'function' ? response(record) : response);
      },
      destroy() {
        assert.equal(++record.destroyed, 1, 'never double-destroy the native HTTP client');
      }
    };
    requests.push(record);
    if (createHook) createHook();
    return record;
  }
};
const log = { info() {}, debug() {}, warn() {}, error() {} };
const disk = new Map();
let diskWrites = 0;
const fileIo = {
  OpenMode: { CREATE: 1, READ_WRITE: 2, TRUNC: 4 },
  accessSync: key => disk.has(key), mkdirSync() {}, closeSync() {},
  openSync: key => ({ fd: key }), readTextSync: key => disk.get(key),
  writeSync(key, value) { diskWrites++; disk.set(key, value); },
  renameSync(from, to) { disk.set(to, disk.get(from)); disk.delete(from); },
  unlinkSync: key => disk.delete(key)
};
for (const operation of ['access', 'mkdir', 'open', 'write', 'close', 'readText', 'rename', 'unlink']) {
  fileIo[operation] = async (...args) => fileIo[operation + 'Sync'](...args);
}
fileIo.fsync = async () => {};
Module._load = function (name, parent, main) {
  if (name === '@kit.NetworkKit') return { http };
  if (name === '@kit.ArkTS') return { taskpool: {}, util: { TextEncoder, TextDecoder } };
  if (name === '@kit.CoreFileKit') return { fileIo };
  if (name === '@kit.PerformanceAnalysisKit') return { hilog: log };
  if (name.endsWith('/WebEgressGate')) return { WebEgressGate: gate };
  if (name.endsWith('/MihomoCore')) return { MihomoCore: {
    async normalizeSubscriptionAsync(payload) {
      normalizeCalls++;
      if (normalizeHook) return normalizeHook(JSON.parse(payload));
      throw Error('Synthetic native bridge unavailable');
    }
  } };
  if (name === 'libmihomo.so') return { __esModule: true, default: { webEgressPort: () => 31999 } };
  return previousModuleLoad.call(this, name, parent, main);
};
const { SubscriptionLoader, parseSubscriptionTextFallback, cancelActiveSubscriptionRequests } =
  load('subscription/SubscriptionLoader');
const { Subscriptions } = load('subscription/Subscriptions');
const { SubscriptionUpdater, SUBSCRIPTION_CHECK_IDLE_TTL_MS } = load('subscription/SubscriptionUpdater');
const { defaultFilterConfig, applyStaticFilters, applyStaticFiltersNeverEmpty,
  REASON_DUPLICATE, REASON_INVALID_PROXY, REASON_METADATA, REASON_PROTOCOL } = load('filter/FilterEngine');
const validYaml = [
  'proxies:', '  - name: US Fixture', '    type: ss', '    server: edge.example.net',
  '    port: 443', '    cipher: aes-128-gcm', '    password: offline-fixture-value', ''
].join('\n');
const response = (result, responseCode = 200, header = {}) => ({ result, responseCode, header });
const validNative = () => JSON.stringify({ ok: true, yaml: validYaml, providers: [] });
function resetNetwork() {
  assert.equal(epochListeners.size, 0, 'epoch listener leaked');
  assert.equal(cancelActiveSubscriptionRequests(), 0, 'active HTTP client leaked');
  requests.length = 0;
  responses.length = 0;
  normalizeHook = undefined;
  createHook = undefined;
  normalizeCalls = 0;
}
function cleanNetwork() {
  assert.equal(epochListeners.size, 0);
  assert.equal(cancelActiveSubscriptionRequests(), 0);
  assert.ok(requests.every(record => record.destroyed === 1));
  assert.equal(responses.length, 0);
}
const fetchSubscription = () => SubscriptionLoader.fetchAndParse('https://sub.example.net/path/list');
const deferred = () => {
  let resolve, reject;
  const promise = new Promise((done, fail) => { resolve = done; reject = fail; });
  return { promise, resolve, reject };
};
async function until(predicate) {
  for (let i = 0; i < 100; i++) {
    if (predicate()) return;
    await new Promise(resolve => setImmediate(resolve));
  }
  throw Error('Synthetic operation did not reach expected state');
}
async function bounded(operation) {
  let timeout;
  try {
    return await Promise.race([operation, new Promise((_, reject) => {
      timeout = setTimeout(() => reject(Error('Operation did not settle')), 1000);
    })]);
  } finally { clearTimeout(timeout); }
}

test('purity cache expires at 30 minutes and reads do not renew TTL', () => {
  const cache = new PurityCache();
  const entry = cacheEntry();
  cache.put(entry, 1000);
  assert.equal(cache.get(ip, 1000 + CACHE_TTL_SEC - 1), entry);
  assert.equal(cache.get(ip, 1000 + CACHE_TTL_SEC), undefined);
  assert.equal(cache.get(ip, 1000 + CACHE_TTL_SEC + 1), undefined);
  assert.equal(cache.size(), 0);
});

test('expired samples cannot erase a longer rate-limit backoff', () => {
  const cache = new PurityCache();
  cache.put(cacheEntry(), 1000);
  cache.backoff(ip, 1100, BACKOFF_RATE_LIMIT_SEC, 'HTTP 429');
  assert.equal(cache.get(ip, 1000 + CACHE_TTL_SEC), undefined);
  assert.equal(cache.queryable(ip, 1100 + BACKOFF_RATE_LIMIT_SEC - 1), false);
  assert.equal(cache.get(ip, 1100 + BACKOFF_RATE_LIMIT_SEC), undefined);
  assert.equal(cache.queryable(ip, 1100 + BACKOFF_RATE_LIMIT_SEC), true);
  assert.equal(cache.size(), 0);
});

test('purity cache handles clock rollback and replacement without stale resurrection', () => {
  const cache = new PurityCache();
  cache.put(cacheEntry(), 1000);
  assert.equal(cache.get(ip, 999), undefined);
  const replacement = cacheEntry(ip, 5000);
  cache.put(replacement, 5000);
  assert.equal(cache.get(ip, 5001), replacement);
});

test('purity cache preserves LRU limits and expiry does not corrupt ordering', () => {
  const cache = new PurityCache();
  for (let i = 0; i < CACHE_MAX_IPS; i++) cache.put(cacheEntry(String(i)), 1000);
  cache.get('0', 1001);
  cache.put(cacheEntry('new'), 1001);
  assert.equal(cache.get('1', 1001), undefined);
  assert.ok(cache.get('0', 1001));
  cache.get('0', 1000 + CACHE_TTL_SEC);
  cache.put(cacheEntry('replacement', 3000), 3000);
  assert.equal(cache.size(), CACHE_MAX_IPS);
});

test('IPure low-confidence, stale and mismatched scores remain display-only', () => {
  const report = { ip, purity: 95, confidence: 'high', checked_at: 1000 };
  const accepted = parseIPureResponse(JSON.stringify(report), ip, 1001);
  assert.equal(accepted.usableForRanking, true);
  assert.equal(accepted.sample.complete, true);
  for (const outcome of [
    parseIPureResponse(JSON.stringify({ ...report, confidence: ' LOW ' }), ip, 1001),
    parseIPureResponse(JSON.stringify(report), ip, 1001 + IPURE_MAX_REPORT_AGE_SEC),
    parseIPureResponse(JSON.stringify(report), '198.51.100.1', 1001)
  ]) {
    assert.equal(outcome.usableForRanking, false);
    assert.equal(outcome.sample.complete, false);
    assert.equal(outcome.sample.estimated, true);
    assert.equal(outcome.sample.purity, 95);
  }
});

test('IPCECE stale, incomplete and mismatched scores cannot be verified scores', () => {
  const report = { ip, checked_at: 1000, flags: { type: 'residential' }, blacklist_checked: 4 };
  assert.equal(parseIpceceResponse(JSON.stringify(report), ip, 1001).sample.complete, true);
  for (const outcome of [
    parseIpceceResponse(JSON.stringify(report), ip, 1001 + IPCECE_MAX_REPORT_AGE_SEC),
    parseIpceceResponse(JSON.stringify({ ...report, flags: {} }), ip, 1001),
    parseIpceceResponse(JSON.stringify(report), '198.51.100.1', 1001)
  ]) {
    assert.equal(outcome.usableForRanking, false);
    assert.equal(outcome.sample.complete, false);
    assert.equal(outcome.sample.estimated, true);
    assert.equal(outcome.sample.purity, 90);
  }
});

test('subscription fallback accepts BOM/CRLF, padded, unpadded and URL-safe Base64', async () => {
  const uri = 'trojan://synthetic-test-value@edge.example.net:443#US%20Fixture';
  for (const text of [validYaml, '\uFEFF' + validYaml.replaceAll('\n', '\r\n'),
    Buffer.from(validYaml).toString('base64'), Buffer.from(validYaml).toString('base64').replace(/=+$/, ''),
    '\uFEFF' + Buffer.from(uri).toString('base64url').match(/.{1,17}/g).join('\r\n')]) {
    resetNetwork();
    const fallback = parseSubscriptionTextFallback(text);
    assert.equal(fallback.ok, true, fallback.error);
    assert.equal(fallback.data.proxies.length, 1);
    const pasted = await SubscriptionLoader.parsePasted(text);
    assert.equal(pasted.ok, true, pasted.error);
    responses.push(response(text));
    const fetched = await fetchSubscription();
    assert.equal(fetched.ok, true, fetched.error);
    assert.equal(fetched.data.proxies.length, 1);
    cleanNetwork();
  }
  assert.equal(SubscriptionLoader.parseYaml('\uFEFF' + validYaml.replaceAll('\n', '\r\n')).proxies.length, 1);
});

test('subscription ingress classifies empty/HTML/error responses without native parsing', async () => {
  for (const [body, expected] of [
    ['', /empty/], ['\uFEFF\r\n  ', /empty/],
    ['\uFEFF<!DOCTYPE html><html>Access denied</html>', /HTML/],
    ['<!-- proxy gateway --><HTML><BODY>Login</BODY></HTML>', /HTML/],
    ['{"error":"expired subscription"}', /unrecognized subscription/],
    ['proxies:\n  - {name: Bad, type: ss, server: localhost, port: 0}', /no nodes parsed/]
  ]) {
    resetNetwork();
    responses.push(response(body));
    const result = await fetchSubscription();
    assert.equal(result.ok, false);
    assert.match(result.error, expected);
    if (/empty|HTML/.test(expected.source)) assert.equal(normalizeCalls, 0);
    cleanNetwork();
  }
});

test('subscription Base64 rejects invalid padding and non-UTF8 and diagnoses encoded HTML', () => {
  const encoded = Buffer.from(validYaml).toString('base64');
  for (const body of ['A', '====', encoded + '===', encoded + 'A',
    encoded.slice(0, 10) + '=' + encoded.slice(10), '/w==', '7aCA', '9JCAgA==']) {
    assert.equal(parseSubscriptionTextFallback(body).ok, false, 'must reject malformed Base64');
  }
  assert.match(parseSubscriptionTextFallback(Buffer.from('<html>Login</html>').toString('base64')).error, /HTML/);
});

test('native normalizer receives normalized text and its rejection remains authoritative', async () => {
  resetNetwork();
  normalizeHook = input => {
    assert.equal(input.body, validYaml);
    return validNative();
  };
  assert.equal((await SubscriptionLoader.parsePasted('\uFEFF' + validYaml.replaceAll('\n', '\r\n'))).ok, true);
  normalizeHook = () => JSON.stringify({ ok: false, yaml: '', providers: [], error: 'synthetic native rejection' });
  const result = await SubscriptionLoader.parsePasted(validYaml);
  assert.equal(result.ok, false);
  assert.match(result.error, /synthetic native rejection/);
  cleanNetwork();
});

test('HTTP errors and redirects have bounded, secret-free diagnostics and single-use clients', async () => {
  for (const code of [301, 302, 303, 307, 308]) {
    resetNetwork();
    responses.push(response('', code, { Location: '/resolved' }), response(validYaml, 200, { 'Profile-Update-Interval': '12' }));
    const result = await fetchSubscription();
    assert.equal(result.ok, true, result.error);
    assert.equal(result.updateIntervalHours, 12);
    assert.equal(requests.length, 2);
    assert.equal(requests[1].url, 'https://sub.example.net/resolved');
    assert.ok(requests.every(item => item.options.usingProxy.port === 31999));
    cleanNetwork();
  }
  for (const [reply, expected] of [
    [response('private response text', 403), /HTTP 403/],
    [response('', 302, { location: 'http://sub.example.net/private-token' }), /downgrade rejected/],
    [response('', 307, { location: 'https://127.0.0.1/private-token' }), /redirect rejected/],
    [response('', 308), /redirect rejected/],
    [response({ message: 'unexpected object' }), /body is not text/]
  ]) {
    resetNetwork();
    responses.push(reply);
    const result = await fetchSubscription();
    assert.equal(result.ok, false);
    assert.match(result.error, expected);
    assert.doesNotMatch(result.error, /private-token|private response text|unexpected object/);
    cleanNetwork();
  }
  resetNetwork();
  for (let i = 0; i < 6; i++) responses.push(response('', 308, { location: '/loop' }));
  assert.match((await fetchSubscription()).error, /too many subscription redirects/);
  assert.equal(requests.length, 6);
  cleanNetwork();
});

test('epoch abort settles promptly, observes late rejection, and destroys each client once', async () => {
  resetNetwork();
  const pending = deferred();
  responses.push(() => pending.promise);
  const task = fetchSubscription();
  await until(() => requests.length === 1 && requests[0].calls === 1);
  handoff();
  assert.equal(requests[0].destroyed, 1);
  cancelActiveSubscriptionRequests();
  handoff();
  assert.match((await bounded(task)).error, /canceled by network handoff/);
  pending.reject(Error('late synthetic socket rejection'));
  await new Promise(resolve => setImmediate(resolve));
  cleanNetwork();
  responses.push(response(validYaml));
  assert.equal((await fetchSubscription()).ok, true, 'fresh epoch must not inherit cancellation');
  cleanNetwork();
});

test('handoff during client creation never dispatches on a canceled task', async () => {
  resetNetwork();
  createHook = handoff;
  assert.match((await fetchSubscription()).error, /canceled by network handoff/);
  assert.equal(requests[0].calls, 0);
  cleanNetwork();
});

test('handoff during normalization prevents provider dispatch and stale publication', async () => {
  resetNetwork();
  responses.push(response(validYaml));
  const pending = deferred();
  normalizeHook = () => pending.promise;
  const task = fetchSubscription();
  await until(() => normalizeCalls === 1);
  handoff();
  pending.resolve(JSON.stringify({ ok: true, yaml: '', providers: [
    { name: 'fixture', url: 'https://provider.example.net/nodes' }
  ] }));
  assert.match((await bounded(task)).error, /canceled by network handoff/);
  assert.equal(requests.length, 1);
  cleanNetwork();
});

test('provider fetch abort and HTML failure preserve diagnostics and cleanup', async () => {
  for (const abort of [false, true]) {
    resetNetwork();
    normalizeHook = () => JSON.stringify({ ok: true, yaml: '', providers: [
      { name: 'fixture', url: 'https://provider.example.net/nodes' }
    ] });
    const pending = deferred();
    responses.push(response('proxy-providers: {}'), abort ? () => pending.promise : response('<html>blocked</html>'));
    const task = fetchSubscription();
    if (abort) {
      await until(() => requests.length === 2 && requests[1].calls === 1);
      handoff();
    }
    assert.match((await bounded(task)).error, abort ? /canceled by network handoff/ : /proxy-provider fetch failed:.*HTML/);
    if (abort) pending.resolve(response(validYaml));
    cleanNetwork();
  }
});

test('failed refresh retains valid cached nodes, metadata and on-disk data', async () => {
  for (const body of ['<html>blocked</html>', '', 'proxies: []', '{"error":"expired"}']) {
    resetNetwork();
    disk.clear();
    diskWrites = 0;
    const subs = new Subscriptions(null, '/synthetic', log);
    const record = { id: 'fixture', name: 'Fixture', url: 'https://sub.example.net/nodes',
      enabled: true, updatedAt: 1000, nodeCount: 1, updateIntervalHours: 12 };
    subs.records = [record];
    await subs.init();
    const cached = SubscriptionLoader.parseYaml(validYaml);
    subs.dataCache.set(record.id, cached);
    disk.set('/synthetic/subscriptions/fixture.yaml', validYaml);
    responses.push(response(body));
    const result = await subs.refreshSubscription(record.id);
    assert.equal(result.ok, true);
    assert.equal(result.fromCache, true);
    assert.equal(result.data, cached);
    assert.equal(subs.dataCache.get(record.id), cached);
    assert.equal(record.updatedAt, 1000);
    assert.equal(record.nodeCount, 1);
    assert.equal(disk.get('/synthetic/subscriptions/fixture.yaml'), validYaml);
    assert.equal(diskWrites, 0);
    cleanNetwork();
  }
});

test('updater reports cached refresh failure, skips kernel reload and retries after backoff', async () => {
  SubscriptionUpdater.lastCheckAt = 0;
  SubscriptionUpdater.inFlight = null;
  let reloads = 0;
  const start = Date.now();
  const result = await SubscriptionUpdater.maybeUpdate({
    async init() {}, list: () => [{ id: 'fixture', name: 'Fixture', updatedAt: 1, updateIntervalHours: 1 }],
    hasRefreshableSource: () => true, getActiveId: () => 'fixture',
    refreshSubscription: async () => ({ ok: true, fromCache: true, error: 'using local cache' })
  }, () => false, async () => { reloads++; return true; });
  assert.equal(result.updated, false);
  assert.match(result.error, /using local cache/);
  assert.equal(reloads, 0);
  const nextCheck = SubscriptionUpdater.lastCheckAt + SUBSCRIPTION_CHECK_IDLE_TTL_MS;
  assert.ok(nextCheck >= start + 10 * 60 * 1000);
  assert.ok(nextCheck <= Date.now() + 10 * 60 * 1000);
  assert.equal(SubscriptionUpdater.inFlight, null);
});

const makeNode = (name = 'US Fixture', type = 'ss', server = 'edge.example.net', port = 443) => ({
  name, type, server, port, lines: [], airport: 'Fixture', regionCode: '', regionLabel: '',
  regionTier: 'other', isNativeTag: false, delayMs: -1, alive: false
});
const clone = value => JSON.parse(JSON.stringify(value));

test('never-empty filtering equals ordinary filtering whenever ordinary keeps nodes', () => {
  for (const advanced of [true, false, undefined]) {
    const config = defaultFilterConfig();
    config.enableAdvancedRules = advanced;
    const nodes = [makeNode(), makeNode(), makeNode('JP Fixture', 'vless', 'jp.example.net')];
    assert.deepEqual(applyStaticFiltersNeverEmpty(clone(nodes), config), applyStaticFilters(clone(nodes), config));
  }
});

test('never-empty relaxes restrictive region/ISP/native/multiplier gates without mutating config', () => {
  const config = defaultFilterConfig();
  Object.assign(config, { enableAdvancedRules: true, blockedRegions: ['US'],
    ispFilter: 'CN2', nativeOnly: true, maxMultiplier: 0.1 });
  const saved = clone(config);
  const nodes = [makeNode('US Fixture 2x'), makeNode('US Fixture 2x')];
  assert.equal(applyStaticFilters(clone(nodes), config).kept.length, 0);
  const report = applyStaticFiltersNeverEmpty(clone(nodes), config);
  assert.equal(report.kept.length, 1);
  assert.equal(report.rejected[0].reason, REASON_DUPLICATE);
  assert.equal(report.kept[0].regionCode, 'US');
  assert.deepEqual(config, saved);
});

test('last-resort protocol recovery preserves endpoint dedupe and metadata exclusion', () => {
  const config = defaultFilterConfig();
  config.allowedProtocols = [];
  config.dedupeMode = 'server_port';
  const nodes = [makeNode('US One', 'tuic'), makeNode('US Two', 'tuic'),
    makeNode('\u5269\u4f59\u6d41\u91cf: 120GB', 'tuic', 'meta.example.net')];
  const report = applyStaticFiltersNeverEmpty(nodes, config);
  assert.equal(report.kept.length, 1);
  assert.equal(report.kept[0].regionCode, 'US');
  assert.deepEqual(report.rejected.map(item => item.reason), [REASON_DUPLICATE, REASON_METADATA]);
  const expectedConfig = defaultFilterConfig();
  expectedConfig.allowedProtocols = ['tuic'];
  expectedConfig.dedupeMode = 'server_port';
  assert.deepEqual(report, applyStaticFilters(clone(nodes), expectedConfig));
  assert.deepEqual(config.allowedProtocols, []);
});

test('last-resort recovery respects structured chains sharing an endpoint', () => {
  const config = defaultFilterConfig();
  config.allowedProtocols = [];
  config.dedupeMode = 'server_port';
  const first = makeNode('\u843d\u5730\u51fa\u53e3 | Fixture | US One', 'tuic');
  const second = makeNode('\u843d\u5730\u51fa\u53e3 | Fixture | JP Two', 'tuic');
  const report = applyStaticFiltersNeverEmpty([first, second, clone(first)], config);
  assert.equal(report.kept.length, 2);
  assert.equal(report.rejected.length, 1);
  assert.equal(report.rejected[0].reason, REASON_DUPLICATE);
});

test('filter fallback cannot resurrect invalid endpoints, unsupported protocols or builtins', () => {
  const config = defaultFilterConfig();
  config.allowedProtocols = [];
  const junk = [makeNode('DIRECT'), makeNode('GLOBAL'), makeNode('REJECT'), makeNode(''),
    makeNode('US Missing', 'ss', ''), makeNode('US Local', 'ss', 'localhost'),
    makeNode('US Zero', 'ss', 'edge.example.net', 0),
    makeNode('US Fractional', 'ss', 'edge.example.net', 443.5),
    makeNode('US NaN', 'ss', 'edge.example.net', NaN),
    makeNode('US Invalid', 'unsupported'), makeNode('US Direct', 'direct')];
  const empty = applyStaticFiltersNeverEmpty(junk, config);
  assert.equal(empty.kept.length, 0);
  assert.ok(empty.rejected.every(item =>
    item.reason === REASON_INVALID_PROXY || item.reason === REASON_PROTOCOL));
  const rescued = applyStaticFiltersNeverEmpty([...junk, makeNode('US Valid', 'tuic')], config);
  assert.equal(rescued.kept.length, 1);
  assert.equal(rescued.kept[0].name, 'US Valid');
  assert.equal(rescued.rejected.length, junk.length);
});

test('empty and metadata-only pools remain empty', () => {
  const config = defaultFilterConfig();
  assert.deepEqual(applyStaticFiltersNeverEmpty([], config), { kept: [], rejected: [] });
  const report = applyStaticFiltersNeverEmpty([makeNode('\u5269\u4f59\u6d41\u91cf: 120GB')], config);
  assert.equal(report.kept.length, 0);
  assert.equal(report.rejected[0].reason, REASON_METADATA);
});

test('protocol gates and never-empty fallback share parser case/whitespace semantics', () => {
  const config = defaultFilterConfig();
  config.allowedProtocols = [' SS '];
  assert.equal(applyStaticFilters([makeNode('US Mixed', 'Ss')], config).kept.length, 1);
  config.allowedProtocols = [];
  assert.equal(applyStaticFiltersNeverEmpty([makeNode('US Mixed', ' TUIC ')], config).kept.length, 1);
});

(async () => {
  for (const item of cases) {
    await item.run();
    console.log('PASS ' + item.name);
  }
  console.log(cases.length + ' wave7 A5 regression tests PASS');
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
}).finally(() => {
  Module._load = previousModuleLoad;
  if (previousEtsLoader) require.extensions['.ets'] = previousEtsLoader;
  else delete require.extensions['.ets'];
});
