'use strict';

// Focused Wave 9 guards: UTF-8 archive sizing and WebStorage field bounds.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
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

