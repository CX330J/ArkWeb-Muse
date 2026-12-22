'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const sdkRoot = process.env.DEVECO_HOME || (process.env.DEVECO_SDK_HOME
  ? path.dirname(process.env.DEVECO_SDK_HOME) : 'D:/DevEco Studio');
const ts = require(process.argv[2] || path.join(sdkRoot,
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));

const explorerPath = path.join(__dirname, '../entry/src/main/ets/ui/proxy/NodeExplorerView.ets');
const explorer = fs.readFileSync(explorerPath, 'utf8');
const batchSizeMatch = explorer.match(/const NODE_REBUILD_BATCH_SIZE: number = (\d+);/);
assert.ok(batchSizeMatch, 'bounded rebuild slice size exists');
const batchSize = Number(batchSizeMatch[1]);
assert.ok(batchSize > 0 && batchSize < 5000, 'rebuild yields before scanning the full test pool');
const helperMatch = explorer.match(/function filterNodeRebuildChunk\([\s\S]*?\n\}/);
assert.ok(helperMatch, 'chunked filter helper exists');
const helperSource = ts.transpileModule(helperMatch[0], {
  compilerOptions: { target: ts.ScriptTarget.ES2021 }
}).outputText;

function effectiveRegionCode(node, memo) {
  const code = node.regionCode || 'other';
  memo.set(node.name, code);
  return code;
}

function nodeMatchesListFilterNormalized(node, countryKey, search, availableOnly) {
  if (availableOnly && node.delayMs <= 0) return false;
  if (countryKey !== 'all' && node.regionCode !== countryKey) return false;
  const haystack = (node.name + ' ' + node.regionLabel + ' ' + node.type + ' ' + node.server).toLowerCase();
  return search.length === 0 || haystack.includes(search);
}

const dedicatedRegions = new Set(['US', 'JP', 'SG', 'TW', 'HK', 'KR', 'GB', 'DE']);
const filterNodeRebuildChunk = new Function('effectiveRegionCode', 'nodeMatchesListFilterNormalized',
  'NODE_REBUILD_DEDICATED_REGION_CODES', helperSource + '\nreturn filterNodeRebuildChunk;')(
  effectiveRegionCode, nodeMatchesListFilterNormalized, dedicatedRegions);
const nodes = Array.from({ length: 5000 }, (_, index) => {
  const regionCode = ['HK', 'JP', 'US', 'GB', 'DE', 'CA'][index % 6];
  return {
    name: (index % 17 === 0 ? 'Match ' : 'Node ') + index.toString().padStart(4, '0'),
    regionCode,
    regionLabel: regionCode === 'CA' ? 'Canada' : regionCode,
    type: 'ss',
    server: 'node' + index.toString() + '.example',
    delayMs: index % 4 === 0 ? 0 : index % 5 === 0 ? -1 : (index % 900) + 1
  };
});
const bucketKeys = ['all', 'HK', 'TW', 'JP', 'SG', 'US', 'GB', 'DE', 'KR', 'other'];

function runBatched(countryKey, normalizedSearch, availableOnly) {
  const rows = [];
  const counts = new Map(bucketKeys.map(key => [key, 0]));
  const memo = new Map();
  for (let start = 0; start < nodes.length; start += batchSize) {
    filterNodeRebuildChunk(nodes, start, Math.min(start + batchSize, nodes.length), countryKey,
      normalizedSearch, availableOnly, memo, rows, counts);
  }
  return { rows, counts };
}

function expectedFor(countryKey, normalizedSearch, availableOnly) {
  const rows = [];
  const counts = new Map(bucketKeys.map(key => [key, 0]));
  const dedicated = new Set(['US', 'JP', 'SG', 'TW', 'HK', 'KR', 'GB', 'DE']);
  for (const node of nodes) {
    if (availableOnly && node.delayMs <= 0) continue;
    const haystack = (node.name + ' ' + node.regionLabel + ' ' + node.type + ' ' + node.server).toLowerCase();
    if (normalizedSearch.length > 0 && !haystack.includes(normalizedSearch)) continue;
    counts.set('all', counts.get('all') + 1);
    const bucket = dedicated.has(node.regionCode) ? node.regionCode : 'other';
    counts.set(bucket, counts.get(bucket) + 1);
    if (countryKey === 'all' || (countryKey === 'other' && bucket === 'other')
      || (countryKey !== 'other' && countryKey !== 'all' && node.regionCode === countryKey)) {
      rows.push(node);
    }
  }
  return { rows, counts };
}

for (const [countryKey, search, availableOnly] of [
  ['all', '', false], ['JP', 'match', true], ['other', '', true], ['all', 'node 4', false]
]) {
  const actual = runBatched(countryKey, search, availableOnly);
  const expected = expectedFor(countryKey, search, availableOnly);
  assert.deepEqual(actual.rows.map(node => node.name), expected.rows.map(node => node.name));
  for (const key of bucketKeys) assert.equal(actual.counts.get(key), expected.counts.get(key), key);
}

assert.match(explorer, /NODE_LIST_MAX_COUNT: number = 5000/);
assert.match(explorer, /if \(this\.nodes\.length > NODE_REBUILD_BATCH_SIZE[\s\S]*?this\.rebuildDataSourceInBatches\(resetWindow, sameNodes, samePurity\)/);
assert.match(explorer, /private rebuildDataSourceInBatches[\s\S]*?generation !== this\.rebuildGeneration[\s\S]*?setTimeout\(runBatch, 0\)/);
assert.match(explorer, /aboutToAppear\(\): void \{[\s\S]*?initialRebuildPending = true[\s\S]*?postFrameCallback/);
assert.match(explorer, /if \(!this\.dataSourceReady\) \{[\s\S]*?正在准备节点列表/);
assert.match(explorer, /private applyRebuiltPartition[\s\S]*?this\.dataSourceReady = true/);
assert.match(explorer, /aboutToDisappear\(\): void \{[\s\S]*?cancelPendingNodeRebuild\(\)/);
console.log('PASS 5000-node rebuild batches preserve filter and bucket semantics and yield between slices');
