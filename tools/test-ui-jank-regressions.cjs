const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const root = path.resolve(__dirname, '../entry/src/main/ets');
function read(relativePath) {
  return fs.readFileSync(path.join(root, relativePath), 'utf8');
}

const index = read('pages/Index.ets');
assert.match(index, /private hubDismissPending: boolean = false;/);
assert.match(index, /private hubSheetSize\(\): SheetSize \| undefined \{[\s\S]*?if \(!this\.hubVisible \|\| this\.hubDismissPending\) \{ return undefined; \}/);
assert.match(index, /private beginHubDismiss\(\): void \{[\s\S]*?this\.hubDismissPending = true;[\s\S]*?this\.hubVisible = false;/);
const hubDismissOptions = index.slice(index.indexOf('.bindSheet($$this.hubVisible'), index.indexOf('.bindSheet($$this.fpVisible'));
const hubWillDismiss = hubDismissOptions.match(/onWillDismiss: ([\s\S]*?)\n\s*},/);
assert.ok(hubWillDismiss);
assert.doesNotMatch(hubWillDismiss[1], /this\.hubDismissPending\s*=/);
assert.match(index, /onWillSpringBackWhenDismiss: \(_action: SpringBackAction\): void => \{\}/);
assert.match(index, /detents: \[SheetSize\.MEDIUM, SheetSize\.LARGE\],[\s\S]*?scrollSizeMode: ScrollSizeMode\.CONTINUOUS,/);
assert.doesNotMatch(index, /onWillDismiss: \(action: DismissSheetAction\): void => \{[\s\S]*?action\.dismiss\(\);\s*this\.hubVisible = false;/);
assert.match(index, /onDisappear: \(\): void => \{[\s\S]*?this\.hubDismissPending = false;[\s\S]*?this\.restingHubSize = SheetSize\.MEDIUM;/);
const tokenSource = read('ui/theme/DesignTokens.ets').replace(/\s+/g, ' ');
assert.match(tokenSource, /export const SHEET_RADIUS: BorderRadiuses = \{ topLeft: RADIUS_LG, topRight: RADIUS_LG, bottomLeft: 0, bottomRight: 0 \};/,
  'sheet radius uses the API 15+ BorderRadiuses shape (no AceSheet default coercion)');
for (const sheet of ['hubVisible', 'fpVisible', 'subVisible']) {
  const at = index.indexOf(`.bindSheet($$this.${sheet}`);
  assert.ok(at >= 0, sheet);
  const options = index.slice(at, index.indexOf('})', at));
  assert.match(options, /radius: SHEET_RADIUS/, `${sheet} bindSheet passes an explicit radius`);
}
const shellOAuth = read('app/ShellPanels.ets');
const oauthAt = shellOAuth.indexOf('.bindSheet($$this.oauthVisible');
assert.ok(oauthAt >= 0, 'oauthVisible bindSheet');
assert.match(shellOAuth.slice(oauthAt, shellOAuth.indexOf('})', oauthAt)), /radius: SHEET_RADIUS/,
  'oauthVisible bindSheet passes an explicit radius');
console.log('PASS interactive sheet dismissal does not pre-mutate detent state');

const explorer = read('ui/proxy/NodeExplorerView.ets');
const widgets = read('ui/proxy/ProxyUiWidgets.ets');
// ad74cf7: row identity covers the endpoint (airport/name/type/server/port)
// and excludes mutable latency/selection state, so in-place updates keep rows.
assert.match(explorer, /export function nodeExplorerIdentity\(node: ProxyNode\): string \{\s*return nodeExplorerKeyParts\(\[node\.airport, node\.name, node\.type, node\.server, node\.port\]\);/);
assert.match(explorer, /private listScrolling: boolean = false;/);
assert.match(explorer, /private pendingStructuralRebuild: boolean = false;/);
assert.match(explorer, /private onNodeListDidScroll\(\): void \{[\s\S]*?this\.listScrolling = true;[\s\S]*?this\.boostForInnerScroll\(\);/);
assert.match(explorer, /private onNodeListScrollStop\(\): void \{[\s\S]*?this\.listScrolling = false;[\s\S]*?this\.pendingStructuralRebuild = false;[\s\S]*?this\.scheduleDataRebuild\(\);/);
assert.match(explorer, /if \(this\.listScrolling && !resetWindow && !sameInputs\) \{[\s\S]*?this\.patchVisibleNodeDataInPlace\(\);[\s\S]*?this\.pendingStructuralRebuild = true;/);
assert.equal((explorer.match(/\.onDidScroll\(\(\) => this\.onNodeListDidScroll\(\)\)/g) || []).length, 2);
assert.equal((explorer.match(/\.onScrollStop\(\(\) => this\.onNodeListScrollStop\(\)\)/g) || []).length, 2);
assert.match(widgets, /sys\.symbol\.chevron_down[\s\S]*?\.width\(14\)[\s\S]*?\.height\(14\)/);
assert.match(widgets, /\.constraintSize\(\{ minWidth: this\.label\.length > 0 \? 48 : 16 \}\)/);
console.log('PASS node-list scroll updates stay in place and dropdown indicators keep a stable width');

const scoreCard = read('ui/advanced/AutoSelectScoreCard.ets');
const advanced = read('ui/advanced/AdvancedProxyTabView.ets');
const smartFilter = read('ui/advanced/SmartFilterPanel.ets');
const proxyTab = read('ui/proxy/ProxyTabView.ets');
const hub = read('ui/hub/ControlHubSheet.ets');
assert.match(scoreCard, /\.backgroundColor\(ProxyUiColors\.card\(this\.darkMode\)\)\s*\.clip\(true\)/);
assert.match(scoreCard, /\.onClick\(\(\) => \{ this\.expanded = !this\.expanded; \}\)/);
assert.doesNotMatch(scoreCard, /animateAt120Hz|animateDropdown/);
assert.doesNotMatch(scoreCard, /if \(this\.expanded\) \{[\s\S]*?\.transition\(dropdownExpandTransition\(\)\)/);
assert.match(advanced, /\.backgroundColor\(ProxyUiColors\.bg\(this\.darkMode\)\)\s*\.clip\(true\)/);
assert.match(smartFilter, /if \(this\.preferencesExpanded\) \{[\s\S]*?\.backgroundColor\(ProxyUiColors\.card\(this\.darkMode\)\)\s*\.clip\(true\)/);
assert.match(proxyTab, /if \(this\.scheduleExpanded\) \{[\s\S]*?\.backgroundColor\(ProxyUiColors\.card\(this\.darkMode\)\)\s*\.clip\(true\)/);
assert.equal((hub.match(/\.backgroundColor\(this\.palette\(\)\.bgPage\)\s*\.clip\(true\)/g) || []).length, 5);
assert.match(hub, /\.layoutWeight\(1\)\s*\.backgroundColor\(this\.palette\(\)\.bgPage\)\s*\.clip\(true\)/);
console.log('PASS tab and collapsible surfaces are opaque and clipped without crossfade bleed-through');

const ability = read('entryability/EntryAbility.ets');
const toast = read('ui/shell/SystemToast.ets');
assert.match(ability, /onForeground\(\): void \{[\s\S]*?publishWindowMetrics\(foregroundWindow\);[\s\S]*?publishAvoidAreaInsets\(foregroundWindow\);/);
assert.match(index, /private pageVisible: boolean = false;/);
assert.match(index, /snap\.proxyGateError\.length > 0 \|\| this\.hubVisible \|\| !this\.pageVisible/);
assert.match(index, /this\.handoffToast\.setVisible\(this\.pageVisible && !this\.hubVisible\);/);
assert.match(toast, /message: message, bottom: 168/);
console.log('PASS foreground refreshes SafeArea and system toast stays clear of bottom controls and hub');
