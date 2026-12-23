'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');

const raceFile = path.join(__dirname, 'test-handoff-proof-race.cjs');
const raceSource = fs.readFileSync(raceFile, 'utf8');
const prelude = raceSource.slice(0, raceSource.lastIndexOf('\n(async () => {'))
  .replace(/process\.on\('beforeExit',[\s\S]*?\);\s*$/, '');
const harness = new Module(raceFile, module);
harness.filename = raceFile;
harness.paths = Module._nodeModulePaths(__dirname);
harness._compile(prelude + '\nmodule.exports = { fixture, advance, env, jobs };', raceFile);
const { fixture, advance, env, jobs } = harness.exports;
const managerSource = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/proxy/core/ProxyManager.ets'), 'utf8');
const watcherSource = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/proxy/core/NetworkWatcher.ets'), 'utf8');
let completed = false;
process.on('beforeExit', () => {
  if (!completed && !process.exitCode) throw Error('handoff regression did not settle');
});

async function flush() {
  for (let index = 0; index < 8; index++) { await new Promise(resolve => setImmediate(resolve)); }
}

async function run() {
  {
    const f = fixture({ crossBearer: true, realHead: { A: [180, 204] }, delays: { B: [700, 40], C: [800, 70] } });
    await flush();
    assert.deepEqual(f.writes, [['A', 0]], 'primary route proof starts at t=0');
    assert.deepEqual(f.probes, [], 'a fast primary proof has no competing reserve traffic');
    await advance(180);
    await f.promise;
    console.log('PASS cross-bearer primary route proof starts before the delayed reserve');
  }
  {
    const f = fixture({ crossBearer: true, realHead: { A: [180, 204] }, nativeDelays: true,
      delays: { B: [900, 40], C: [900, 70] } });
    await flush();
    await advance(180);
    await f.promise;
    assert.deepEqual(f.writes, [['A', 0]], 'primary wins without a competing reserve PUT');
    assert.equal(f.delayReleases.length, 2, 'fast primary cancels the 150 ms parallel reserves before they compete');
    assert.equal(f.result(), true);
    console.log('PASS winning primary proof opens without waiting for slow reserve probes');
  }
  {
    const f = fixture({ crossBearer: true, realHead: { A: [5000, 204], B: [260, 204] },
      delays: { B: [50, 40], C: [70, 60] } });
    await flush();
    await advance(2600);
    await f.promise;
    assert.equal(f.result(), true);
    assert.deepEqual(f.writes.map(row => row[0]), ['A', 'B']);
    assert.ok(f.at() < 3200, 'winning reserve avoids the 3200 ms primary stall');
    console.log('PASS failed primary yields to a delay-qualified reserve before 3200 ms');
  }
  {
    assert.match(managerSource, /standbyConfigRevision/);
    assert.match(managerSource, /standbySettingsFingerprint/);
    assert.match(managerSource, /control\('\/version',[\s\S]{0,100}150\)/);
    assert.match(managerSource, /control\('\/connections',[\s\S]{0,120}200/);
    assert.match(managerSource, /standbyNetworkKey\.length === 0 \|\| this\.standbyNetworkKey !== bootKey[\s\S]{0,240}standbyMissCode = 11/);
    assert.match(managerSource, /\/cache\/dns\/flush/);
    assert.match(managerSource, /standbyReuse=1/);
    assert.match(managerSource, /if \(!reusedStandbyKernel\) \{[\s\S]{0,120}if \(this\.standbyProbeActive\) \{ this\.stopStandbyProbeKernel\(\); \}/);
    assert.match(managerSource, /standbyReuse=0 miss=' \+ standbyMissCode\.toString\(\)/);
    assert.match(managerSource, /reusedStandbyKernel\s*\?\s*\{ ok: true, running: 1 \}/);
    console.log('PASS standby promotion is fingerprint-gated, bounded, and falls back on mismatch or unhealthy controller');
  }
  {
    assert.match(watcherSource, /isResolvedWifiFastPath\(env\)/);
    assert.match(watcherSource, /!isUnknownWifiSsid\(env\.ssid\) && env\.networkKey !== NetworkWatcher\.lastWifiKey/);
    assert.match(watcherSource, /NetworkWatcher\.currentNetId\(\) !== NetworkWatcher\.lastNetId/);
    assert.doesNotMatch(watcherSource.match(/private static isResolvedWifiFastPath[\s\S]*?\n  \}/)[0],
      /!NetworkWatcher\.transitionPending/);
    assert.match(watcherSource, /resolvedWifiFastPath \? ONLINE_DEBOUNCE_MS/);
    assert.match(watcherSource, /unresolvedWifiSettlePath/);
    assert.match(watcherSource, /WIFI_SETTLE_RECHECK_MS: number = 500/);
    assert.match(watcherSource, /OFFLINE_DEBOUNCE_MS: number = 1200/);
    console.log('PASS resolved Wi-Fi, unresolved Wi-Fi, and offline use 80/500/1200 ms policies');
  }
  {
    const healthy = fixture({ crossBearer: true, realHead: { A: [5000, 204] },
      delays: { B: [50, -1], C: [70, -1] } });
    await advance(5000);
    await healthy.promise;
    assert.equal(healthy.result(), true, 'failed reserves cannot truncate a usable primary');
    const f = fixture({ crossBearer: true, realHead: { A: [9000, 503] },
      delays: { B: [50, -1], C: [70, -1] } });
    // Cross-bearer handoff now budgets a 5500 ms primary proof plus one bounded
    // 500 ms post-settle retry, so a fully failing switch settles near 11.5 s.
    await advance(12000);
    await f.promise;
    assert.equal(f.result(), false);
    assert.equal(f.m.snapshot.verifiedExitReady, false);
    assert.equal(f.m.snapshot.networkTransitionPending, true);
    const stale = fixture({ crossBearer: true, realHead: { A: [600, 204] } });
    await flush();
    stale.m.lifecycleGeneration++;
    await advance(1000);
    await stale.promise;
    assert.equal(stale.result(), false);
    assert.equal(stale.m.snapshot.verifiedExitReady, false);
    const staleBearer = fixture({ crossBearer: true, realHead: { A: [600, 204] } });
    await flush();
    env.netId++;
    await advance(1000);
    await staleBearer.promise;
    assert.equal(staleBearer.result(), false);
    assert.equal(staleBearer.m.snapshot.verifiedExitReady, false);
    console.log('PASS all-failing candidates and stale generations keep the egress gate closed');
  }
  env.netId = 4;
  jobs.clear();
  completed = true;
  process.exitCode = 0;
}

run().catch(error => {
  console.error(error.stack || error);
  process.exitCode = 1;
});
