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
const { ConfigBuilder } = require(path.join(root, 'proxy/config/ConfigBuilder.ets'));
const { ProxyMode } = require(path.join(root, 'contracts/ProxyContracts.ets'));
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

  const directYaml = validYaml.replace('type: ss', 'type: direct');
  assert.equal(SubscriptionLoader.parseYaml(directYaml).proxies.length, 0,
    'direct is not an importable exit protocol');
  const parsed = SubscriptionLoader.parseYaml(validYaml);
  const directNode = Object.assign({}, parsed.proxies[0], {
    type: 'direct',
    lines: [
      '- name: Synthetic direct',
      '  type: direct',
      '  server: edge.example.net',
      '  port: 443'
    ]
  });
  const built = ConfigBuilder.buildMihomoConfig({
    mixedPort: 17891, controllerPort: 19091, controllerSecret: 'synthetic',
    filesDir: '/synthetic',
    parsed: { proxies: [directNode], groups: [], ruleProviders: [], rules: [] },
    groupSelections: new Map(), mode: ProxyMode.STANDARD
  });
  assert.doesNotMatch(built, /Synthetic direct|type: direct/,
    'builder rejects direct nodes supplied outside the parser');

  const policyYaml = validYaml + '\n' + [
    'proxy-groups:',
    '  - name: Relay Fixture',
    '    type: relay',
    '    proxies: [Synthetic SS]',
    'rules:',
    '  - IP-ASN,13335,PROXY',
    '  - AND,((GEOSITE,google),(NETWORK,TCP)),PROXY',
    '  - SRC-GEOIP,US,PROXY',
    '  - DOMAIN,edge.example.net,PROXY'
  ].join('\n');
  const policyConfig = ConfigBuilder.buildMihomoConfig({
    mixedPort: 17891, controllerPort: 19091, controllerSecret: 'synthetic',
    filesDir: '/synthetic', parsed: SubscriptionLoader.parseYaml(policyYaml),
    groupSelections: new Map(), mode: ProxyMode.STANDARD
  });
  assert.match(policyConfig, /name: "Relay Fixture"\s+type: select/);
  assert.doesNotMatch(policyConfig, /type: relay|IP-ASN|GEOSITE|SRC-GEOIP/);
  assert.match(policyConfig, /DOMAIN,edge\.example\.net/);

  console.log('PASS native failure, safe proxy types, relay downgrade and geodata rule filtering');
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
