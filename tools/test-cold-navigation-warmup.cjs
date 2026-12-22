'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require('D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.resolve(__dirname, '../entry/src/main/ets');

function compile(file, requireLocal = () => { throw Error('unexpected import'); }, globals = {}) {
  const output = ts.transpileModule(fs.readFileSync(file, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText;
  const result = {};
  Function('exports', 'require', ...Object.keys(globals), output)(result, requireLocal, ...Object.values(globals));
  return result;
}

const { ColdNavigationWarmup } = compile(path.join(root, 'proxy/core/ColdNavigationWarmup.ets'));

function gateFixture(routeSucceeds = true, advancedSecurity = true) {
  const events = [];
  // c711263: proxy ingress requires the MyAbilityStage advanced-security flag.
  const AppStorage = { get: key => key === 'muse_advanced_security_udp_disabled' ? advancedSecurity : undefined };
  let routeCalls = 0;
  const native = {
    webEgressPort: () => 31999,
    webEgressBlock: () => events.push('block'),
    webEgressRoute: (port, network) => {
      events.push([port, network]);
      routeCalls++;
      return routeCalls === 1 || routeSucceeds;
    }
  };
  const webview = {
    ProxyConfig: class { clearImplicitRules() {} insertProxyRule() {} },
    ProxyController: { applyProxyOverride: (_, done) => done() }
  };
  const mod = compile(path.join(root, 'proxy/core/WebEgressGate.ets'), id => {
    if (id === '@kit.ArkWeb') return { webview };
    if (id === 'libmihomo.so') return { default: native };
    if (id.endsWith('/SafeLogger')) return { appLogger: { info() {}, error() {} } };
    throw Error(id);
  }, { AppStorage });
  return { gate: mod.WebEgressGate, events, key: mod.stableProxyIngressKey(31001, 1, 2, true) };
}

async function warmupTests() {
  const broker = new ColdNavigationWarmup();
  let ticket = 0;
  let starts = 0;
  let cancels = 0;
  let current = true;
  const unregister = broker.register({
    available: () => true,
    start: value => { ticket = value; starts++; return true; },
    cancel: value => { assert.equal(value, ticket); cancels++; }
  });
  assert.equal(broker.available(), true);
  const active = broker.start(() => current);
  assert.ok(active > 0);
  assert.equal(starts, 1);
  assert.equal(broker.start(() => true), 0, 'only one speculative document can be active');
  assert.equal(broker.owns(active), true);
  current = false;
  assert.equal(broker.commit(active), false, 'stale route cannot commit a warmup');
  broker.abort();
  assert.equal(cancels, 1);
  assert.equal(broker.owns(active), false, 'cancelled ticket cannot be reused');
  current = true;
  const committed = broker.start(() => current);
  assert.equal(broker.commit(committed), true);
  assert.equal(broker.owns(committed), false);
  assert.equal(cancels, 1, 'successful promotion keeps the mounted document');
  const pending = broker.start(() => current);
  unregister();
  assert.equal(broker.owns(pending), false);
  assert.equal(cancels, 2, 'host teardown cancels an active speculative document');
  assert.equal(broker.available(), false);
}

async function gateTests() {
  const f = gateFixture();
  assert.equal(f.gate.beginColdNavigation(31001, f.key, () => {}), false);
  await f.gate.initialize();
  f.gate.beginHandoff();
  assert.equal(f.gate.beginColdNavigation(31001, f.key, () => {}), true);
  assert.deepEqual(f.events.at(-1), [31001, 0], 'all speculative HTTP(S) uses the selected loopback proxy');
  assert.equal(f.gate.isOpen(), false, 'warmup does not grant readiness');
  assert.equal(f.gate.open(true, 31001, 0, f.key), false, 'unproved route stays unavailable');
  assert.equal(f.gate.isColdNavigation(), false);

  const approved = gateFixture();
  await approved.gate.initialize();
  approved.gate.beginHandoff();
  let cancelled = 0;
  assert.equal(approved.gate.beginColdNavigation(31001, approved.key, () => cancelled++), true);
  assert.equal(approved.gate.approveColdNavigation('stale'), false);
  assert.equal(approved.gate.approveColdNavigation(approved.key), true);
  const beforePromotion = approved.events.length;
  assert.equal(approved.gate.open(true, 31001, 0, approved.key), true);
  assert.equal(approved.events.slice(beforePromotion).includes('block'), false,
    'the already-live selected route is promoted without disconnecting the document');
  assert.equal(approved.gate.openedOnce, true);
  approved.gate.block();
  assert.equal(approved.gate.beginColdNavigation(31001, approved.key, () => {}), false,
    'warm restarts cannot reuse first-boot admission');

  const failedPromotion = gateFixture(false);
  await failedPromotion.gate.initialize();
  failedPromotion.gate.beginHandoff();
  let revoked = false;
  assert.equal(failedPromotion.gate.beginColdNavigation(31001, failedPromotion.key, () => { revoked = true; }), true);
  assert.equal(failedPromotion.gate.approveColdNavigation(failedPromotion.key), true);
  assert.equal(failedPromotion.gate.open(true, 31001, 0, failedPromotion.key), false);
  assert.equal(revoked, true, 'failed native promotion cancels the staged page');
  assert.equal(failedPromotion.gate.isColdNavigation(), false);

  const unhardened = gateFixture(true, false);
  await unhardened.gate.initialize();
  unhardened.gate.beginHandoff();
  let unhardenedCancelled = 0;
  assert.equal(unhardened.gate.beginColdNavigation(31001, unhardened.key, () => unhardenedCancelled++), true);
  assert.equal(unhardened.gate.approveColdNavigation(unhardened.key), true);
  assert.equal(unhardened.gate.open(true, 31001, 0, unhardened.key), false,
    'an approved warmup cannot promote without ArkWeb advanced security');
  assert.equal(unhardened.gate.isOpen(), false);
  assert.equal(unhardened.events.at(-1), 'block');
  assert.equal(unhardenedCancelled, 1, 'the denied promotion revokes the staged page');
  assert.equal(unhardened.gate.isColdNavigation(), false);

  for (const action of ['handoff', 'direct', 'different-proxy']) {
    const sample = gateFixture();
    await sample.gate.initialize();
    sample.gate.beginHandoff();
    let revoked = false;
    sample.gate.beginColdNavigation(31001, sample.key, () => { revoked = true; });
    if (action === 'handoff') sample.gate.beginHandoff();
    if (action === 'direct') assert.equal(sample.gate.open(false, 0, 7), false);
    if (action === 'different-proxy') assert.equal(sample.gate.open(true, 31002, 0, sample.key), false);
    assert.equal(revoked, true, action + ' cancels provisional document');
    assert.equal(sample.gate.isOpen(), false);
  }
}

(async () => {
  await warmupTests();
  await gateTests();
  const manager = fs.readFileSync(path.join(root, 'proxy/core/ProxyManager.ets'), 'utf8');
  const start = manager.indexOf('coldNavigationWarmup.start(current)');
  const independentProof = manager.indexOf('await this.probeWebRoute(probeTimeoutMs, deadline)', start);
  assert.ok(start >= 0 && independentProof > start, 'native website proof runs after warmup dispatch');
  assert.match(manager.slice(manager.indexOf('  private async writeRoute('), manager.indexOf('  private async selectVerifiedRoute(')),
    /this\.mode === ProxyMode\.CHAINED && isStrictLandingChainName\(leaf\)/);
  const host = fs.readFileSync(path.join(root, 'web/MuseWebHost.ets'), 'utf8');
  assert.doesNotMatch(host, /performance\.getEntriesByType|cold document sample/,
    'page-controlled performance data cannot certify egress');
  // 5d1e68c releases the touch frame booster first; the warmup abort must
  // still be the first teardown step that touches navigation state.
  assert.match(host, /onNativeForegroundChanged\(\): void \{\s*if \(!this\.nativeForeground\) \{\s*(?:this\.frameBooster\.stop\(\);\s*)?if \(this\.coldNavigationTicket > 0\) \{ coldNavigationWarmup\.abort\(\); \}/);
  assert.match(host, /onRenderExited\(\(event: OnRenderExitedEvent\) => \{\s*if \(this\.coldNavigationTicket > 0\) \{ coldNavigationWarmup\.abort\(\); \}/);
  console.log('PASS speculative cold navigation, independent HTTPS proof, selected-proxy promotion and lifecycle cancellation');
})().catch(error => { console.error(error.stack); process.exitCode = 1; });
