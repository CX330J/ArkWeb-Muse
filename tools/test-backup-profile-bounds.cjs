'use strict';

// Focused Wave 9 guards: UTF-8 archive sizing and WebStorage field bounds.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.argv[2] ||
  path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
    'tools/ohpm/node_modules/typescript/lib/typescript.js'));

function loadCapsuleByteLength() {
  const file = path.resolve(__dirname, '../entry/src/main/ets/core/backup/CapsuleBackupCodec.ets');
  const source = fs.readFileSync(file, 'utf8');
  const start = source.indexOf('export function capsuleTextByteLength');
  const end = source.indexOf('export function readCapsuleSnapshot', start);
  assert.ok(start >= 0 && end > start);
  const body = source.slice(start, end).replace(/export function /g, 'function ');
  const compiled = ts.transpileModule('const MAX_CAPSULE_BYTES = 64 * 1024 * 1024;\n' + body +
    '\nmodule.exports = { capsuleTextByteLength };', {
      compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
    }).outputText;
  const module = { exports: {} };
  // eslint-disable-next-line no-new-func
  new Function('module', 'exports', compiled)(module, module.exports);
  return module.exports.capsuleTextByteLength;
}

const capsuleTextByteLength = loadCapsuleByteLength();
assert.equal(capsuleTextByteLength('ascii'), 5);
assert.equal(capsuleTextByteLength('中文'), 6);
assert.equal(capsuleTextByteLength('\uD83D\uDE80'), 4);
assert.equal(capsuleTextByteLength('\uD800'), 3);
assert.equal(capsuleTextByteLength('x'.repeat(64 * 1024 * 1024 + 1)), 64 * 1024 * 1024 + 1);
console.log('PASS UTF-8 capsule size guard');

const codecPath = path.resolve(__dirname, '../entry/src/main/ets/core/backup/CapsuleBackupCodec.ets');
const previousLoad = Module._load;
const previousEts = require.extensions['.ets'];
require.extensions['.ets'] = (module, filename) => {
  const text = fs.readFileSync(filename, 'utf8');
  module._compile(ts.transpileModule(text, {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};
Module._load = function (request, parent, isMain) {
  if (request === '../constants/StorageKeys' || request === '../../proxy/core/ProxySettings') {
    const keys = ['FILTER_CONFIG_JSON', 'LAST_PROXY_MODE', 'LAST_PROXY_NETWORK_KEY', 'KEY_PROXY_MODE',
      'KEY_PROXY_ENABLED', 'KEY_CHAIN_ADVANCED', 'KEY_NETWORK_AUTOMATION', 'KEY_GROUP_SELECTIONS',
      'KEY_PENDING_PREFERRED_NODE', 'KEY_REFRESH_AFTER_SWITCH', 'KEY_AUTO_SELECT_ON_START', 'KEY_MIXED_PORT',
      'KEY_CONTROLLER_PORT', 'KEY_AUTO_PROBE_INTERVAL_SEC', 'KEY_AUTO_SWITCH_COOLDOWN_SEC', 'KEY_AUTO_SWITCH_ENABLED'];
    return Object.fromEntries(keys.map(key => [key, key]));
  }
  return previousLoad.call(this, request, parent, isMain);
};
try {
  const codec = require(codecPath);
  const snapshot = {
    settings: codec.CAPSULE_FIELDS.map(field => ({ id: field.id,
      value: field.type === 'string' ? 'x' : field.type === 'boolean' ? false : 1 })),
    subscriptions: Array.from({ length: codec.MAX_CAPSULE_SUBSCRIPTIONS }, (_, index) => ({
      record: { id: 'sub_' + index, name: 'subscription', url: 'https://example.test/' + index,
        urlEncrypted: '', updatedAt: 0, nodeCount: 0, updateIntervalHours: 24, active: false }, yaml: null
    })),
    activeSubscription: ''
  };
  const copy = codec.readCapsuleSnapshot(snapshot, false);
  assert.equal(copy.subscriptions.length, 1024);
  snapshot.subscriptions[0].record.name = 'mutated';
  assert.equal(copy.subscriptions[0].record.name, 'subscription', 'snapshot records are detached copies');
  snapshot.subscriptions.push(snapshot.subscriptions[0]);
  assert.throws(() => codec.readCapsuleSnapshot(snapshot, false), /备份格式无效/);
  console.log('PASS capsule subscription cap and detached copies');
} finally {
  Module._load = previousLoad;
  if (previousEts === undefined) delete require.extensions['.ets'];
  else require.extensions['.ets'] = previousEts;
}

