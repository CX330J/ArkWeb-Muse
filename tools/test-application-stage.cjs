const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require('D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const source = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/application/MyAbilityStage.ets'), 'utf8');
function fixture(failingCall = '') {
  const calls = [];
  const controller = {};
  for (const name of ['initializeWebEngine', 'enableBackForwardCache', 'setRenderProcessMode',
    'setSiteIsolationMode', 'setUserAgentClientHintsEnabled', 'setWebDebuggingAccess',
    'setAutoPreconnect', 'setConnectionTimeout', 'setSocketIdleTimeout', 'enableAdvancedSecurityMode']) {
    controller[name] = (...args) => {
      calls.push({ name, args });
      if (name === failingCall) throw Error('fixture failure');
    };
  }
  const output = ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
  } }).outputText;
  const storage = new Map();
  const sandbox = { exports: {}, Date, AppStorage: { setOrCreate: (key, value) => storage.set(key, value) },
    require(name) {
      if (name === '@kit.AbilityKit') return { AbilityStage: class {} };
      if (name === '@kit.ArkWeb') return { webview: { WebviewController: controller,
        BackForwardCacheSupportedFeatures: class {}, RenderProcessMode: { MULTIPLE: 1 },
        SiteIsolationMode: { STRICT: 1 } } };
      if (name.endsWith('/CoreServices')) return { CoreServices: { init: async () => {} } };
      if (name.endsWith('/SafeLogger')) return { appLogger: { info() {}, errorObject() {} } };
      if (name.endsWith('/AppConfig')) return { WEB_CONNECTION_TIMEOUT_S: 30, WEB_SOCKET_IDLE_TIMEOUT_S: 60 };
      if (name.endsWith('/StorageKeys')) return { STAGE_STARTED_AT_MS: 'stage' };
      if (name.endsWith('/MihomoCore')) return { MihomoCore: { isAvailable: () => true } };
      throw Error('Unexpected import ' + name);
    }
  };
  vm.runInNewContext(output, sandbox);
  return { Stage: sandbox.exports.default, calls, storage };
}
let checks = 0;
function test(name, run) { run(); checks++; console.log('PASS ' + name); }
test('automatic preconnect is disabled before the first engine initialization', () => {
  const { Stage, calls } = fixture();
  new Stage().onCreate();
  const disabled = calls.findIndex(call => call.name === 'setAutoPreconnect' && call.args[0] === false);
  const initialized = calls.findIndex(call => call.name === 'initializeWebEngine');
  assert.ok(disabled >= 0 && disabled < initialized, 'disable preconnect before engine startup');
  assert.equal(calls[0].name, 'setAutoPreconnect');
  assert.equal(calls.filter(call => call.name === 'setAutoPreconnect').length, 1);
});
test('engine initialization remains once per process on repeated stage creation', () => {
  const { Stage, calls } = fixture();
  new Stage().onCreate(); new Stage().onCreate();
  assert.equal(calls.filter(call => call.name === 'initializeWebEngine').length, 1);
});
test('an unavailable preconnect API does not prevent application creation', () => {
  const { Stage, calls } = fixture('setAutoPreconnect');
  assert.doesNotThrow(() => new Stage().onCreate());
  assert.ok(calls.some(call => call.name === 'initializeWebEngine'));
});
test('engine failure still applies UDP and service worker security', () => {
  const { Stage, calls, storage } = fixture('initializeWebEngine');
  new Stage().onCreate();
  const security = calls.find(call => call.name === 'enableAdvancedSecurityMode');
  assert.equal(security.args[0].disableNonProxyUDP, true);
  assert.equal(security.args[0].disableServiceWorker, true);
  assert.equal(storage.get('muse_advanced_security_udp_disabled'), true);
});
test('debugging stays disabled and process isolation remains strict', () => {
  const { Stage, calls } = fixture(); new Stage().onCreate();
  assert.equal(calls.find(call => call.name === 'setWebDebuggingAccess').args[0], false);
  assert.equal(calls.find(call => call.name === 'setRenderProcessMode').args[0], 1);
  assert.equal(calls.find(call => call.name === 'setSiteIsolationMode').args[0], 1);
});
console.log('Passed ' + checks + ' application stage checks.');
