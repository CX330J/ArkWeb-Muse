'use strict';
// Wave A1 items 5, 6: non-destructive validated-pool restore, exact-first
// network-scoped ordering, and per-network manual-probe progress with
// failed/timeout tracking.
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

const root = path.resolve(__dirname, '../entry/src/main/ets');
const { ValidatedPoolCache, VALIDATED_POOL_CROSS_NETWORK_TTL_MS, VALIDATED_POOL_TTL_MS } =
  require(path.join(root, 'proxy/core/ValidatedPoolCache.ets'));
const { ManualProbeProgress } = require(path.join(root, 'proxy/core/ManualProbeProgress.ets'));

const now = 1_000_000;
const node = (name) => ({ name: name, type: 'ss', server: name + '.reserved.test', port: 443,
  airport: 'fixture', lines: ['- name: ' + name, '  type: ss', '  server: ' + name + '.reserved.test'] });

function testValidatedPool() {
  // Non-destructive restore: a smaller identity subset must not delete samples.
  const cache = new ValidatedPoolCache();
  cache.record(node('A'), 'A', 90, 'net', 'standard', 'topo', now);
  cache.record(node('B'), 'B', 80, 'net', 'standard', 'topo', now);
  const view = cache.restoreDetailed([node('B')], 'net', 'standard', 'topo', now + 10);
  assert.equal(view.delays.size, 1, 'restore view filters to the requested identities');
  assert.equal(view.delays.get('B'), 80);
  assert.equal(JSON.parse(cache.exportJson()).samples.length, 2,
    'a truncated identity subset never deletes still-fresh samples');

  // orderingSamples with a networkKey: exact network first (latency asc), then
  // recent cross-network warm fallback (also latency asc).
  const ordered = new ValidatedPoolCache();
  ordered.record(node('B'), 'B', 40, 'cellular:x', 'standard', 'topo', now);
  ordered.record(node('C'), 'C', 80, 'cellular:x', 'standard', 'topo', now);
  ordered.record(node('A'), 'A', 10, 'wifi:y', 'standard', 'topo', now);
  const scoped = ordered.orderingSamples([node('A'), node('B'), node('C')], 'standard', 'topo', now + 100, 'cellular:x');
  assert.deepEqual([...scoped.keys()], ['B', 'C', 'A'], 'exact network ranks ahead of a faster cross-network hint');
  assert.deepEqual([...scoped.values()], [40, 80, 10]);
  const legacy = ordered.orderingSamples([node('A'), node('B'), node('C')], 'standard', 'topo', now + 100);
  assert.equal(legacy.size, 3, 'omitting networkKey keeps the legacy any-network view');
  assert.deepEqual([...legacy.keys()].sort(), ['A', 'B', 'C']);

  // Cross-network samples expire at the 45-minute warm TTL; exact survive.
  const expired = ordered.orderingSamples([node('A'), node('B'), node('C')], 'standard', 'topo',
    now + VALIDATED_POOL_CROSS_NETWORK_TTL_MS, 'cellular:x');
  assert.equal(expired.has('A'), false, 'stale cross-network sample is dropped');
  assert.deepEqual([...expired.keys()], ['B', 'C'], 'exact-network samples remain within the full TTL');
  assert.ok(VALIDATED_POOL_TTL_MS > VALIDATED_POOL_CROSS_NETWORK_TTL_MS);
  console.log('PASS validated-pool restore is non-destructive and ordering is network-scoped');
}

async function testManualProgress() {
  const progress = new ManualProbeProgress();

  // Positive and failed rows both advance attempted progress on the same network.
  progress.record('src1', 4, 'a', 120, 'wifi:1');
  progress.record('src1', 4, 'b', -1, 'wifi:1');
  assert.equal(progress.summary('src1', 'wifi:1'), '已测 2/4', 'timeouts advance attempted progress');

  // Wi-Fi progress never certifies routes after switching to cellular.
  const scoped = new ManualProbeProgress();
  scoped.record('src2', 4, 'a', 120, 'wifi:1');
  assert.equal(scoped.resume('src2', new Set(['a', 'b']), 4, 'cellular:2').size, 0,
    'a Wi-Fi sweep never skips unverified cellular nodes');
  assert.deepEqual([...scoped.resume('src2', new Set(['a', 'b']), 4, 'wifi:1')], ['a'],
    'the same network resumes its verified rows');

  // Completion (positive + failed === total) clears the checkpoint.
  const done = new ManualProbeProgress();
  done.record('src3', 2, 'a', 50, 'net');
  done.record('src3', 2, 'b', -1, 'net');
  assert.equal(done.summary('src3', 'net'), '', 'a completed sweep clears its checkpoint');
  assert.equal(done.resume('src3', new Set(['a', 'b', 'c']), 2, 'net').size, 0);

  // retryFailed re-probes failures while still skipping positives.
  const retry = new ManualProbeProgress();
  retry.record('src4', 3, 'a', 50, 'net');
  retry.record('src4', 3, 'b', -1, 'net');
  assert.deepEqual([...retry.resume('src4', new Set(['a', 'b', 'c']), 3, 'net')].sort(), ['a', 'b'],
    'default resume skips already-attempted failures');
  assert.deepEqual([...retry.resume('src4', new Set(['a', 'b', 'c']), 3, 'net', true)], ['a'],
    'retryFailed skips positives but re-probes failures');

  // Persistence round-trip keeps the network scope and failed rows.
  const prefs = { data: '',
    getString(_key, fallback) { return this.data.length > 0 ? this.data : fallback; },
    putString(_key, value) { this.data = value; return Promise.resolve(); },
    putStringDurable(_key, value) { this.data = value; return Promise.resolve(); } };
  const writer = new ManualProbeProgress();
  writer.attach(prefs);
  writer.record('abcd:1234', 3, 'beef:0001', 50, 'wifi:key');
  writer.record('abcd:1234', 3, 'beef:0002', -1, 'wifi:key');
  writer.flush();
  for (let i = 0; i < 6; i++) await new Promise((resolve) => setImmediate(resolve));
  assert.ok(prefs.data.length > 0, 'progress was persisted');
  const reader = new ManualProbeProgress();
  reader.attach(prefs);
  assert.deepEqual([...reader.resume('abcd:1234', new Set(['beef:0001', 'beef:0002', 'beef:0003']), 3,
    'wifi:key')].sort(), ['beef:0001', 'beef:0002'],
    'persisted network scope and failed rows rehydrate');
  assert.equal(reader.resume('abcd:1234', new Set(['beef:0001']), 3, 'cellular:other').size, 0,
    'rehydrated progress stays scoped to its own network');
  console.log('PASS manual-probe progress is network-scoped and tracks failures/timeouts');
}

(async () => {
  testValidatedPool();
  await testManualProgress();
  console.log('PASS Wave A1 cache / progress contract');
})().catch(error => { console.error(error.stack || error); process.exitCode = 1; });
