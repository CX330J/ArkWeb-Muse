const assert = require('node:assert/strict');
const path = require('node:path');
require('./test-notification-content.cjs');
const { ValidatedPoolCache, poolNodeIdentity } = require('../entry/src/main/ets/proxy/core/ValidatedPoolCache.ets');
const now = Date.now();
const node = (name, password = 'fixture-secret') => ({ name, type: 'ss', server: 'reserved.test', port: 443,
  airport: 'fixture', lines: ['- name: ' + name, '  type: ss', '  password: ' + password] });
const cache = new ValidatedPoolCache();
cache.record(node('original'), 'original', 90, 'wifi:fixture', 'standard', 'topology', now);
cache.setMembers(['original']);
const json = cache.exportJson();
assert.ok(!json.includes('fixture-secret'));
const restored = new ValidatedPoolCache(); restored.importJson(json);
assert.equal(restored.restore([node('original')], 'wifi:fixture', 'standard', 'topology', now + 100).get('original'), 90);
assert.equal(restored.restore([node('renamed')], 'wifi:fixture', 'standard', 'topology', now + 100).get('renamed'), 90);
assert.equal(poolNodeIdentity(node('renamed')), poolNodeIdentity(node('original')));
assert.equal(restored.restore([node('original')], 'wifi:other', 'standard', 'topology', now).get('original'), 90,
  'recent exact-TTL sample from another network seeds a warm fallback');
assert.equal(restored.restore([node('original')], 'wifi:fixture', 'chained', 'topology', now).size, 0);
assert.equal(restored.restore([node('original')], 'wifi:fixture', 'standard', 'changed', now).size, 0);
assert.equal(restored.restore([node('original')], 'wifi:fixture', 'standard', 'topology', now + 86400001).size, 0);
assert.equal(restored.restore([node('original', 'new-secret')], 'wifi:fixture', 'standard', 'topology', now).size, 0);
restored.importJson(json);
assert.equal(restored.restore([], 'wifi:fixture', 'standard', 'topology', now).size, 0,
  'an empty identity subset yields an empty restored view');
assert.equal(JSON.parse(restored.exportJson()).samples.length, 1,
  'a truncated identity subset must not destructively delete still-fresh samples');
restored.importJson('{broken'); assert.equal(JSON.parse(restored.exportJson()).samples.length, 0);
const duplicateEnvelope = JSON.parse(json);
duplicateEnvelope.samples.push({ ...duplicateEnvelope.samples[0], delayMs: 70, testedAt: now + 1 });
const deduped = new ValidatedPoolCache();
deduped.importJson(JSON.stringify(duplicateEnvelope));
assert.equal(JSON.parse(deduped.exportJson()).samples.length, 1, 'legacy duplicate keys collapse on import');
assert.equal(deduped.restore([node('original')], 'wifi:fixture', 'standard', 'topology', now + 10).get('original'), 70,
  'the newest duplicate sample wins');
restored.record(node('original'), 'original', -1, '', '', '', now);
assert.equal(JSON.parse(restored.exportJson()).samples.length, 0);
restored.importJson(json); restored.importJson('{"version":2,"samples":[]}');
assert.equal(JSON.parse(restored.exportJson()).samples.length, 0, 'unsupported version clears an earlier import');
const chained = new ValidatedPoolCache();
const chainName = '落地出口 | fixture | original';
chained.record(node('original'), chainName, 120, 'wifi:fixture', 'chained', 'topology', now);
chained.record(node('original'), 'original', 20, 'wifi:fixture', 'chained', 'topology', now + 1);
const chainScores = chained.restore([node('original')], 'wifi:fixture', 'chained', 'topology', now + 100);
assert.equal(chainScores.get(chainName), 120, 'plain 1-hop result cannot replace full chain evidence');
assert.equal(chainScores.has('original'), false, 'chained samples never emit a plain-node alias');
const renamedScores = chained.restore([node('renamed')], 'wifi:fixture', 'chained', 'topology', now + 100);
assert.equal(renamedScores.has(chainName), false, 'a renamed source never revives a stale structured route');
assert.equal(renamedScores.has('renamed'), false, 'renamed chained sources never emit a plain-node alias');
assert.equal(chained.restore([node('renamed')], 'wifi:fixture', 'chained', 'topology', now + 86400000).size, 0);
const bounded = new ValidatedPoolCache();
const huge = 'x'.repeat(2048);
bounded.setMembers([huge, 'ok']);
bounded.record(node('original'), huge, 80, huge, 'standard', huge, Number.NaN);
assert.equal(JSON.parse(bounded.exportJson()).members.includes(huge), false);
assert.ok(Buffer.byteLength(bounded.exportJson(), 'utf8') <= 131072);
bounded.importJson(JSON.stringify({ version: 1, members: [huge], samples: [] }));
assert.equal(JSON.parse(bounded.exportJson()).members.length, 0);

// Cross-network fallback: exact-network samples stay first, recent Wi-Fi
// samples seed cellular probes within 45 minutes, and stale/mismatched samples
// never leak into the restored hints.
const distinctNode = (name) => ({ name, type: 'ss', server: name + '.reserved.test', port: 443,
  airport: 'fixture', lines: ['- name: ' + name, '  type: ss', '  password: ' + name] });
const cross = new ValidatedPoolCache();
const crossChain = '落地出口 | fixture | original';
cross.record(distinctNode('original'), 'original', 55, 'wifi:fixture', 'standard', 'topology', now);
cross.record(distinctNode('second'), 'second', 35, 'wifi:fixture', 'standard', 'topology', now + 1);
cross.record(distinctNode('exact'), 'exact', 95, 'cellular:fixture', 'standard', 'topology', now + 2);
const crossDetail = cross.restoreDetailed(
  [distinctNode('original'), distinctNode('second'), distinctNode('exact')], 'cellular:fixture', 'standard', 'topology', now + 100);
assert.equal(crossDetail.delays.get('exact'), 95);
assert.equal(crossDetail.exact.has('exact'), true);
assert.equal(crossDetail.exact.size, 1);
assert.equal(crossDetail.delays.size, 3, 'sparse exact-network hints fall back to recent cross-network samples');
assert.equal(crossDetail.crossNetwork.has('original'), true);
assert.equal(crossDetail.crossNetwork.has('second'), true);
assert.deepEqual(Array.from(crossDetail.delays.keys()),
  ['exact', 'second', 'original'],
  'exact-network entries are ordered ahead of faster cross-network hints');
const staleCross = new ValidatedPoolCache();
staleCross.record(node('original'), 'original', 55, 'wifi:fixture', 'standard', 'topology', now);
assert.equal(staleCross.restore([node('original')], 'cellular:fixture', 'standard', 'topology',
  now + 45 * 60 * 1000).size, 0, 'cross-network fallback expires at 45 minutes');
const chainedCross = new ValidatedPoolCache();
chainedCross.record(node('original'), crossChain, 120, 'wifi:fixture', 'chained', 'topology', now);
const chainedDetail = chainedCross.restoreDetailed(
  [node('original')], 'cellular:fixture', 'chained', 'topology', now + 60 * 1000);
assert.equal(chainedDetail.delays.get(crossChain), 120);
assert.equal(chainedDetail.crossNetwork.has(crossChain), true);
assert.equal(chainedDetail.delays.has('original'), false, 'cross-network chained hints never become plain aliases');
console.log('PASS pool restart, renamed identity, exact/cross-network fallback, expiry, configuration changes, removed nodes, malformed cache, secret exclusion, strict-chain sample separation');
