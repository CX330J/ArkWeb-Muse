// Exercise real registry, fetch, cache and merge code under reordered completions.
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const file = path.join(__dirname, 'test-network-handoff.cjs');
const harness = new Module(file, module);
harness.filename = file;
harness.paths = module.paths;
harness._compile(fs.readFileSync(file, 'utf8').split('(async () => {')[0] +
  '\nmodule.exports = { root, kit, log };', file);
const { root, kit, log } = harness.exports;
const load = name => require(path.join(root, 'proxy', name + '.ets'));
const { Subscriptions } = load('subscription/Subscriptions');
const { SubscriptionLoader } = load('subscription/SubscriptionLoader');
const disk = new Map();
const writes = [];
Object.assign(kit['@kit.CoreFileKit'].fileIo, {
  accessSync: key => disk.has(key), mkdirSync() {}, closeSync() {},
  openSync: key => ({ fd: key }), readTextSync: key => disk.get(key),
  writeSync(key, body) { writes.push(key); disk.set(key, body); },
  renameSync(from, to) { disk.set(to, disk.get(from)); disk.delete(from); },
  unlinkSync: key => disk.delete(key)
});
for (const operation of ['access', 'mkdir', 'open', 'write', 'close', 'readText', 'rename', 'unlink']) {
  kit['@kit.CoreFileKit'].fileIo[operation] = async (...args) =>
    kit['@kit.CoreFileKit'].fileIo[operation + 'Sync'](...args);
}
kit['@kit.CoreFileKit'].fileIo.fsync = async () => {};


const cases = [];
const test = (name, run) => cases.push({ name, run });
const settle = () => new Promise(resolve => setImmediate(resolve));
function deferred() {
  let resolve;
  const promise = new Promise(done => { resolve = done; });
  return { resolve, promise };
}
const node = name => ({ name, type: 'ss', server: 'proxy.example.org', port: 443, airport: 'fixture',
  regionCode: '', regionLabel: '', regionTier: 'other', isNativeTag: false, delayMs: -1, alive: false,
  lines: ['- name: ' + name, '  type: ss', '  server: proxy.example.org', '  port: 443'] });
const parsed = name => ({ proxies: [node(name)], groups: [], rules: [], ruleProviders: [] });
const response = name => ({ ok: true, rawYaml: 'proxies: [' + name + ']', data: parsed(name), updateIntervalHours: 6 });
function subscriptions(...ids) {
  const subs = new Subscriptions(null, '/offline', log);
  subs.records = ids.map(id => ({ id, name: id, url: 'https://fixture.invalid/' + id,
    enabled: true, updatedAt: 0, nodeCount: 0 }));
  subs.activeId = ids[0];
  return subs;
}
test('all-enabled getPooledData reuses one merge for the enabled cache', async () => {
  const subs = subscriptions('one', 'two');
  await subs.init();
  subs.dataCache.set('one', parsed('first'));
  subs.dataCache.set('two', parsed('second'));
  let loads = 0;
  subs.loadCached = async id => { loads++; return subs.dataCache.get(id) || null; };

  const pooled = await subs.getPooledData();
  assert.equal(pooled.proxies.length, 2);
  assert.equal(loads, 2, 'each source cache is read once, with no second enabled build');
  assert.equal(subs.getPoolCacheStats().builds, 1);
  const enabled = await subs.getEnabledPooledData();
  assert.equal(enabled, pooled, 'the enabled cache is seeded from the all-provider result');
  assert.equal(loads, 2);
  assert.equal(subs.getPoolCacheStats().hits, 1);
});
test('mixed enabled state retains a filtered enabled-pool build', async () => {
  const subs = subscriptions('one', 'two');
  await subs.init();
  subs.records[1].enabled = false;
  subs.dataCache.set('one', parsed('first'));
  subs.dataCache.set('two', parsed('second'));
  let loads = 0;
  subs.loadCached = async id => { loads++; return subs.dataCache.get(id) || null; };

  const pooled = await subs.getPooledData();
  assert.equal(pooled.proxies.length, 2);
  assert.equal(loads, 3, 'all sources are loaded once, then only the enabled source');
  const enabled = await subs.getEnabledPooledData();
  assert.equal(enabled.proxies.length, 1);
  assert.equal(enabled.proxies[0].name, 'first');
  assert.equal(subs.getPoolCacheStats().builds, 1);
  assert.equal(subs.getPoolCacheStats().hits, 1);
});
test('concurrent pool mutation retries before seeding an all-enabled cache', async () => {
  const subs = subscriptions('one', 'two');
  await subs.init();
  subs.dataCache.set('one', parsed('old'));
  subs.dataCache.set('two', parsed('second'));
  const gate = deferred();
  let waiting = true;
  let loads = 0;
  subs.loadCached = async id => {
    loads++;
    if (waiting) { await gate.promise; }
    return subs.dataCache.get(id) || null;
  };

  const pending = subs.getPooledData();
  await settle();
  subs.dataCache.set('one', parsed('fresh'));
  subs.invalidatePoolCache();
  waiting = false;
  gate.resolve();

  const pooled = await pending;
  assert.equal(loads, 4, 'the generation change retries the all-provider build once');
  assert.equal(pooled.proxies.some(node => node.name === 'fresh'), true);
  const enabled = await subs.getEnabledPooledData();
  assert.equal(enabled, pooled);
  assert.equal(enabled.proxies.some(node => node.name === 'fresh'), true);
  assert.equal(subs.getPoolCacheStats().builds, 1);
  assert.equal(subs.getPoolCacheStats().hits, 1);
});
test('an old batch slot cannot replace a newer manual result even if its worker starts later', async () => {
  const subs = subscriptions('a', 'b');
  await subs.init();
  const gate = deferred();
  let calls = 0;
  SubscriptionLoader.fetchAndParse = async () => ++calls === 1 ? gate.promise : response('manual');
  const batch = subs.refreshAllSubscriptions(1);
  await settle();
  assert.equal((await subs.refreshSubscription('b')).ok, true);
  gate.resolve(response('batch'));
  const summary = await batch;
  assert.equal(summary.succeeded, 1);
  assert.equal(calls, 2);
  assert.equal(subs.dataCache.get('b').proxies[0].name, 'manual');
});
test('deletion during URL decryption prevents dispatch, publication and stale pool reads', async () => {
  const subs = subscriptions('one', 'two');
  await subs.init();
  subs.dataCache.set('one', parsed('old'));
  subs.dataCache.set('two', parsed('remaining'));
  await subs.getPooledData();
  const gate = deferred();
  let calls = 0;
  subs.resolveRecordUrl = () => gate.promise;
  SubscriptionLoader.fetchAndParse = async () => { calls++; return response('unexpected'); };
  const request = subs.refreshSubscription('one');
  await settle();
  const record = subs.records[0];
  const removal = subs.remove('one');
  await settle();
  assert.equal(subs.getLoadedNodes().some(n => n.name === 'old'), false);
  gate.resolve('https://fixture.invalid/one');
  await removal;
  assert.equal((await request).ok, false);
  assert.equal((await subs.fetchInto(record)).ok, false);
  assert.equal(calls, 0);
});
test('first URL and paste registrations cannot alias or report success after disk failure', async () => {
  const subs = subscriptions();
  await subs.init();
  subs.activeId = '';
  const oldNow = Date.now, oldRandom = Math.random;
  Date.now = () => 144000;
  Math.random = () => 0;
  try {
    SubscriptionLoader.fetchAndParse = async () => response('url');
    SubscriptionLoader.parsePasted = async () => response('paste');
    const [a, b] = await Promise.all([subs.addSubscriptionFromUrl('https://fixture.invalid/url', 'one'),
      subs.addSubscriptionFromText('fixture', 'two')]);
    assert.equal(a.ok && b.ok, true);
    assert.notEqual(a.record.id, b.record.id);
    assert.equal(subs.dataCache.size, 2);
    subs.writeRawYaml = async () => false;
    assert.equal((await subs.addSubscriptionFromUrl('https://fixture.invalid/next', 'bad')).ok, false);
    assert.equal((await subs.addSubscriptionFromText('fixture', 'bad')).ok, false);
    assert.equal(subs.records.length, 2);
    assert.equal(subs.dataCache.size, 2);
  } finally { Date.now = oldNow; Math.random = oldRandom; }
});
test('a merge invalidated on all three attempts never publishes an obsolete provider', async () => {
  const subs = subscriptions('one');
  await subs.init();
  let attempts = 0;
  subs.loadCached = async () => { attempts++; subs.invalidatePoolCache(); return parsed('deleted'); };
  assert.equal(await subs.getPooledData(), null);
  assert.equal(attempts, 6, 'three bounded attempts for each of the complete and enabled pools');
  assert.deepEqual(subs.getLoadedNodes(), []);
  assert.deepEqual(subs.getEnabledLoadedNodes(), []);
});
test('active fallback remains usable and a late read cannot publish a different subscription', async () => {
  const subs = subscriptions('one', 'two');
  await subs.init();
  subs.activeId = 'removed';
  subs.dataCache.set('one', parsed('first'));
  assert.equal((await subs.getActiveData()).proxies[0].name, 'first');
  const gate = deferred();
  subs.loadCached = () => gate.promise;
  const read = subs.getActiveData();
  subs.activeId = 'two';
  gate.resolve(parsed('old'));
  assert.equal(await read, null);
});
test('re-import updates only a pasted record, retaining its ID, active selection and pool switch', async () => {
  const subs = subscriptions('one', 'paste');
  await subs.init();
  const target = subs.records[1];
  Object.assign(target, { url: '', enabled: false, updatedAt: 100, nodeCount: 1 });
  subs.dataCache.set('one', parsed('untouched'));
  subs.dataCache.set('paste', parsed('old'));
  SubscriptionLoader.parsePasted = async () => response('new');
  const result = await subs.addSubscriptionFromText('fixture', 'different', 'paste');
  assert.equal(result.ok, true);
  assert.equal(result.record, target);
  assert.equal(target.enabled, false);
  assert.equal(target.name, 'paste');
  assert.equal(subs.activeId, 'one');
  assert.equal(subs.records.length, 2);
  assert.ok(target.updatedAt > 100);
  assert.equal(subs.dataCache.get('paste').proxies[0].name, 'new');
  assert.equal(subs.getEnabledLoadedNodes().some(item => item.name === 'new'), false);
  for (const id of ['missing', 'one']) {
    assert.equal((await subs.addSubscriptionFromText('fixture', 'paste', id)).ok, false);
  }
  subs.encryptedUrls.set('paste', 'fixture');
  assert.equal((await subs.addSubscriptionFromText('fixture', 'paste', 'paste')).ok, false);
  assert.equal(subs.records.length, 2);
});
test('invalid, info-only and unwritable re-imports retain original metadata and cache', async () => {
  const subs = subscriptions('paste');
  await subs.init();
  const target = subs.records[0];
  target.url = '';
  const original = parsed('old');
  subs.dataCache.set('paste', original);
  for (const responseData of [{ ok: false, error: 'private input' }, response('剩余流量'), response('new')]) {
    SubscriptionLoader.parsePasted = async () => responseData;
    let writes = 0;
    subs.writeRawYaml = async () => { writes++; return false; };
    const result = await subs.addSubscriptionFromText('fixture', 'paste', 'paste');
    assert.equal(result.ok, false);
    assert.doesNotMatch(result.error, /private input/);
    assert.equal(writes, responseData.data?.proxies[0].name === 'new' ? 1 : 0);
    assert.equal(subs.dataCache.get('paste'), original);
    assert.equal(target.updatedAt, 0);
  }
});
test('a re-import cannot race another import or resurrect a deleted target', async () => {
  const subs = subscriptions('paste');
  await subs.init();
  subs.records[0].url = '';
  const gate = deferred();
  SubscriptionLoader.parsePasted = () => gate.promise;
  const pending = subs.addSubscriptionFromText('fixture', 'paste', 'paste');
  await settle();
  assert.equal((await subs.addSubscriptionFromText('repeat', 'paste', 'paste')).ok, false);
  await subs.remove('paste');
  gate.resolve(response('late'));
  assert.equal((await pending).ok, false);
  assert.equal(subs.records.length, 0);
  assert.equal(subs.dataCache.size, 0);
  assert.equal(writes.length, 0);
});
let complete = false;
process.on('beforeExit', () => {
  if (!complete && !process.exitCode) throw Error('subscription race fixture did not settle');
});
(async () => {
  for (const { name, run } of cases) {
    disk.clear();
    writes.length = 0;
    await run();
    console.log('PASS ' + name);
  }
  complete = true;
})().catch(error => { console.error(error.stack); process.exitCode = 1; });
