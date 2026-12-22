'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.argv[2] ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = file => fs.readFileSync(path.join(root, file + '.ets'), 'utf8');
const readRaw = file => fs.readFileSync(path.resolve(__dirname, '..', file), 'utf8');
function compile(source) {
  const module = { exports: {} };
  const js = ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
  } }).outputText;
  new Function('module', 'exports', js)(module, module.exports);
  return module.exports;
}

const handoff = compile(read('web/HandoffNavigation'));
const nav = new handoff.HandoffNavigation();
const target = 'https://muse.ai/';
nav.request(target, 1);
assert.equal(nav.presentForCurrentGate(target, 2, true), true,
  'paint callback accepts the current open gate after an epoch change');
assert.equal(nav.presentForCurrentGate('https://other.test/', 2, true), false,
  'URL mismatch remains rejected');
nav.clear();
nav.request(target, 3);
assert.equal(nav.presentForCurrentGate(target, 4, false), false,
  'closed gate remains rejected');
assert.equal(nav.presentForCurrentGate(target, 4, true), true,
  'latched same-document begin is recoverable only on an open gate');
nav.clear();
nav.request(target, 5);
nav.failDocument(true, true);
assert.equal(nav.presentForCurrentGate(target, 6, true), false,
  'failed documents remain rejected until an explicit reload');

const muse = read('web/MuseWebHost');
const overlays = read('web/MuseWebOverlays');
const index = read('pages/Index');
const coordinator = read('app/AppCoordinator');
const hub = read('ui/hub/ControlHubSheet');
const capsule = read('ui/hub/CapsuleBackupPanel');
const scripts = read('web/WebEnhancementScripts');
const html = readRaw('entry/src/main/resources/rawfile/fp_selftest.html');

assert.ok((muse.match(/presentForCurrentGate\(/g) || []).length >= 3,
  'page end, FCP and FMP use current-gate presentation');
assert.match(muse, /guard=' \+ reason \+ ' epoch=/);
for (const reason of ['url', 'failed', 'gate', 'present']) {
  assert.match(muse, new RegExp("logNavigationGuard\\?\\.\\('" + reason + "'\\)"));
}
assert.match(muse, /this\.navigation\?\.failedDocument\(\) === true/);
assert.match(muse, /this\.navigation\?\.awaitingRecovery\(\) === true/);
assert.match(muse, /!this\.dispatchFailed && this\.hasReservedNavigation\?\.\(\) !== true/);
assert.match(muse, /private navigateBack\(\): void \{[\s\S]*?isFingerprintSelfTestUrl\(this\.currentUrlSafe\(\)\)[\s\S]*?markLoadStarted\(\)/);
assert.match(muse, /case WebNavCommand\.BACK:\s*this\.navigateBack\(\);/);
assert.match(index, /private webHostBuilder\(\)/);
assert.doesNotMatch(index, /webHostBuilder\(selfTestBar:/);
assert.match(index, /if \(this\.selfTestBarVisible\(\) && this\.latestWebLoadState\.isLoading\)/);
assert.match(index, /this\.webHostBuilder\(\)/);
assert.match(index, /!this\.hubVisible && !this\.selfTestBarVisible\(\)/);
assert.match(coordinator, /setTimeout\(\(\): void => \{[\s\S]*measureScriptBundleBytes\(entries\)/);
assert.match(coordinator, /this\.disposed \|\| auditGeneration !== this\.scriptByteAuditGeneration/);
assert.match(coordinator, /startupTimeline=' \+ this\.startupTimeline\.formatLog\(\)/);
assert.match(hub, /private navEnabled\(cmd: WebNavCommand\): boolean \{\s*return true;/);
assert.match(capsule, /account\.name\.startsWith\(prefix\) \? account\.name : prefix \+ account\.name/);
assert.doesNotMatch(html, /word-break:\s*break-all/);
assert.match(html, /\.row \{[^}]*min-width:\s*0/);
assert.match(html, /\.v \{[^}]*overflow-wrap:\s*anywhere[^}]*word-break:\s*normal/);
assert.match(muse, /if \(!this\.proxyGateReady && this\.retainedNetworkDocument && this\.proxyGateError\.length > 0\) \{\s*MuseWebRetainedRetryBar\(\{/);
assert.match(overlays, /export struct MuseWebRetainedRetryBar \{[\s\S]*?Column\(\)[\s\S]*?Button\('网络暂停 · 重试'\)[\s\S]*?FlexAlign\.End[\s\S]*?HitTestMode\.Transparent/);
assert.doesNotMatch(muse, /Column\(\) \{[\s\S]*?MuseWebRetainedRetryBar\(\{[\s\S]*?Web\(\{/);
assert.match(index, /!this\.hubVisible && !this\.selfTestBarVisible\(\)/);
assert.match(scripts, /v\.loop=false;v\.pause\(\)/);
assert.match(scripts, /v\.autoplay===true&&v\.loop===true&&v\.muted===true&&v\.controls!==true/);

console.log('PASS emulator P1-P3 focused regressions (16 assertions)');
