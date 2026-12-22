'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const file = path.resolve(__dirname,
  '../entry/src/main/ets/ui/proxy/ProxyTabView.ets');
const source = fs.readFileSync(file, 'utf8').replace(/\r/g, '');
const componentStart = source.indexOf('@Component\nexport struct ProxyTabView');
assert.ok(componentStart >= 0, 'ProxyTabView component found');
const component = source.slice(componentStart);
const panels = fs.readFileSync(path.resolve(__dirname,
  '../entry/src/main/ets/app/ShellPanels.ets'), 'utf8').replace(/\r/g, '');
const hostStart = panels.indexOf('export struct ProxyTabHost');
assert.ok(hostStart >= 0, 'ProxyTabHost component found');
const host = panels.slice(hostStart, panels.indexOf('\n}', hostStart));

function test(name, check) {
  check();
  console.log('PASS ' + name);
}

test('@ObjectLink uses an @Observed wrapper instead of a bare Array', () => {
  assert.match(source, /@Observed\nexport class ProxyNodeListState \{\s*nodes: Array<ProxyNode> = \[\];/,
    'wrapper class holding the node array is @Observed');
  assert.match(component, /@ObjectLink nodeList: ProxyNodeListState;/,
    'nodeList is a non-initialized ObjectLink over the @Observed wrapper');
  assert.doesNotMatch(component, /@ObjectLink nodes: Array<ProxyNode>;/,
    'no bare Array @ObjectLink (runtime not-@Observed warning)');
  assert.doesNotMatch(component, /@Prop nodes: Array<ProxyNode>/,
    'nodes is not a Prop deep copy');
});

test('host swaps the observed wrapper by reference (no clone)', () => {
  assert.match(host, /@State private nodeList: ProxyNodeListState = new ProxyNodeListState\(\);/,
    'host owns one persistent observed wrapper');
  assert.match(host, /@Prop @Watch\('syncNodeListFromUi'\) ui: AppUiSnapshot/,
    'host watches snapshot updates');
  assert.match(host, /private syncNodeListFromUi\(\): void \{\s*if \(this\.nodeList\.nodes !== this\.ui\.nodes\) \{\s*this\.nodeList\.nodes = this\.ui\.nodes;\s*\}\s*\}/,
    'host only reassigns when the published array reference changes');
  assert.match(host, /aboutToAppear\(\): void \{\s*this\.syncNodeListFromUi\(\);\s*\}/,
    'initial snapshot seeds the wrapper');
  assert.match(host, /ProxyTabView\(\{\s*snapshot: this\.ui\.proxySnapshot,/s,
    'ProxyTabView call order stays anchored on snapshot');
  assert.match(host, /nodeList: this\.nodeList,/,
    'host passes the observed wrapper to ProxyTabView');
});

test('node list has no local array copy or projection', () => {
  assert.doesNotMatch(component,
    /this\.nodeList\.nodes\s*(?:\.slice\(|\.map\(|\.filter\(|\.concat\(|\.toSorted\(|\.toReversed\()/,
    'ProxyTabView does not clone or project this.nodeList.nodes');
  assert.doesNotMatch(component, /\[\s*\.\.\.this\.nodeList\.nodes\s*\]/,
    'ProxyTabView does not spread nodeList.nodes into a new array');
  assert.match(component, /NodeExplorerView\(\{\s*nodes: this\.nodeList\?\.nodes \?\? \[\],/s,
    'NodeExplorerView receives the same host node-list reference');
});

test('empty-state behavior still reads the linked list directly', () => {
  assert.match(component, /if \(\(this\.nodeList\?\.nodes\?\.length \?\? 0\) === 0\) \{ this\.onManageSubscriptions\(\); \}/,
    'empty node list still opens subscription management');
  assert.match(component, /const hasSource: boolean = this\.batchTesting \|\| \(this\.nodeList\?\.nodes\?\.length \?\? 0\) > 0/,
    'hero source detection still uses the linked node list');
});
