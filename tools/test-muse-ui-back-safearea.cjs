'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const devEcoHome = process.env.DEVECO_HOME ||
  (process.env.DEVECO_SDK_HOME ? path.dirname(process.env.DEVECO_SDK_HOME) : 'D:/DevEco Studio');
const ts = require(process.argv[2] || path.join(devEcoHome,
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));

const read = relative => fs.readFileSync(path.join(__dirname, relative), 'utf8').replace(/\r\n/g, '\n');
const indexSource = fs.readFileSync(path.join(__dirname,
  '../entry/src/main/ets/pages/Index.ets'), 'utf8').replace(/\r\n/g, '\n');
const webSheetSource = read('../entry/src/main/ets/web/WebSheetNavigation.ets');
const hostSource = read('../entry/src/main/ets/web/MuseWebHost.ets');

const dockedStart = indexSource.indexOf(
  'if (this.hubVisible && this.screenWidthVp >= PHONE_BREAKPOINT_VP) {');
assert.ok(dockedStart >= 0, 'tablet docked hub branch exists');
const dockedEnd = indexSource.indexOf('\n      }', dockedStart);
assert.ok(dockedEnd > dockedStart, 'tablet docked hub branch closes');
const dockedBranch = indexSource.slice(dockedStart, dockedEnd);
assert.match(dockedBranch,
  /\.padding\(\{\s*top:\s*this\.topInsetVp,\s*bottom:\s*this\.bottomInsetVp\s*\}\)/,
  'docked panel reserves both system safe areas');

const builderStart = indexSource.indexOf('private hubModalBuilder()');
const builderEnd = indexSource.indexOf('\n  /** Profile targeted by', builderStart);
assert.ok(builderStart >= 0 && builderEnd > builderStart, 'shared hub builder exists');
assert.match(indexSource.slice(builderStart, builderEnd),
  /\.padding\(\{\s*bottom:\s*this\.hubKeyboardInset\(\)\s*\}\)/,
  'keyboard avoidance remains applied inside the panel');

console.log('PASS docked tablet hub applies top and bottom safe-area insets');
console.log('PASS docked hub retains keyboard bottom avoidance');

function compileModule(source) {
  const module = { exports: {} };
  const { outputText } = ts.transpileModule(source, { compilerOptions: {
    module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021
  } });
  vm.runInNewContext(outputText, { module, exports: module.exports });
  return module.exports;
}

const { WEB_SHEET_BACK_JS } = compileModule(webSheetSource);
assert.equal(vm.runInNewContext(WEB_SHEET_BACK_JS, { document: { body: { children: [] } } }), false);
assert.equal(vm.runInNewContext(WEB_SHEET_BACK_JS, {
  document: { body: { get children() { throw Error('detached DOM'); } } }
}), false);
assert.equal(vm.runInNewContext(WEB_SHEET_BACK_JS, {
  document: { body: { children: [{ matches: () => true, querySelectorAll: () => [] }] },
    dispatchEvent: () => true }
}), false);
console.log('PASS P1-2 web-sheet script reports absent or failed dismissal');

const hostStart = hostSource.indexOf('export struct MuseWebHost {');
const hostEnd = hostSource.indexOf('\n}', hostStart);
assert.ok(hostStart >= 0 && hostEnd > hostStart, 'production MuseWebHost struct exists');
const hostBody = hostSource.slice(hostStart, hostEnd);
function hostMethod(name) {
  const found = hostBody.match(new RegExp('^  private ' + name + '\\([^]*?^  }$', 'm'));
  assert.ok(found, 'production MuseWebHost.' + name);
  return found[0];
}
assert.match(hostBody,
  /case WebNavCommand\.BACK_WEB_SHEET:\s*this\.requestWebSheetBack\(\);\s*break;/);
assert.match(hostBody, /case WebNavCommand\.BACK:\s*this\.navigateBack\(\);\s*break;/);
const hostClass = ts.transpileModule('class BackHarness {\n' + hostMethod('requestWebSheetBack') +
  '\n' + hostMethod('fallbackWebSheetBack') + '\n' + hostMethod('navigateBack') + '\n}', { compilerOptions: {
    module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021
  } }).outputText;
const hostModule = { exports: {} };
vm.runInNewContext(hostClass + '\nmodule.exports = BackHarness;', {
  module: hostModule, exports: hostModule.exports, WEB_SHEET_BACK_JS, TAG: 'test',
  appLogger: { warn() {} }, isFingerprintSelfTestUrl: () => false,
  isMuseOrigin: url => url.startsWith('https://') && url.includes('.muse.ai')
});
const BackHarness = hostModule.exports;

function hostFixture(options = {}) {
  const events = [];
  const steps = [];
  let resolveScript = () => {};
  let runCount = 0;
  const settings = { url: 'https://app.muse.ai/chat', result: 'false', canGoBack: true, ...options };
  const host = new BackHarness();
  host.disposed = false;
  host.navCommandTick = 4;
  host.controllerAttached = settings.attached !== false;
  host.currentUrlSafe = () => settings.url;
  host.canTouchController = function () { return !this.disposed && this.controllerAttached; };
  host.onWebSheetChange = open => { events.push(open ? 'sheet-open' : 'sheet-closed'); };
  host.markLoadStarted = () => { events.push('load-started'); };
  host.controller = {
    runJavaScript(script) {
      runCount++;
      assert.equal(script, WEB_SHEET_BACK_JS);
      if (settings.defer) { return new Promise(resolve => { resolveScript = resolve; }); }
      if (settings.throwSync) { throw Error('simulated synchronous JS failure'); }
      if (settings.reject) { return Promise.reject(Error('simulated JS rejection')); }
      return Promise.resolve(settings.result);
    },
    accessStep(step) { steps.push(step); return settings.canGoBack; },
    backward() { events.push('history-back'); }
  };
  return { host, events, steps, runCount: () => runCount, resolveScript: result => resolveScript(result) };
}

async function verifyBackFallbacks() {
  const failed = hostFixture();
  failed.host.requestWebSheetBack();
  await new Promise(resolve => setImmediate(resolve));
  assert.deepEqual(failed.events, ['sheet-closed', 'history-back']);
  assert.deepEqual(failed.steps, [-1]);
  console.log('PASS P1-2 false result clears stale state and falls back to history');

  const successful = hostFixture({ result: 'true' });
  successful.host.requestWebSheetBack();
  await new Promise(resolve => setImmediate(resolve));
  assert.deepEqual(successful.events, []);
  assert.deepEqual(successful.steps, []);
  console.log('PASS P1-2 successful dismissal does not also navigate history');

  const rejected = hostFixture({ reject: true });
  rejected.host.requestWebSheetBack();
  await new Promise(resolve => setImmediate(resolve));
  assert.deepEqual(rejected.events, ['sheet-closed', 'history-back']);
  console.log('PASS P1-2 rejected JS dismissal falls back to history');

  const synchronous = hostFixture({ throwSync: true });
  synchronous.host.requestWebSheetBack();
  assert.deepEqual(synchronous.events, ['sheet-closed', 'history-back']);
  console.log('PASS P1-2 synchronous JS failure falls back to history');

  const external = hostFixture({ url: 'https://example.org/chat' });
  external.host.requestWebSheetBack();
  assert.equal(external.runCount(), 0);
  assert.deepEqual(external.events, ['sheet-closed', 'history-back']);
  console.log('PASS P1-2 non-Muse URL clears stale state and falls back');

  const noHistory = hostFixture({ canGoBack: false });
  noHistory.host.requestWebSheetBack();
  await new Promise(resolve => setImmediate(resolve));
  assert.deepEqual(noHistory.events, ['sheet-closed']);
  console.log('PASS P1-2 failed dismissal clears state when history is unavailable');

  const stale = hostFixture({ defer: true });
  stale.host.requestWebSheetBack();
  stale.host.navCommandTick++;
  stale.resolveScript('false');
  await new Promise(resolve => setImmediate(resolve));
  assert.deepEqual(stale.events, []);
  assert.deepEqual(stale.steps, []);
  console.log('PASS P1-2 stale result cannot navigate after a newer command');
}

verifyBackFallbacks().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
