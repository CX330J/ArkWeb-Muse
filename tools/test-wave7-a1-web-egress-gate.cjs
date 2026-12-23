'use strict';
// Wave A1 item 8: WebEgressGate non-empty routeKey guard, native-port reapply
// recovery, and handoffWaitDeadlineAt alignment with native HANDOFF_WAIT_MS.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.env.ARKWEB_TYPESCRIPT ||
  path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio', 'tools/ohpm/node_modules/typescript/lib/typescript.js'));

const root = path.resolve(__dirname, '../entry/src/main/ets');
const source = name => fs.readFileSync(path.join(root, name + '.ets'), 'utf8');
const logger = { info() {}, warn() {}, error() {} };

function load(name, mocks = {}, globals = {}, text = source(name)) {
  const cache = new Map();
  function compile(id, code) {
    const api = {};
    cache.set(id, api);
    const { outputText } = ts.transpileModule(code, { compilerOptions: {
      target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
    } });
    vm.runInNewContext(outputText, { exports: api, ...globals, require(dep) {
      if (Object.prototype.hasOwnProperty.call(mocks, dep)) return mocks[dep];
      if (dep.endsWith('/SafeLogger')) return { appLogger: logger };
      if (!dep.startsWith('.')) throw Error('Unexpected dependency ' + dep);
      const key = path.posix.join(path.posix.dirname(id), dep);
      return cache.get(key) || compile(key, source(key));
    } }, { filename: id + '.ets' });
    return api;
  }
  return compile(name, text);
}

(async () => {
  const timers = new Map();
  let seq = 0;
  const native = {
    port: 17890,
    blocks: 0,
    routes: [],
    webEgressPort() { return this.port; },
    webEgressBlock() { this.blocks++; },
    webEgressRoute(port, networkId) { this.routes.push([port, networkId]); return true; }
  };
  const ProxyConfig = class { clearImplicitRules() {} insertProxyRule(rule) { this.rule = rule; } };
  const ProxyController = { applyProxyOverride(config, callback) { lastRule = config.rule; if (callback) callback(); } };
  let lastRule = '';
  const AppStorage = { get: key => key === 'muse_advanced_security_udp_disabled' ? true : undefined };
  const gateModule = load('proxy/core/WebEgressGate', {
    '@kit.ArkWeb': { webview: { ProxyConfig: ProxyConfig, ProxyController: ProxyController } },
    '@kit.BasicServicesKit': {},
    'libmihomo.so': { default: native }
  }, {
    AppStorage,
    setTimeout(callback) { timers.set(++seq, callback); return seq; },
    clearTimeout(id) { timers.delete(id); }
  });
  const { WebEgressGate: gate, HANDOFF_WAIT_MS } = gateModule;

  assert.equal(HANDOFF_WAIT_MS, 15000, 'HANDOFF_WAIT_MS mirrors native 15,000ms');
  await gate.initialize();
  assert.equal(gate.isProtected(), true, 'ingress applies with advanced security ready');
  assert.equal(lastRule, 'http://127.0.0.1:17890');

  const blocksBefore = native.blocks;
  assert.equal(gate.open(true, 17890, 3, ''), false, 'a proxy route without a verified key fails closed');
  assert.ok(native.blocks > blocksBefore, 'denying the empty key blocks the native route');
  assert.equal(native.routes.length, 0);

  assert.equal(gate.open(true, 17890, 3, 'route-key'), true, 'a keyed proxy route opens');
  assert.deepEqual(native.routes, [[17890, 3]]);

  gate.beginHandoff();
  assert.ok(gate.handoffWaitDeadlineAt > Date.now(), 'a live handoff arms the native wait deadline');
  assert.equal(gate.isWaitingForRoute(), true);
  gate.handoffWaitDeadlineAt = Date.now() - 1;
  assert.equal(gate.isWaitingForRoute(), false, 'an elapsed native wait window no longer reports waiting');
  assert.equal(gate.handoffWaitDeadlineAt, 0, 'expiry clears the deadline');

  native.port = 32001;
  await gate.reapplyProxyOverride();
  assert.equal(lastRule, 'http://127.0.0.1:32001', 'reapply re-reads native webEgressPort()');
  assert.equal(gate.isProtected(), true, 'reapply re-establishes the ingress acknowledgement');
  console.log('PASS WebEgressGate empty-key guard, reapply-on-port-change and handoff deadline');
  console.log('PASS Wave A1 web-egress gate contract');
})().catch(error => { console.error(error.stack || error); process.exitCode = 1; });
