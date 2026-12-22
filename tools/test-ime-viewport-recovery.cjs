'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const read = name => fs.readFileSync(path.join(__dirname, '../entry/src/main/ets', name + '.ets'), 'utf8');
const compile = source => ts.transpileModule(source, {
  compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
}).outputText;
let id = 0;
let clock = 100;
const timers = new Map();
const logs = [];
const logger = { debug(...args) { logs.push(args); }, warn() {}, info() {}, errorObject(...args) { throw args[2]; } };
const recovery = {};
vm.runInNewContext(compile(read('web/WebImeRecovery')), {
  exports: recovery, require: () => ({ appLogger: logger }), Date: { now: () => clock },
  setTimeout(cb, delay) {
    assert.ok(delay > 0 && delay <= 160, 'settle within a bounded interval');
    timers.set(++id, cb);
    return id;
  },
  clearTimeout(key) { timers.delete(key); }
});
function finish() {
  assert.equal(timers.size, 1);
  const [[key, callback]] = timers;
  timers.delete(key);
  callback();
  assert.equal(timers.size, 0);
}
const repaired = [];
const editor = new recovery.WebImeRecovery(h => repaired.push(h));
editor.heightChanged(260);
editor.heightChanged(0);
assert.equal(timers.size, 0, 'native sheet');
editor.attach(0, true);
editor.heightChanged(0);
clock += 3800;
editor.heightChanged(300);
editor.heightChanged(0);
assert.equal(timers.size, 0, 'floating or hardware keyboard did not claim later native input');
editor.attach(0, true);
for (const h of [260, 260, 310, 0, 0]) editor.heightChanged(h);
const stale = [...timers.values()][0];
editor.attach(0, true);
assert.equal(timers.size, 0, 'reopen cancels previous correction');
editor.heightChanged(320);
stale();
assert.deepEqual(repaired, []);
editor.heightChanged(0);
editor.heightChanged(300);
editor.heightChanged(35);
editor.heightChanged(1);
assert.equal(timers.size, 0, 'positive overlap cancels a transient zero');
editor.heightChanged(0);
editor.setForeground(false);
assert.equal(timers.size, 0, 'no timer in background');
editor.setForeground(true);
finish();
assert.deepEqual(repaired, [300]);
editor.heightChanged(0);
editor.setForeground(true);
assert.equal(timers.size, 0, 'duplicate close ignored');
editor.attach(310, true);
editor.heightChanged(0);
const oldDocument = [...timers.values()][0];
editor.reset();
oldDocument();
assert.deepEqual(repaired, [300], 'navigation/disposal cancels stale work');
editor.attach(250, false);
editor.heightChanged(0);
assert.equal(timers.size, 0);
editor.setForeground(true);
finish();
assert.deepEqual(repaired, [300, 250]);
for (const closeBeforeHome of [true, false]) {
  const attempts = [];
  const e = new recovery.WebImeRecovery(h => attempts.push(h));
  e.attach(275, true);
  e.heightChanged(0);
  if (closeBeforeHome) finish();
  e.setForeground(false);
  clock += 4300;
  e.setForeground(true);
  if (!closeBeforeHome) finish();
  e.heightChanged(288); // same focused editor resumes without a new attach
  e.heightChanged(0);
  finish();
  assert.deepEqual(attempts, [275, 288]);
  clock += 3500;
  e.setForeground(false);
  e.setForeground(true);
  e.heightChanged(350);
  e.heightChanged(0);
  assert.equal(timers.size, 0, 'old closed editor cannot claim unrelated new height');
}
console.log('PASS one correction per Web IME, quick reopens, background, detach and stale callbacks');

function page(changes = {}) {
  let bottom = changes.bottom ?? 448;
  let reads = 0;
  const events = [];
  const viewport = { height: changes.visible ?? 638, scale: changes.scale ?? 1,
    dispatchEvent(e) { events.push('viewport:' + e.type); } };
  const window = { innerHeight: 638, innerWidth: 360, visualViewport: viewport,
    dispatchEvent(e) { events.push('window:' + e.type); bottom = 638; } };
  window.top = changes.subframe ? {} : window;
  const document = { hidden: !!changes.hidden, fullscreenElement: changes.full,
    getElementsByTagName(tag) {
      assert.equal(tag, 'nav');
      return Array.from({ length: 100 }, () => ({ getBoundingClientRect() {
        reads++;
        return { bottom, height: 48, width: changes.width ?? 340 };
      } }));
    }
  };
  const ctx = { window, document, Event: class { constructor(type) { this.type = type; } } };
  const script = recovery.buildImeLayoutRepair(190);
  vm.runInNewContext(script, ctx);
  assert.ok(reads <= 8);
  return { events, bottom };
}
assert.deepEqual(page(), { events: ['window:resize', 'viewport:resize'], bottom: 638 });
for (const state of [{ bottom: 638 }, { bottom: 600 }, { bottom: 80 }, { width: 112 }, { visible: 448 },
  { scale: 1.5 }, { subframe: true }, { hidden: true }, { full: {} }]) {
  assert.deepEqual(page(state).events, [], JSON.stringify(state));
}
assert.doesNotMatch(recovery.buildImeLayoutRepair(190),
  /\.style\b|\.value\b|\.blur\(|\.focus\(|location\.|\.scroll|\.click\(|\.reload|setTimeout|setInterval/);
const controllerCalls = [];
recovery.restoreImeViewport({
  avoidVisibleViewportBottom(h) { controllerCalls.push(h); },
  runJavaScript(s) { controllerCalls.push(s); return Promise.resolve(''); }
}, 190);
assert.deepEqual(controllerCalls, [0, recovery.buildImeLayoutRepair(190)]);
recovery.restoreImeViewport({
  avoidVisibleViewportBottom() { throw Error('unsupported'); },
  runJavaScript() { throw Error('destroyed'); }
}, 190);
assert.equal(logs.length, 2);
console.log('PASS zero inset only, targeted footer repair, bounded geometry, no editor access or navigation');

const host = read('web/MuseWebHost');
const fragment = name => {
  const start = host.indexOf('  private ' + name + '(');
  assert.ok(start > 0, name);
  return host.slice(start, host.indexOf('\n  }', start) + 4);
};
const code = compile('class Host {\n' + ['interceptNotificationKeyboard', 'onWebImeHeightChanged',
  'restoreWebViewport', 'onNativeForegroundChanged'].map(fragment).join('\n') + '\n}');
let effects = 0;
const Host = new Function('WebImeRecovery', 'restoreImeViewport', 'isMuseOrigin', code + '\nreturn Host;')(
  recovery.WebImeRecovery, () => { effects++; }, s => s === 'https://muse.ai/');
function webSession() {
  return Object.assign(new Host(), {
    webIme: null, nativeForeground: true, webImeHeightVp: 0, disposed: false,
    canTouchController: () => true, isTrustedBridgePage: () => true,
    navigation: { requestedUrl: () => 'https://muse.ai/' }, frameBooster: { stop() {} },
    blurNotificationEditor() {}, syncNotificationForeground() {},
    height(h) { this.webImeHeightVp = h; this.onWebImeHeightChanged(); }
  });
}
for (const flip of [p => { p.isTrustedBridgePage = () => false; }, p => { p.canTouchController = () => false; },
  p => { p.notificationKeyboardDeferred = true; }, p => { p.webImeHeightVp = 210; }, () => {}]) {
  const p = webSession();
  assert.equal(p.interceptNotificationKeyboard().useSystemKeyboard, true);
  p.height(240);
  p.height(0);
  flip(p);
  finish();
}
assert.equal(effects, 1);
const deferred = webSession();
deferred.notificationKeyboardDeferred = true;
assert.equal(deferred.interceptNotificationKeyboard().useSystemKeyboard, false);
deferred.height(250);
deferred.height(0);
assert.equal(timers.size, 0);
const other = webSession();
other.navigation.requestedUrl = () => 'https://example.invalid/';
other.interceptNotificationKeyboard();
other.height(250);
other.height(0);
assert.equal(timers.size, 0);
for (const hook of ['.onPageBegin(', '.onRenderExited(']) {
  const start = host.indexOf(hook);
  assert.ok(start > 0 && host.slice(start, start + 265).includes('this.webIme?.reset();'), hook);
}
{
  // Unmount resets the IME session while the controller is still live, i.e.
  // before the host flips `disposed` and detaches the controller.
  const start = host.indexOf('  aboutToDisappear(): void {');
  assert.ok(start > 0, 'aboutToDisappear');
  const body = host.slice(start, host.indexOf('\n  }', start));
  const reset = body.indexOf('this.webIme?.reset();');
  assert.ok(reset > 0 && reset < body.indexOf('this.disposed = true;') &&
    reset < body.indexOf('this.controllerAttached = false;'), 'aboutToDisappear resets IME before disposal');
}
assert.match(host, /@StorageProp\(IME_HEIGHT_VP\)\s*@Watch\('onWebImeHeightChanged'\)/);
assert.doesNotMatch(fragment('interceptNotificationKeyboard'), /this\.controller\.|this\.currentUrlSafe\(/);
console.log('PASS host only repairs a trusted attached editor, never notification-suppressed input or native sheets');
