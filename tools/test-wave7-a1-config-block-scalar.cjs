'use strict';
// Wave A1 item 7: ConfigBuilder all-junk fallback + YAML block-scalar safety.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.env.ARKWEB_TYPESCRIPT ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

require.extensions['.ets'] = (module, filename) => {
  module._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};
const kit = {
  '@kit.NetworkKit': { connection: {}, http: { RequestMethod: { GET: 'GET' }, createHttp() { throw Error('unused'); } } },
  '@kit.PerformanceAnalysisKit': { hilog: { info() {}, debug() {}, warn() {}, error() {} } }
};
const originalLoad = Module._load;
Module._load = function (name, parent, main) {
  return Object.prototype.hasOwnProperty.call(kit, name) ? kit[name] : originalLoad.call(this, name, parent, main);
};
const root = path.resolve(__dirname, '../entry/src/main/ets');
const {
  filterRealProxyNodes,
  isInfoOrJunkNode,
  isYamlBlockScalarHeader,
  YamlBlockScalarTracker,
  decodeYamlBlockScalar,
  blockScalarFieldOf,
  blockScalarNameOf
} = require(path.join(root, 'proxy/config/ConfigBuilder.ets'));

const node = (name, server, port) => ({ name: name, type: 'ss', server: server, port: port,
  airport: 'fixture', lines: ['- name: ' + name, '  type: ss', '  server: ' + server, '  port: ' + String(port)] });

// --- All-junk fallback ------------------------------------------------------
const realJunkName = node('剩余流量', '203.0.113.9', 443);
const banner = node('公告', '', 0);
assert.equal(isInfoOrJunkNode(realJunkName), true, 'a banner name is junk');
assert.equal(isInfoOrJunkNode(banner), true, 'an empty-server banner is junk');
assert.deepEqual(filterRealProxyNodes([realJunkName, banner]), [realJunkName],
  'all-junk fallback recovers only entries with a real server + port');
assert.deepEqual(filterRealProxyNodes([banner]),
  [], 'a truly unusable entry list stays empty');
const real = node('Node Real', '198.51.100.5', 8443);
assert.deepEqual(filterRealProxyNodes([real]), [real], 'a real node passes through unchanged');
console.log('PASS all-junk fallback keeps recoverable proxies and drops banners');

// --- Block-scalar header detection -----------------------------------------
assert.equal(isYamlBlockScalarHeader('payload: |'), true);
assert.equal(isYamlBlockScalarHeader('payload: >-'), true);
assert.equal(isYamlBlockScalarHeader('- |'), true);
assert.equal(isYamlBlockScalarHeader('payload: |2+ # note'), true);
assert.equal(isYamlBlockScalarHeader('name: value'), false);
assert.equal(isYamlBlockScalarHeader('server: 1.2.3.4'), false);
console.log('PASS YAML block-scalar header detection');

// --- Literal + folded decoding ---------------------------------------------
const literal = decodeYamlBlockScalar(['payload: |', '  line one', '  line two'], 0);
assert.equal(literal.value, 'line one\nline two\n', 'literal + clip');
assert.equal(literal.nextIndex, 3);
const folded = decodeYamlBlockScalar(['note: >-', '  a', '  b'], 0);
assert.equal(folded.value, 'a b', 'folded + strip joins lines with a space');
assert.equal(decodeYamlBlockScalar(['plain: value'], 0), null, 'a plain scalar opens no block');
console.log('PASS literal/folded block-scalar decoding');

// --- Tracker treats payload mapping-looking lines as data -------------------
const block = [
  '- name: |-',
  '    real: name',
  '    type: vless',
  '  type: >-',
  '    vless',
  '  server: 203.0.113.7'
];
const tracker = new YamlBlockScalarTracker();
assert.equal(tracker.isPayload(block[0]), false, 'the header line is structural');
assert.equal(tracker.isPayload(block[1]), true, 'payload line 1');
assert.equal(tracker.isPayload(block[2]), true, 'a "type: vless" line inside the name block is data');
assert.equal(tracker.isPayload(block[3]), false, 'a shallower type block key is structural');
assert.equal(blockScalarNameOf(block), 'real: name\ntype: vless',
  'the parsed name is the literal payload, not the inner "type" line');
assert.equal(blockScalarFieldOf(block, 'type'), 'vless',
  'the structural type block scalar is decoded, ignoring the payload impostor');
assert.equal(blockScalarFieldOf(['name: plain'], 'name'), null, 'a plain name is not a block scalar');
console.log('PASS block-scalar tracker protects payload lines and node name/type');
console.log('PASS Wave A1 config block-scalar / fallback contract');
