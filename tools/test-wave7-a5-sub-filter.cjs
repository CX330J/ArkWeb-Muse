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
  if (previousEtsLoader) require.extensions['.ets'] = previousEtsLoader;
  else delete require.extensions['.ets'];
});
