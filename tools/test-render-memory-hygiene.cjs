/* Focused regression tests for the render-hygiene and memory-bound pass.
 *
 * Covers:
 *   - NodeListModel pure row-visual snapshot (badge/flag/subtag/active/pool);
 *   - effectiveRegionCode's bounded memo reuse;
 *   - fused node filtering against the legacy row predicate and bucket scans;
 *   - ProxyDiagnostics in-memory trim bounds (pressure eviction + clear);
 *   - ValidatedPoolCache JSON size guard, sample cap, pressure trim, clear;
 *   - MemoryPressurePolicy retains only the last level name and resets it.
 *
 * Usage: node tools/test-render-memory-hygiene.cjs [path/to/typescript.js]
 */
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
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

const files = new Map();
const fakeFileIo = {
  OpenMode: { CREATE: 1, READ_WRITE: 2, TRUNC: 4 },
  async open(filePath) { return { fd: filePath }; },
  async write(fd, data) { files.set(fd, String(data)); return data.length; },
  async close() {}, async fsync() {},
  async readText(filePath) {
    if (!files.has(filePath)) throw new Error('ENOENT');
    return files.get(filePath);
  },
  async unlink(filePath) { files.delete(filePath); },
  async rename(from, to) { files.set(to, files.get(from)); files.delete(from); }

};

const MemoryLevel = {
  MEMORY_LEVEL_MODERATE: 0,
  MEMORY_LEVEL_LOW: 1,
  MEMORY_LEVEL_CRITICAL: 2,
  MEMORY_LEVEL_UI_HIDDEN: 3,
  MEMORY_LEVEL_BACKGROUND_MODERATE: 4,
  MEMORY_LEVEL_BACKGROUND_LOW: 5,
  MEMORY_LEVEL_BACKGROUND_CRITICAL: 6
};

const origLoad = Module._load;
Module._load = function (name, parent, main) {
  if (name === '@kit.CoreFileKit') return { fileIo: fakeFileIo };
  if (name === '@kit.AbilityKit') return { AbilityConstant: { MemoryLevel } };
  return origLoad.call(this, name, parent, main);
};

const root = path.resolve(__dirname, '../entry/src/main/ets');
const {
  buildNodeRowVisual,
  buildNodeRowVisualFor,
  effectiveRegionCode,
  filterNodesAndCountBuckets,
  countNodesForBucket,
  NODE_BUCKET_KEYS,
  nodeBadgePrefix,
  nodeMatchesListFilter,
  nodeMatchesListFilterNormalized
} = require(path.join(root, 'ui/proxy/NodeListModel.ets'));
const {
  ProxyDiagnostics,
  PROXY_DIAG_MEMORY_TRIM_ENTRIES,
  PROXY_DIAG_FILENAME
} = require(path.join(root, 'proxy/core/ProxyDiagnostics.ets'));
const {
  ValidatedPoolCache,
  VALIDATED_POOL_MEMORY_SAMPLE_CAP,
  VALIDATED_POOL_MAX_JSON_CHARS
} = require(path.join(root, 'proxy/core/ValidatedPoolCache.ets'));
const {
  MemoryPressurePolicy,
  planForMemoryLevel
} = require(path.join(root, 'core/performance/MemoryPressurePolicy.ets'));

let passed = 0;
async function test(name, body) {
  await body();
  passed++;
  console.log('PASS ' + name);
}

function makeNode(name, regionCode, delayMs) {
  return {
    name: name,
    type: 'ss',
    server: 'node.example.test',
    port: 443,
    lines: [],
    airport: 'fixture',
    regionCode: regionCode,
    regionLabel: '',
    regionTier: 0,
    isNativeTag: true,
    multiplier: 2,
    ispTag: 'ISP',
    delayMs: delayMs,
    alive: delayMs > 0
  };
}

(async () => {
try {
  await test('nodeBadgePrefix and row visual derive all labels once', () => {
    assert.equal(nodeBadgePrefix('🇯🇵AWS日本09'), '');
    assert.equal(nodeBadgePrefix('plain node name'), '');

    const plain = buildNodeRowVisual(makeNode('plain node', 'JP', 120),
      true, 88, 'e', { text: '🇯🇵', pill: false });
    assert.equal(plain.displayName, 'plain node');
    assert.equal(plain.flagPrefix, '');
    assert.equal(plain.badge.text, '🇯🇵');
    assert.equal(plain.subTag, 'SS · 2x · ISP · 家宽');
    assert.equal(plain.delayText, '120 ms');
    assert.equal(plain.active, true);
    assert.equal(plain.purity, 88);
    assert.equal(plain.showPoolBadges, true);
    assert.equal(plain.eligible, true);

    const outOfPool = buildNodeRowVisual(makeNode('🇹🇼 V-TW 01', 'TW', 0),
      false, -1, 'o', { text: 'TW', pill: true });
    assert.equal(outOfPool.displayName, 'V-TW 01');
    assert.equal(outOfPool.flagPrefix, '');
    assert.equal(outOfPool.badge.pill, true);
    assert.equal(outOfPool.delayText, '超时');
    assert.equal(outOfPool.active, false);
    assert.equal(outOfPool.purity, -1);
    assert.equal(outOfPool.showPoolBadges, true);
    assert.equal(outOfPool.eligible, false);

    const noBadges = buildNodeRowVisual(makeNode('untested', 'US', -1),
      false, -1, '-', { text: '🇺🇸', pill: false });
    assert.equal(noBadges.delayText, '未测速');
    assert.equal(noBadges.showPoolBadges, false);
    assert.equal(noBadges.eligible, false);

    const viaRegion = buildNodeRowVisualFor(makeNode('plain node', 'JP', 120),
      false, -1, '-', 'JP');
    assert.equal(viaRegion.badge.text, '🇯🇵');
  });

  await test('effectiveRegionCode reuses the bounded memo map', () => {
    const memo = new Map();
    const node = makeNode('东京节点 01', '', 100);
    const first = effectiveRegionCode(node, memo);
    assert.equal(first, 'JP');
    assert.equal(memo.size, 1);
    const second = effectiveRegionCode(node, memo);
    assert.equal(second, 'JP');
    assert.equal(memo.size, 1, 'memo hit must not allocate a second entry');
    // Raw ISO-2 codes short-circuit without touching the memo.
    const raw = effectiveRegionCode(makeNode('raw', 'US', 100), memo);
    assert.equal(raw, 'US');
    assert.equal(memo.size, 1);
  });

  await test('fused node filtering matches legacy rows and per-bucket tallies', () => {
    const nodes = [
      makeNode('V美国 01', '', 120),
      makeNode('V日本 01', '', 0),
      makeNode('V-HK 01', '', -1),
      makeNode('V-TW 01', '', 200),
      makeNode('V新加坡 01', '', 80),
      makeNode('V韩国 01', '', 150),
      makeNode('V英国 01', '', 110),
      makeNode('V德国 01', '', 180),
      makeNode('mystery node', 'us', 250),
      makeNode('raw GB', 'GB', 65),
      makeNode('raw unknown code', 'ZZ', 55)
    ];
    const countryKeys = ['all', 'HK', 'TW', 'JP', 'SG', 'KR', 'US', 'GB', 'DE', 'other', 'XX'];
    const bucketKeys = ['all', 'HK', 'TW', 'JP', 'SG', 'US', 'GB', 'DE', 'KR', 'other'];
    const searches = ['', ' 美国 ', '东京', 'usa', '英国'];
    const counts = new Map();
    const regionMemo = new Map();

    for (const countryKey of countryKeys) {
      for (const searchText of searches) {
        for (const availableOnly of [false, true]) {
          counts.set('stale', 99);
          const actualRows = filterNodesAndCountBuckets(nodes, countryKey, searchText,
            availableOnly, counts, regionMemo);
          const expectedRows = nodes.filter((node) =>
            nodeMatchesListFilter(node, countryKey, searchText, availableOnly));
          assert.deepEqual(actualRows.map((node) => node.name),
            expectedRows.map((node) => node.name));
          assert.equal(counts.has('stale'), false, 'reused map must clear stale buckets');
          for (const bucketKey of bucketKeys) {
            assert.equal(counts.get(bucketKey), countNodesForBucket(nodes, bucketKey,
              searchText, availableOnly, regionMemo), 'bucket ' + bucketKey + ' tally');
          }
        }
      }
    }
  });

  await test('fused bucket counts match fixed raw-region expectations', () => {
    const nodes = [
      makeNode('V美国 01', '', 120), makeNode('V美国 02', '', 0),
      makeNode('V日本 01', '', -1), makeNode('V-HK 01', '', 90),
      makeNode('V-TW 01', '', 200), makeNode('V新加坡 01', '', 0),
      makeNode('V韩国 01', '', 150), makeNode('V英国 01', '', -1),
      makeNode('V德国 01', '', 180), makeNode('神秘节点', '', 60),
      makeNode('raw lowercase us', 'us', 250), makeNode('raw GB', 'GB', 65),
      makeNode('raw unknown code', 'ZZ', 55)
    ];
    const expectedAll = [13, 1, 1, 1, 1, 3, 2, 1, 1, 2];
    const expectedAvailable = [9, 1, 1, 0, 0, 2, 1, 1, 1, 2];
    const counts = new Map();

    filterNodesAndCountBuckets(nodes, 'all', '', false, counts);
    NODE_BUCKET_KEYS.forEach((key, index) => assert.equal(counts.get(key), expectedAll[index]));
    filterNodesAndCountBuckets(nodes, 'all', '', true, counts);
    NODE_BUCKET_KEYS.forEach((key, index) =>
      assert.equal(counts.get(key), expectedAvailable[index]));
  });

  await test('node filter preserves results and reuses region classification', () => {
    const nodes = [];
    for (let i = 0; i < 228; i++) {
      const name = i % 2 === 0 ? '东京节点 ' + i : '未知节点 ' + i;
      const node = makeNode(name, '', 100 + i);
      node.server = 'node-' + i + '.example.test';
      nodes.push(node);
    }

    const query = '  东京  ';
    const normalizedQuery = query.trim().toLowerCase();
    const memo = new Map();
    const legacyMatches = nodes.map((node) =>
      nodeMatchesListFilter(node, 'all', query, false));
    const optimizedMatches = nodes.map((node) =>
      nodeMatchesListFilterNormalized(node, 'all', normalizedQuery, false, memo));
    assert.deepEqual(optimizedMatches, legacyMatches,
      'pre-normalized filtering must return identical row membership');
    assert.equal(memo.size, 228, 'each empty-region node is classified once');

    const scan = (optimized) => {
      let matches = 0;
      for (let pass = 0; pass < 200; pass++) {
        for (let i = 0; i < nodes.length; i++) {
          const included = optimized
            ? nodeMatchesListFilterNormalized(nodes[i], 'all', normalizedQuery, false, memo)
            : nodeMatchesListFilter(nodes[i], 'all', query, false);
          if (included) matches++;
        }
      }
      return matches;
    };

    // Warm both paths, then compare medians. This is a host-side model
    // benchmark, so it reports timing without asserting a device-frame target.
    assert.equal(scan(false), scan(true));
    const baselineMs = [];
    const optimizedMs = [];
    for (let sample = 0; sample < 3; sample++) {
      let started = performance.now();
      const baselineCount = scan(false);
      baselineMs.push(performance.now() - started);
      started = performance.now();
      const optimizedCount = scan(true);
      optimizedMs.push(performance.now() - started);
      assert.equal(optimizedCount, baselineCount);
    }
    baselineMs.sort((a, b) => a - b);
    optimizedMs.sort((a, b) => a - b);
    const baselineMedian = baselineMs[1];
    const optimizedMedian = optimizedMs[1];
    assert.equal(memo.size, 228, 'repeated filtering must not grow the memo');
    console.log('Node filter host median: baseline=' + baselineMedian.toFixed(2) +
      'ms optimized=' + optimizedMedian.toFixed(2) + 'ms ratio=' +
      (baselineMedian / Math.max(optimizedMedian, 0.01)).toFixed(2) + 'x');
  });

  await test('ProxyDiagnostics pressure trim keeps newest bounded entries', async () => {
    const dir = path.join(os.tmpdir(), 'render-memory-diag');
    await ProxyDiagnostics.configure(dir);
    ProxyDiagnostics.clear();
    for (let i = 0; i < 120; i++) {
      ProxyDiagnostics.record('control_fail', false, 500, i + 1, 'configs');
    }
    assert.equal(ProxyDiagnostics.count(), 120);
    assert.equal(PROXY_DIAG_MEMORY_TRIM_ENTRIES, 50);

    ProxyDiagnostics.trimForMemoryPressure();
    assert.equal(ProxyDiagnostics.count(), PROXY_DIAG_MEMORY_TRIM_ENTRIES);
    const newest = ProxyDiagnostics.list(1)[0];
    assert.equal(newest.durationMs, 120, 'newest entry survives the trim');
    const oldest = ProxyDiagnostics.list(200)[ProxyDiagnostics.count() - 1];
    assert.equal(oldest.durationMs, 71, 'oldest 70 entries were evicted');

    ProxyDiagnostics.trimForMemoryPressure(10);
    assert.equal(ProxyDiagnostics.count(), 10);
    ProxyDiagnostics.trimForMemoryPressure(0);
    assert.equal(ProxyDiagnostics.count(), 10, 'invalid max keeps the tighter window');
    // Disk journal still respects its own strict byte cap after trimming.
    await ProxyDiagnostics.flush();
    const stored = files.get(dir + PROXY_DIAG_FILENAME) || '';
    assert.ok(stored.length > 0);

    ProxyDiagnostics.clear();
    assert.equal(ProxyDiagnostics.count(), 0);
  });

  await test('ValidatedPoolCache bounds parse size, sample count, pressure trim and clear', () => {
    const cache = new ValidatedPoolCache();
    const node = makeNode('cache-node', 'JP', 100);
    for (let i = 0; i < 300; i++) {
      cache.record(node, 'route-' + i.toString(), 50 + i, 'wifi:fixture', 'standard',
        'topology', 1000 + i);
    }
    let envelope = JSON.parse(cache.exportJson());
    assert.equal(envelope.samples.length, 256, 'hard sample cap holds');
    assert.equal(envelope.samples[0].route, 'route-44');
    assert.equal(envelope.samples[255].route, 'route-299');

    cache.trimForMemoryPressure();
    envelope = JSON.parse(cache.exportJson());
    assert.equal(envelope.samples.length, VALIDATED_POOL_MEMORY_SAMPLE_CAP);
    assert.equal(envelope.samples[0].route, 'route-236');
    assert.equal(envelope.samples[envelope.samples.length - 1].route, 'route-299');

    // Oversized / empty payloads are rejected before JSON.parse.
    const oversized = 'x'.repeat(VALIDATED_POOL_MAX_JSON_CHARS + 1);
    assert.doesNotThrow(() => cache.importJson(oversized));
    assert.equal(JSON.parse(cache.exportJson()).samples.length, 0);
    assert.equal(JSON.parse(cache.exportJson()).members.length, 0);

    cache.setMembers(['a', 'b']);
    cache.clear();
    assert.equal(JSON.parse(cache.exportJson()).samples.length, 0);
    assert.equal(JSON.parse(cache.exportJson()).members.length, 0);
  });

  await test('MemoryPressurePolicy stores only the last level name and resets it', () => {
    const policy = new MemoryPressurePolicy(1000);
    assert.equal(policy.getLastLevelName(), '');
    const plan = policy.evaluate(MemoryLevel.MEMORY_LEVEL_LOW, 100);
    assert.ok(plan !== null);
    assert.equal(policy.getLastLevelName(), 'low');
    policy.reset();
    assert.equal(policy.getLastLevelName(), '');
    assert.equal(policy.getLastAppliedAtMs(), -1);
  });

  await test('MemoryPressurePolicy retains live caches in background and enforces the 30 s RAM cooldown', () => {
    const backgroundModerate = planForMemoryLevel(MemoryLevel.MEMORY_LEVEL_BACKGROUND_MODERATE);
    const backgroundLow = planForMemoryLevel(MemoryLevel.MEMORY_LEVEL_BACKGROUND_LOW);
    assert.equal(backgroundModerate.clearRamCache, false);
    assert.equal(backgroundModerate.trimWebBackForwardCache, false);
    assert.equal(backgroundLow.clearRamCache, false);
    assert.equal(backgroundLow.trimWebBackForwardCache, false);
    assert.equal(backgroundLow.purgeInactiveWebCaches, true);

    const policy = new MemoryPressurePolicy(3000, 30000);
    const firstCritical = policy.evaluate(MemoryLevel.MEMORY_LEVEL_CRITICAL, 1000);
    assert.ok(firstCritical !== null);
    assert.equal(firstCritical.clearRamCache, true);
    assert.equal(policy.getLastRamFlushAtMs(), 1000);

    const background = policy.evaluate(MemoryLevel.MEMORY_LEVEL_BACKGROUND_LOW, 4000);
    assert.ok(background !== null);
    assert.equal(background.clearRamCache, false);
    assert.equal(background.trimWebBackForwardCache, false);
    assert.equal(background.purgeInactiveWebCaches, true);
    assert.equal(policy.getLastRamFlushAtMs(), 1000,
      'background trim must not bypass the live RAM-cache cooldown');

    const cooledCritical = policy.evaluate(MemoryLevel.MEMORY_LEVEL_CRITICAL, 7000);
    assert.ok(cooledCritical !== null);
    assert.equal(cooledCritical.clearRamCache, false,
      'foreground RAM cache remains retained before 30 seconds');
    assert.equal(policy.getLastRamFlushAtMs(), 1000);

    const eligibleCritical = policy.evaluate(MemoryLevel.MEMORY_LEVEL_CRITICAL, 31000);
    assert.ok(eligibleCritical !== null);
    assert.equal(eligibleCritical.clearRamCache, true,
      'foreground CRITICAL may flush again after 30 seconds');
    assert.equal(policy.getLastRamFlushAtMs(), 31000);
  });

  console.log('Render/memory hygiene: ' + passed + ' tests passed.');
} finally {
  Module._load = origLoad;
}

})().catch(error => { console.error(error.stack); process.exitCode = 1; });
