'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const root = path.resolve(__dirname, '../entry/src/main/ets/ui/proxy');
const explorerPath = path.join(root, 'NodeExplorerView.ets');
const explorer = fs.readFileSync(explorerPath, 'utf8');
const proxyFiles = fs.readdirSync(root).filter(file => file.endsWith('.ets'));

assert.doesNotMatch(explorer, /NodeExplorerLazyRow\(\{\s*model:\s*row,\s*content:\s*this\.lazyRowContent\s*\}\)/,
  'lazy row must not receive an unbound parent Builder method');
assert.equal((explorer.match(/content:\s*\(node:\s*ProxyNode\):\s*void\s*=>\s*\{\s*this\.lazyRowContent\(node\);\s*\}/g) || []).length, 2,
  'both primary and timeout rows capture the NodeExplorerView in an arrow closure');
assert.match(explorer, /\.onClick\(\(\)\s*=>\s*this\.selectNode\(node\.name\)\)/,
  'row selection callback stays on the NodeExplorerView builder context');
assert.match(explorer, /\.onClick\(\(\)\s*=>\s*this\.onPingNode\(node\.name\)\)/,
  'ping callback stays on the NodeExplorerView builder context');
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
console.log('PASS NodeExplorer row callbacks retain parent binding and LazyForEach performance invariants');
