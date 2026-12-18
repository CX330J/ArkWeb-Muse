const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.env.TYPESCRIPT_MODULE || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
require.extensions['.ets'] = (module, filename) => module._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
  compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
}).outputText, filename);
const originalLoad = Module._load;
Module._load = function (name, parent, main) {
  if (name === '@kit.NetworkKit') return { http: {} };
  if (name === 'libmihomo.so') return { default: {} };
  return originalLoad.call(this, name, parent, main);
};
const root = path.resolve(__dirname, '../entry/src/main/ets');
const loader = require(path.join(root, 'proxy/subscription/SubscriptionLoader.ets'));
const validator = require(path.join(root, 'proxy/chain/ChainValidator.ets'));
const builder = require(path.join(root, 'proxy/chain/ChainBuilder.ets'));
const contracts = require(path.join(root, 'contracts/ProxyContracts.ets'));
const publicKey = 'A'.repeat(43);
function normalize(uri) {
  const result = loader.normalizeSubscriptionFallback(uri);
  assert.equal(result.ok, true, result.error);
  return result.yaml;
}
const reality = normalize('vless://11111111-1111-1111-1111-111111111111@example.test:443?type=grpc&serviceName=grpc-api&security=reality&pbk=' + publicKey + '&sid=0123456789abcdef&fp=chrome&spx=%2F#reality');
assert.match(reality, /reality-opts:/);
assert.match(reality, /public-key:/);
assert.match(reality, /short-id:/);
assert.match(reality, /client-fingerprint: "chrome"/);
assert.match(reality, /spider-x: "\/"/);
assert.match(reality, /grpc-opts:/);
assert.match(reality, /grpc-service-name: "grpc-api"/);
const realityLines = reality.split('\n').slice(1);
assert.equal(validator.passesProtocolGate(realityLines), true);
const h2 = normalize('vless://11111111-1111-1111-1111-111111111111@example.test:443?type=h2&path=%2Fchat&host=cdn.example&security=tls');
assert.match(h2, /h2-opts:/);
assert.match(h2, /path: "\/chat"/);
const unknownNetwork = loader.normalizeSubscriptionFallback('vless://11111111-1111-1111-1111-111111111111@example.test:443?type=quic&security=tls');
assert.equal(unknownNetwork.yaml, '');
const ss = normalize('ss://YWVzLTEyOC1nY206cGFzcw==@example.test:443?plugin=v2ray-plugin%3Bmode%3Dwebsocket%3Bhost%3Dexample.test#ss');
assert.match(ss, /plugin: "v2ray-plugin"/);
assert.match(ss, /plugin-opts:/);
assert.match(ss, /mode: "websocket"/);
const unknownPlugin = loader.normalizeSubscriptionFallback('ss://YWVzLTEyOC1nY206cGFzcw==@example.test:443?plugin=unknown-plugin');
assert.equal(unknownPlugin.yaml, '');
const hysteria = normalize('hysteria2://token@example.test:443?alpn=h3&mport=443-445&up=10%20Mbps&down=50%20Mbps&salamander=1');
assert.match(hysteria, /alpn: \["h3"\]/);
assert.match(hysteria, /ports: "443-445"/);
assert.match(hysteria, /up: "10 Mbps"/);
assert.match(hysteria, /salamander: true/);
const tuic = normalize('tuic://11111111-1111-1111-1111-111111111111:secret@example.test:443?congestion_control=bbr&udp_relay_mode=native&alpn=h3');
assert.match(tuic, /congestion-controller: "bbr"/);
assert.match(tuic, /udp-relay-mode: "native"/);
assert.match(tuic, /alpn: \["h3"\]/);
const landing = builder.buildLandingProxyLines('chain', 'transit', {
  protocol: contracts.LandingProtocol.HTTP, server: 'example.test', port: 443, username: '',
  passwordEncrypted: '', uuidOrSecretEncrypted: '', sni: 'example.test', skipCertVerify: false, tls: true
}, 'secret');
assert.match(landing.join('\n'), /tls: true/);
const https = normalize('https://proxy.example:8443?allowInsecure=true#secure');
assert.match(https, /tls: true/);
assert.match(https, /skip-cert-verify: true/);
console.log('Protocol URI fidelity: 5 focused fixtures passed.');
