const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.env.TYPESCRIPT_MODULE || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

require.extensions['.ets'] = (loadedModule, filename) => {
  loadedModule._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};

let nativeResult = JSON.stringify({ ok: false, error: 'native rejected fixture', providers: [] });
let nativeThrows = false;
const nativeStub = {
  normalizeSubscription() {
    if (nativeThrows) throw Error('native unavailable fixture');
    return nativeResult;
  },
  async normalizeSubscriptionAsync() {
    if (nativeThrows) throw Error('native unavailable fixture');
    return nativeResult;
  }
};
const originalLoad = Module._load;
Module._load = function (name, parent, main) {
  if (name === '@kit.NetworkKit') return { http: {} };
  if (name.endsWith('/MihomoCore')) return { MihomoCore: nativeStub };
  if (name === 'libmihomo.so') return { default: {} };
  return originalLoad.call(this, name, parent, main);
};

const root = path.resolve(__dirname, '../entry/src/main/ets');
const { SubscriptionLoader } = require(path.join(root, 'proxy/subscription/SubscriptionLoader.ets'));
const validYaml = [
  'proxies:',
  '  - name: Synthetic SS',
  '    type: ss',
  '    server: edge.example.net',
  '    port: 443',
  '    cipher: aes-128-gcm',
  '    password: fixture-password'
].join('\n');

(async () => {
  const rejected = await SubscriptionLoader.parsePasted(validYaml);
  assert.equal(rejected.ok, false, 'native ok:false must remain a hard failure');
  assert.match(rejected.error, /native rejected fixture/);

  nativeThrows = true;
  const fallback = await SubscriptionLoader.parsePasted(validYaml);
  assert.equal(fallback.ok, true, fallback.error);
  assert.equal(fallback.data.proxies.length, 1);

  console.log('PASS native rejection is fail-closed; thrown native bridge uses TS fallback');
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
