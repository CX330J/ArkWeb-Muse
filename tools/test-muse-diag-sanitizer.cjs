const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

require.extensions['.ets'] = (m, f) => {
  m._compile(ts.transpileModule(fs.readFileSync(f, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, f);
};
const origLoad = Module._load;
Module._load = function (name, parent, main) {
  if (name === '@kit.CoreFileKit') return { fileIo: {} };
  return origLoad.call(this, name, parent, main);
};

const { sanitizeDiagDetail } = require(path.resolve(__dirname,
  '../entry/src/main/ets/proxy/core/ProxyDiagnostics.ets'));

const cases = [
  ['gain/minGain,samples/host', 'gain/minGain,samples/host'],
  ['gain/minGain,samples/host,span', 'gain/minGain,samples/host,span'],
  ['samples,samples', 'samples,samples'],
  ['https://secret.example.com/sub?token=abc', 'redacted'],
  ['node 203.0.113.7 failed', 'redacted'],
  ['Bearer supersecret', 'redacted'],
  ['connect api.private-node.example failed', 'redacted'],
  ['token=abc123', 'redacted']
];
for (const [input, expected] of cases) {
  assert.equal(sanitizeDiagDetail(input), expected, `sanitize ${input}`);
}
console.log(`PASS ${cases.length} diagnostic sanitizer cases`);
