const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require('D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const source = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/application/MyAbilityStage.ets'), 'utf8');
function fixture(failingCall = '', coreAvailable = true, deviceType = 'phone',
  proxyConfigured = true, loadOk = true, modeToken = 'direct', rememberedNetworkKey = 'wifi:home',
  environment = { online: true, transport: 'wifi', ssid: 'home', networkKey: 'wifi:home', detectedAt: 1 }) {
  const calls = [], events = [], loadArgs = [], logs = [];
  let resolveInit;
  let coreLoad = null, nativeLoads = 0, loadAsyncCalls = 0;
  const controller = {};
  for (const name of ['initializeWebEngine', 'enableBackForwardCache', 'setRenderProcessMode',
    'setSiteIsolationMode', 'setUserAgentClientHintsEnabled', 'setWebDebuggingAccess',
    'setAutoPreconnect', 'setConnectionTimeout', 'setSocketIdleTimeout', 'enableAdvancedSecurityMode',
    'prepareForPageLoad']) {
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
      if (name === '@kit.AbilityKit') return { AbilityStage: class {
        context = { bundleCodeDir: 'bundle-code-dir', filesDir: 'safe-files-dir' };
      } };
      if (name === '@kit.BasicServicesKit') return { BusinessError: class {}, deviceInfo: { deviceType } };
      if (name === '@kit.ArkWeb') return { webview: { WebviewController: controller,
        BackForwardCacheSupportedFeatures: class {}, RenderProcessMode: { SINGLE: 0, MULTIPLE: 1 },
        SiteIsolationMode: { STRICT: 1 } } };
      if (name.endsWith('/CoreServices')) return { CoreServices: { init: () => {
        events.push('core-services-init');
        return new Promise(resolve => { resolveInit = resolve; });
      }, prefs: { isReady: () => true, getString: (key, fallback) => {
        if (key === 'last-proxy-mode') return modeToken;
        if (key === 'last-proxy-network') return rememberedNetworkKey;
        return fallback;
      } }, logger: { info() {}, warn() {} } } };
      if (name.endsWith('/AppCoordinator')) return { AppCoordinator: { dispatchMemoryLevel() {} } };
      if (name.endsWith('/ProxySettings')) return {
        ProxySettingsStore: class {
          loadAll() {
            events.push('proxy-settings-read');
            return Promise.resolve({ configured: proxyConfigured });
          }
        },
        shouldPreloadProxyCore: snapshot => snapshot.configured
      };
      if (name.endsWith('/SafeLogger')) return { appLogger: {
        info: (...args) => logs.push(args), errorObject() {}
      } };
      if (name.endsWith('/AppConfig')) return { MUSE_HOME_URL: 'https://muse.ai',
        WEB_CONNECTION_TIMEOUT_S: 30, WEB_SOCKET_IDLE_TIMEOUT_S: 60 };
      if (name.endsWith('/StorageKeys')) return { STAGE_STARTED_AT_MS: 'stage',
        LAST_PROXY_MODE: 'last-proxy-mode', LAST_PROXY_NETWORK_KEY: 'last-proxy-network' };
      if (name.endsWith('/LastExitMemory')) return { LastProxyMode: { DIRECT: 'direct' },
        parseLastProxyMode: value => value === 'direct' ? 'direct' : value === 'standard' ? 'standard' :
          value === 'chained' ? 'chained' : 'unknown' };
      if (name.endsWith('/NetworkAutomationContracts')) return { NetworkTransportType: { WIFI: 'wifi' } };
      if (name.endsWith('/NetworkWatcher')) return { NetworkWatcher: {
        queryCurrentEnvironment: () => environment
      } };
      if (name.endsWith('/NetworkAutoRuleEngine')) return { isUnknownWifiSsid: ssid => {
        const value = ssid.trim().toLowerCase();
        return value.length === 0 || value === '<unknown>' || value === '<unknown ssid>';
      } };
      if (name.endsWith('/MihomoCore')) return { MihomoCore: {
        isAvailable: () => coreAvailable,
        loadAsync: (...args) => {
          loadAsyncCalls++;
          loadArgs.push(args);
          if (coreLoad) return coreLoad;
          events.push('core-load-start');
          nativeLoads++;
          coreLoad = Promise.resolve({ ok: loadOk });
          return coreLoad;
        }
      } };
      throw Error('Unexpected import ' + name);
    }
  };
  vm.runInNewContext(output, sandbox);
  return { Stage: sandbox.exports.default, calls, storage, events, loadArgs, logs,
    shouldPreconnectForRememberedDirectWifi: sandbox.exports.shouldPreconnectForRememberedDirectWifi,
    resolveInit: () => resolveInit(), nativeLoads: () => nativeLoads,
    loadAsyncCalls: () => loadAsyncCalls };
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
test('SINGLE renderer skips unsupported site isolation and logs the reason', () => {
  const { Stage, calls, logs } = fixture(); new Stage().onCreate();
  assert.equal(calls.find(call => call.name === 'setWebDebuggingAccess').args[0], false);
  assert.equal(calls.find(call => call.name === 'setRenderProcessMode').args[0], 0);
  assert.equal(calls.some(call => call.name === 'setSiteIsolationMode'), false);
  assert.ok(logs.some(args => args[1] === 'site isolation mode skipped for SINGLE render process mode'));
});
test('MULTIPLE renderer keeps strict site isolation', () => {
  const { Stage, calls } = fixture('', true, '2in1'); new Stage().onCreate();
  assert.equal(calls.find(call => call.name === 'setRenderProcessMode').args[0], 1);
  assert.equal(calls.find(call => call.name === 'setSiteIsolationMode').args[0], 1);
});
console.log('Passed ' + checks + ' application stage checks.');
async function verifyEarlyProxyCoreLoad() {
  const f = fixture('', false);
  new f.Stage().onCreate();
  assert.deepEqual(f.events, ['core-services-init', 'proxy-settings-read'],
    'preferences are checked without waiting for HUKS initialization');
  await Promise.resolve();
  assert.equal(f.events[2], 'core-load-start',
    'configured proxy preload begins while the CoreServices promise is still pending');
  assert.deepEqual(f.loadArgs[0], ['bundle-code-dir', 'safe-files-dir'],
    'the safe directory is supplied before native core loading');
  f.resolveInit();
  await Promise.resolve(); await Promise.resolve();
  assert.equal(f.loadAsyncCalls(), 1, 'one configured preload is attempted per AbilityStage');
  assert.equal(f.nativeLoads(), 1, 'both calls join one native load');
  checks++;
  console.log('PASS configured proxy core preload overlaps CoreServices without duplicate loads');
  const skipped = fixture('', false, 'phone', false);
  new skipped.Stage().onCreate();
  skipped.resolveInit();
  await Promise.resolve(); await Promise.resolve();
  assert.equal(skipped.loadAsyncCalls(), 0, 'unconfigured installs do not dlopen Mihomo');
  checks++;
  console.log('PASS unconfigured installs skip the native proxy preload');
  const failed = fixture('', false, 'phone', true, false);
  new failed.Stage().onCreate();
  await Promise.resolve();
  failed.resolveInit();
  await Promise.resolve(); await Promise.resolve();
  assert.equal(failed.loadAsyncCalls(), 1, 'a failed dlopen is not retried by the stage completion callback');
  new failed.Stage().onCreate();
  failed.resolveInit();
  await Promise.resolve(); await Promise.resolve();
  assert.equal(failed.loadAsyncCalls(), 1, 'a second AbilityStage does not retry the process-cached failure');
  checks++;
  console.log('PASS a failed AbilityStage dlopen is cached for the stage lifetime');
  await verifyRememberedWifiPreconnect();
  console.log('Passed ' + checks + ' application stage checks.');
}

async function verifyRememberedWifiPreconnect() {
  const matching = fixture();
  new matching.Stage().onCreate();
  await Promise.resolve(); await Promise.resolve();
  const prepare = matching.calls.find(call => call.name === 'prepareForPageLoad');
  assert.deepEqual(prepare.args, ['https://muse.ai', true, 2]);
  assert.ok(matching.calls.findIndex(call => call.name === 'prepareForPageLoad') >
    matching.calls.findIndex(call => call.name === 'initializeWebEngine'),
  'preconnect starts asynchronously after engine initialization');
  checks++;
  console.log('PASS matching persisted Wi-Fi direct route prepares two page-load sockets');

  const cases = [
    ['standard', 'wifi:home', { online: true, transport: 'wifi', ssid: 'home', networkKey: 'wifi:home', detectedAt: 1 }],
    ['chained', 'wifi:home', { online: true, transport: 'wifi', ssid: 'home', networkKey: 'wifi:home', detectedAt: 1 }],
    ['direct', 'wifi:home', { online: true, transport: 'cellular', ssid: '', networkKey: 'cellular', detectedAt: 1 }],
    ['direct', 'wifi:other', { online: true, transport: 'wifi', ssid: 'home', networkKey: 'wifi:home', detectedAt: 1 }],
    ['direct', 'wifi:<unknown>', { online: true, transport: 'wifi', ssid: '<unknown>',
      networkKey: 'wifi:<unknown>', detectedAt: 1 }]
  ];
  for (const [mode, rememberedKey, environment] of cases) {
    const skipped = fixture('', true, 'phone', true, true, mode, rememberedKey, environment);
    new skipped.Stage().onCreate();
    await Promise.resolve(); await Promise.resolve();
    assert.equal(skipped.calls.some(call => call.name === 'prepareForPageLoad'), false,
      'non-direct, cellular, mismatched, and unknown Wi-Fi routes do not preconnect');
  }
  const failedEngine = fixture('initializeWebEngine');
  new failedEngine.Stage().onCreate();
  await Promise.resolve(); await Promise.resolve();
  assert.equal(failedEngine.calls.some(call => call.name === 'prepareForPageLoad'), false,
    'preconnect is skipped when engine initialization fails');
  checks++;
  console.log('PASS proxy-required, cellular, mismatched, unknown Wi-Fi, and failed-engine routes skip preconnect');
}

verifyEarlyProxyCoreLoad().catch(error => { console.error(error.stack); process.exitCode = 1; });
