'use strict';

// Execute production declarations with platform boundaries mocked, without I/O.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.env.ARKWEB_TYPESCRIPT ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = file => fs.readFileSync(path.join(root, file), 'utf8');
const transpile = source => ts.transpileModule(source, { compilerOptions: {
  target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
} }).outputText;

function declarations(file, names, globals = {}) {
  const source = read(file);
  const tree = ts.createSourceFile(file, source, ts.ScriptTarget.Latest, true);
  const wanted = new Set(names);
  const parts = [];
  for (const node of tree.statements) {
    const declared = ts.isVariableStatement(node)
      ? node.declarationList.declarations.map(item => item.name.getText(tree))
      : node.name ? [node.name.getText(tree)] : [];
    if (declared.some(name => wanted.has(name))) {
      parts.push(node.getText(tree));
      declared.forEach(name => wanted.delete(name));
    }
  }
  assert.equal(wanted.size, 0, 'missing declarations: ' + [...wanted]);
  return vm.runInNewContext(transpile(parts.join('\n') + '\nconst selected = { '
    + names.join(', ') + ' };') + '\nselected;', { exports: {}, ...globals });
}

function testJunkBoundaries() {
  const config = declarations('proxy/config/ConfigBuilder.ets', [
    'INFO_JUNK_KEYWORDS', 'INFO_JUNK_URL_MARKERS', 'INFO_JUNK_GROUP_RE',
    'INFO_JUNK_TELEGRAM_RE', 'PLACEHOLDER_SERVERS', 'stripPoolAnnotation',
    'isInfoOrJunkText', 'isInfoOrJunkNode', 'filterRealProxyNodes',
    'isRecoverableProxyNode', 'containsWhitespace'
  ]);
  const good = ['Tokyo集群 01', 'channel.example.com', 'edge-channel.example.com',
    'channel-01', 'mychannel', 'Tokyo群 01', 'Tokyo频道 01',
    '[通知群机场] Tokyo集群 01'];
  for (const name of good) {
    assert.equal(config.isInfoOrJunkText(name), false, 'real node/host: ' + name);
  }
  for (const name of ['TG通知群', 'TG群', 'Telegram Channel', '官网', '剩余流量',
    '到期时间', 't.me/channel', 'https://t.me/channel', '交流群', '【频道】', 'Channel']) {
    assert.equal(config.isInfoOrJunkText(name), true, 'banner: ' + name);
  }
  const real = good.map(name => ({ name, server: 'channel.example.com', port: 443 }));
  const banner = { name: 'TG通知群', server: '203.0.113.4', port: 443 };
  assert.equal(config.filterRealProxyNodes(real), real, 'all-real fast path stays allocation-free');
  assert.deepEqual(Array.from(config.filterRealProxyNodes([...real, banner])), real,
    'mixed pools retain legitimate cluster nodes and drop banners');
  assert.deepEqual(Array.from(config.filterRealProxyNodes([
    { name: '官网', server: '', port: 0 }
  ])), [], 'unusable all-banner pools still fail closed');
  console.log('PASS B2 junk keyword, group and hostname boundaries');
}

testJunkBoundaries();
