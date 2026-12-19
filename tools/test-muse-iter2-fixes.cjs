'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = relative => fs.readFileSync(path.join(root, relative + '.ets'), 'utf8');

function method(source, start, end) {
  const from = source.indexOf(start);
  const to = source.indexOf(end, from);
  assert.ok(from >= 0 && to > from, `missing method boundary: ${start}`);
  return source.slice(from, to).trim();
}

function makeClass(classBody, globals = {}) {
  const compiled = ts.transpileModule(`class Harness { ${classBody} }\nreturn Harness;`, {
    compilerOptions: { target: ts.ScriptTarget.ES2021 }
  }).outputText;
  return new Function(...Object.keys(globals), compiled)(...Object.values(globals));
}

const profiles = read('profiles/ProfileRepository');
const fallback = method(profiles, 'private cachedFallbackFingerprint(', '/** In-memory-only fallback profile');
const ProfileHarness = makeClass(`fallbackFingerprints = new Map(); ${fallback}`, {
  MAX_FALLBACK_FINGERPRINT_CACHE: 64,
  generateUniqueMobileFingerprint: () => ({ generated: true })
});
const profile = new ProfileHarness();
for (let i = 0; i < 70; i++) profile.cachedFallbackFingerprint('profile-' + i);
assert.equal(profile.fallbackFingerprints.size, 64);
assert.equal(profile.fallbackFingerprints.has('profile-0'), false);
assert.equal(profile.fallbackFingerprints.has('profile-5'), false);
assert.equal(profile.fallbackFingerprints.has('profile-6'), true);
assert.equal(profile.fallbackFingerprints.has('profile-69'), true);
console.log('PASS fallback fingerprint cache evicts FIFO at 64');

const regions = read('proxy/filter/RegionDict');
const aliasMatch = regions.match(/export function regionSearchAliases\([^]*?\n\}/);
assert.ok(aliasMatch, 'missing regionSearchAliases');
const aliases = aliasMatch[0];
const aliasCache = new Map();
// The function receives the same cache object used by the harness.
const regionSearchAliases = new Function('REGION_OTHER', 'REGION_CODE_SET', 'REGION_SEARCH_ALIAS_CACHE',
  'regionLabelOf', 'ALL_COUNTRY_ALIASES', 'ALL_CITY_ALIASES',
  ts.transpileModule(`${aliases.replace('export function', 'function')}\nreturn regionSearchAliases;`, {
    compilerOptions: { target: ts.ScriptTarget.ES2021 }
  }).outputText)(
  'OTHER', new Set(['US']), aliasCache, code => code === 'US' ? '美国' : '其他',
  [{ code: 'US', alias: 'usa' }], [{ code: 'US', alias: '纽约' }]
);
assert.equal(regionSearchAliases('zz'), '');
assert.equal(regionSearchAliases('zz'), '');
assert.equal(aliasCache.size, 0);
assert.equal(regionSearchAliases('us'), '美国 usa 纽约');
assert.equal(aliasCache.size, 1);
console.log('PASS region aliases do not cache unknown codes');

const app = read('app/AppCoordinator');
const flush = method(app, 'private flushPingBatch(', '\n  private findNodeByName(');
const refresh = method(app, 'private refreshProxyData(): void {', '\n  private evaluateProxyRequirement(');
assert.equal((flush.match(/applyDelaysToNodes\(/g) || []).length, 0);
assert.equal((refresh.match(/reuseOrRebuildNodeList\(/g) || []).length, 1);
const FlushHarness = makeClass(`nodes = []; refreshCalls = 0; publishCalls = 0; ${flush}`, {
  applyDelaysToNodes: () => { throw new Error('flush must not merge delays twice'); }
});
const coordinator = new FlushHarness();
coordinator.refreshProxyData = () => coordinator.refreshCalls++;
coordinator.publish = () => coordinator.publishCalls++;
coordinator.flushPingBatch({ take: () => new Map([['node', 55]]) });
assert.equal(coordinator.refreshCalls, 1);
assert.equal(coordinator.publishCalls, 1);
console.log('PASS one delay projection per ping flush');

const account = read('ui/accounts/AccountTabView');
const confirm = method(account, 'private showConfirm(', '\n  private confirmClearSession(');
const ConfirmHarness = makeClass(`disposed = false; lifecycleEpoch = 1; ${confirm}`, {
  setTimeout: () => { throw new Error('showConfirm must not schedule a delayed timer'); }
});
const dialogParams = [];
const confirmView = new ConfirmHarness();
confirmView.getUIContext = () => ({ showAlertDialog: params => dialogParams.push(params) });
confirmView.palette = () => ({ danger: '#f00' });
confirmView.showConfirm('title', 'message', '确认', () => {});
assert.equal(dialogParams.length, 1);
assert.equal(dialogParams[0].message, 'message');
console.log('PASS showConfirm opens the alert synchronously');

assert.match(account, /private revealRenameBar\(\): void \{[\s\S]*?scrollToIndex\(0\)/);
assert.doesNotMatch(account, /private revealRenameBar\(\): void \{[\s\S]*?setTimeout/);
console.log('PASS rename bar reveal has no fixed delay');

const hub = read('ui/hub/ControlHubSheet');
const visit = method(hub, '  onCurrentTabChanged(): void {', '\n  private markTabVisited(');
assert.match(visit, /setTimeout\([\s\S]*?, 0\)/);
assert.match(hub, /aboutToDisappear\(\): void \{[\s\S]*?clearTimeout\(this\.tabMountTimer\)/);
console.log('PASS first-visit tab mount is deferred one event-loop turn and lifecycle guarded');
