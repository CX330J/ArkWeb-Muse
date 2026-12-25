'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const root = path.resolve(__dirname, '../entry/src/main/ets/ui/proxy');
const explorerPath = path.join(root, 'NodeExplorerView.ets');
const explorer = fs.readFileSync(explorerPath, 'utf8');
const modelPath = path.join(root, 'NodeListModel.ets');
const model = fs.readFileSync(modelPath, 'utf8');
const proxyFiles = fs.readdirSync(root).filter(file => file.endsWith('.ets'));
const sdkRoot = process.env.DEVECO_HOME || (process.env.DEVECO_SDK_HOME
  ? path.dirname(process.env.DEVECO_SDK_HOME) : 'D:/DevEco Studio');
const ts = require(process.argv[2] || path.join(sdkRoot,
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));

/** Transpile a named top-level function source snippet into callable JS. */
function transpileFunction(source, name) {
  const match = source.match(new RegExp('export function ' + name + '\\([\\s\\S]*?\\n\\}'));
  assert.ok(match, name + ' helper exists');
  return ts.transpileModule(match[0].replace(/^export\s+/, ''), {
    compilerOptions: { target: ts.ScriptTarget.ES2021 }
  }).outputText;
}

const uniqueHelperScope = new Function(
  transpileFunction(model, 'claimUniqueLazyForEachKey') + '\n'
  + transpileFunction(model, 'uniqueLazyForEachKeys') + '\n'
  + 'return { claimUniqueLazyForEachKey, uniqueLazyForEachKeys };')();
const { uniqueLazyForEachKeys } = uniqueHelperScope;
const nodeExplorerIdentity = new Function(
  transpileFunction(explorer, 'nodeExplorerKeyParts') + '\n'
  + transpileFunction(explorer, 'nodeExplorerIdentity') + '\n'
  + 'return nodeExplorerIdentity;')();

const row = explorer.match(/@Reusable\s+@Component\s+struct NodeExplorerLazyRow \{[\s\S]*?\n}/)[0];
assert.doesNotMatch(row, /@BuilderParam|@Prop|@State/);
assert.match(row, /Text\(this\.model\.display\.visual\.displayName\)/);
assert.match(row, /\.enabled\(!this\.model\.display\.batchTesting && !this\.model\.display\.pinging\)/);
assert.equal((explorer.match(/NodeExplorerLazyRow\(\{\s*model: row,\s*select: \(node: ProxyNode\): void => this\.selectNode\(node\.name\),\s*ping: \(node: ProxyNode\): void => this\.onPingNode\(node\.name\)/g) || []).length, 2,
  'both windows forward actions without closing over the initial row');
for (const action of ['select', 'ping']) {
  const handler = row.match(new RegExp(`\\.onClick\\((\\(\\) => this\\.${action}\\(this\\.model\\.node\\))\\)`))[1];
  const target = { model: { node: { name: 'old' } }, [action]: node => node.name };
  const click = new Function('return ' + handler).call(target);
  target.model = { node: { name: 'new' } };
  assert.equal(click(), 'new', action + ' reads the rebound model at click time');
}
assert.match(explorer, /@ObjectLink model: NodeExplorerRowState/,
  'lazy row keeps ObjectLink-backed row updates');
assert.equal((explorer.match(/LazyForEach\(this\.(?:primarySource|timeoutSource)/g) || []).length, 2,
  'both lists remain LazyForEach-backed');
assert.equal((explorer.match(/\.cachedCount\(8\)/g) || []).length, 2,
  'both lists retain the eight-row cache');
assert.match(explorer, /List\(\{\s*scroller:\s*this\.primaryScroller[\s\S]*?\.scrollBar\(BarState\.Off\)/,
  'the primary vertical node list hides its scrollbar');
assert.match(explorer, /List\(\{\s*scroller:\s*this\.timeoutScroller[\s\S]*?\.scrollBar\(BarState\.Off\)/,
  'the timeout vertical node list hides its scrollbar');
assert.match(explorer, /listener\.onDataChange\(changedIndices\[i\]\)/,
  'changed observed rows notify LazyForEach');
assert.match(explorer, /nodeExplorerIdentity\(node\)/,
  'row identity remains based on nodeExplorerIdentity');
assert.match(explorer, /private boostForInnerScroll\(\): void[\s\S]*?coalescedBoostFor\(FRAME_BOOST_SCROLL_MS,\s*FRAME_BOOST_SCROLL_COALESCE_MS\)/,
  'inner scrolling retains the coalesced 120 Hz booster');
assert.doesNotMatch(explorer, /池内|池外/,
  'node rows and header summary must not render pool membership badges');

for (const file of proxyFiles) {
  const source = fs.readFileSync(path.join(root, file), 'utf8');
  assert.doesNotMatch(source, /@BuilderParam\s+\w+\s*:[^;\n]+;[\s\S]{0,600}?\w+\s*:\s*this\.\w+\s*[,}]/,
    file + ' must not pass a this.method reference directly into a BuilderParam');
}

assert.match(explorer, /\.padding\(REGION_CHIP_INSETS\)[\s\S]*?\.flexShrink\(0\)/,
  'region pills use tighter horizontal insets and never shrink inside the horizontal strip');
assert.match(explorer, /Scroll\(\) \{\s*Row\(\{ space: 6 \}\) \{\s*ForEach\(this\.bucketRows/,
  'region strip keeps the denser 6vp gap so the fifth region pill fits without clipping');

// LazyForEach key uniqueness: the first occurrence keeps the exact stable base
// key; only duplicate base keys get a deterministic '#2', '#3', ... suffix.
const duplicateKeys = uniqueLazyForEachKeys(['dup', 'unique', 'dup', 'dup', 'unique']);
assert.deepEqual(duplicateKeys, ['dup', 'unique', 'dup#2', 'dup#3', 'unique#2'],
  'duplicate base keys receive deterministic occurrence suffixes');
assert.deepEqual(uniqueLazyForEachKeys(['dup', 'unique', 'dup', 'dup', 'unique']), duplicateKeys,
  'repeated snapshots produce identical LazyForEach keys');
assert.equal(new Set(duplicateKeys).size, duplicateKeys.length,
  'every emitted LazyForEach key is distinct');
assert.equal(duplicateKeys[1], 'unique', 'an unchanged unique row keeps its exact base key');

// Duplicate node names across subscriptions: the same display name on two
// different endpoints keeps distinct identities/keys; an identical endpoint
// entry collides only on the base key and is disambiguated by the suffix.
const sharedNameA = { airport: 'SubA', name: '日本高速1', type: 'vless', server: 'jp-a.example.test', port: 443 };
const sharedNameB = { airport: 'SubB', name: '日本高速1', type: 'vless', server: 'jp-b.example.test', port: 443 };
const duplicateEntry = { airport: 'SubA', name: '美国光速1', type: 'vless', server: 'us.example.test', port: 443 };
const pool = [sharedNameA, sharedNameB, duplicateEntry, { ...duplicateEntry }, sharedNameA];
const identities = pool.map(node => nodeExplorerIdentity(node));
assert.notEqual(identities[0], identities[1],
  'same node name in different subscriptions keeps distinct identities');
assert.equal(identities[2], identities[3], 'identical endpoints share a base identity');
assert.equal(identities[0], identities[4], 'the same endpoint keeps its identity on re-publish');
const poolKeys = uniqueLazyForEachKeys(identities);
assert.deepEqual(poolKeys, [
  identities[0],
  identities[1],
  identities[2],
  identities[2] + '#2',
  identities[0] + '#2'
], 'duplicate node names/keys produce distinct LazyForEach keys while unique rows stay unchanged');
assert.deepEqual(uniqueLazyForEachKeys(identities), poolKeys,
  'duplicate LazyForEach key assignment is deterministic');
assert.equal(new Set(poolKeys).size, poolKeys.length,
  'all visible rows map to unique LazyForEach keys');

assert.match(explorer, /const baseKeys: Array<string> = \[\];[\s\S]*?baseKeys\.push\(nodeExplorerIdentity\(next\[i\]\)\);[\s\S]*?const uniqueKeys: Array<string> = uniqueLazyForEachKeys\(baseKeys\);/,
  'replaceAll claims snapshot-unique keys from the stable row identities');
assert.equal((explorer.match(/\(row: NodeExplorerRowState\) => row\.key/g) || []).length, 2,
  'both LazyForEach key generators return the snapshot-unique row key');
assert.doesNotMatch(explorer, /nodeExplorerKeyParts\(\[identity, identityOrdinal\]\)/,
  'row keys no longer rely on a raw identity ordinal pair');
console.log('PASS NodeExplorer row callbacks retain parent binding, unique LazyForEach keys and performance invariants');
