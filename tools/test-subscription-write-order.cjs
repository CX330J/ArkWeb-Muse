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
  '\nmodule.exports = { root, kit, log, ts };', file);
const { root, kit, log, ts } = harness.exports;
const load = name => require(path.join(root, 'proxy', name + '.ets'));
kit['@kit.ArkData'] = { preferences: {} };
const { PreferencesStore } = require(path.join(root, 'core/storage/PreferencesStore.ets'));
const { Subscriptions, SubscriptionActivation, KEY_REGISTRY, KEY_ACTIVE_ID } = load('subscription/Subscriptions');
const { SubscriptionUpdater, SUBSCRIPTION_CHECK_IDLE_TTL_MS } = load('subscription/SubscriptionUpdater');
const { SubscriptionLoader } = load('subscription/SubscriptionLoader');
function coordinator(subs, names, bindings = {}) {
  const source = fs.readFileSync(path.join(root, 'app/AppCoordinator.ets'), 'utf8');
  const tree = ts.createSourceFile('AppCoordinator.ts', source, ts.ScriptTarget.Latest, true);
  const owner = tree.statements.find(item => ts.isClassDeclaration(item) && item.name.text === 'AppCoordinator');
  const methods = names.map(name => owner.members.find(member => member.name?.getText(tree) === name).getText(tree));
  const js = ts.transpileModule('class Coordinator {\n' + methods.join('\n') + '\n}', {
    compilerOptions: { target: ts.ScriptTarget.ES2021 }
  }).outputText;
  const Subject = new Function(...Object.keys(bindings), js + '\nreturn Coordinator;')(...Object.values(bindings));
  return Object.assign(new Subject(), {
    subs, disposed: false, messages: [], notifications: 0, publications: 0, prewarms: 0,
    proxyManager: { ensureCoreLoaded: () => true }, refreshProxyData() {},
    toast(text) { this.messages.push(text); }, notifyPoolChangedSafe() { this.notifications++; },
    publish() { this.publications++; }, async kickStandbyPoolScreenQuiet() { this.prewarms++; }
  });
}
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
  subs.activeId = ids[0] ?? '';
  return subs;
}
async function heldRegistry(...ids) {
  const subs = subscriptions(...ids);
  await subs.init();
  const prefs = new PreferencesStore();
  const memory = new Map([[KEY_REGISTRY, JSON.stringify(subs.list())], [KEY_ACTIVE_ID, subs.getActiveId()]]);
  const persisted = new Map(memory);
  const snapshots = [];
  const failedFlushes = new Set();
  const first = deferred();
  prefs.store = {
    getSync: (key, fallback) => memory.get(key) ?? fallback, hasSync: key => memory.has(key),
    putSync: (key, value) => memory.set(key, value), deleteSync: key => memory.delete(key),
    async flush() {
      const snapshot = new Map(memory);
      snapshots.push(snapshot);
      if (snapshots.length === 1) await first.promise;
      if (failedFlushes.has(snapshots.length)) throw Error('flush failed');
      for (const [key, value] of snapshot) persisted.set(key, value);
    }
  };
  subs.prefs = prefs;
  SubscriptionLoader.fetchAndParse = async () => response('fresh');
  return { subs, snapshots, release: first.resolve, persisted, failedFlushes };
}
async function assertRestored(subs, persisted, ids, activeId) {
  const restored = new Subscriptions({ getString: (key, fallback) => persisted.get(key) ?? fallback }, '/offline', log);
  await restored.init();
  assert.equal(persisted.get(KEY_ACTIVE_ID), activeId);
  assert.deepEqual(JSON.parse(persisted.get(KEY_REGISTRY)).map(row => row.id), ids);
  for (const source of [subs, restored]) {
    assert.deepEqual(source.list().map(row => row.id), ids);
    assert.equal(source.getActiveId(), activeId);
  }
  assert.deepEqual(restored.list().map(row => [row.updatedAt, row.nodeCount, row.enabled]),
    subs.list().map(row => [row.updatedAt, row.nodeCount, row.enabled]));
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
test('a completed batch slot superseded while waiting for another provider is not counted', async () => {
  const subs = subscriptions('first', 'second');
  await subs.init();
  const waiting = deferred();
  let calls = 0;
  SubscriptionLoader.fetchAndParse = async () => ++calls === 2 ? waiting.promise : response('revision' + calls);
  const batch = subs.refreshAllSubscriptions(1);
  await settle();
  assert.equal(calls, 2);
  assert.equal((await subs.refreshSubscription('first')).ok, true);
  waiting.resolve(response('other'));
  const summary = await batch;
  assert.equal(summary.succeeded, 1);
  assert.deepEqual(summary.failedNames, ['first']);
  assert.equal(subs.dataCache.get('first').proxies[0].name, 'revision3');
});
test('a failed manual fallback cannot orphan a published batch YAML, even if the other provider fails', async () => {
  for (const failFlush of [false, true]) {
    disk.clear();
    const { subs, snapshots, persisted, release, failedFlushes } = await heldRegistry('A', 'B');
    subs.records[0].nodeCount = 1;
    persisted.set(KEY_REGISTRY, JSON.stringify(subs.list()));
    if (failFlush) failedFlushes.add(1);
    release();
    const waiting = deferred();
    const fresh = response('first');
    fresh.rawYaml = 'proxies:\n' + ['first', 'second'].map(name =>
      node(name).lines.map(line => '  ' + line).join('\n')).join('\n');
    fresh.data = SubscriptionLoader.parseYaml(fresh.rawYaml);
    let requests = 0;
    SubscriptionLoader.fetchAndParse = async url => {
      if (url.endsWith('/B')) return waiting.promise;
      return ++requests === 1 ? fresh : { ok: false };
    };
    const subject = coordinator(subs, ['publishRefreshedPool', 'refreshSubscription', 'refreshActiveSubscription'], {
      DEFAULT_REFRESH_CONCURRENCY: 2, ...load('core/ProxyRecoveryPolicy')
    });
    const refresh = subs.refreshAllSubscriptions.bind(subs);
    let summary;
    subs.refreshAllSubscriptions = async count => (summary = await refresh(count));
    const batch = subject.refreshActiveSubscription();
    await settle();
    assert.equal(subs.records[0].nodeCount, 2);
    assert.equal(disk.get(subs.cachePath('A')), fresh.rawYaml);
    await subject.refreshSubscription('A');
    assert.match(subject.messages[0], /保留本地缓存/);
    assert.equal(subject.notifications, 0);
    waiting.resolve({ ok: false });
    await batch;
    assert.equal(summary.succeeded, 0);
    assert.deepEqual(summary.failedNames, ['A', 'B']);
    assert.equal(snapshots.length, 1);
    assert.equal(snapshots[0].get(KEY_ACTIVE_ID), 'A');
    assert.equal(subs.registrySavePending, failFlush);
    assert.equal(summary.registrySaveFailed === true, failFlush);
    assert.equal(subject.messages.at(-1).includes('保存失败'), failFlush);
    assert.doesNotMatch(subject.messages.at(-1), /已刷新|已更新 0/);
    assert.deepEqual([subject.notifications, subject.publications, subject.prewarms], [1, 1, 0]);
    assert.equal(await subs.retryPendingRegistrySave(), true);
    assert.equal(snapshots.length, failFlush ? 2 : 1);
    assert.equal(requests, 2);
    await assertRestored(subs, persisted, ['A', 'B'], 'A');
    disk.delete(subs.parsedCachePath('A'));
    const restart = new Subscriptions({ getString: (key, fallback) => persisted.get(key) ?? fallback }, '/offline', log);
    await restart.init();
    assert.equal((await restart.getActiveData()).proxies.length, 2);
    assert.equal(restart.getActive().nodeCount, 2);
  }
});
test('a completed rename still owns its metadata if superseded during raw or parsed file acknowledgement', async () => {
  for (const phase of ['raw', 'parsed']) {
    for (const replacement of ['fallback', 'fresh', 'memory']) {
      disk.clear();
      const { subs, snapshots, persisted, release } = await heldRegistry('A', 'B');
      release();
      subs.dataCache.set('A', parsed('old'));
      const entered = deferred(), resume = deferred(), last = deferred();
      SubscriptionLoader.fetchAndParse = async url => url.endsWith('/B') ? last.promise : response('fresh');
      const io = kit['@kit.CoreFileKit'].fileIo;
      const rename = io.rename;
      const pauseAt = phase === 'raw' ? subs.cachePath('A') : subs.parsedCachePath('A');
      io.rename = async (from, to) => {
        await rename(from, to);
        if (to === pauseAt) { entered.resolve(); await resume.promise; }
      };
      try {
        const batch = subs.refreshAllSubscriptions(2);
        await entered.promise;
        assert.equal(disk.get(subs.cachePath('A')), response('fresh').rawYaml);
        const next = response('newer');
        next.data.proxies.push(node('other'));
        if (replacement === 'memory') next.rawYaml = '';
        SubscriptionLoader.fetchAndParse = async () => replacement === 'fallback' ? { ok: false } : next;
        const manual = subs.refreshSubscription('A');
        await settle();
        resume.resolve();
        const result = await manual;
        last.resolve({ ok: false });
        const summary = await batch;
        assert.equal(result.fromCache === true, replacement === 'fallback');
        assert.equal(result.memoryOnly === true, replacement === 'memory');
        assert.equal(summary.succeeded, 0);
        assert.equal(summary.poolChanged === true, replacement === 'fallback');
        assert.equal(subs.dataCache.get('A').proxies[0].name, replacement === 'fallback' ? 'fresh' : 'newer');
        assert.equal(subs.getActive().nodeCount, replacement === 'fresh' ? 2 : 1);
        assert.equal(disk.get(subs.cachePath('A')), replacement === 'fresh' ? next.rawYaml : response('fresh').rawYaml);
        assert.equal(snapshots.length, 1);
        await assertRestored(subs, persisted, ['A', 'B'], 'A');
      } finally {
        resume.resolve();
        last.resolve({ ok: false });
        io.rename = rename;
      }
    }
  }
});
test('only surviving publications own the batch save and pool notification', async () => {
  for (const replacement of ['fresh', 'memory', 'removed', 'fallback']) {
    disk.clear();
    const { subs, snapshots, persisted, release } = await heldRegistry('A', 'B');
    release();
    const waiting = deferred();
    SubscriptionLoader.fetchAndParse = async url => url.endsWith('/B') ? waiting.promise : response('original');
    if (replacement === 'fallback') subs.writeRawYaml = async () => false;
    const batch = subs.refreshAllSubscriptions(1);
    await settle();
    assert.equal(subs.dataCache.get('A').proxies[0].name, 'original');
    if (replacement === 'removed') {
      await subs.remove('A');
    } else {
      if (replacement === 'memory') subs.writeRawYaml = async () => false;
      SubscriptionLoader.fetchAndParse = async () => replacement === 'fallback' ? { ok: false } : response('later');
      const manual = await subs.refreshSubscription('A');
      assert.equal(manual.fromCache === true, replacement === 'fallback');
      assert.equal(manual.memoryOnly === true, replacement === 'memory');
    }
    waiting.resolve({ ok: false });
    const summary = await batch;
    assert.equal(summary.succeeded, 0);
    assert.equal(summary.poolChanged === true, replacement === 'fallback');
    assert.equal(snapshots.length, replacement === 'fallback' ? 0 : 1);
    const removed = replacement === 'removed';
    await assertRestored(subs, persisted, removed ? ['B'] : ['A', 'B'], removed ? 'B' : 'A');
  }
});
test('a manual fallback while a single publication flushes still applies the retained pool once', async () => {
  const { subs, snapshots, release } = await heldRegistry('A');
  subs.records[0].updatedAt = 1;
  let reloads = 0;
  SubscriptionUpdater.lastCheckAt = 0;
  const round = SubscriptionUpdater.maybeUpdate(subs, () => false, async () => { reloads++; return true; });
  await settle();
  assert.equal(snapshots.length, 1);
  SubscriptionLoader.fetchAndParse = async () => ({ ok: false });
  assert.equal((await subs.refreshSubscription('A')).fromCache, true);
  release();
  assert.equal((await round).updated, true);
  assert.equal(reloads, 1);
  assert.equal(snapshots.length, 1);
  SubscriptionUpdater.lastCheckAt = 0;
});
test('timed refresh consumes retained publications, not failed batches with no new pool', async () => {
  const { ProxyManagerImpl } = load('core/ProxyManager');
  const { ProxyRuntimeState } = require(path.join(root, 'contracts/ProxyContracts.ets'));
  const manager = new ProxyManagerImpl(log);
  Object.assign(manager, { appForeground: true, state: ProxyRuntimeState.RUNNING, poolTasksStopped: false,
    isKernelLifecycleBusy: () => false, schedulePendingLifecycleDrain() {} });
  const version = manager.downloadedPoolVersion;
  for (const poolChanged of [false, true]) {
    manager.subs = { refreshAllSubscriptions: async () => ({ succeeded: 0, poolChanged }) };
    await manager.silentTimedPoolRefresh(manager.lifecycleGeneration);
    assert.equal(manager.downloadedPoolVersion, version + Number(poolChanged));
  }
});
test('fallback and memory-only refreshes do not rewrite metadata or advance last success', async () => {
  const subs = subscriptions('first');
  await subs.init();
  let persisted = 0;
  subs.persist = async () => { persisted++; return true; };
  subs.dataCache.set('first', parsed('old'));
  SubscriptionLoader.fetchAndParse = async () => ({ ok: false });
  assert.equal((await subs.refreshSubscription('first')).fromCache, true);
  SubscriptionLoader.fetchAndParse = async () => response('new');
  subs.writeRawYaml = async () => false;
  assert.equal((await subs.refreshSubscription('first')).memoryOnly, true);
  assert.equal(persisted, 0);
  assert.equal(subs.records[0].updatedAt, 0);
  assert.equal(subs.dataCache.get('first').proxies[0].name, 'new');
});
test('metadata write rejection stays distinct from both a lost node cache and a successful save', async () => {
  const subs = subscriptions('first');
  await subs.init();
  let durableWrites = 0;
  subs.prefs = { async putStringDurable() { durableWrites++; throw Error('offline fixture'); },
    async putString() { assert.fail('must observe durable write result'); } };
  SubscriptionLoader.fetchAndParse = async () => response('fresh');
  const result = await subs.refreshSubscription('first');
  assert.equal(result.ok, true);
  assert.equal(result.registrySaveFailed, true);
  assert.equal(result.memoryOnly, undefined);
  assert.equal(result.fromCache, undefined);
  assert.equal(subs.dataCache.get('first').proxies[0].name, 'fresh');
  const batch = await subs.refreshAllSubscriptions(1);
  assert.equal(batch.succeeded, 1);
  assert.equal(batch.registrySaveFailed, true);
  assert.equal(durableWrites, 4);
});
test('neither missing preferences nor a buffered putString confirms registry persistence', async () => {
  for (const prefs of [null, { async putString() {} }, new PreferencesStore()]) {
    const subs = subscriptions('first');
    await subs.init();
    subs.prefs = prefs;
    SubscriptionLoader.fetchAndParse = async () => response('fresh');
    const result = await subs.refreshSubscription('first');
    assert.equal(result.registrySaveFailed, true);
    assert.equal(result.memoryOnly, undefined);
    assert.equal(disk.get(subs.cachePath('first')), response('fresh').rawYaml);
    const batch = await subs.refreshAllSubscriptions(1);
    assert.equal(batch.succeeded, 1);
    assert.equal(batch.registrySaveFailed, true);
  }
});
test('registry and active ID settle together even when either key rejects first', async () => {
  for (const failedKey of [KEY_REGISTRY, KEY_ACTIVE_ID]) {
    const subs = subscriptions('first');
    await subs.init();
    const pending = deferred();
    const keys = [];
    subs.prefs = { async putStringDurable(key) {
      keys.push(key);
      if (key === failedKey) throw Error('private fixture');
      await pending.promise;
    } };
    SubscriptionLoader.fetchAndParse = async () => response('fresh');
    let completed = false;
    const refresh = subs.refreshSubscription('first').then(result => { completed = true; return result; });
    await settle();
    assert.deepEqual(keys, [KEY_REGISTRY, KEY_ACTIVE_ID]);
    assert.equal(completed, false);
    pending.resolve();
    assert.equal((await refresh).registrySaveFailed, true);
  }
});
test('cold callers share one migration and a late cipher cannot outlive its removed subscription', async () => {
  const pending = deferred();
  const persisted = new Map([[KEY_REGISTRY, JSON.stringify(subscriptions('A', 'B').list())], [KEY_ACTIVE_ID, 'A']]);
  let reads = 0;
  let encryptions = 0;
  let writes = 0;
  const prefs = {
    getString(key, fallback) { reads++; return persisted.get(key) ?? fallback; },
    async putStringDurable(key, value) { writes++; persisted.set(key, value); }
  };
  const subs = new Subscriptions(prefs, '/offline', log, { async encryptString() {
    if (++encryptions === 1) await pending.promise;
    return 'fixture-cipher';
  } });
  const startup = subs.init();
  const removal = subs.remove('A');
  const duplicate = subs.remove('A');
  await settle();
  assert.deepEqual([reads, encryptions, writes], [2, 1, 0]);
  pending.resolve();
  await Promise.all([startup, removal, duplicate]);
  assert.deepEqual([reads, encryptions, writes], [2, 2, 4]);
  assert.equal(subs.hasRefreshableSource('A'), false);
  assert.equal(subs.encryptedUrls.has('A'), false);
  assert.equal(subs.pendingRemovals.size, 0);
  await assertRestored(subs, persisted, ['B'], 'B');
});
test('cold start normalizes an orphan active id without overwriting an unreadable registry', async () => {
  for (const raw of [JSON.stringify(subscriptions('B').list()), '[]', '{']) {
    const persisted = new Map([[KEY_REGISTRY, raw], [KEY_ACTIVE_ID, 'A']]);
    const subs = new Subscriptions({
      getString: (key, fallback) => persisted.get(key) ?? fallback,
      async putStringDurable(key, value) { persisted.set(key, value); }
    }, '/offline', log);
    await subs.init();
    const hasRecord = subs.list().length !== 0;
    assert.equal(subs.getActiveId(), hasRecord ? 'B' : '');
    assert.equal(subs.registrySavePending, hasRecord);
    assert.equal(await subs.retryPendingRegistrySave(), true);
    if (hasRecord) await assertRestored(subs, persisted, ['B'], 'B');
    else assert.equal(persisted.get(KEY_REGISTRY), raw);
  }
});
function activationSubject(subs) {
  const queue = require(path.join(root, 'app/ProxyLifecycleQueue.ets'));
  const contracts = require(path.join(root, 'contracts/ProxyContracts.ets'));
  const helpers = require(path.join(root, 'app/CoordinatorHelpers.ets'));
  const subject = coordinator(subs, ['activateSubscription', 'runActivateSubscriptionTransition',
    'subscriptionTransitionOutcome'], {
    ...queue, ...contracts, ...helpers, ...load('subscription/Subscriptions'), TAG: 'fixture',
    CoreServices: { logger: log }, buildKernelReloadOutcome: (restarted, busy) => ({ restarted, busy })
  });
  return Object.assign(subject, {
    lifecycleQueue: new queue.ProxyLifecycleQueue(() => false, { maxBusyRetries: 0 }),
    applies: 0, refreshGateView() {}, errText: () => 'fixture',
    proxyManager: { isBusy: () => false, getSnapshot: () => ({ state: contracts.ProxyRuntimeState.STOPPED }) },
    async applyKernelConfigChange() { this.applies++; return { restarted: true, busy: false }; }
  });
}
test('missing activation targets return SKIPPED without a write or a pending retry', async () => {
  const { subs, snapshots, release } = await heldRegistry('A');
  release();
  for (const staleId of ['', 'removed', 'a']) {
    assert.equal(await subs.setActive(staleId), SubscriptionActivation.SKIPPED);
    await subs.remove(staleId);
  }
  assert.equal(subs.getActiveId(), 'A');
  assert.equal(snapshots.length, 0);
  assert.equal(subs.registrySavePending, false);
  assert.equal(subs.registryWrite, null);
  assert.equal(subs.pendingRemovals.size, 0);
});
test('queued activation after confirmed deletion skips cache reads, kernel apply and success toast', async () => {
  const { subs, snapshots, persisted, release } = await heldRegistry('A', 'B');
  const subject = activationSubject(subs);
  let reads = 0;
  subs.getActiveData = async () => { reads++; return null; };
  const deletion = subs.remove('B');
  await settle();
  const activation = subject.activateSubscription('B');
  await settle();
  assert.equal(snapshots.length, 1);
  release();
  await Promise.all([deletion, activation]);
  await assertRestored(subs, persisted, ['A'], 'A');
  assert.deepEqual([reads, subject.applies, subject.publications, snapshots.length], [0, 0, 0, 1]);
  assert.deepEqual(subject.messages, []);
});
test('activation distinguishes session-only, durable and unapplied switches and retries without another apply', async () => {
  for (const failFlush of [true, false]) {
    for (const kernel of ['ok', 'busy', 'failed']) {
      const { subs, persisted, snapshots, failedFlushes, release } = await heldRegistry('A', 'B');
      const subject = activationSubject(subs);
      subject.proxyManager.isBusy = () => kernel === 'busy';
      subject.applyKernelConfigChange = async () => {
        subject.applies++;
        return { restarted: kernel === 'ok', busy: false };
      };
      if (failFlush) failedFlushes.add(1);
      release();
      await subject.activateSubscription('B');
      assert.equal(subs.getActiveId(), 'B');
      assert.equal(persisted.get(KEY_ACTIVE_ID), failFlush ? 'A' : 'B');
      assert.equal(subs.registrySavePending, failFlush);
      assert.equal(subject.messages.length, 1);
      const message = subject.messages[0];
      assert.equal(message.includes('仅本次'), failFlush);
      assert.equal(message.includes('保存失败'), failFlush);
      assert.equal(message.includes('已切换当前订阅'), !failFlush);
      assert.equal(message.includes('内核'), kernel !== 'ok');
      assert.equal(await subs.retryPendingRegistrySave(), true);
      await assertRestored(subs, persisted, ['A', 'B'], 'B');
      assert.equal(snapshots.length, failFlush ? 2 : 1);
      assert.equal(subject.applies, kernel === 'busy' ? 0 : 1);
    }
  }
});
test('a stale activation never applies after a delayed cache read or toasts after a delayed reload', async () => {
  for (const phase of ['read', 'apply']) {
    for (const stale of ['delete', 'dispose', 'replace']) {
      const { subs, release } = await heldRegistry('A', 'B');
      const subject = activationSubject(subs);
      release();
      const gate = deferred(), entered = deferred();
      if (phase === 'read') {
        subs.getActiveData = async () => { entered.resolve(); await gate.promise; return null; };
      } else {
        subject.applyKernelConfigChange = async () => {
          subject.applies++;
          entered.resolve();
          await gate.promise;
          return { restarted: true, busy: false };
        };
      }
      const switchToB = subject.activateSubscription('B');
      await entered.promise;
      if (stale === 'delete') await subs.remove('B');
      if (stale === 'dispose') subject.disposed = true;
      if (stale === 'replace') subject.subs = subscriptions('C');
      gate.resolve();
      await switchToB;
      assert.equal(subject.applies, phase === 'read' ? 0 : 1);
      assert.equal(subject.publications, 0);
      assert.deepEqual(subject.messages, []);
    }
  }
});
test('queued refreshes cannot undo a later activation on the real preference pump', async () => {
  const { subs, snapshots, release, persisted } = await heldRegistry('A', 'B');
  const first = subs.refreshSubscription('A');
  await settle();
  const second = subs.refreshSubscription('B');
  await settle();
  const activation = subs.setActive('B');
  await settle();
  assert.equal(snapshots.length, 1);
  release();
  await Promise.all([first, second, activation]);
  await assertRestored(subs, persisted, ['A', 'B'], 'B');
  assert.deepEqual(snapshots.map(snapshot => snapshot.get(KEY_ACTIVE_ID)), ['A', 'A', 'B']);
});
test('removal commits before a queued refresh builds its snapshot', async () => {
  const { subs, release, persisted } = await heldRegistry('A', 'B');
  const removal = subs.remove('A');
  await settle();
  const refresh = subs.refreshSubscription('B');
  await settle();
  release();
  await removal;
  assert.equal((await refresh).ok, true);
  assert.ok(subs.list()[0].updatedAt > 0);
  await assertRestored(subs, persisted, ['B'], 'B');
});
test('two overlapping removals compose even when the last subscription disappears', async () => {
  for (const remaining of [[], ['C']]) {
    const { subs, release, persisted } = await heldRegistry('A', 'B', ...remaining);
    const first = subs.remove('A');
    await settle();
    const second = subs.remove('B');
    await settle();
    release();
    await Promise.all([first, second]);
    await assertRestored(subs, persisted, remaining, remaining[0] ?? '');
  }
});
test('removal cannot drop additions, revive stale UI targets or reset a queued pool toggle', async () => {
  const { subs, release, persisted } = await heldRegistry('A', 'B', 'C');
  SubscriptionLoader.parsePasted = async () => response('paste');
  const removal = subs.remove('A');
  await settle();
  const paste = subs.addSubscriptionFromText('fixture', 'paste');
  const url = subs.addSubscriptionFromUrl('https://fixture.invalid/new', 'new');
  const toggle = subs.setSubscriptionEnabled('B', false);
  const activation = subs.setActive('C');
  const staleToggle = subs.setSubscriptionEnabled('A', false);
  const staleActivation = subs.setActive('A');
  await settle();
  release();
  await Promise.all([removal, activation, staleActivation]);
  assert.equal(await toggle, true);
  assert.equal(await staleToggle, false);
  assert.equal(subs.list()[0].enabled, false);
  const added = await Promise.all([paste, url]);
  assert.ok(added.every(result => result.ok));
  const ids = subs.list().map(row => row.id);
  assert.deepEqual(ids.slice(0, 2), ['B', 'C']);
  assert.deepEqual(ids.slice(2).sort(), added.map(result => result.record.id).sort());
  await assertRestored(subs, persisted, ids, 'C');
});
test('concurrent registry snapshots serialize so an older write cannot overwrite a newer one', async () => {
  const subs = subscriptions('old');
  const gates = [];
  const persisted = new Map();
  let current = null;
  subs.prefs = { putStringDurable(key, value) {
    if (key === KEY_REGISTRY) {
      current = { registry: value, active: '', waiters: [] };
      current.finish = () => {
        persisted.set(KEY_REGISTRY, current.registry);
        persisted.set(KEY_ACTIVE_ID, current.active);
        for (const resolve of current.waiters) { resolve(); }
      };
      gates.push(current);
    } else {
      current.active = value;
    }
    const group = current;
    return new Promise(resolve => { group.waiters.push(resolve); });
  } };
  const oldRecord = { id: 'old', name: 'old', url: '', enabled: true,
    updatedAt: 1, nodeCount: 1, updateIntervalHours: 6, active: true };
  const newRecord = { id: 'new', name: 'new', url: '', enabled: true,
    updatedAt: 2, nodeCount: 1, updateIntervalHours: 6, active: true };
  subs.records = [oldRecord];
  const first = subs.persist();
  await settle();
  const second = subs.persist();
  await settle();
  assert.equal(gates.length, 1);
  subs.records = [newRecord];
  subs.activeId = 'new';
  subs.encryptedUrls.set('new', 'fixture-cipher');
  gates[0].finish();
  await settle();
  assert.equal(gates.length, 2);
  assert.equal(JSON.parse(gates[0].registry)[0].id, 'old');
  assert.equal(gates[0].active, 'old');
  newRecord.updatedAt = 3;
  subs.encryptedUrls.delete('new');
  gates[1].finish();
  await Promise.all([first, second]);
  assert.equal(JSON.parse(persisted.get(KEY_REGISTRY))[0].id, 'new');
  assert.equal(JSON.parse(persisted.get(KEY_REGISTRY))[0].updatedAt, 2);
  assert.equal(JSON.parse(persisted.get(KEY_REGISTRY))[0].urlEncrypted, 'fixture-cipher');
  assert.equal(persisted.get(KEY_ACTIVE_ID), 'new');
});
test('two failed shared flushes retain the refreshed timestamp and the rejected removal for retry', async () => {
  const { subs, release, persisted, failedFlushes, snapshots } = await heldRegistry('A', 'B');
  failedFlushes.add(1);
  failedFlushes.add(2);
  const refresh = subs.refreshSubscription('B');
  await settle();
  const removal = assert.rejects(subs.remove('A'), /not persisted/);
  await settle();
  release();
  await removal;
  assert.equal((await refresh).registrySaveFailed, true);
  assert.equal(snapshots.length, 2);
  assert.ok(subs.list()[1].updatedAt > 0);
  assert.equal(JSON.parse(persisted.get(KEY_REGISTRY))[1].updatedAt, 0);
  assert.equal(subs.registrySavePending, true);
  assert.equal(await subs.retryPendingRegistrySave(), true);
  assert.equal(snapshots.length, 3);
  assert.equal(subs.registrySavePending, false);
  await assertRestored(subs, persisted, ['A', 'B'], 'A');
});
async function checkRegistryPair(refreshFailures, removalFailures, order) {
  const subs = subscriptions('A', 'B');
  await subs.init();
  const persisted = new Map([[KEY_REGISTRY, JSON.stringify(subs.list())], [KEY_ACTIVE_ID, 'A']]);
  const keys = [KEY_REGISTRY, KEY_ACTIVE_ID];
  const calls = [];
  const failures = [refreshFailures, removalFailures];
  subs.prefs = { async putStringDurable(key, value) {
    const round = Math.floor(calls.length / 2);
    const gate = deferred();
    calls.push({ key, value, release: gate.resolve });
    if (round < failures.length) {
      await gate.promise;
      if (failures[round].includes(key)) throw Error('fixture');
    }
    persisted.set(key, value);
  } };
  SubscriptionLoader.fetchAndParse = async () => response('fresh');
  disk.set(subs.cachePath('A'), 'old');
  subs.dataCache.set('A', parsed('old'));
  const refresh = subs.refreshSubscription('B');
  await settle();
  const removal = subs.remove('A').then(() => true, error => {
    assert.match(error.message, /not persisted/);
    return false;
  });
  for (const round of [0, 1]) {
    await settle();
    const pair = calls.slice(round * 2);
    assert.deepEqual(pair.map(call => call.key), keys);
    assert.deepEqual(JSON.parse(pair[0].value).map(row => row.id), round === 0 ? ['A', 'B'] : ['B']);
    assert.equal(pair[1].value, round === 0 ? 'A' : 'B');
    pair[order[0]].release();
    await settle();
    assert.equal(calls.length, (round + 1) * 2, 'a half-settled pair still owns the queue');
    assert.equal(subs.getActiveId(), 'A');
    assert.equal(disk.has(subs.cachePath('A')), true);
    pair[order[1]].release();
  }
  const removed = removalFailures.length === 0;
  assert.equal(await removal, removed);
  assert.equal((await refresh).registrySaveFailed === true, refreshFailures.length !== 0);
  assert.equal(subs.dataCache.has('A'), !removed);
  assert.equal(disk.has(subs.cachePath('A')), !removed);
  assert.equal(calls.length, removalFailures.length === 1 ? 6 : 4);
  assert.equal(subs.registrySavePending, removalFailures.length === 2);
  if (subs.registrySavePending) assert.equal(await subs.retryPendingRegistrySave(), true);
  assert.equal(calls.length, removed ? 4 : 6);
  assert.equal(subs.registrySavePending, false);
  await assertRestored(subs, persisted, removed ? ['B'] : ['A', 'B'], removed ? 'B' : 'A');
}
test('32 independent two-key combinations: refresh B then delete A, four outcomes per pair, both completion orders', async () => {
  const outcomes = [[], [KEY_REGISTRY], [KEY_ACTIVE_ID], [KEY_REGISTRY, KEY_ACTIVE_ID]];
  let checked = 0;
  for (const refresh of outcomes) {
    for (const removal of outcomes) {
      for (const order of [[0, 1], [1, 0]]) {
        disk.clear();
        await checkRegistryPair(refresh, removal, order);
        checked++;
      }
    }
  }
  assert.equal(checked, 32);
});
async function checkRegistryInterleavings(faultMasks) {
  const orders = [
    ['remove', 'refresh', 'activate'], ['remove', 'activate', 'refresh'],
    ['refresh', 'remove', 'activate'], ['refresh', 'activate', 'remove'],
    ['activate', 'remove', 'refresh'], ['activate', 'refresh', 'remove']
  ];
  let checked = 0;
  for (const order of orders) {
    for (let failedWrites = 0; failedWrites < faultMasks; failedWrites++) {
      disk.clear();
      const subs = subscriptions('A', 'B', 'C');
      await subs.init();
      const persisted = new Map([[KEY_REGISTRY, JSON.stringify(subs.list())], [KEY_ACTIVE_ID, 'A']]);
      const first = deferred();
      const keys = [];
      subs.prefs = { async putStringDurable(key, value) {
        const position = keys.length;
        keys.push(key);
        if (position < 2) await first.promise;
        if (failedWrites & (1 << position)) throw Error('fixture');
        persisted.set(key, value);
      } };
      SubscriptionLoader.fetchAndParse = async () => response('fresh');
      const scenario = `${order.join(' -> ')}, failure mask ${failedWrites}`;
      let expectedWrites = 0;
      let shouldRemove = false;
      const tasks = [];
      for (const action of order) {
        const failedKeys = (failedWrites >> expectedWrites) & 3;
        expectedWrites += 2;
        if (action === 'remove') {
          shouldRemove = failedKeys === 0;
          if (failedKeys === 1 || failedKeys === 2) expectedWrites += 2;
          const removal = subs.remove('A');
          tasks.push(shouldRemove ? removal : assert.rejects(removal, /not persisted/, scenario));
        } else if (action === 'refresh') {
          tasks.push(subs.refreshSubscription('B').then(result => {
            assert.equal(result.ok, true, scenario);
            assert.equal(result.registrySaveFailed === true, failedKeys !== 0, scenario);
          }));
        } else {
          const expected = failedKeys === 0 ? SubscriptionActivation.DURABLE : SubscriptionActivation.SESSION_ONLY;
          tasks.push(subs.setActive('C').then(result => assert.equal(result, expected, scenario)));
        }
        await settle();
        assert.equal(keys.length, 2);
      }
      first.resolve();
      await Promise.all(tasks);
      assert.equal(keys.length, expectedWrites, scenario);
      const pending = ((failedWrites >> (expectedWrites - 2)) & 3) !== 0;
      assert.equal(subs.registrySavePending, pending, scenario);
      if (pending) {
        const retryFails = ((failedWrites >> expectedWrites) & 3) !== 0;
        assert.equal(await subs.retryPendingRegistrySave(), !retryFails);
        assert.equal(subs.registrySavePending, retryFails);
        if (retryFails) assert.equal(await subs.retryPendingRegistrySave(), true);
        expectedWrites += retryFails ? 4 : 2;
      }
      assert.equal(keys.length, expectedWrites, scenario);
      assert.equal(subs.registrySavePending, false);
      assert.equal(subs.registryWrite, null);
      assert.equal(subs.pendingRemovals.size, 0);
      assert.deepEqual(keys, Array(keys.length / 2).fill([KEY_REGISTRY, KEY_ACTIVE_ID]).flat());
      await assertRestored(subs, persisted, shouldRemove ? ['B', 'C'] : ['A', 'B', 'C'], 'C');
      checked++;
    }
  }
  return checked;
}
test('384 interleavings converge after retry across activation, removal and refresh', async () => {
  assert.equal(await checkRegistryInterleavings(64), 384);
});
test('1536 interleavings cover eight write faults including compensation and retry failure', async () => {
  assert.equal(await checkRegistryInterleavings(256), 1536);
});
test('failed compensation retains both caches and retries the live pair, not the rejected deletion', async () => {
  for (const failedKey of [KEY_REGISTRY, KEY_ACTIVE_ID]) {
    const subs = subscriptions('A', 'B');
    await subs.init();
    const persisted = new Map([[KEY_REGISTRY, JSON.stringify(subs.list())], [KEY_ACTIVE_ID, 'A']]);
    const paths = [subs.cachePath('A'), subs.parsedCachePath('A')];
    for (const cache of paths) disk.set(cache, 'old');
    let writes = 0;
    subs.prefs = { async putStringDurable(key, value) {
      writes++;
      if (writes <= 2 ? key === failedKey : writes <= 4) throw Error('fixture');
      persisted.set(key, value);
    } };
    await assert.rejects(subs.remove('A'), /not persisted/);
    assert.equal(writes, 4);
    assert.ok(paths.every(cache => disk.get(cache) === 'old'));
    assert.equal(subs.registrySavePending, true);
    assert.equal(await subs.retryPendingRegistrySave(), true);
    assert.equal(writes, 6);
    assert.equal(subs.registrySavePending, false);
    await assertRestored(subs, persisted, ['A', 'B'], 'A');
  }
});
test('real preference facade waits for shared flush, rolls back failure and retries locally after backoff', async () => {
  const subs = subscriptions('first');
  await subs.init();
  const prefs = new PreferencesStore();
  const memory = new Map([[KEY_REGISTRY, '[]'], [KEY_ACTIVE_ID, 'old']]);
  let persisted = new Map(memory);
  const gates = [];
  prefs.store = {
    getSync: (key, fallback) => memory.get(key) ?? fallback, hasSync: key => memory.has(key),
    putSync: (key, value) => memory.set(key, value), deleteSync: key => memory.delete(key),
    flush: () => new Promise((resolve, reject) => {
      const snapshot = new Map(memory);
      gates.push({ commit() { persisted = snapshot; resolve(); }, fail() { reject(Error('fixture')); } });
    })
  };
  subs.prefs = prefs;
  const originalNow = Date.now;
  let now = 48 * 3600000;
  Date.now = () => now;
  SubscriptionUpdater.lastCheckAt = 0;
  try {
    subs.records[0].updatedAt = 1;
    let fetches = 0;
    let reloads = 0;
    SubscriptionLoader.fetchAndParse = async () => { fetches++; return response('fresh'); };
    const update = () => SubscriptionUpdater.maybeUpdate(subs, () => false, async () => { reloads++; return true; });
    const running = update();
    await settle();
    assert.equal(gates.length, 1);
    assert.equal(JSON.parse(memory.get(KEY_REGISTRY))[0].updatedAt, now);
    assert.equal(prefs.getString(KEY_REGISTRY, ''), '[]');
    assert.equal(persisted.get(KEY_ACTIVE_ID), 'old');
    assert.equal(reloads, 0);
    gates.shift().fail();
    const result = await running;
    assert.equal(result.updated, true);
    assert.match(result.error, /订阅信息保存失败/);
    assert.deepEqual(memory, persisted);
    assert.equal(SubscriptionUpdater.lastCheckAt, now - SUBSCRIPTION_CHECK_IDLE_TTL_MS + 600000);
    now += 599999;
    assert.equal(await update(), null);
    assert.equal(gates.length, 0);
    now++;
    const poolBeforeRetry = subs.getPoolCacheStats();
    const retry = update();
    await settle();
    assert.equal(gates.length, 1);
    gates.shift().commit();
    assert.equal(await retry, null);
    assert.equal(JSON.parse(persisted.get(KEY_REGISTRY))[0].updatedAt, now - 600000);
    assert.equal(persisted.get(KEY_ACTIVE_ID), 'first');
    assert.equal(SubscriptionUpdater.lastCheckAt, now);
    assert.deepEqual(subs.getPoolCacheStats(), poolBeforeRetry);
    assert.equal(fetches, 1);
    assert.equal(reloads, 1);
  } finally {
    Date.now = originalNow;
    SubscriptionUpdater.lastCheckAt = 0;
  }
});
test('a rejected automatic update releases its owner before a replacement registry starts', async () => {
  const previousCheckAt = SubscriptionUpdater.lastCheckAt;
  SubscriptionUpdater.lastCheckAt = 0;
  const original = subscriptions('A');
  original.init = async () => { throw Error('fixture'); };
  const next = subscriptions('B');
  const begin = subs => SubscriptionUpdater.maybeUpdate(subs, () => false, async () => true);
  const failed = begin(original);
  assert.equal(begin(original), failed);
  assert.equal(SubscriptionUpdater.inFlightOwner, original);
  const overlapping = begin(next);
  assert.notEqual(overlapping, failed);
  assert.equal(await overlapping, null);
  assert.equal(await failed, null);
  assert.equal(SubscriptionUpdater.inFlightOwner, null);
  const again = begin(next);
  assert.equal(SubscriptionUpdater.inFlightOwner, next);
  await again;
  assert.equal(SubscriptionUpdater.inFlightOwner, null);
  SubscriptionUpdater.lastCheckAt = previousCheckAt;
});
test('manual save failure retries locally after ten minutes inside a persisted or in-memory eight-hour window', async () => {
  const originalNow = Date.now;
  const lastCheck = 48 * 3600000;
  let now = lastCheck;
  Date.now = () => now;
  try {
    for (const persistedThrottle of [false, true]) {
      now = lastCheck + 3600000;
      SubscriptionUpdater.lastCheckAt = persistedThrottle ? 0 : lastCheck;
      const subs = subscriptions('A', 'B');
      await subs.init();
      subs.records[0].updatedAt = 1;
      const stored = new Map();
      let calls = 0;
      let fetches = 0;
      let checks = 0;
      let reloads = 0;
      let clockWrites = 0;
      const prefs = {
        getNumber: () => persistedThrottle ? lastCheck : 0,
        async putNumber() { clockWrites++; },
        async putStringDurable(key, value) {
          if (++calls <= 4) throw Error('fixture');
          stored.set(key, value);
        }
      };
      subs.prefs = prefs;
      SubscriptionLoader.fetchAndParse = async () => { fetches++; return response('manual'); };
      const update = () => SubscriptionUpdater.maybeUpdate(subs, () => { checks++; return false; },
        async () => { reloads++; return true; }, undefined, prefs);
      assert.equal((await subs.refreshSubscription('B')).registrySaveFailed, true);
      const pool = subs.getPoolCacheStats();
      now += 599999;
      assert.equal(await update(), null);
      assert.equal(calls, 2);
      now++;
      const retry = update();
      assert.equal(update(), retry);
      assert.equal(await retry, null);
      assert.equal(calls, 4);
      assert.equal(subs.registrySavePending, true);
      now += 599999;
      assert.equal(await update(), null);
      assert.equal(calls, 4);
      now += 2400001;
      assert.equal(await update(), null);
      assert.equal(calls, 6);
      assert.equal(subs.registrySavePending, false);
      assert.equal(await update(), null);
      assert.deepEqual([calls, fetches, checks, reloads, clockWrites], [6, 1, 0, 0, 0]);
      assert.equal(SubscriptionUpdater.lastCheckAt, persistedThrottle ? 0 : lastCheck);
      assert.deepEqual(subs.getPoolCacheStats(), pool);
      await assertRestored(subs, stored, ['A', 'B'], 'A');
    }
  } finally {
    Date.now = originalNow;
    SubscriptionUpdater.lastCheckAt = 0;
  }
});
test('URL and pasted imports disclose a failed registry save without discarding cached nodes', async () => {
  const subs = subscriptions();
  await subs.init();
  const stored = new Map();
  let failing = true;
  subs.prefs = { async putStringDurable(key, value) {
    if (failing) throw Error('private fixture');
    stored.set(key, value);
  } };
  let fetches = 0;
  SubscriptionLoader.fetchAndParse = async () => { fetches++; return response('url'); };
  SubscriptionLoader.parsePasted = async () => response('paste');
  const address = 'https://fixture.invalid/provider';
  const added = await subs.addSubscriptionFromUrl(address, 'link');
  const pasted = await subs.addSubscriptionFromText('fixture', 'paste');
  const replaced = await subs.addSubscriptionFromText('fixture', 'paste', pasted.record.id);
  for (const result of [added, pasted, replaced]) {
    assert.equal(result.ok, true);
    assert.equal(result.registrySaveFailed, true);
    assert.match(result.error, /订阅信息.*保存/);
    assert.doesNotMatch(result.error, /private/);
    assert.ok(disk.has(subs.cachePath(result.record.id)));
  }
  failing = false;
  const duplicate = await subs.addSubscriptionFromUrl(address, 'link');
  assert.equal(duplicate.registrySaveFailed, undefined);
  assert.equal(duplicate.record.id, added.record.id);
  assert.equal(fetches, 1);
  assert.equal(JSON.parse(stored.get(KEY_REGISTRY)).length, 2);
});
test('a late registry failure cannot turn a superseded slot into a fresh update or a pending retry', async () => {
  for (const batch of [false, true]) {
    const subs = subscriptions('first');
    await subs.init();
    const pending = deferred();
    let calls = 0;
    subs.prefs = { async putStringDurable() {
      if (++calls <= 2) { await pending.promise; throw Error('old write'); }
    } };
    let fetches = 0;
    SubscriptionLoader.fetchAndParse = async () => response('revision' + ++fetches);
    const old = batch ? subs.refreshAllSubscriptions(1) : subs.refreshSubscription('first');
    await settle();
    assert.equal(calls, 2);
    const currentPromise = subs.refreshSubscription('first');
    await settle();
    assert.equal(calls, 2, 'the newer snapshot waits behind the older write');
    pending.resolve();
    const [current, result] = await Promise.all([currentPromise, old]);
    assert.equal(current.ok, true);
    assert.equal(current.registrySaveFailed, undefined);
    if (batch) assert.equal(result.succeeded, 0);
    else assert.equal(result.ok, false);
    assert.equal(result.registrySaveFailed, undefined);
    assert.equal(subs.registrySavePending, false);
    assert.equal(subs.dataCache.get('first').proxies[0].name, 'revision2');
  }
});
test('retry does not re-register a provider while its removal is awaiting acknowledgement', async () => {
  const subs = subscriptions('first');
  await subs.init();
  const pending = deferred();
  const snapshots = [];
  let failing = true;
  subs.prefs = { async putStringDurable(key, value) {
    if (failing) throw Error('fixture');
    if (key === KEY_REGISTRY) snapshots.push(JSON.parse(value).map(row => row.id));
    await pending.promise;
  } };
  SubscriptionLoader.fetchAndParse = async () => response('fresh');
  assert.equal((await subs.refreshSubscription('first')).registrySaveFailed, true);
  failing = false;
  const removal = subs.remove('first');
  await settle();
  SubscriptionUpdater.lastCheckAt = 0;
  const update = SubscriptionUpdater.maybeUpdate(subs, () => false, async () => true);
  await settle();
  pending.resolve();
  await Promise.all([removal, update]);
  SubscriptionUpdater.lastCheckAt = 0;
  assert.deepEqual(snapshots, [[]]);
  assert.equal(subs.registrySavePending, false);
});
test('a direct refresh of a pasted record cannot supersede its pending re-import', async () => {
  const subs = subscriptions('paste');
  await subs.init();
  subs.records[0].url = '';
  const pending = deferred();
  SubscriptionLoader.parsePasted = () => pending.promise;
  const replacing = subs.addSubscriptionFromText('fixture', 'paste', 'paste');
  await settle();
  assert.equal((await subs.refreshSubscription('paste')).ok, false);
  pending.resolve(response('replacement'));
  assert.equal((await replacing).ok, true);
});
test('duplicate deletions without durable storage preserve caches and the original retry deadline', async () => {
  for (const absent of [false, true]) {
    for (const pending of [false, true]) {
      disk.clear();
      const { subs, release, snapshots, failedFlushes, persisted } = await heldRegistry('A', 'B');
      if (pending) failedFlushes.add(1);
      release();
      await subs.refreshSubscription('A');
      const initial = new Map(disk);
      assert.ok(initial.has(subs.cachePath('A')) && initial.has(subs.parsedCachePath('A')));
      const failedAt = subs.registrySaveFailedAt;
      const durable = subs.prefs;
      let staged = 0;
      subs.prefs = absent ? null : { async putString() { staged++; } };
      await Promise.all([assert.rejects(subs.remove('A'), /not persisted/),
        assert.rejects(subs.remove('A'), /not persisted/)]);
      assert.equal(staged, 0);
      assert.equal(subs.registrySaveFailedAt, failedAt);
      assert.equal(subs.registrySavePending, pending);
      assert.equal(subs.pendingRemovals.size, 0);
      assert.equal(subs.registryWrite, null);
      assert.deepEqual(disk, initial);
      assert.equal(subs.getActiveId(), 'A');
      assert.equal(snapshots.length, 1);
      subs.prefs = durable;
      assert.equal(await subs.retryPendingRegistrySave(), true);
      await assertRestored(subs, persisted, ['A', 'B'], 'A');
    }
  }
});
test('a rejected buffered deletion retains both files and any earlier pending save across retry and restart', async () => {
  const { subs, persisted, snapshots, release } = await heldRegistry('A', 'B');
  release();
  const durable = subs.prefs;
  const buffered = new Map();
  subs.prefs = { async putString(key, value) { buffered.set(key, value); } };
  assert.equal((await subs.refreshSubscription('A')).registrySaveFailed, true);
  const prior = new Map(buffered);
  const files = [subs.cachePath('A'), subs.parsedCachePath('A')];
  const contents = files.map(name => disk.get(name));
  assert.ok(contents.every(Boolean));
  await assert.rejects(subs.remove('A'), /not persisted/);
  assert.deepEqual(buffered, prior);
  assert.equal(subs.registrySavePending, true);
  assert.deepEqual(files.map(name => disk.get(name)), contents);
  subs.prefs = durable;
  assert.equal(await subs.retryPendingRegistrySave(), true);
  assert.equal(snapshots.length, 1);
  await assertRestored(subs, persisted, ['A', 'B'], 'A');
  await subs.remove('A');
  await assertRestored(subs, persisted, ['B'], 'B');
  assert.ok(files.every(name => !disk.has(name)));
});
test('deletion during URL decryption prevents dispatch, publication and stale pool reads', async () => {
  const { subs, release } = await heldRegistry('one', 'two');
  release();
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
test('failed deletion cannot discard an earlier queued replacement after its file was published', async () => {
  const { subs, failedFlushes, persisted, release, snapshots } = await heldRegistry('A', 'paste');
  subs.records[1].url = '';
  subs.dataCache.set('paste', parsed('old'));
  disk.set(subs.cachePath('paste'), response('old').rawYaml);
  SubscriptionLoader.parsePasted = async () => response('replacement');
  const first = subs.refreshSubscription('A');
  await settle();
  const replacement = subs.addSubscriptionFromText('fixture', 'paste', 'paste');
  await settle();
  assert.equal(disk.get(subs.cachePath('paste')), response('replacement').rawYaml);
  failedFlushes.add(3);
  const removal = assert.rejects(subs.remove('paste'), /not persisted/);
  await settle();
  assert.equal((await subs.addSubscriptionFromText('later', 'paste', 'paste')).ok, false);
  release();
  await Promise.all([first, removal]);
  assert.equal((await replacement).ok, true);
  assert.equal(snapshots.length, 3);
  assert.ok(subs.list()[1].updatedAt > 0);
  assert.equal(subs.dataCache.get('paste').proxies[0].name, 'replacement');
  assert.equal(subs.pendingRemovals.size, 0);
  assert.equal(await subs.retryPendingRegistrySave(), true);
  await assertRestored(subs, persisted, ['A', 'paste'], 'A');
});
test('pending removal suppresses new network dispatch even before its registry turn', async () => {
  const { subs, release, persisted } = await heldRegistry('A', 'B');
  const activation = subs.setActive('B');
  const source = deferred();
  subs.resolveRecordUrl = () => source.promise;
  let fetches = 0;
  SubscriptionLoader.fetchAndParse = async () => { fetches++; return response('unexpected'); };
  const earlier = subs.refreshSubscription('A');
  await settle();
  const removal = subs.remove('A');
  await settle();
  source.resolve('https://fixture.invalid/A');
  assert.equal((await earlier).ok, false);
  assert.equal((await subs.refreshSubscription('A')).ok, false);
  assert.equal(fetches, 0);
  release();
  await Promise.all([activation, removal]);
  await assertRestored(subs, persisted, ['B'], 'B');
});
test('a re-import cannot race another import or resurrect a deleted target', async () => {
  const { subs, release } = await heldRegistry('paste');
  release();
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
    try {
      await run();
    } catch (error) {
      console.error('FAIL ' + name);
      throw error;
    }
    console.log('PASS ' + name);
  }
  complete = true;
})().catch(error => { console.error(error.stack); process.exitCode = 1; });
