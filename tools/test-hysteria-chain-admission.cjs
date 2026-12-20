'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const file = path.join(__dirname, 'test-network-handoff.cjs');
const harness = new Module(file, module);
harness.filename = file;
harness.paths = Module._nodeModulePaths(__dirname);
harness._compile(fs.readFileSync(file, 'utf8').split('(async () => {')[0] +
  '\nmodule.exports = { root };', file);
const { root } = harness.exports;
const load = name => require(path.join(root, 'proxy', name + '.ets'));
const { defaultFilterConfig, restoreAllowedProtocols, applyStaticFilters,
  isHarmonyChainCompatible } = load('filter/FilterEngine');
const { passesProtocolGate } = load('chain/ChainValidator');
const { buildChainedPool } = load('chain/ChainBuilder');
const { ProxySettingsStore } = load('core/ProxySettings');
const { TransitSelectionMode } = require(path.join(root, 'contracts/ProxyContracts.ets'));
const legacy = ['vless', 'trojan', 'vmess', 'ss', 'socks5', 'http'];
assert.deepEqual(restoreAllowedProtocols(legacy), [...legacy, 'hysteria2']);
assert.equal(legacy.includes('hysteria2'), false, 'restoring never mutates saved preferences');
assert.deepEqual(restoreAllowedProtocols(['trojan']), ['trojan'], 'explicit subsets remain effective');
assert.deepEqual(restoreAllowedProtocols([]), [], 'an explicit empty list stays empty');
assert.deepEqual(restoreAllowedProtocols([...legacy, 'hysteria2']), [...legacy, 'hysteria2']);
const node = {
  name: 'JP encrypted QUIC', airport: 'fixture', type: 'hysteria2',
  server: 'front.example.test', port: 443, regionCode: 'JP', delayMs: -1, alive: false,
  lines: ['- name: JP encrypted QUIC', '  type: hysteria2', '  server: front.example.test',
    '  port: 443', '  password: fixture-only', '  sni: front.example.test']
};
assert.equal(passesProtocolGate(node.lines), true);
assert.equal(isHarmonyChainCompatible(node), true);
const filter = defaultFilterConfig();
assert.equal(applyStaticFilters([node], filter).kept.length, 1);
const log = { info() {}, warn() {}, error() {}, debug() {} };
const config = new ProxySettingsStore({}, log).getCached().chainAdvanced;
Object.assign(config, { enabled: true, strictProtocolGate: true,
  transitMode: TransitSelectionMode.AUTO_FALLBACK_POOL });
Object.assign(config.landing, { enabled: true, protocol: 'http',
  server: 'landing.example.test', port: 443 });
const built = buildChainedPool([node], config, 'fixture-only', new Map(), new Set(), '');
assert.equal(built.pairs.length, 1, 'a supported front must reach the actual chained pool');
assert.deepEqual(built.validationIssues, []);
const text = built.extraProxiesYaml.join('\n');
assert.match(text, /type: hysteria2/);
assert.match(text, /dialer-proxy:/, 'web traffic still uses the landing over the front');
assert.equal(config.rejectOverseasQuic, true, 'web QUIC policy remains effective');
assert.equal(passesProtocolGate(['type: vless', 'tls: false']), false);
assert.equal(passesProtocolGate(['type: unsupported']), false);
console.log('PASS native Hysteria2 survives filtering and strict two-hop composition, with explicit filters preserved');
