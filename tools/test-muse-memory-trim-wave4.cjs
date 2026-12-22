const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = file => fs.readFileSync(path.join(root, file + '.ets'), 'utf8');
function method(source, name) {
  const match = source.match(new RegExp('^  (?:private )?(?:async )?' + name + '\\(', 'm'));
  assert.ok(match, name + ' exists');
  const ast = ts.createSourceFile('Fixture.ts', 'class Fixture {\n' + source.slice(match.index),
    ts.ScriptTarget.Latest, true);
  return ast.statements[0].members[0].getText(ast);
}
function harness(source, names, bindings) {
  const body = names.map(name => method(source, name)).join('\n');
  const sandbox = { exports: {}, ...bindings };
  vm.runInNewContext(ts.transpileModule('class Fixture {\n' + body +
    '\n} exports.Fixture=Fixture;', { compilerOptions: {
      target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
    } }).outputText, sandbox);
  return sandbox.exports.Fixture;
}

const levels = {
  MEMORY_LEVEL_MODERATE: 0,
  MEMORY_LEVEL_LOW: 1,
  MEMORY_LEVEL_CRITICAL: 2,
  MEMORY_LEVEL_UI_HIDDEN: 3,
  MEMORY_LEVEL_BACKGROUND_MODERATE: 4,
  MEMORY_LEVEL_BACKGROUND_LOW: 5,
  MEMORY_LEVEL_BACKGROUND_CRITICAL: 6
};
const stageSource = read('application/MyAbilityStage');
const stageStorage = new Map();
const dispatched = [];
const Stage = harness(stageSource, ['onMemoryLevel'], {
  AbilityConstant: { MemoryLevel: levels },
  AppCoordinator: { dispatchMemoryLevel: level => dispatched.push(level) },
  AppStorage: {
    get: key => stageStorage.get(key),
    setOrCreate(key, value) { stageStorage.set(key, value); }
  }
});
const stage = new Stage();
for (const level of Object.values(levels)) stage.onMemoryLevel(level);
assert.deepEqual(dispatched, Object.values(levels),
  'AbilityStage forwards every level so the coordinator can trim bounded caches');
assert.equal(stageStorage.get('muse_continuity_snapshot_evict_tick'), 4,
  'snapshot eviction remains limited to LOW and CRITICAL foreground/background levels');

const proxySettingsSource = read('proxy/core/ProxySettings');
const proxySettingsAst = ts.createSourceFile('ProxySettings.ts', proxySettingsSource,
  ts.ScriptTarget.Latest, true);
const preloadFunction = proxySettingsAst.statements.find(statement =>
  ts.isFunctionDeclaration(statement) && statement.name?.text === 'shouldPreloadProxyCore');
assert.ok(preloadFunction, 'shared proxy preload gate exists');
const preloadSandbox = { exports: {} };
vm.runInNewContext(ts.transpileModule("const ProxyMode = { DIRECT: 'direct' };\n" +
  preloadFunction.getText(proxySettingsAst) +
  '\nexports.shouldPreloadProxyCore=shouldPreloadProxyCore;', { compilerOptions: {
    target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
  } }).outputText, preloadSandbox);
const shouldPreloadProxyCore = preloadSandbox.exports.shouldPreloadProxyCore;
const emptyProxySettings = {
  enabled: false, mode: 'direct', chainAdvanced: { enabled: false },
  automation: { enabled: false }, groupSelections: [], pendingPreferredNode: ''
};
assert.equal(shouldPreloadProxyCore(emptyProxySettings, false), false,
  'a clean direct install avoids loading an unused Go kernel');
assert.equal(shouldPreloadProxyCore({ ...emptyProxySettings, enabled: true }, false), true,
  'an enabled proxy preserves early preload');
assert.equal(shouldPreloadProxyCore({ ...emptyProxySettings, mode: 'standard' }, false), true,
  'a saved exit mode preserves early preload');
assert.equal(shouldPreloadProxyCore({ ...emptyProxySettings,
  chainAdvanced: { enabled: true } }, false), true, 'configured chain preserves early preload');
assert.equal(shouldPreloadProxyCore({ ...emptyProxySettings,
  automation: { enabled: true } }, false), true, 'network automation preserves early preload');
assert.equal(shouldPreloadProxyCore({ ...emptyProxySettings,
  groupSelections: [{ group: 'exit', node: 'saved-node' }] }, false), true,
  'a saved exit selection preserves early preload');
assert.equal(shouldPreloadProxyCore(emptyProxySettings, true), true,
  'saved subscription metadata preserves early preload');

const plans = new Map([
  [levels.MEMORY_LEVEL_LOW, {
    levelName: 'low', trimUiCaches: true, trimFingerprintCache: true,
    trimWebBackForwardCache: true, purgeInactiveWebCaches: false,
    keepActiveSessionCookies: true, keepLiveMuseWebView: true
  }],
  [levels.MEMORY_LEVEL_CRITICAL, {
    levelName: 'critical', trimUiCaches: true, trimFingerprintCache: true,
    trimWebBackForwardCache: true, purgeInactiveWebCaches: true,
    keepActiveSessionCookies: true, keepLiveMuseWebView: true
  }]
]);
const trims = [];
const fingerprintResets = [];
let uiTrimCount = 0;
let relaxCount = 0;
const Coordinator = harness(read('app/AppCoordinator'), ['handleMemoryLevel'], {
  appLogger: { info() {}, warn() {} },
  TAG: 'test',
  resetFingerprintScriptCache: () => fingerprintResets.push(true),
  applyWebMemoryTrim: (plan, controller) => trims.push({ plan, controller })
});
const controller = { marker: 'live-controller' };
const coordinator = Object.assign(new Coordinator(), {
  disposed: false,
  memoryPressurePolicy: { evaluate: level => plans.get(level) },
  proxyManager: { trimMemoryCaches: () => { uiTrimCount++; } },
  controller,
  armBfCacheRelax: () => { relaxCount++; }
});
coordinator.handleMemoryLevel(levels.MEMORY_LEVEL_LOW);
coordinator.handleMemoryLevel(levels.MEMORY_LEVEL_CRITICAL);
assert.equal(uiTrimCount, 2, 'LOW and CRITICAL trim bounded coordinator caches');
assert.equal(fingerprintResets.length, 2, 'rebuildable fingerprint cache is released');
assert.equal(trims.length, 2, 'ArkWeb receives both pressure trim plans');
assert.equal(trims[0].controller, controller, 'the active controller is retained and trimmed in place');
assert.equal(relaxCount, 2, 'BFCache pressure mode is scheduled to relax again');
assert.ok(trims.every(item => item.plan.keepActiveSessionCookies && item.plan.keepLiveMuseWebView),
  'trim plans preserve the active session and live WebView');
assert.doesNotMatch(method(read('app/AppCoordinator'), 'handleMemoryLevel'), /remountWebHost|clearCache\(true\)/,
  'pressure handling neither remounts the live page nor clears persistent cache');

const webLifecycle = read('web/WebLifecycle');
assert.match(webLifecycle, /trimMemoryByPressureLevel\(pressure\)/,
  'ArkWeb engine receives its safe pressure-level trim');
assert.match(webLifecycle, /removeCache\(WEB_RAM_CACHE_CLEAR_ROM\)/,
  'critical cache clearing uses the RAM-only flag');
assert.match(webLifecycle, /WEB_RAM_CACHE_CLEAR_ROM: boolean = false/,
  'disk cache, cookies, and localStorage remain intact');

const coordinatorSource = read('app/AppCoordinator');
let fingerprintBuilds = 0;
let enhancementBuilds = 0;
const CoordinatorScripts = harness(coordinatorSource, ['rebuildDocumentStartScripts'], {
  buildFingerprintScriptCacheKey: fingerprint => fingerprint.key,
  buildFingerprintDocumentStartScript: () => { fingerprintBuilds++; return 'fp-' + fingerprintBuilds; },
  buildDefaultEnhancementScripts: () => {
    enhancementBuilds++;
    return [{ script: 'enh', scriptRules: [] }];
  }
});
const profile = { fingerprint: { key: 'fp-a' } };
const scripts = Object.assign(new CoordinatorScripts(), {
  activeProfile: profile,
  pendingStorageRestoreScript: '',
  documentStartScripts: [],
  cachedDocumentStartFingerprintKey: '',
  cachedDocumentStartRestoreScript: '',
  documentStartScriptsCacheValid: false,
  scriptByteReport: { totalBytes: 0 },
  syncApplicationLanguage() {}
});
scripts.rebuildDocumentStartScripts();
const firstBundle = scripts.documentStartScripts;
scripts.rebuildDocumentStartScripts();
assert.equal(scripts.documentStartScripts, firstBundle,
  'identical profile and restore state reuse the same ScriptItem bundle');
assert.equal(fingerprintBuilds, 1, 'same-profile rebuild skips fingerprint JavaScript construction');
assert.equal(enhancementBuilds, 1, 'same-profile rebuild skips enhancement wrappers');
profile.fingerprint.key = 'fp-b';
scripts.rebuildDocumentStartScripts();
assert.equal(fingerprintBuilds, 2, 'fingerprint edits invalidate the script bundle');
scripts.pendingStorageRestoreScript = 'restore-b';
scripts.rebuildDocumentStartScripts();
assert.equal(scripts.documentStartScripts[1].script, 'restore-b',
  'session restore script changes invalidate the cache and retain restore ordering');

const hostSource = read('web/MuseWebHost');
const iconBoost = '__ICON_BOOST__';
const HostScripts = harness(hostSource, ['documentStartScriptsForLoad'], { ICON_BOOST_JS: iconBoost });
const hostSourceA = [
  { script: 'fp', scriptRules: [] },
  { script: iconBoost, scriptRules: [] }
];
const host = Object.assign(new HostScripts(), {
  appliedDocumentStartScripts: hostSourceA,
  documentStartScriptsRevision: 1,
  defaultEnhancementScripts: [{ script: 'default', scriptRules: [] }],
  downloadScripts: [{ script: 'download', scriptRules: [] }],
  cachedDocumentStartRevision: -1,
  cachedDocumentStartSource: null,
  cachedDocumentStartLoadScripts: []
});
const hostBundle = host.documentStartScriptsForLoad();
assert.equal(host.documentStartScriptsForLoad(), hostBundle,
  'render repeats reuse the filtered document-start bundle');
assert.equal(hostBundle.map(item => item.script).join(','), 'fp,download',
  'the icon boost stays excluded and the download bridge remains included');
host.appliedDocumentStartScripts = [{ script: 'fp-next', scriptRules: [] }];
host.documentStartScriptsRevision += 1;
assert.equal(host.documentStartScriptsForLoad().map(item => item.script).join(','), 'fp-next,download',
  'an applied script-set revision invalidates the WebHost cache');

const configCalls = [];
const LazyCloud = harness(coordinatorSource,
  ['ensureCloudPushConfigured', 'hasPersistedCloudPushBinding'], {});
const lazy = Object.assign(new LazyCloud(), {
  cloudPushConfigured: false,
  context: { marker: 'ui-context' },
  activeProfile: { id: 'active' },
  profiles: [],
  cloudPush: {
    hasSavedSystemBinding: () => false,
    hasSavedBinding: () => false,
    configure: context => configCalls.push(context)
  }
});
assert.equal(lazy.ensureCloudPushConfigured(false), false,
  'unpaired cold startup skips configuration and remote_push.json parsing');
assert.equal(configCalls.length, 0);
assert.equal(lazy.ensureCloudPushConfigured(true), true,
  'an explicit push UI action configures the service on demand');
assert.equal(lazy.ensureCloudPushConfigured(true), true);
assert.equal(configCalls.length, 1, 'configuration is idempotent');
const savedBindingLazy = Object.assign(new LazyCloud(), {
  cloudPushConfigured: false,
  context: { marker: 'ui-context' },
  activeProfile: { id: 'active' },
  profiles: [{ id: 'other' }],
  cloudPush: {
    hasSavedSystemBinding: () => false,
    hasSavedBinding: profileId => profileId === 'other',
    configure: context => configCalls.push(context)
  }
});
assert.equal(savedBindingLazy.ensureCloudPushConfigured(false), true,
  'a saved binding on another profile still warms push after the first paint');
assert.equal(configCalls.length, 2);

const warmupTimers = new Map();
let warmupTimerId = 0;
const Warmup = harness(coordinatorSource,
  ['scheduleCloudPushWarmup', 'cancelCloudPushWarmup'], {
    // Bind the production module constant; the delay assertion below pins its value.
    CLOUD_PUSH_WARMUP_DELAY_MS: Number(
      /^const CLOUD_PUSH_WARMUP_DELAY_MS: number = (\d+);/m.exec(coordinatorSource)[1]),
    setTimeout: (callback, delay) => {
      const id = ++warmupTimerId;
      warmupTimers.set(id, { callback, delay });
      return id;
    },
    clearTimeout: id => warmupTimers.delete(id)
  });
let refreshCount = 0;
let pollCount = 0;
const warmup = Object.assign(new Warmup(), {
  cloudPushWarmupDone: false,
  cloudPushWarmupTimerId: -1,
  disposed: false,
  pageVisible: true,
  initialized: false,
  refreshCloudPush: () => { refreshCount++; },
  pollLocalPushReceiver: () => { pollCount++; }
});
warmup.scheduleCloudPushWarmup();
const firstWarmupId = warmupTimerId;
assert.equal(warmupTimers.get(firstWarmupId).delay, 500,
  'cloud push setup waits until after the shell frame');
const firstWarmup = warmupTimers.get(firstWarmupId);
warmupTimers.delete(firstWarmupId);
firstWarmup.callback();
assert.equal(refreshCount, 0, 'cloud warmup waits until coordinator initialization completes');
warmup.initialized = true;
warmup.scheduleCloudPushWarmup();
const secondWarmupId = warmupTimerId;
const secondWarmup = warmupTimers.get(secondWarmupId);
warmupTimers.delete(secondWarmupId);
secondWarmup.callback();
assert.equal(refreshCount, 1);
assert.equal(pollCount, 1);

warmup.cloudPushWarmupDone = false;
warmup.scheduleCloudPushWarmup();
const pendingWarmupId = warmup.cloudPushWarmupTimerId;
warmup.cancelCloudPushWarmup();
assert.equal(warmupTimers.has(pendingWarmupId), false,
  'backgrounding cancels pending cold-start cloud work');

const runInit = method(coordinatorSource, 'runInit');
assert.doesNotMatch(runInit, /cloudPush\.configure\(/,
  'cloud configuration is removed from the cold-start init path');
const runtimeBranch = method(coordinatorSource, 'initRuntimeBranch');
assert.match(runtimeBranch, /shouldPreloadProxyCore\(settings\.getCached\(\), false\)/,
  'the coordinator gates core load on persisted settings');
assert.match(runtimeBranch, /this\.subs\.list\(\)\.length > 0/,
  'saved subscription metadata can still trigger an early load');
console.log('PASS memory trim forwarding, script bundle caching, and lazy push setup');
