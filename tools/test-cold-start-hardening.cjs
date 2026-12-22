'use strict';
/* P2-2: the cold-start speculative first document must not load until
 * MyAbilityStage has confirmed ArkWeb advanced security (non-proxy UDP and
 * Service Workers disabled). Executes the shipped MuseWebHost cold-navigation
 * host, the real ColdNavigationWarmup broker and the real WebEgressGate with
 * a fake controller. No device, network or Web page is involved.
 * Usage: node tools/test-cold-start-hardening.cjs [path/to/typescript.js]
 */
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2] ||
  path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio', 'tools/ohpm/node_modules/typescript/lib/typescript.js'));
const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = name => fs.readFileSync(path.join(root, name), 'utf8');
const compile = text => ts.transpileModule(text, {
  compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
}).outputText;
const host = read('web/MuseWebHost.ets');
const KEY = 'muse_advanced_security_udp_disabled';

function method(name) {
  const offset = host.indexOf('\n  private ' + name + '(');
  assert.ok(offset >= 0, name);
  const ast = ts.createSourceFile('host.ts', 'class Host {' + host.slice(offset), ts.ScriptTarget.Latest, true);
  return ast.statements[0].members[0].getText(ast);
}
function topLevel(signature) {
  const start = host.indexOf(signature);
  assert.ok(start >= 0, signature);
  const end = host.slice(start).search(/\r?\n\}\r?\n/);
  assert.ok(end > 0, signature + ' end');
  return host.slice(start, start + end).replace(/^export /, '') + '\n}\n';
}

/** AppStorage double whose readiness value (or failure) the test controls. */
function appStorage() {
  const storage = { value: undefined, throws: false, reads: 0 };
  storage.get = key => {
    storage.reads++;
    if (storage.throws) throw Error('storage unavailable');
    return key === KEY ? storage.value : undefined;
  };
  return storage;
}

function loadModule(file, imports, globals) {
  const ctx = { exports: {}, require: id => {
    for (const [suffix, value] of Object.entries(imports)) if (id === suffix || id.endsWith(suffix)) return value;
    throw Error('unexpected import ' + id);
  }, ...globals };
  vm.runInNewContext(compile(read(file)), ctx);
  return ctx.exports;
}

function fixture() {
  const storage = appStorage();
  const native = { routes: [], blocks: 0,
    webEgressPort: () => 31999, webEgressBlock() { native.blocks++; },
    webEgressRoute(port, network) { native.routes.push([port, network]); return true; } };
  const logs = [];
  const logger = { info(t, m) { logs.push(m); }, warn(t, m) { logs.push(m); }, error(t, m) { logs.push(m); } };
  const gateModule = loadModule('proxy/core/WebEgressGate.ets', {
    '@kit.ArkWeb': { webview: { ProxyConfig: class { clearImplicitRules() {} insertProxyRule() {} },
      ProxyController: { applyProxyOverride: (_, done) => done() } } },
    '@kit.BasicServicesKit': {}, 'libmihomo.so': { __esModule: true, default: native },
    '/SafeLogger': { appLogger: logger }
  }, { AppStorage: storage, setTimeout, clearTimeout });
  const { coldNavigationWarmup } = loadModule('proxy/core/ColdNavigationWarmup.ets', {}, {});
  const code = compile([
    'const ARKWEB_HARDENING_READY_KEY = ' + JSON.stringify(KEY) + ';',
    topLevel('export function isArkWebHardeningReady(): boolean {'),
    'class Host {',
    ['coldTransportAvailable', 'coldNavigationHardened', 'registerColdNavigation'].map(method).join('\n'),
    '}',
    'globalThis.Host = Host; globalThis.isArkWebHardeningReady = isArkWebHardeningReady;'
  ].join('\n'));
  const ctx = {
    AppStorage: storage, WebEgressGate: gateModule.WebEgressGate, coldNavigationWarmup,
    appLogger: logger, TAG: 'test', StartupPhase: { LOAD_DISPATCH: 'dispatch' },
    buildAcceptLanguageHeaders: () => []
  };
  vm.runInNewContext(code, ctx);
  const loads = [];
  const h = new ctx.Host();
  Object.assign(h, {
    coldNavigationTicket: 0, coldNavigationEnded: false, coldNavigationPainted: false,
    coldHardeningDenialLogged: false, releaseColdNavigation: null,
    nativeForeground: true, firstLoadDone: false, firstLoadCompleted: false, proxyGateReady: false,
    needsReloadOnGateOpen: false, initialUrl: 'https://muse.ai', startupTimeline: null, fingerprint: {},
    navigation: { request() {}, clear() {} }, markLoadStarted() {},
    canTouchController: () => true, isRetryableDocument: () => true, hasReservedNavigation: () => false,
    controller: { loadUrl(url) { loads.push(url); }, stop() {} }
  });
  h.registerColdNavigation();
  const gate = gateModule.WebEgressGate;
  const key = gateModule.stableProxyIngressKey(31001, 1, 2, true);
  /** The ProxyManager.writeRoute cold-start admission sequence. */
  const stageColdRoute = () => coldNavigationWarmup.available() &&
    gate.beginColdNavigation(31001, key, () => coldNavigationWarmup.abort());
  return { h, storage, gate, key, native, loads, logs, broker: coldNavigationWarmup,
    isReady: ctx.isArkWebHardeningReady, stageColdRoute };
}

let count = 0;
async function test(name, body) { await body(); count++; console.log('PASS ' + name); }

(async () => {
  await test('the host readiness key matches the stage publisher and the egress gate', () => {
    const stage = read('application/MyAbilityStage.ets');
    const gate = read('proxy/core/WebEgressGate.ets');
    assert.match(host, new RegExp("export const ARKWEB_HARDENING_READY_KEY: string = '" + KEY + "';"));
    assert.match(stage, new RegExp("export const ADVANCED_SECURITY_UDP_DISABLED_KEY: string = '" + KEY + "';"));
    assert.match(gate, new RegExp("ADVANCED_SECURITY_READY_KEY: string = '" + KEY + "';"));
    assert.match(stage, /enableAdvancedSecurityMode\(securityParams\);\s*udpDisabled = true;/);
    assert.match(stage, /AppStorage\.setOrCreate\(ADVANCED_SECURITY_UDP_DISABLED_KEY, udpDisabled\);/,
      'a throwing enableAdvancedSecurityMode publishes false');
  });

  await test('only an explicit true counts as hardened', () => {
    const f = fixture();
    for (const [value, throws, expected] of [[undefined, false, false], [false, false, false],
      ['true', false, false], [1, false, false], [true, true, false], [true, false, true]]) {
      f.storage.value = value; f.storage.throws = throws;
      assert.equal(f.isReady(), expected, JSON.stringify([value, throws]));
    }
  });

  for (const [label, value, throws] of [['unpublished', undefined, false],
    ['failed (false)', false, false], ['unreadable', true, true]]) {
    await test('hardening ' + label + ': no speculative first document is staged or loaded', async () => {
      const f = fixture();
      f.storage.value = value; f.storage.throws = throws;
      await f.gate.initialize();
      f.gate.beginHandoff();
      const routesBefore = f.native.routes.length;
      assert.equal(f.broker.available(), false, 'the broker reports unavailable to ProxyManager');
      assert.equal(f.stageColdRoute(), false);
      assert.equal(f.native.routes.length, routesBefore, 'no native proxy route opens for the warmup');
      assert.equal(f.gate.isColdNavigation(), false);
      assert.equal(f.broker.start(() => true), 0);
      assert.deepEqual(f.loads, [], 'the first page waits for the verified gate');
      assert.equal(f.h.firstLoadDone, false, 'the normal gate-open load stays armed');
      assert.equal(f.logs.filter(line => line.includes('cold navigation denied')).length, 1,
        'one fixed log marker, no per-call spam');
      assert.equal(f.gate.open(true, 31001, 0, f.key), false, 'the normal proxy route applies the same check');
      assert.deepEqual(f.loads, []);
    });
  }

  await test('a hardened engine keeps the overlapped cold start', async () => {
    const f = fixture();
    f.storage.value = true;
    await f.gate.initialize();
    f.gate.beginHandoff();
    assert.equal(f.broker.available(), true);
    assert.equal(f.stageColdRoute(), true);
    assert.deepEqual(f.native.routes.at(-1), [31001, 0], 'speculative HTTP(S) uses the selected proxy');
    const ticket = f.broker.start(() => true);
    assert.ok(ticket > 0);
    assert.deepEqual(f.loads, ['https://muse.ai']);
    assert.equal(f.h.coldTransportAvailable(), true);
    assert.equal(f.gate.approveColdNavigation(f.key), true);
    assert.equal(f.gate.open(true, 31001, 0, f.key), true);
  });

  await test('losing hardening after dispatch revokes cold transport and promotion', async () => {
    const f = fixture();
    f.storage.value = true;
    await f.gate.initialize();
    f.gate.beginHandoff();
    assert.equal(f.stageColdRoute(), true);
    assert.ok(f.broker.start(() => true) > 0);
    f.storage.value = false;
    assert.equal(f.h.coldTransportAvailable(), false,
      'onLoadIntercept / onPageBegin stop treating the speculative document as routable');
    f.gate.approveColdNavigation(f.key);
    assert.equal(f.gate.open(true, 31001, 0, f.key), false);
    assert.equal(f.gate.isColdNavigation(), false);
    assert.equal(f.h.coldNavigationTicket, 0, 'the staged page is cancelled');
    assert.equal(f.loads.at(-1), 'about:blank');
    assert.equal(f.h.needsReloadOnGateOpen, true);
  });

  await test('the start callback re-checks readiness if it changed after the broker check', async () => {
    const f = fixture();
    f.storage.value = true;
    await f.gate.initialize();
    f.gate.beginHandoff();
    assert.equal(f.stageColdRoute(), true);
    f.storage.value = false;
    assert.equal(f.broker.start(() => true), 0);
    assert.deepEqual(f.loads, []);
  });

  await test('ProxyManager stages the cold route only through the host broker', () => {
    const manager = read('proxy/core/ProxyManager.ets');
    const body = manager.slice(manager.indexOf('  private async writeRoute('),
      manager.indexOf('  private async selectVerifiedRoute('));
    assert.match(body, /const cold: boolean = [^;]*coldNavigationWarmup\.available\(\);/);
    assert.match(body, /const staged: boolean = cold && WebEgressGate\.beginColdNavigation\(/);
    assert.equal((manager.match(/beginColdNavigation\(/g) || []).length, 1, 'no other cold-start entry point');
    assert.match(host, /shouldBlockUrlForProxyGate\(requestUrl,\s*\(this\.proxyGateReady && WebEgressGate\.isOpen\(\)\) \|\| this\.coldTransportAvailable\(\)\)/,
      'onLoadIntercept admits a cold document only through the hardened transport check');
  });

  console.log('Cold-start hardening:', count, 'groups passed.');
})().catch(error => { console.error(error && error.stack || error); process.exitCode = 1; });
