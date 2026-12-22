'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.env.ARKWEB_TYPESCRIPT ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

require.extensions['.ets'] = (mod, filename) => {
  mod._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};

const log = { info() {}, debug() {}, warn() {}, error() {}, fatal() {} };
const nativeStub = new Proxy({}, { get: () => () => ({ ok: true }) });
const kit = {
  '@kit.NetworkKit': {
    http: { RequestMethod: { GET: 'GET', POST: 'POST' } },
    connection: {
      NetBearType: { BEARER_WIFI: 1, BEARER_CELLULAR: 2, BEARER_ETHERNET: 3 },
      getDefaultNetSync: () => ({ netId: 1 }),
      getNetCapabilitiesSync: () => ({ bearerTypes: [1] }),
      createNetConnection: () => ({ on() {}, register() {}, unregister() {} })
    }
  },
  '@kit.PerformanceAnalysisKit': { hilog: log },
  '@kit.CoreFileKit': { fileIo: { OpenMode: {} } },
  '@kit.ArkTS': { util: { generateRandomUUID: () => 'muse-chain-test' } },
  'libmihomo.so': { default: nativeStub }
};
const originalLoad = Module._load;
Module._load = function (name, parent, main) {
  return Object.hasOwn(kit, name) ? kit[name] : originalLoad.call(this, name, parent, main);
};

const root = path.resolve(__dirname, '../entry/src/main/ets');
const { buildChainedPool, buildLandingProxyLines, sanitizeTransitLinesForMobile } =
  require(path.join(root, 'proxy/chain/ChainBuilder.ets'));
const {
  hasDialerProxy,
  ISSUE_DANGLING_DIALER_PROXY,
  ISSUE_DUPLICATE_NAME,
  ISSUE_PROTOCOL_GATE,
  hasBlockScalarField,
  passesProtocolGate,
  validateChainPool,
  yamlScalar
} = require(path.join(root, 'proxy/chain/ChainValidator.ets'));
const { q } = require(path.join(root, 'proxy/config/ConfigBuilder.ets'));
const { LandingProtocol, TransitSelectionMode } = require(path.join(root, 'contracts/ProxyContracts.ets'));

function makeNode(name, type, lines) {
  return {
    name,
    type,
    server: 'transit.example.test',
    port: 443,
    lines: lines || [
      '- name: ' + q(name),
      '  type: ' + type,
      '  server: transit.example.test',
      '  port: 443',
      '  password: test-fixture-value'
    ],
    airport: 'AirA',
    regionCode: 'HK',
    regionLabel: 'HK',
    regionTier: 0,
    isNativeTag: false,
    delayMs: -1,
    alive: false
  };
}

function makeConfig(overrides) {
  const options = overrides || {};
  return {
    enabled: true,
    transitMode: options.transitMode || TransitSelectionMode.AUTO_FALLBACK_POOL,
    pinnedTransitNode: options.pinnedTransitNode || '',
    landing: {
      enabled: true,
      name: options.landingName || 'Landing',
      protocol: LandingProtocol.HTTP,
      server: options.landingServer || 'landing.example.test',
      port: 443,
      username: 'fixture-user',
      passwordEncrypted: '',
      uuidOrSecretEncrypted: '',
      sni: '',
      skipCertVerify: false,
      tls: false
    },
    probeTransitSeparately: false,
    consecutiveFailThreshold: 3,
    switchCooldownSeconds: 120,
    fallbackPoolSize: 60,
    maxSlotsPerSharedHost: 4,
    strictProtocolGate: options.strictProtocolGate === true,
    rejectOverseasQuic: true,
    bypassAirportDomains: false
  };
}

function build(nodes, config) {
  return buildChainedPool(nodes, config || makeConfig(), 'fixture-secret', new Map(), new Set(), '');
}

for (const type of ['direct', 'relay']) {
  const result = build([makeNode('Synthetic ' + type + ' hop', type)], makeConfig());
  assert.equal(result.pairs.length, 0, type + ' must not enter the chained pool');
  assert.equal(result.extraProxiesYaml.length, 0);
  assert.match(result.extraGroupsYaml.join('\n'), /REJECT/);
}

for (const type of ['direct', 'relay']) {
  const issues = validateChainPool({
    pairs: [{
      transitName: 'Transit',
      chainName: 'Landing | AirA | HK 01',
      transitYamlLines: ['- name: Transit', '  type: ' + type],
      landingYamlLines: [
        '- name: Landing | AirA | HK 01',
        '  type: http',
        '  dialer-proxy: Transit'
      ]
    }],
    landingProtocol: LandingProtocol.HTTP,
    landingServer: 'landing.example.test',
    landingPort: 443,
    strictProtocolGate: false,
    emittedProxyNames: ['Transit', 'Landing | AirA | HK 01']
  });
  assert.ok(issues.some(issue => issue.code === ISSUE_PROTOCOL_GATE), type + ' is never a chain hop');
}

const opaqueNode = makeNode('Opaque HK 01', 'trojan', [
  '- name: Opaque HK 01',
  '  private-key: |2- # opaque fixture',
  '    type: direct',
  '    dialer-proxy: "Self"',
  '    name: payload-name',
  '',
  '    final-key-line',
  '  type: trojan',
  '  server: transit.example.test',
  '  port: 443',
  '  password: test-fixture-value'
]);
assert.equal(yamlScalar(opaqueNode.lines, 'type'), 'trojan');
assert.equal(hasBlockScalarField(opaqueNode.lines, 'private-key'), true);
assert.equal(hasBlockScalarField(opaqueNode.lines, 'type'), false);
assert.equal(hasDialerProxy(opaqueNode.lines), false);
assert.equal(passesProtocolGate(opaqueNode.lines), true);
assert.equal(build([opaqueNode], makeConfig({ strictProtocolGate: true })).pairs.length, 1);
const sanitizedOpaque = sanitizeTransitLinesForMobile(opaqueNode.lines, 'Renamed Opaque');
assert.ok(sanitizedOpaque.includes('    dialer-proxy: "Self"'));
assert.ok(sanitizedOpaque.includes('    type: direct'));

const blockName = build([makeNode('HK 01', 'trojan')]).pairs[0].chainName;
const blockNameNode = makeNode(blockName, 'trojan', [
  '- name: >2- # multiline proxy name',
  '    ' + blockName,
  '  type: trojan',
  '  server: transit.example.test',
  '  port: 443',
  '  password: test-fixture-value'
]);
const blockTypeNode = makeNode('Block Type HK 01', 'trojan', [
  '- name: Block Type HK 01',
  '  type: |2-',
  '    direct',
  '  server: transit.example.test',
  '  port: 443',
  '  password: test-fixture-value'
]);
assert.equal(build([blockTypeNode]).pairs.length, 0);
const duplicateRisk = build([blockNameNode, makeNode('HK 01', 'trojan')]);
const emittedNames = [blockNameNode.name, 'HK 01'];
for (const pair of duplicateRisk.pairs) {
  emittedNames.push(pair.transitName, pair.chainName);
}
assert.equal(new Set(emittedNames).size, emittedNames.length);
assert.ok(!duplicateRisk.validationIssues.some(issue => issue.code === ISSUE_DUPLICATE_NAME));

const equalLandingIdentity = build([makeNode('HK 01', 'trojan')], makeConfig({
  landingName: '前置',
  landingServer: '前置'
}));
assert.equal(equalLandingIdentity.pairs.length, 1);
assert.ok(equalLandingIdentity.pairs[0].chainName.length > 0);
assert.ok(!equalLandingIdentity.validationIssues.some(issue => issue.code === ISSUE_DUPLICATE_NAME));

const selfLoopIssues = validateChainPool({
  pairs: [{
    transitName: 'Transit',
    chainName: 'Landing | AirA | HK 01',
    transitYamlLines: ['- name: Transit', '  type: trojan'],
    landingYamlLines: [
      '- name: Landing | AirA | HK 01',
      '  type: http',
      '  dialer-proxy: ' + q('Landing | AirA | HK 01')
    ]
  }],
  landingProtocol: LandingProtocol.HTTP,
  landingServer: 'landing.example.test',
  landingPort: 443,
  strictProtocolGate: false,
  emittedProxyNames: ['Transit', 'Landing | AirA | HK 01']
});
assert.ok(selfLoopIssues.some(issue => issue.code === ISSUE_DANGLING_DIALER_PROXY));

const specialName = 'HK, #1: [a] "quoted"';
const quoted = build([makeNode(specialName, 'trojan')]);
assert.equal(quoted.pairs.length, 1);
const quotedPair = quoted.pairs[0];
assert.ok(quoted.extraProxiesYaml.includes('- name: ' + q(quotedPair.transitName)));
assert.ok(quoted.extraProxiesYaml.includes('- name: ' + q(quotedPair.chainName)));
assert.ok(quoted.extraProxiesYaml.includes('  dialer-proxy: ' + q(quotedPair.transitName)));
assert.ok(quoted.extraGroupsYaml.some(line => line.includes(q(quotedPair.chainName))));
const landingLines = buildLandingProxyLines(quotedPair.chainName, quotedPair.transitName,
  makeConfig().landing, 'password #1: "quoted"');
assert.ok(landingLines.includes('  password: ' + q('password #1: "quoted"')));
assert.equal(landingLines.filter(line => line.startsWith('  dialer-proxy:')).length, 1);

console.log('PASS Muse chain block scalars, hop admission, name collisions, dialer safety, and YAML quoting');
