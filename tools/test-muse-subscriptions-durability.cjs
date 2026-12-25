'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

require.extensions['.ets'] = (mod, filename) => {
  mod._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};

const root = path.resolve(__dirname, '../entry/src/main/ets');
const subscriptionsPath = path.join(root, 'proxy/subscription/Subscriptions.ets');
const originalLoad = Module._load;
const fileIo = {};
let nextFetchResult;
const loader = {
  SUBSCRIPTION_PARSE_OFFLOAD_CHARS: 100000,
  SubscriptionLoader: class {
    static async fetchAndParse() { return nextFetchResult; }
  },
  async parseSubscriptionYamlAsync() {
    return { proxies: [], groups: [], ruleProviders: [], rules: [] };
  }
};
Module._load = function (name, parent, main) {
  if (parent && parent.filename === subscriptionsPath) {
    if (name === '@kit.CoreFileKit') return { fileIo };
    if (name === '../chain/ChainModel') return { decodeYamlUnicodeEscapes: text => text };
    if (name === '../chain/ChainBuilder') {
      return {
        GROUP_FALLBACK: 'fallback', GROUP_NEAR: 'near', GROUP_PRIMARY: 'primary',
        GROUP_REMOTE: 'remote', GROUP_PROBE_ONLY: 'probe'
      };
    }
    if (name === '../config/ConfigBuilder') {
      return {
        AUTO_GROUP: 'auto',
        isInfoOrJunkNode: node => /套餐到期|剩余流量|traffic|expire/i.test(node.name) ||
          !node.server || node.port <= 0 || node.port > 65535,
        q: value => value,
        STANDARD_EXIT_GROUP: 'exit'
      };
    }
    if (name === '../../core/logging/SafeLogger') {
      return { appLogger: { warn() {}, error() {}, info() {} } };
    }
    if (name === '../filter/RegionDict') return { classifyNodeRegion: () => ({}) };
    if (name === './SubscriptionLoader') return loader;
  }
  return originalLoad.call(this, name, parent, main);
};

let subscriptionsModule;
try {
  subscriptionsModule = require(subscriptionsPath);
} finally {
  Module._load = originalLoad;
}

const { KEY_ACTIVE_ID, KEY_REGISTRY, Subscriptions } = subscriptionsModule;

function makeRecord(id, overrides = {}) {
  return {
    id,
    name: id,
    url: 'https://provider.example/sub',
    updatedAt: 10,
    nodeCount: 2,
    updateIntervalHours: 12,
    active: true,
    enabled: true,
    ...overrides
  };
}

function makeSubscriptions(prefs, events) {
  const subscriptions = new Subscriptions(prefs, '/cache', null);
  subscriptions.initialized = true;
  subscriptions.records = [makeRecord('removed'), makeRecord('kept')];
  subscriptions.activeId = 'removed';
  subscriptions.dataCache.set('removed', { proxies: [{ name: 'old' }], groups: [], rules: [], ruleProviders: [] });
  subscriptions.encryptedUrls.set('removed', 'encrypted-url');
  subscriptions.requestGenerations.set('removed', 4);
  subscriptions.removeCacheFile = async cachePath => { events.push('unlink:' + cachePath); };
  subscriptions.getPooledData = async () => {};
  return subscriptions;
}

async function test(name, body) {
  await body();
  console.log('PASS ' + name);
}

(async () => {
  await test('remove persists registry and active id before deleting either cache', async () => {
    const events = [];
    const persisted = new Map();
    const prefs = {
      async putString() { assert.fail('remove must use durable preference writes'); },
      async putStringDurable(key, value) {
        events.push('durable:start:' + key);
        await Promise.resolve();
        persisted.set(key, value);
        events.push('durable:done:' + key);
      }
    };
    const subscriptions = makeSubscriptions(prefs, events);

    await subscriptions.remove('removed');

    const firstUnlink = events.findIndex(event => event.startsWith('unlink:'));
    assert.ok(firstUnlink >= 0, 'both cache files should be removed after persistence');
    assert.ok(events.indexOf('durable:done:' + KEY_REGISTRY) < firstUnlink);
    assert.ok(events.indexOf('durable:done:' + KEY_ACTIVE_ID) < firstUnlink);
    assert.deepEqual(JSON.parse(persisted.get(KEY_REGISTRY)).map(record => record.id), ['kept']);
    assert.equal(persisted.get(KEY_ACTIVE_ID), 'kept');
    assert.equal(events.filter(event => event.startsWith('unlink:')).length, 2);
    assert.deepEqual(subscriptions.records.map(record => record.id), ['kept']);
    assert.equal(subscriptions.dataCache.has('removed'), false);
    assert.equal(subscriptions.encryptedUrls.has('removed'), false);
  });

  await test('failed durable registry persistence keeps in-memory and disk caches', async () => {
    const events = [];
    const prefs = {
      async putString() { assert.fail('remove must use durable preference writes'); },
      async putStringDurable(key) {
        events.push('durable:' + key);
        if (key === KEY_REGISTRY) throw new Error('simulated flush failure');
      }
    };
    const subscriptions = makeSubscriptions(prefs, events);

    await assert.rejects(subscriptions.remove('removed'), /not persisted/);

    assert.deepEqual(subscriptions.records.map(record => record.id), ['removed', 'kept']);
    assert.equal(subscriptions.activeId, 'removed');
    assert.equal(subscriptions.dataCache.has('removed'), true);
    assert.equal(subscriptions.encryptedUrls.has('removed'), true);
    assert.equal(events.some(event => event.startsWith('unlink:')), false);
  });

  await test('missing and buffered-only stores cannot stage a deletion or invalidate either cache', async () => {
    for (const buffered of [true, false]) {
      const events = [];
      const prefs = buffered ? { async putString(key) { events.push('persist:' + key); } } : null;
      const subscriptions = makeSubscriptions(prefs, events);
      await subscriptions.remove('missing');
      await assert.rejects(subscriptions.remove('removed'), /not persisted/);
      assert.deepEqual(events, []);
      assert.equal(subscriptions.getActiveId(), 'removed');
      assert.deepEqual(subscriptions.list().map(record => record.id), ['removed', 'kept']);
      assert.equal(subscriptions.dataCache.has('removed'), true);
      assert.equal(subscriptions.encryptedUrls.has('removed'), true);
      assert.equal(subscriptions.requestGenerations.get('removed'), 4);
      assert.equal(subscriptions.registrySavePending, false);
      assert.equal(subscriptions.pendingRemovals.size, 0);
    }
  });

  await test('info-only refresh preserves the last-known-good cache and metadata', async () => {
    const events = [];
    const goodData = {
      proxies: [{ name: 'working node', server: 'edge.example', port: 443 }],
      groups: [], rules: [], ruleProviders: []
    };
    const record = makeRecord('cached', { updatedAt: 123, nodeCount: 5 });
    const subscriptions = new Subscriptions({ putString: async () => {} }, '/cache', null);
    subscriptions.initialized = true;
    subscriptions.records = [record];
    subscriptions.activeId = record.id;
    subscriptions.dataCache.set(record.id, goodData);
    subscriptions.resolveRecordUrl = async () => 'https://provider.example/sub';
    subscriptions.writeRawYaml = async () => { events.push('write-yaml'); return true; };
    nextFetchResult = {
      ok: true,
      rawYaml: 'proxies:\n  - {name: 套餐到期, type: ss, server: 1.1.1.1, port: 443}',
      updateIntervalHours: 1,
      data: {
        proxies: [{ name: '套餐到期', server: '1.1.1.1', port: 443 }],
        groups: [], rules: [], ruleProviders: []
      }
    };

    const result = await subscriptions.fetchInto(record);

    assert.equal(result.ok, true);
    assert.match(result.error, /no usable proxy nodes; using local cache/);
    assert.equal(result.data, goodData);
    assert.equal(subscriptions.dataCache.get(record.id), goodData);
    assert.equal(record.updatedAt, 123);
    assert.equal(record.nodeCount, 5);
    assert.deepEqual(events, []);
  });

  await test('info-only refresh without a usable cache is rejected without writing YAML', async () => {
    const events = [];
    const record = makeRecord('empty-cache');
    const subscriptions = new Subscriptions({ putString: async () => {} }, '/cache', null);
    subscriptions.initialized = true;
    subscriptions.records = [record];
    subscriptions.activeId = record.id;
    subscriptions.resolveRecordUrl = async () => 'https://provider.example/sub';
    subscriptions.writeRawYaml = async () => { events.push('write-yaml'); return true; };
    nextFetchResult = {
      ok: true,
      rawYaml: 'proxies:\n  - {name: 套餐到期, type: ss, server: 1.1.1.1, port: 443}',
      updateIntervalHours: 1,
      data: {
        proxies: [{ name: '套餐到期', server: '1.1.1.1', port: 443 }],
        groups: [], rules: [], ruleProviders: []
      }
    };

    const result = await subscriptions.fetchInto(record);

    assert.equal(result.ok, false);
    assert.match(result.error, /contained no usable proxy nodes/);
    assert.equal(subscriptions.dataCache.has(record.id), false);
    assert.equal(record.updatedAt, 10);
    assert.equal(record.nodeCount, 2);
    assert.deepEqual(events, []);
  });
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
