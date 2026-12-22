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
const networkRequests = [];
let networkResponses = [];
const webEgressGate = {
  isProtected: () => true,
  isOpen: () => true,
  isWaitingForRoute: () => false,
  generation: () => 7
};
const httpStub = {
  RequestMethod: { GET: 'GET' },
  HttpDataType: { STRING: 'string' },
  createHttp() {
    return {
      async request(url, options) {
        networkRequests.push({ url, options });
        if (networkResponses.length === 0) throw Error('no synthetic response');
        return networkResponses.shift();
      },
      destroy() {}
    };
  }
};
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
  if (name === '@kit.NetworkKit') return { http: httpStub };
  if (name.endsWith('/WebEgressGate')) return { WebEgressGate: webEgressGate };
  if (name.endsWith('/MihomoCore')) return { MihomoCore: nativeStub };
  if (name === 'libmihomo.so') return { __esModule: true, default: { webEgressPort: () => 1080 } };
  return originalLoad.call(this, name, parent, main);
};

const root = path.resolve(__dirname, '../entry/src/main/ets');
const { SubscriptionLoader, normalizeSubscriptionFallback } = require(path.join(root,
  'proxy/subscription/SubscriptionLoader.ets'));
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

  const ssObfs = normalizeSubscriptionFallback(
    'ss://YWVzLTEyOC1nY206cGFzcw==@edge.example.net:8388?plugin=obfs-local%3Bobfs%3Dhttp%3Bobfs-host%3Dcdn.example.net#obfs');
  assert.match(ssObfs.yaml, /plugin: "obfs"/);
  assert.match(ssObfs.yaml, /mode: "http"/);
  assert.match(ssObfs.yaml, /host: "cdn\.example\.net"/);
  const ssV2ray = normalizeSubscriptionFallback(
    'ss://YWVzLTEyOC1nY206cGFzcw==@edge.example.net:8388?plugin=v2ray-plugin%3Btls%3Bhost%3Dcdn.example.net%3Bpath%3D%2Fws#v2ray');
  assert.match(ssV2ray.yaml, /plugin: "v2ray-plugin"/);
  assert.match(ssV2ray.yaml, /mode: "websocket"/);
  assert.match(ssV2ray.yaml, /tls: true/);

  const publicKey = 'A'.repeat(43);
  const reality = normalizeSubscriptionFallback(
    'vless://11111111-1111-1111-1111-111111111111@edge.example.net:443?security=reality&pbk=' +
    publicKey + '&type=ws&path=%2Fsecure#reality');
  assert.match(reality.yaml, /client-fingerprint: "chrome"/);
  assert.match(reality.yaml, /reality-opts:/);
  assert.doesNotMatch(reality.yaml, /short-id:/);

  const invalidFlow = normalizeSubscriptionFallback(
    'vless://11111111-1111-1111-1111-111111111111@edge.example.net:443?security=tls&flow=xtls-rprx-direct');
  assert.equal(invalidFlow.yaml, '');
  const visionFlow = normalizeSubscriptionFallback(
    'vless://11111111-1111-1111-1111-111111111111@edge.example.net:443?security=tls&flow=xtls-rprx-vision-udp443');
  assert.match(visionFlow.yaml, /flow: "xtls-rprx-vision-udp443"/);

  const upgrade = normalizeSubscriptionFallback(
    'vless://11111111-1111-1111-1111-111111111111@edge.example.net:443?type=httpupgrade&path=%2Fup&host=cdn.example.net');
  assert.match(upgrade.yaml, /network: ws/);
  assert.match(upgrade.yaml, /v2ray-http-upgrade: true/);
  const xhttp = normalizeSubscriptionFallback(
    'vless://11111111-1111-1111-1111-111111111111@edge.example.net:443?type=splithttp&path=%2Fx&host=cdn.example.net&mode=packet-up');
  assert.match(xhttp.yaml, /network: xhttp/);
  assert.match(xhttp.yaml, /xhttp-opts:/);
  assert.match(xhttp.yaml, /mode: "packet-up"/);
  const trojanWs = normalizeSubscriptionFallback(
    'trojan://pass@edge.example.net:443?type=ws&path=%2Fws&host=cdn.example.net');
  assert.match(trojanWs.yaml, /network: ws/);
  const trojanGrpc = normalizeSubscriptionFallback(
    'trojan://pass@edge.example.net:443?type=grpc&serviceName=grpc-api');
  assert.match(trojanGrpc.yaml, /grpc-service-name: "grpc-api"/);

  const vmessJson = Buffer.from(JSON.stringify({
    ps: null, add: 'edge.example.net', port: 443, id: '11111111-1111-1111-1111-111111111111',
    aid: null, net: 'ws', host: null, path: '/vmess', tls: null, sni: null
  })).toString('base64');
  const vmess = normalizeSubscriptionFallback('vmess://' + vmessJson);
  assert.match(vmess.yaml, /name: "edge\.example\.net:443"/);
  assert.match(vmess.yaml, /port: 443/);
  assert.match(vmess.yaml, /alterId: 0/);
  assert.match(vmess.yaml, /network: ws/);
  const numericVmessJson = Buffer.from(JSON.stringify({
    ps: 23, add: 'edge.example.net', port: 443, id: '11111111-1111-1111-1111-111111111111',
    aid: 2, net: 'tcp', scy: 0
  })).toString('base64');
  const numericVmess = normalizeSubscriptionFallback('vmess://' + numericVmessJson);
  assert.match(numericVmess.yaml, /name: "23"/);
  assert.match(numericVmess.yaml, /alterId: 2/);
  const vmessRealityJson = Buffer.from(JSON.stringify({
    ps: 'VMess Reality', add: 'edge.example.net', port: 443,
    id: '11111111-1111-1111-1111-111111111111', aid: 0, net: 'tcp',
    tls: 'reality', pbk: publicKey, sid: null, fp: null
  })).toString('base64');
  const vmessReality = normalizeSubscriptionFallback('vmess://' + vmessRealityJson);
  assert.match(vmessReality.yaml, /client-fingerprint: "chrome"/);
  assert.doesNotMatch(vmessReality.yaml, /short-id:/);

  nativeThrows = false;
  nativeResult = JSON.stringify({ ok: true, yaml: validYaml, providers: [] });
  networkRequests.length = 0;
  networkResponses = [
    { responseCode: 301, header: { Location: 'next.yaml' }, result: '' },
    { responseCode: 200, header: { 'profile-update-interval': '12' }, result: validYaml }
  ];
  const redirected = await SubscriptionLoader.fetchAndParse('https://sub.example.net/path/start');
  assert.equal(redirected.ok, true, redirected.error);
  assert.equal(redirected.updateIntervalHours, 12);
  assert.deepEqual(networkRequests.map(request => request.url), [
    'https://sub.example.net/path/start', 'https://sub.example.net/path/next.yaml'
  ]);
  assert.ok(networkRequests.every(request => request.options.maxRedirects === 0 &&
    request.options.usingProxy.host === '127.0.0.1' && request.options.usingProxy.port === 1080));

  networkRequests.length = 0;
  networkResponses = [
    ...Array.from({ length: 5 }, () => ({
      responseCode: 302, header: { location: '/next.yaml' }, result: ''
    })),
    { responseCode: 200, header: {}, result: validYaml }
  ];
  const fiveRedirects = await SubscriptionLoader.fetchAndParse('https://sub.example.net/start');
  assert.equal(fiveRedirects.ok, true, fiveRedirects.error);
  assert.equal(networkRequests.length, 6, 'five redirect hops are accepted');

  networkRequests.length = 0;
  networkResponses = [
    { responseCode: 302, header: { location: 'http://127.0.0.1/private.yaml' }, result: '' }
  ];
  const privateRedirect = await SubscriptionLoader.fetchAndParse('https://sub.example.net/start');
  assert.equal(privateRedirect.ok, false);
  assert.equal(networkRequests.length, 1, 'private redirect target must not be requested');

  networkRequests.length = 0;
  networkResponses = [
    { responseCode: 302, header: { location: 'http://sub.example.net/plain.yaml' }, result: '' }
  ];
  const downgrade = await SubscriptionLoader.fetchAndParse('https://sub.example.net/start');
  assert.equal(downgrade.ok, false);
  assert.equal(networkRequests.length, 1, 'HTTPS downgrade target must not be requested');

  networkRequests.length = 0;
  networkResponses = Array.from({ length: 6 }, () => ({
    responseCode: 302, header: { location: '/next.yaml' }, result: ''
  }));
  const tooManyRedirects = await SubscriptionLoader.fetchAndParse('https://sub.example.net/start');
  assert.equal(tooManyRedirects.ok, false);
  assert.equal(networkRequests.length, 6, 'redirect loop stops after five followed redirects');

  console.log('PASS P0/P1 parser, config safety and bounded redirect fixtures');
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
