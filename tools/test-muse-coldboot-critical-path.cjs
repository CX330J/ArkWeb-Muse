'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const source = fs.readFileSync(path.resolve(__dirname,
  '../entry/src/main/ets/app/AppCoordinator.ets'), 'utf8').replace(/\r/g, '');
const ast = ts.createSourceFile('Coordinator.ts', source, ts.ScriptTarget.Latest, true);
const coordinator = ast.statements.find(node => ts.isClassDeclaration(node) &&
  node.name?.text === 'AppCoordinator');
function method(name) {
  const member = coordinator.members.find(item => item.name?.getText(ast) === name);
  assert.ok(member, name);
  return member.getText(ast);
}
const names = ['initRuntimeBranch', 'shouldUseDirectWifiStartupFastLane',
  'loadStartupSubscriptionCacheInBackground', 'loadStartupSubscriptionCache',
  'scheduleInstalledVersionLookup'];
const code = ts.transpileModule('class Fixture {' + names.map(method).join('\n') +
  '} globalThis.Fixture = Fixture;', { compilerOptions: { target: ts.ScriptTarget.ES2021 } }).outputText;
let preloadCore = false;
const sandbox = { Promise, Date, TAG: 'test', LastProxyMode: { DIRECT: 'direct' },
  UpdateCheckStatus: { IDLE: 'idle' },
  ProxyMode: { DIRECT: 'direct', STANDARD: 'standard' }, CoreServices: { logger: { warn() {} } },
  shouldPreloadProxyCore: () => preloadCore,
  mapNetworkEnvironment: value => value,
  mapAutomationConfig: () => ({}), isUnknownWifiSsid: value => !value || value === '<unknown>' };
vm.runInNewContext(code, sandbox);
const Fixture = sandbox.Fixture;
function deferred() {
  let resolve;
  const promise = new Promise(done => { resolve = done; });
  return { promise, resolve };
}
const tick = () => new Promise(resolve => setImmediate(resolve));
function setup(network, requiresProxy, pendingInit, pendingCache = null) {
  const events = [];
  const cacheWait = pendingCache === null ? Promise.resolve() : pendingCache.promise;
  const subs = { init() { events.push('subs-init'); return pendingInit.promise; },
    list: () => [{ id: 'saved' }],
    getActiveData: async () => { events.push('cache-start'); await cacheWait; events.push('cache-done'); },
    getEnabledPooledData: async () => { events.push('pool-cache-start'); await cacheWait; events.push('pool-cache-done'); } };
  const settings = { loadAll: async () => {}, getCached: () => ({ enabled: false,
    mode: 'direct', refreshAfterSwitch: true, autoSelectOnStart: false,
    chainAdvanced: { enabled: false } }) };
  const value = Object.assign(new Fixture(), { disposed: false, initialized: false,
    lastExitMode: 'direct', proxyRequired: requiresProxy,
    targetMode: requiresProxy ? 'standard' : 'direct',
    proxyManager: { init: async () => {}, wireDependencies() {}, setSwitchObserver() {},
      setChainInjectionBuilder() {}, getSubscriptions: () => subs,
      getAutomationConfig: async () => ({}), getCurrentNetwork: () => network,
      getLastAutomationDecision: () => null },
    evaluateProxyRequirement() { this.proxyRequired = requiresProxy;
      this.targetMode = requiresProxy ? 'standard' : 'direct'; },
    startProxyEarlyIfReady: async () => { events.push('policy-ready'); },
    beginStartupCoreLoad: () => { events.push('core'); return Promise.resolve(); },
    refreshProxyData() {}, publish() {}, errText: String });
  return { value, events, settings };
}
async function test(name, action) { await action(); console.log('PASS ' + name); }
(async () => {
  await test('DIRECT known Wi-Fi does not await subscription cache or core', async () => {
    const pending = deferred();
    const pendingCore = deferred();
    const pendingCache = deferred();
    const { value, events, settings } = setup({ online: true, transport: 'wifi', ssid: 'home' },
      false, pending, pendingCache);
    value.beginStartupCoreLoad = () => { events.push('core'); return pendingCore.promise; };
    preloadCore = true;
    let done = false;
    const running = value.initRuntimeBranch({}, settings, {}, {}, {}).then(() => { done = true; });
    await tick();
    assert.equal(done, false, 'registry initialization still finishes before UI access');
    pending.resolve();
    await running;
    assert.equal(done, true);
    assert.ok(events.includes('policy-ready') && events.includes('subs-init'));
    assert.ok(events.includes('cache-start') && events.includes('core'));
    assert.ok(!events.includes('cache-done'), 'provider cache remains pending after runtime branch returns');
    pendingCache.resolve();
    pendingCore.resolve(); preloadCore = false;
    await tick();
    assert.ok(events.includes('cache-done'));
  });
  await test('cellular, unknown Wi-Fi, and proxy-required decisions miss fast lane', async () => {
    for (const network of [{ online: true, transport: 'cellular', ssid: '' },
      { online: true, transport: 'wifi', ssid: '<unknown>' }]) {
      const { value } = setup(network, false, deferred());
      assert.equal(await value.shouldUseDirectWifiStartupFastLane({ getCached: () => ({}) }), false);
    }
    const { value } = setup({ online: true, transport: 'wifi', ssid: 'home' }, true, deferred());
    assert.equal(await value.shouldUseDirectWifiStartupFastLane({ getCached: () => ({}) }), false);
  });
  await test('proxy-required branch retains awaited subscription/cache work', async () => {
    const pending = deferred();
    const { value, events, settings } = setup({ online: true, transport: 'wifi', ssid: 'home' },
      true, pending);
    preloadCore = true;
    let done = false;
    const running = value.initRuntimeBranch({}, settings, {}, {}, {}).then(() => { done = true; });
    await tick(); assert.equal(done, false);
    pending.resolve(); await running;
    assert.ok(events.includes('core') && events.includes('cache-done') && events.includes('policy-ready'));
    preloadCore = false;
  });
  await test('version lookup is single-flight and updates after its caller returns', async () => {
    const pending = deferred(); let reads = 0;
    const value = Object.assign(new Fixture(), { disposed: false, initialized: true,
      installedVersionLookupStarted: false,
      updateState: { status: 'idle', currentVersion: '1.0.0', dismissedTag: 'v1', lastCheckedAt: 7 },
      readInstalledVersionName() { reads++; return pending.promise; },
      publish() { this.published = true; } });
    assert.equal(value.scheduleInstalledVersionLookup(), undefined);
    value.scheduleInstalledVersionLookup(); assert.equal(reads, 1);
    pending.resolve('2.0.0'); await tick();
    assert.equal(value.updateState.currentVersion, '2.0.0');
    assert.equal(value.updateState.dismissedTag, 'v1');
    assert.equal(value.updateState.lastCheckedAt, 7); assert.equal(value.published, true);
  });
  await test('filter decoding is deduplicated and startup ordering is retained', () => {
    assert.equal((source.match(/this\.filterConfig = this\.loadFilterConfig\(\);/g) || []).length, 1);
    assert.match(source, /this\.scheduleInstalledVersionLookup\(\);/);
    assert.doesNotMatch(source, /await this\.readInstalledVersionName\(\)/);
    const start = source.indexOf('private async initRuntimeBranch(');
    assert.ok(source.indexOf('shouldUseDirectWifiStartupFastLane(settings)', start) <
      source.indexOf('await this.subs.init();', start));
    assert.ok(source.indexOf('await Promise.all(branches);') <
      source.indexOf('this.rebuildDocumentStartScripts();'));
  });
})().catch(error => { console.error(error); process.exitCode = 1; });
