'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const sourcePath = path.join(__dirname, '../entry/src/main/ets/proxy/core/ProxyManager.ets');
const source = fs.readFileSync(sourcePath, 'utf8');
const buildStart = source.indexOf('private async buildActiveConfig(');
const buildEnd = source.indexOf('private static async startKernelBounded(', buildStart);
assert.ok(buildStart >= 0 && buildEnd > buildStart, 'active config builder boundaries are missing');
const buildSource = source.slice(buildStart, buildEnd);
const signatureCalls = buildSource.match(/computePoolSignature\(data\.proxies\)/g) || [];

assert.equal(signatureCalls.length, 1,
  'the config builder computes the full pool signature once per pass');
assert.match(buildSource,
  /const poolSignature: string = computePoolSignature\(data\.proxies\);[\s\S]{0,160}restoreValidatedPool\(data\.proxies, effectiveMode, poolSignature\)/,
  'pool restoration reuses the signature already computed for the config result');
assert.match(buildSource, /signature: poolSignature,/,
  'the applied config result retains the same full-pool signature');

const restoreStart = source.indexOf('private restoreValidatedPool(');
const restoreEnd = source.indexOf('private scheduleValidatedPoolSave(', restoreStart);
assert.ok(restoreStart >= 0 && restoreEnd > restoreStart, 'pool restore boundaries are missing');
assert.match(source.slice(restoreStart, restoreEnd),
  /poolSignature\.length > 0 \? poolSignature : computePoolSignature\(nodes\)/,
  'callers without a precomputed signature keep the existing safe fallback');

console.log('PASS config builds share one pool signature across restore and result');
