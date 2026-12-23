'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');

const root = path.resolve(__dirname, '../entry/src/main/ets');
const managerPath = path.join(root, 'proxy/core/ProxyManager.ets');
const watcherPath = path.join(root, 'proxy/core/NetworkWatcher.ets');
const corePath = path.join(root, 'proxy/core/MihomoCore.ets');
const constantsPath = path.join(root, 'proxy/core/ProxyConstants.ets');
const managerSource = fs.readFileSync(managerPath, 'utf8').replace(/\r/g, '');
const watcherSource = fs.readFileSync(watcherPath, 'utf8').replace(/\r/g, '');
const constantsSource = fs.readFileSync(constantsPath, 'utf8').replace(/\r/g, '');

assert.match(watcherSource, /static start\([\s\S]*onWifiDisabling\?: NetworkTransitionListener/,
  'NetworkWatcher exposes a synchronous Wi-Fi DISABLING callback');
assert.match(watcherSource, /status === 3[\s\S]*wifiDisablingListener[\s\S]*listener\('wifi_disabling'\)/,
  'Wi-Fi DISABLING invokes the pre-arm callback before settlement debounce');
assert.match(watcherSource, /validatedByNetId[\s\S]*validatedUpgradeNetId/,
  'validation state is tracked per netId and has an upgrade edge');
assert.match(watcherSource, /currentId === NetworkWatcher\.lastNetId && !validationUpgrade/,
  'validated upgrade bypasses same-snapshot deduplication');

assert.match(managerSource, /handoffRetryImmediate = this\.mode !== ProxyMode\.DIRECT/,
  'DIRECT mode cannot retain an immediate proxy-handoff retry');
assert.match(managerSource, /this\.state === ProxyRuntimeState\.RUNNING \|\| this\.isKernelLifecycleBusy\(\)/,
  'cached pre-arm does not start a second kernel over a running lifecycle');
assert.match(managerSource, /isRecoverableHandoffError\([\s\S]*新网络的代理出口验证失败/,
  'recoverable handoff failures are identified centrally');
assert.match(managerSource, /preserveHandoffRecovery[\s\S]*networkTransitionPending = true/,
  'fail-closed handoff errors retain a later VALIDATED recovery lane');
assert.match(managerSource, /currentDefaultValidated\(\)[\s\S]*retrying exit verification/,
  'VALIDATED edge retries exit verification without opening the gate');
assert.match(managerSource, /CHAINED_MIN_PROBE_REMAINING_MS[\s\S]*timeout < minimumBudget/,
  'starved chained and single probes are skipped before /delay');
assert.match(managerSource, /rankByRealProbeWall[\s\S]*realProbeWallMs[\s\S]*NetworkTransportType\.CELLULAR/,
  'route ranking uses real wall time with cellular fast-transport preference');
assert.match(managerSource, /WebEgressGate\.open\(true, this\.snapshot\.mixedPort, 0, routeKey\)/,
  'optimistic startup opens only the proxy route and never grants DIRECT');
assert.equal(constantsSource.includes("PRIMARY_PROBE_URL: string = 'https://1.1.1.1/cdn-cgi/trace'"), true,
  'the literal Cloudflare IP is the primary probe');
assert.equal(constantsSource.includes("FALLBACK_PROBE_URL: string = 'http://cp.cloudflare.com/generate_204'"), true,
  'the fallback probe is present');

const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const originalExtension = require.extensions['.ets'];
require.extensions['.ets'] = (module, filename) => {
  module._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};

async function flush() {
  for (let index = 0; index < 12; index++) await Promise.resolve();
}

async function testMihomoDeadlines() {
  const originalLoad = Module._load;
  Module._load = function (name, parent, main) {
    if (name === 'libmihomo.so') return { default: {} };
    return originalLoad.call(this, name, parent, main);
  };
  const coreModule = new Module(corePath, module);
  coreModule.filename = corePath;
  coreModule.paths = Module._nodeModulePaths(path.dirname(corePath));
  coreModule._compile(ts.transpileModule(fs.readFileSync(corePath, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, corePath);
  Module._load = originalLoad;

  const { MihomoCore } = coreModule.exports;
  const originalSetTimeout = global.setTimeout;
  const originalClearTimeout = global.clearTimeout;
  let timerId = 0;
  const timers = new Map();
  global.setTimeout = (callback, delay) => {
    const id = ++timerId;
    timers.set(id, { callback, delay });
    return id;
  };
  global.clearTimeout = id => timers.delete(id);
  try {
    MihomoCore.resetForTests();
    MihomoCore.testHooks = {
      start: async () => ({ ok: true }),
      stop: () => {},
      stopAsync: () => new Promise(() => {}),
      statusAsync: () => new Promise(() => {})
    };
    const stopped = MihomoCore.stopAsync();
    await flush();
    const stopTimer = [...timers.values()].find(item => item.delay === 10000);
    assert.ok(stopTimer, 'stopAsync installs a ten-second deadline aligned with native stop');
    stopTimer.callback();
    assert.equal((await stopped).error, '内核停止超时，已暂缓新的启动');

    MihomoCore.resetForTests();
    timers.clear();
    const status = MihomoCore.statusAsync();
    await flush();
    const statusTimer = [...timers.values()].find(item => item.delay === 2000);
    assert.ok(statusTimer, 'statusAsync installs a two-second deadline');
    statusTimer.callback();
    assert.equal((await status).error, '内核无响应，请重启应用');
    console.log('PASS Mihomo stop/status calls fail closed on bounded deadlines');
  } finally {
    MihomoCore.testHooks = null;
    MihomoCore.resetForTests();
    global.setTimeout = originalSetTimeout;
    global.clearTimeout = originalClearTimeout;
  }
}

async function testHandoffRecoveryState() {
  const sourcePath = path.join(__dirname, 'test-network-handoff.cjs');
  const source = fs.readFileSync(sourcePath, 'utf8');
  const end = source.indexOf('(async () => {');
  assert.ok(end > 0, 'network handoff fixture has an exportable prelude');
  const harness = new Module(sourcePath, module);
  harness.filename = sourcePath;
  harness.paths = Module._nodeModulePaths(__dirname);
  harness._compile(source.slice(0, end) +
    '\nmodule.exports = { ProxyManagerImpl, ProxyRuntimeState, ProxyMode, log };', sourcePath);
  const { ProxyManagerImpl, ProxyRuntimeState, ProxyMode, log } = harness.exports;
  const manager = new ProxyManagerImpl(log);
  manager.state = ProxyRuntimeState.RUNNING;
  manager.snapshot.state = ProxyRuntimeState.RUNNING;
  manager.mode = ProxyMode.STANDARD;
  manager.snapshot.networkTransitionPending = true;
  manager.stopStickyHeartbeat = () => {};
  manager.fail('新网络的代理出口验证失败，已保持阻断');
  assert.equal(manager.state, ProxyRuntimeState.ERROR);
  assert.equal(manager.snapshot.networkTransitionPending, true,
    'a failed handoff remains eligible for a later validation-edge retry');
  console.log('PASS failed handoff keeps the fail-closed VALIDATED recovery lane');
}

(async () => {
  await testMihomoDeadlines();
  await testHandoffRecoveryState();
  console.log('PASS handoff recovery and speed contract checks');
})().catch(error => {
  console.error(error.stack || error);
  process.exitCode = 1;
}).finally(() => {
  require.extensions['.ets'] = originalExtension;
});
