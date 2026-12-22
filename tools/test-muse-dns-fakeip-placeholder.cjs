'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.argv[2] ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

require.extensions['.ets'] = (module, filename) => {
  module._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};

const root = path.resolve(__dirname, '../entry/src/main/ets');
const originalLoad = Module._load;
Module._load = function (name, parent, main) {
  if (name === '@kit.NetworkKit') {
    return { http: { createHttp() { throw new Error('unused'); } } };
  }
  if (name.endsWith('/core/MihomoCore')) {
    return { MihomoCore: { normalizeSubscription() { throw new Error('unused'); } } };
  }
  return originalLoad.call(this, name, parent, main);
};

const { ConfigBuilder, filterRealProxyNodes } =
  require(path.join(root, 'proxy/config/ConfigBuilder.ets'));
const { SubscriptionLoader } =
  require(path.join(root, 'proxy/subscription/SubscriptionLoader.ets'));

const placeholders = [
  '若无HY节点-更换客户端即可',
  'ios-小火箭Shadowrocket客户端',
  '安卓-clashmeta客户端',
  '电脑-clashverge客户端',
  '更新节点',
  '剩余流量',
  '到期时间',
  '官网',
  '套餐',
  '过期',
  '重置'
];
const proxyYaml = (name, index) =>
  `  - name: "${name}"\n    type: ss\n    server: node${index}.example.net\n    port: 443`;

const parsed = SubscriptionLoader.parseYaml('proxies:\n' + [
  proxyYaml('usable-node', 0),
  ...placeholders.map((name, index) => proxyYaml(name, index + 1))
].join('\n') + '\n');
assert.deepEqual(parsed.proxies.map(node => node.name), ['usable-node']);
assert.deepEqual(filterRealProxyNodes(placeholders.map((name, index) => ({
  name,
  server: `node${index}.example.net`,
  port: 443
}))), []);

const config = ConfigBuilder.buildMihomoConfig({
  mixedPort: 7890,
  controllerPort: 9090,
  controllerSecret: '',
  filesDir: '/data/files',
  parsed: { proxies: parsed.proxies, groups: [], ruleProviders: [], rules: [] },
  groupSelections: new Map(),
  mode: 'standard'
});
const dnsBlock = config.match(/(?:^|\r?\n)dns:\r?\n([\s\S]*?)(?=\r?\nproxies:)/);
assert.ok(dnsBlock, 'DNS config is present before proxies');
assert.match(dnsBlock[0], /enable: true/);
assert.match(dnsBlock[0], /ipv6: false/);
assert.match(dnsBlock[0], /default-nameserver:\r?\n    - 223\.5\.5\.5\r?\n    - 1\.12\.12\.12/);
assert.match(dnsBlock[0], /proxy-server-nameserver:\r?\n    - 223\.5\.5\.5\r?\n    - 1\.12\.12\.12/);

console.log('PASS placeholder filtering and fake-IP-safe DNS config');
