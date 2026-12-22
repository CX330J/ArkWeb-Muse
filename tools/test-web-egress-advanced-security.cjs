'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));

const root = path.resolve(__dirname, '..');
const source = fs.readFileSync(path.join(root,
  'entry/src/main/ets/proxy/core/WebEgressGate.ets'), 'utf8');
let ready;
let throwOnRead = false;
let routeCalls = 0;
let blockCalls = 0;
const api = {};
const imports = {
  '@kit.ArkWeb': { webview: {} },
  '@kit.BasicServicesKit': {},
  'libmihomo.so': { __esModule: true, default: {
    webEgressRoute: () => { routeCalls++; return true; },
    webEgressBlock: () => { blockCalls++; },
    webEgressPort: () => 7811
  } },
  '../../core/logging/SafeLogger': { appLogger: { info() {}, error() {} } }
};
const compiled = ts.transpileModule(source, { compilerOptions: {
  target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
} }).outputText;
vm.runInNewContext(compiled, {
  exports: api,
  require: name => imports[name] || {},
  AppStorage: { get: () => { if (throwOnRead) throw Error('storage unavailable'); return ready; } }
});
const gate = api.WebEgressGate;
gate.ingressApplied = true;

assert.equal(gate.open(true, 7812, 0, 'verified-route'), false,
  'missing readiness must fail closed for proxy ingress');
assert.equal(routeCalls, 0, 'missing readiness does not call the native route opener');
ready = false;
assert.equal(gate.open(true, 7812, 0, 'verified-route'), false,
  'explicit advanced-security failure blocks proxy ingress');
assert.equal(routeCalls, 0);
throwOnRead = true;
assert.equal(gate.open(true, 7812, 0, 'verified-route'), false,
  'AppStorage read failure also blocks proxy ingress');
assert.equal(routeCalls, 0);

assert.equal(gate.open(false, 0, 42), true, 'DIRECT keeps its network-bound route when proxy hardening is unavailable');
assert.equal(routeCalls, 1);
throwOnRead = false;
ready = true;
assert.equal(gate.open(true, 7812, 0, 'verified-route'), true,
  'proxy ingress opens once AbilityStage confirms advanced security');
assert.equal(routeCalls, 2);
assert.ok(blockCalls >= 3, 'failed proxy ingress attempts explicitly block native egress');

console.log('PASS proxy-required egress stays closed until ArkWeb advanced security is ready');
