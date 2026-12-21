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

const applyStart = source.indexOf('private async applyPendingPoolChange(');
const applyEnd = source.indexOf('\n  private ', applyStart + 1);
assert.ok(applyStart >= 0 && applyEnd > applyStart, 'pool apply boundaries are missing');
const applySource = source.slice(applyStart, applyEnd);
assert.match(applySource,
  /if \(cfg\.ok && cfg\.effectiveDigest === this\.appliedConfigDigest\) \{\s*this\.recordAppliedConfig\(cfg\);\s*return;\s*\}/,
  'an unchanged effective digest exits before hot reload or restart');
assert.ok(applySource.indexOf('cfg.effectiveDigest === this.appliedConfigDigest') <
  applySource.indexOf('hotReloadConfig(cfg'),
  'unchanged candidate configurations do not reach the config write path');
assert.match(buildSource,
  /if \(!candidate\) \{[\s\S]{0,240}writeActiveConfigFileAtomically\(configPath, yaml\)/,
  'candidate builds never write the active YAML before the digest comparison');

const coordinatorPath = path.join(__dirname, '../entry/src/main/ets/app/AppCoordinator.ets');
const coordinator = fs.readFileSync(coordinatorPath, 'utf8');
const chainStart = coordinator.indexOf('private async buildChainInjection(timing: ChainInjectionTiming)');
const chainEnd = coordinator.indexOf('\n  private ', chainStart + 1);
assert.ok(chainStart >= 0 && chainEnd > chainStart, 'chain injection builder boundaries are missing');
const chainSource = coordinator.slice(chainStart, chainEnd);
assert.doesNotMatch(chainSource, /await settings\.loadAll\(\)/,
  'chain injection uses the snapshot already loaded by buildActiveConfig');
assert.match(chainSource, /timing\.huksMs = Date\.now\(\) - huksStartedAt/);
assert.match(chainSource, /timing\.composeMs = Date\.now\(\) - composeStartedAt/);

console.log('PASS config digest fast paths and chain HUKS/composition timing reuse one pool signature');
