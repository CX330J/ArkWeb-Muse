'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require('D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.resolve(__dirname, '../entry/src/main/ets');
require.extensions['.ets'] = (module, filename) => {
  module._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};
let stopImpl = async () => {};
const timers = new Map(); let timerId = 0; const cleared = [];
const originalLoad = Module._load;
Module._load = function (name, parent, isMain) {
  if (name === '@kit.AbilityKit') return { common: {}, wantAgent: {}, WantAgent: class {}, Want: class {} };
  if (name === '@kit.BackgroundTasksKit') return { backgroundTaskManager: {
    on() {}, stopBackgroundRunning: (...args) => stopImpl(...args), updateBackgroundRunning: async () => {},
    BackgroundMode: { DATA_TRANSFER: 0 }
  } };
  if (name.endsWith('/SafeLogger')) return { appLogger: { info() {}, warn() {} } };
  if (name.endsWith('/NotificationModels')) return { APP_FOREGROUND_KEY: 'muse_app_foreground' };
  if (name === '@kit.ArkGraphics2D') return { displaySync: { create() { throw new Error('unused'); } } };
  if (name === '@kit.ArkUI') return { UIContext: class {} };
  return originalLoad.call(this, name, parent, isMain);
};
global.setInterval = (callback, delay) => { const id = ++timerId; timers.set(id, { callback, delay }); return id; };
global.clearInterval = id => { cleared.push(id); timers.delete(id); };
const { BackgroundKeeper } = require(path.join(root, 'proxy/core/BackgroundKeeper.ets'));
const ctx = { abilityInfo: { name: 'EntryAbility', bundleName: 'bundle' } };
(async () => {
  BackgroundKeeper.active = true; BackgroundKeeper.renewTimer = 91;
  stopImpl = async () => { throw new Error('stop rejected'); };
  const failed = await BackgroundKeeper.release(ctx);
  assert.equal(failed.ok, false); assert.equal(BackgroundKeeper.renewTimer, 0);
  assert.ok(cleared.includes(91), 'release rejection clears the renewal interval');

  BackgroundKeeper.active = true; BackgroundKeeper.transferGateEnabled = true;
  BackgroundKeeper.hasUserVisibleTransfer = true; BackgroundKeeper.transferProgress = 5;
  BackgroundKeeper.renewedProgress = 5; stopImpl = async () => {};
  BackgroundKeeper.startRenew(ctx);
  const renewal = [...timers.values()][0]; assert.ok(renewal, 'renewal timer starts'); renewal.callback();
  await Promise.resolve(); await Promise.resolve();
  assert.equal(BackgroundKeeper.renewTimer, 0, 'stalled progress releases and stops renewal');

  const frame = require(path.join(root, 'core/performance/FrameRateHelper.ets'));
  global.AppStorage = { value: false, get() { return this.value; } };
  let starts = 0;
  const pump = { setFrameRateRange() {}, onFrame() {}, offFrame() {}, start() { starts++; }, stop() {} };
  const host = { nowMs: () => 1000, armTimeout: () => 1, clearTimeout() {} };
  const booster = new frame.DisplaySync120HzBooster(undefined, host, () => pump);
  booster.boostFor(100); assert.equal(starts, 0, 'background booster is rejected');
  global.AppStorage.value = true; booster.boostFor(100); assert.equal(starts, 1, 'foreground booster starts');

  const source = fs.readFileSync(path.join(root, 'core/notifications/PersonalPush.ets'), 'utf8');
  assert.match(source, /export function onPersonalBackground\(\): void/);
  assert.match(source, /clearTimeout\(foregroundTimers\[i\]\)/);
  assert.match(source, /muse_app_foreground.*=== false/);
  console.log('Power/background retention: 4 tests passed.');
})().catch(error => { console.error(error.stack); process.exitCode = 1; });
