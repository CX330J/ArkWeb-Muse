'use strict';

// Wave 2b image-save policy regression tests. The helper is extracted from
// the production ETS source so the cases run without a device or HTTP socket.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.argv[2] || path.join(
  process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));

const root = path.resolve(__dirname, '..');
const sourcePath = path.join(root, 'entry/src/main/ets/web/WebContextMenu.ets');
const source = fs.readFileSync(sourcePath, 'utf8');
const ast = ts.createSourceFile('WebContextMenu.ts', source, ts.ScriptTarget.Latest, true);
const declaration = ast.statements.find(node =>
  ts.isFunctionDeclaration(node) && node.name?.text === 'resolveImageDownloadProxy');
assert.ok(declaration, 'resolveImageDownloadProxy must remain exported');
const helperSource = source.slice(declaration.getStart(ast), declaration.end)
  + '\nmodule.exports = { resolveImageDownloadProxy };';
const compiled = ts.transpileModule(helperSource, {
  compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
}).outputText;
const harness = {};
new Function('module', 'exports', compiled)(harness, harness.exports = {});
const { resolveImageDownloadProxy } = harness.exports;

const cases = [
  [{ proxyRequired: true, proxyPort: 17894, gateOpen: false }, false, 'closed gate'],
  [{ proxyRequired: true, proxyPort: 17894, gateOpen: true, gateWaiting: true }, false, 'handoff drain'],
  [{ proxyRequired: false, proxyPort: 0, gateOpen: false }, false, 'direct while closed'],
  [{ proxyRequired: true, proxyPort: 0, gateOpen: true, proxyGateReady: true }, false, 'missing mixed port'],
  [{ proxyRequired: true, proxyPort: 17894, gateOpen: true, proxyGateReady: true }, true, 'verified proxy'],
  [{ proxyRequired: false, proxyPort: 0, gateOpen: true, proxyGateReady: true }, true, 'verified direct']
];

for (const [input, allow, label] of cases) {
  const result = resolveImageDownloadProxy(
    input.proxyRequired,
    input.proxyPort,
    input.gateOpen,
    input.gateWaiting,
    input.proxyGateReady
  );
  assert.equal(result.allow, allow, label);
  if (allow && input.proxyRequired) {
    assert.deepEqual(result, { allow: true, useLocalProxy: true, proxyPort: 17894 });
  }
  if (allow && !input.proxyRequired) {
    assert.deepEqual(result, { allow: true, useLocalProxy: false, proxyPort: 0 });
  }
}

assert.match(source, /WebEgressGate\.isOpen\(\)/);
assert.match(source, /WebEgressGate\.isWaitingForRoute\(\)/);
assert.match(source, /proxyRequired: boolean = true/);
assert.match(source, /usingCache:\s*false/);
assert.match(source, /reuseConnections:\s*false/);
assert.match(source, /proxyGateReady: boolean = false/);
assert.doesNotMatch(source, /usingProxy:\s*undefined/);

console.log('PASS Wave 2b image egress policy and request hygiene');
