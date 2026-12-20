/* Exercise the real native host lifecycle without an attached WebView. */
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2] || path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));
const source = fs.readFileSync(path.resolve(__dirname,
  '../entry/src/main/ets/web/MuseWebHost.ets'), 'utf8');
function extract(name) {
  const start = source.indexOf('  ' + name);
  assert(start >= 0, 'host method exists: ' + name);
  const end = source.indexOf('\n  }', start);
  assert(end >= 0, 'host method ends: ' + name);
  return source.slice(start, end + 4);
}
const code = 'class Host {' + extract('aboutToDisappear():') +
  extract('private dismissContinuityRecovery():') +
  extract('private resetInitialRetryState():') + extract('private clearInitialRetryTimer():') +
  extract('private disposeSideReceivers():') + extract('private canTouchController():') +
  '} globalThis.Host=Host;';
const result = ts.transpileModule(code, {
  compilerOptions: { target: ts.ScriptTarget.ES2021 }, reportDiagnostics: true
});
assert.equal(result.diagnostics.length, 0, 'extracted lifecycle transpiles');
let logs = 0;
const context = {
  appLogger: { warn() { logs++; } }, TAG: 'fixture',
  isControllerCallable: (disposed, attached) => !disposed && attached, clearTimeout() {}
};
vm.runInNewContext(result.outputText, context);
function host(attached = true) {
  const instance = new context.Host();
  instance.disposed = false;
  instance.controllerAttached = attached;
  instance.releaseColdNavigation = null;
  instance.notifyBridge = {};
  instance.blanklessSession = { invalidateOnTransition() {
    assert(instance.disposed); assert(!instance.controllerAttached);
  } };
  instance.frameBooster = { dispose() {} };
  instance.anrTimerId = -1; instance.reloadTimerId = -1;
  instance.clearPostGatePrewarmTimer = () => {};
  instance.clearContinuitySnapshot = () => { instance.snapshotCleared = true; };
  instance.stopFrameRateBoost = () => { instance.boostStopped = true; };
  return instance;
}
(async () => {
  let calls = 0, cleanups = 0;
  const live = host();
  live.initialRetryTimerId = 9;
  live.pendingInitialRetryTarget = 'https://muse.ai/';
  live.pendingInitialRetryRevision = 7;
  live.pendingInitialRetryEpoch = 3;
  live.controller = { runJavaScript(script) {
    assert.equal(live.disposed, false); assert.equal(live.controllerAttached, true);
    calls++;
    vm.runInNewContext(script, { window: { __museDisposeSideReceivers() { cleanups++; } } });
    return Promise.resolve('');
  } };
  live.aboutToDisappear();
  assert(live.disposed); assert(!live.controllerAttached); assert.equal(cleanups, 1);
  assert.equal(live.continuityRecovering, false);
  assert.equal(live.continuityRecoveryPainted, false);
  assert.equal(live.snapshotCleared, true, 'teardown also evicts the in-memory continuity frame');
  assert.equal(live.initialRetryTimerId, -1);
  assert.equal(live.pendingInitialRetryTarget, '');
  assert.equal(live.pendingInitialRetryRevision, -1);
  assert.equal(live.pendingInitialRetryEpoch, -1);
  live.aboutToDisappear(); assert.equal(calls, 1);
  console.log('PASS teardown dispatch precedes detach; repeated disappearance is idempotent');

  const detached = host(false);
  detached.controller = { runJavaScript() { throw Error('must not call'); } };
  detached.aboutToDisappear();
  const missing = host();
  missing.controller = { runJavaScript(script) {
    vm.runInNewContext(script, { window: {} }); return Promise.resolve('');
  } };
  missing.aboutToDisappear();
  assert(detached.disposed); assert(missing.disposed);
  console.log('PASS unattached controllers and documents without receiver hooks are safe');

  const rejected = host();
  rejected.controller = { runJavaScript() { return Promise.reject(Error('fixture detached race')); } };
  rejected.aboutToDisappear(); await Promise.resolve(); assert(rejected.disposed);
  const thrown = host();
  thrown.controller = { runJavaScript() { throw Error('fixture native throw'); } };
  thrown.aboutToDisappear(); assert(thrown.disposed); assert.equal(logs, 2);
  console.log('PASS synchronous and asynchronous dispatch failures preserve disposal and log once');

  const visibility = extract('private syncNotificationForeground():');
  assert(!visibility.includes('disposeSideReceivers'));
  assert.equal((source.match(/this\.disposeSideReceivers\(\)/g) || []).length, 1);
  console.log('PASS background visibility does not tear down document-owned receivers');
})().catch(error => { console.error(error); process.exitCode = 1; });
