'use strict';
// Wave A1 items 2, 3, 9: handoff-proof deadline truth, non-poisoning Mihomo
// stop barrier + 10s timeout, and typed handoff failure classification.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.env.ARKWEB_TYPESCRIPT ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

const root = path.resolve(__dirname, '../entry/src/main/ets');
const originalExtension = require.extensions['.ets'];
require.extensions['.ets'] = (module, filename) => {
  module._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};
const { HandoffProofDeadline } = require(path.join(root, 'proxy/core/HandoffProofDeadline.ets'));

function deferred() {
  let resolve, reject;
  const promise = new Promise((yes, no) => { resolve = yes; reject = no; });
  return { promise, resolve, reject };
}
async function flush() { for (let i = 0; i < 12; i++) await Promise.resolve(); }

function installClock() {
  const previousNow = Date.now;
  const previousSet = global.setTimeout;
  const previousClear = global.clearTimeout;
  const timers = new Map();
  let seq = 0;
  let clockNow = 1000;
  Date.now = () => clockNow;
  global.setTimeout = (callback, delay) => { timers.set(++seq, { callback, delay, at: clockNow + delay }); return seq; };
  global.clearTimeout = id => timers.delete(id);
  const fire = (id) => {
    const timer = timers.get(id);
    if (timer === undefined) return false;
    timers.delete(id);
    clockNow = timer.at;
    timer.callback();
    return true;
  };
  const advance = (ms) => {
    const end = clockNow + ms;
    for (let guard = 0; guard < 50; guard++) {
      const next = [...timers].filter(([, t]) => t.at <= end).sort((a, b) => a[1].at - b[1].at)[0];
      if (next === undefined) break;
      fire(next[0]);
    }
    clockNow = end;
  };
  return {
    timers, fire, advance,
    now: () => clockNow,
    find: delay => [...timers].find(([, t]) => t.delay === delay),
    restore: () => { Date.now = previousNow; global.setTimeout = previousSet; global.clearTimeout = previousClear; }
  };
}

function testDeadline() {
  const clock = installClock();
  try {
    const deadline = new HandoffProofDeadline(clock.now(), 1000, 2000);
    let cancels = 0;
    deadline.attach(() => { cancels++; });
    assert.equal(deadline.remainingMs(), 2000, 'hard budget is in force without a fresh reserve');
    assert.equal(deadline.isExpired(), false);
    clock.advance(2000);
    assert.equal(cancels, 1, 'expiry fires the attached cancel');
    assert.equal(deadline.expired, true, 'expired flag is set on expiry');
    assert.equal(deadline.isExpired(), true);
    deadline.finish();
    assert.equal(deadline.isExpired(), true, 'finish() never clears expired');
    assert.equal(deadline.remainingMs(), 0);

    const empty = new HandoffProofDeadline(clock.now(), 1000, 2000);
    assert.equal(empty.remainingMs(), 2000);
    clock.advance(2500);
    assert.equal(empty.remainingMs(), 0, 'past the hard budget reports zero');
    assert.equal(empty.isExpired(), true, 'expiry is recorded even with no cancel attached');
    empty.finish();
    assert.equal(empty.isExpired(), true, 'finish keeps an empty-cancel expiry recorded');

    const reserved = new HandoffProofDeadline(clock.now(), 500, 2000);
    assert.equal(reserved.remainingMs(), 2000);
    reserved.markReserveReady();
    assert.equal(reserved.remainingMs(), 500, 'reserve-ready narrows the live budget');
    console.log('PASS handoff-proof deadline records expiry and never resets it');
  } finally {
    clock.restore();
  }
}

async function testMihomo() {
  const originalLoad = Module._load;
  Module._load = function (name, parent, main) {
    if (name === 'libmihomo.so') return { default: {} };
    return originalLoad.call(this, name, parent, main);
  };
  const corePath = path.join(root, 'proxy/core/MihomoCore.ets');
  const coreModule = new Module(corePath, module);
  coreModule.filename = corePath;
  coreModule.paths = Module._nodeModulePaths(path.dirname(corePath));
  coreModule._compile(ts.transpileModule(fs.readFileSync(corePath, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, corePath);
  Module._load = originalLoad;
  const { MihomoCore } = coreModule.exports;

  const clock = installClock();
  try {
    MihomoCore.resetForTests();
    const stopping = deferred();
    let statusCalls = 0;
    MihomoCore.testHooks = {
      start: async () => ({ ok: true }),
      stop: () => {},
      stopAsync: () => stopping.promise,
      statusAsync: async () => { statusCalls++; return { ok: true, running: 1 }; }
    };
    const stopped = MihomoCore.stopAsync();
    await flush();
    const stopTimer = clock.find(10000);
    assert.ok(stopTimer, 'stopAsync installs a 10,000ms deadline aligned with native');

    // A pending stop must not poison status: no permanent kernelPoisoned brick.
    const status = await MihomoCore.statusAsync();
    assert.equal(status.ok, true, 'status works while the native stop is still draining');
    assert.equal(statusCalls, 1);

    clock.fire(stopTimer[0]);
    const stopResult = await stopped;
    assert.equal(stopResult.ok, false);
    assert.match(stopResult.error, /内核停止超时/,
      'a still-running native stop reports the deferral message, not a permanent poison');

    // A replacement start waits for the exact native stop, then recovers.
    const starting = MihomoCore.start('fixture-config');
    let startResolved = false;
    starting.then(() => { startResolved = true; }, () => { startResolved = true; });
    await flush();
    assert.equal(startResolved, false, 'start blocks on the stop barrier instead of failing poisoned');
    stopping.resolve({ ok: true });
    await flush(); await flush();
    const startResult = await starting;
    assert.equal(startResult.ok, true, 'the start recovers once the native stop settles');
    console.log('PASS Mihomo stop uses a 10s timeout and a self-clearing barrier (no poison brick)');
  } finally {
    MihomoCore.testHooks = null;
    MihomoCore.resetForTests();
    clock.restore();
  }
}

function testPolicy() {
  const {
    HandoffFailureKind, classifyHandoffFailure, isRecoverableHandoffFailure, isRecoverableStartupFailure
  } = require(path.join(root, 'proxy/core/ProxyRecoveryPolicy.ets'));
  assert.equal(classifyHandoffFailure(''), HandoffFailureKind.NONE);
  assert.equal(classifyHandoffFailure('新网络的代理出口验证失败，已保持阻断'), HandoffFailureKind.EXIT_VERIFICATION);
  assert.equal(isRecoverableHandoffFailure('新网络的代理出口验证失败，已保持阻断'), true);
  assert.equal(classifyHandoffFailure('网络切换后的代理启动失败'), HandoffFailureKind.STARTUP);
  assert.equal(isRecoverableStartupFailure('网络切换后的代理启动失败'), true);
  assert.equal(classifyHandoffFailure('listen tcp 127.0.0.1:7890: bind: address already in use'),
    HandoffFailureKind.PORT_CONFLICT);
  assert.equal(isRecoverableHandoffFailure('listen tcp 127.0.0.1:7890: bind: address already in use'), true);
  assert.equal(classifyHandoffFailure('start canceled by stop'), HandoffFailureKind.CANCELLED);
  assert.equal(isRecoverableHandoffFailure('start canceled by stop'), false);
  assert.equal(classifyHandoffFailure('配置文件解析失败'), HandoffFailureKind.CONFIG);
  assert.equal(isRecoverableStartupFailure('config yaml parse failed'), false);
  assert.equal(classifyHandoffFailure('unexpected boom'), HandoffFailureKind.UNKNOWN);
  assert.equal(isRecoverableHandoffFailure('unexpected boom'), false);
  console.log('PASS handoff failure classification is typed and backward compatible');
}

(async () => {
  testDeadline();
  await testMihomo();
  testPolicy();
  console.log('PASS Wave A1 deadline / Mihomo / recovery-policy contract');
})().catch(error => {
  console.error(error.stack || error);
  process.exitCode = 1;
}).finally(() => { require.extensions['.ets'] = originalExtension; });
