'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const sourcePath = path.join(__dirname, '../entry/src/main/ets/proxy/core/ProxyManager.ets');
const source = fs.readFileSync(sourcePath, 'utf8');

function exportedNumber(name) {
  const match = source.match(new RegExp('export const ' + name + ': number = (\\d+);'));
  assert.ok(match, name + ' must remain an explicit exported policy constant');
  return Number(match[1]);
}

assert.equal(exportedNumber('STARTUP_TOTAL_BUDGET_MS'), 18000,
  'cold startup reserves separate windows for a slow probe and an independent proof');
assert.equal(exportedNumber('COLD_BOOT_VERIFY_RETRY_BUDGET_MS'), 18000,
  'the one bounded retry can contain a full slow 2-hop probe and route proof');
assert.match(source, /const STARTUP_PROBE_TIMEOUT_MS: number = 8500;/,
  'a slow cellular 2-hop response must not be cut off at 3.5 s');

const retryStart = source.indexOf('this.bootVerificationDeadlineAt = Date.now() + COLD_BOOT_VERIFY_RETRY_BUDGET_MS;');
const retryRace = source.indexOf('boot.firstWaveSize, COLD_BOOT_VERIFY_RETRY_BUDGET_MS, rememberedRaceNode);');
assert.ok(retryStart >= 0 && retryRace > retryStart,
  'retry installs a fresh absolute deadline before starting its bounded race');
assert.match(source, /while \(!verified && current\(\) && shouldRetryColdBootVerification/,
  'the expired first-attempt deadline cannot suppress the single bounded retry');
assert.match(source, /const STARTUP_FALLBACK_RESERVE_MS: number = 500;/,
  'the cold-boot comparison leaves a full primary cellular probe window');

assert.match(source, /crossBearer \? STARTUP_PROBE_TIMEOUT_MS/,
  'cross-bearer handoff proof receives the full cellular probe window');
assert.match(source, /crossBearer \? STARTUP_PROBE_TIMEOUT_MS : PIPELINED_SLOT0_MAX_WALL_MS/,
  'same-bearer fast-path limits remain unchanged');
assert.match(source, /started \+ handoffProbeWindow/,
  'cross-bearer reserve probes are not cut off by the old 2.2 s compare deadline');
assert.match(source, /never falls back to direct traffic, never to plain 1-hop/,
  'failure remains closed and chained mode remains strict 2-hop');

console.log('PASS Muse cellular handoff and cold-boot retries retain a full bounded 2-hop probe window');
