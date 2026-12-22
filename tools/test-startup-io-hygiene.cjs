/* Focused regression tests for the Wave 7 cold-start / I/O hygiene pass.
 *
 * Covers:
 *   - PreferencesStore exposes the synchronously-opened store immediately;
 *   - same-tick non-durable writes coalesce into ONE native flush;
 *   - a write landing during an in-flight flush triggers one dirty follow-up;
 *   - durable writes wait out the coalesced pump and still reject on failure;
 *   - SubscriptionLoader pure-TS fallback handles YAML / URI lists / Base64
 *     (including multi-byte UTF-8 node names) with one-split semantics.
 *
 * Usage: node tools/test-startup-io-hygiene.cjs [path/to/typescript.js]
 */
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.argv[2] ||
  path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
    'tools/ohpm/node_modules/typescript/lib/typescript.js'));

require.extensions['.ets'] = (m, f) => {
  m._compile(ts.transpileModule(fs.readFileSync(f, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, f);
};

const logger = { debug() {}, info() {}, warn() {}, error() {}, errorObject() {} };
let preferenceStore = null;
const origLoad = Module._load;
Module._load = function (name, parent, main) {
  if (name === '@kit.ArkData') {
    return { preferences: { getPreferencesSync: () => preferenceStore } };
  }
  if (name === '@kit.PerformanceAnalysisKit') return { hilog: logger };
  if (name === '@kit.NetworkKit') return { http: { createHttp() { throw new Error('unused'); } } };
  if (name.endsWith('/core/MihomoCore')) {
    return { MihomoCore: { normalizeSubscription() { throw new Error('native unavailable'); } } };
  }
  if (name.endsWith('/filter/RegionDict')) {
    return { classifyNodeRegion() { return { code: 'XX', label: '', tier: 0 }; } };
  }
  if (name.endsWith('/config/ConfigBuilder')) {
    return { q: value => String(value), isInfoOrJunkText: () => false };
  }
  return origLoad.call(this, name, parent, main);
};

const root = path.resolve(__dirname, '../entry/src/main/ets');
const { PreferencesStore } = require(path.join(root, 'core/storage/PreferencesStore.ets'));
const {
  normalizeSubscriptionFallback,
  parseSubscriptionTextFallback
} = require(path.join(root, 'proxy/subscription/SubscriptionLoader.ets'));

let passed = 0;
async function test(name, body) {
  await body();
  passed++;
  console.log('PASS ' + name);
}

function deferred() {
  let resolve, reject;
  const promise = new Promise((res, rej) => { resolve = res; reject = rej; });
  return { promise, resolve, reject };
}

function tick() { return new Promise(resolve => setImmediate(resolve)); }

function makeFakeStore() {
  const puts = new Map();
  const removals = [];
  const state = { flushCalls: 0, gates: [], flushFails: false };
  state.flush = async () => {
    state.flushCalls++;
    const gate = deferred();
    state.gates.push(gate);
    if (state.flushFails) {
      await gate.promise;
      throw new Error('fixture flush failed');
    }
    await gate.promise;
  };
  state.store = {
    putSync(key, value) { puts.set(key, value); },
    deleteSync(key) { removals.push(key); },
    flush: state.flush
  };
  return { state, puts, removals };
}

function b64(text) {
  return Buffer.from(text, 'utf8').toString('base64');
}

(async () => {
  await test('PreferencesStore is ready synchronously after init() starts', async () => {
    const fake = makeFakeStore();
    preferenceStore = fake.state.store;
    const prefs = new PreferencesStore();
    assert.equal(prefs.isReady(), false);
    const ready = prefs.init({});
    assert.equal(prefs.isReady(), true, 'store must be assigned before awaiting init');
    await ready;
    assert.equal(prefs.getString('missing', 'fallback'), 'fallback');
  });

  await test('same-tick non-durable writes coalesce into one flush', async () => {
    const fake = makeFakeStore();
    preferenceStore = fake.state.store;
    const prefs = new PreferencesStore();
    await prefs.init({});
    const pending = [
      prefs.putString('a', '1'),
      prefs.putNumber('b', 2),
      prefs.putBoolean('c', true),
      prefs.remove('d')
    ];
    await tick();
    assert.equal(fake.state.flushCalls, 1, 'one flush for the whole burst');
    assert.equal(fake.puts.get('a'), '1');
    assert.equal(fake.puts.get('b'), 2);
    assert.equal(fake.puts.get('c'), true);
    assert.deepEqual(fake.removals, ['d']);
    fake.state.gates[0].resolve();
    await Promise.all(pending);
    assert.equal(fake.state.flushCalls, 1);
  });

  await test('write during in-flight flush triggers exactly one dirty follow-up', async () => {
    const fake = makeFakeStore();
    preferenceStore = fake.state.store;
    const prefs = new PreferencesStore();
    await prefs.init({});
    const first = prefs.putString('a', '1');
    await tick();
    assert.equal(fake.state.flushCalls, 1);
    const duringA = prefs.putString('b', '2');
    const duringB = prefs.putString('c', '3');
    await tick();
    assert.equal(fake.state.flushCalls, 1, 'no overlapping flush while first is in flight');
    fake.state.gates[0].resolve();
    await tick();
    assert.equal(fake.state.flushCalls, 2, 'one follow-up flush covers both writes');
    fake.state.gates[1].resolve();
    await Promise.all([first, duringA, duringB]);
    assert.equal(fake.puts.get('b'), '2');
    assert.equal(fake.puts.get('c'), '3');
    assert.equal(fake.state.flushCalls, 2);
  });

  await test('durable write waits for the coalesced pump and propagates flush failure', async () => {
    const fake = makeFakeStore();
    preferenceStore = fake.state.store;
    const prefs = new PreferencesStore();
    await prefs.init({});
    const nonDurable = prefs.putString('a', '1');
    await tick();
    assert.equal(fake.state.flushCalls, 1);
    const durable = prefs.putStringDurable('critical', 'yes');
    await tick();
    assert.equal(fake.state.flushCalls, 1, 'durable flush must not overlap the pump');
    assert.equal(fake.puts.get('critical'), 'yes');
    fake.state.flushFails = true;
    fake.state.gates[0].resolve();
    await tick();
    assert.equal(fake.state.flushCalls, 2, 'durable write performs its own observed flush');
    fake.state.gates[1].resolve();
    await assert.rejects(durable, /保存失败/);
    await nonDurable;
  });

  await test('fallback normalization preserves YAML, URI list and Base64 semantics', () => {
    const yaml = 'proxies:\n  - name: Direct A\n    type: ss\n    server: a.example.test\n    port: 443';
    const yamlResult = normalizeSubscriptionFallback(yaml);
    assert.equal(yamlResult.ok, true);
    assert.equal(yamlResult.yaml, yaml);

    const uriList = 'ss://' + b64('aes-128-gcm:pass') + '@a.example.test:443#Node%20A\n' +
      'trojan://secret@b.example.test:443?sni=b.example.test#Node%20B\n';
    const uriResult = normalizeSubscriptionFallback(uriList);
    assert.equal(uriResult.ok, true);
    assert.ok(uriResult.yaml.includes('proxies:'));
    assert.ok(uriResult.yaml.includes('name: Node A'));
    assert.ok(uriResult.yaml.includes('name: Node B'));

    const unicodeYaml = 'proxies:\n  - name: 测试节点\n    type: ss\n    server: c.example.test\n    port: 443';
    const decoded = normalizeSubscriptionFallback(b64(unicodeYaml));
    assert.equal(decoded.ok, true);
    assert.ok(decoded.yaml.includes('name: 测试节点'), 'UTF-8 base64 decode must preserve multi-byte text');

    const padded = normalizeSubscriptionFallback(b64(uriList));
    assert.equal(padded.ok, true);
    assert.equal(padded.yaml, uriResult.yaml, 'base64 URI list matches plain URI list');

    const bom = normalizeSubscriptionFallback('\uFEFF' + yaml);
    assert.equal(bom.ok, true);
    assert.equal(bom.yaml, yaml);
  });

  await test('pasted fallback parses nodes and rejects non-subscription text', () => {
    const list = 'ss://' + b64('aes-128-gcm:pass') + '@a.example.test:443#Node%20A\n';
    const parsed = parseSubscriptionTextFallback(list);
    assert.equal(parsed.ok, true);
    assert.equal(parsed.data.proxies.length, 1);
    assert.equal(parsed.data.proxies[0].name, 'Node A');
    const invalid = parseSubscriptionTextFallback('not a subscription');
    assert.equal(invalid.ok, false);
    const empty = normalizeSubscriptionFallback('   ');
    assert.equal(empty.ok, false);
  });

  console.log(`Startup I/O hygiene: ${passed} tests passed.`);
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
