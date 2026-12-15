'use strict';

// Cycle 11 source guards for redraw churn, stable list identity and teardown.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const root = path.resolve(__dirname, '..', 'entry', 'src', 'main', 'ets', 'ui');
const pill = fs.readFileSync(path.join(root, 'shell', 'EdgeControlPill.ets'), 'utf8');
const explorer = fs.readFileSync(path.join(root, 'proxy', 'NodeExplorerView.ets'), 'utf8');
const model = fs.readFileSync(path.join(root, 'proxy', 'NodeListModel.ets'), 'utf8');
const chain = fs.readFileSync(path.join(root, 'advanced', 'ChainedProxyCard.ets'), 'utf8');

assert.match(pill, /private fabTopVp: number = 120/);
assert.doesNotMatch(pill, /@State private fabTopVp/);
assert.match(pill, /private lifecycleEpoch: number = 0/);
assert.match(pill, /if \(this\.disposed \|\| epoch !== this\.lifecycleEpoch\)/);
assert.match(pill, /if \(this\.displayTopVp !== nextDisplayTop\)/);
assert.doesNotMatch(pill, /bypassVsyncCondition/);

assert.match(explorer, /private lifecycleEpoch: number = 0/);
assert.match(explorer, /private lastNodesSource: Array<ProxyNode> \| null = null/);
assert.match(explorer, /function visibleWindowEqual\(/);
assert.match(explorer, /function snapshotNode\(node: ProxyNode\)/);
assert.match(explorer, /function purityEntriesEqual\(/);
assert.match(explorer, /private rebuildResetWindow: boolean = false/);
assert.match(explorer, /this\.rebuildResetWindow = true/);
assert.match(explorer, /if \(this\.disposed \|\| epoch !== this\.lifecycleEpoch\)/);
assert.match(explorer, /buildNodeRowKey\(node\.name, node\.delayMs, node\.alive/);
assert.match(model, /export function buildNodeRowKey\(/);
assert.match(explorer, /this\.purityByName\.clear\(\)/);

assert.match(chain, /private lifecycleEpoch: number = 0/);
assert.match(chain, /if \(this\.disposed \|\| epoch !== this\.lifecycleEpoch\)/);
assert.match(chain, /if \(this\.transitSearchText !== value\)/);
assert.match(chain, /if \(this\.config\.pinnedTransitNode === node\.name\)/);
assert.match(chain, /if \(this\.quickImportMessage !== successMessage\)/);
assert.doesNotMatch(chain, /if \(this\.probing\) \{\s*if \(this\.probing\)/);
assert.doesNotMatch(chain, /bypassVsyncCondition/);

console.log('PASS Cycle 11 UI hot-path, timer and list hygiene guards');
