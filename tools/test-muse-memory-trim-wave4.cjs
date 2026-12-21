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
console.log('PASS AbilityStage memory forwarding and active-session-safe trim');
