'use strict';

// Production manager, scheduler and HTTP timeout handling with a virtual clock.
// Controller responses model a 6.1 s two-hop dial and a 800 ms unified delay.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const file = path.join(__dirname, 'test-network-handoff.cjs');
const harness = new Module(file, module);
harness.filename = file;
harness.paths = Module._nodeModulePaths(__dirname);
harness._compile(fs.readFileSync(file, 'utf8').split('(async () => {')[0] +
  '\nmodule.exports={managerFixture,ProxyMode,NetworkWatcher,root};', file);
const { managerFixture, ProxyMode, NetworkWatcher, root } = harness.exports;
const { formatLandingChainName } = require(path.join(root, 'proxy/chain/ChainModel.ets'));
const { PRIMARY_PROBE_URL } = require(path.join(root, 'proxy/core/ProxyConstants.ets'));
const { http } = require('@kit.NetworkKit');
http.RequestMethod = { GET: 'GET', PUT: 'PUT', HEAD: 'HEAD' };
http.HttpDataType = { STRING: 0 };
const jobs = new Map();
let now = 1000000, seq = 0, finished = false;
Date.now = () => now;
global.setTimeout = (fn, ms) => {
  jobs.set(++seq, { at: now + ms, fn });
  return seq;
};
global.clearTimeout = id => jobs.delete(id);
const wait = ms => new Promise(resolve => setTimeout(resolve, ms));
async function complete(task) {
  let settled = false, value, failure;
  task.then(result => { value = result; settled = true; }, err => { failure = err; settled = true; });
  for (let i = 0; i < 1000 && !settled; i++) {
    await new Promise(resolve => setImmediate(resolve));
    if (settled) break;
    const next = [...jobs].sort((a, b) => a[1].at - b[1].at)[0];
    assert.ok(next, 'an unresolved operation must own a timer');
    jobs.delete(next[0]);
    now = next[1].at;
    next[1].fn();
  }
  assert.ok(settled, 'bounded operations must settle');
  if (failure) throw failure;
  return value;
}
async function fixture(count = 1, primaryFails = false) {
  jobs.clear();
  const m = await managerFixture();
  const nodes = Array.from({ length: count }, (_, i) => ({
    name: 'JP ' + i, airport: 'fixture', type: 'ss', server: 'fixture.reserved.test',
    port: 8000 + i, lines: [], alive: false, delayMs: -1
  }));
  const names = nodes.map(node => formatLandingChainName('fixture', node.name));
  m.mode = m.snapshot.mode = ProxyMode.CHAINED;
  m.snapshot.activeNode = '';
  m.getLoadedNodes = () => nodes;
  m.fetchGroupMembersDetailed = async () => ({ ok: true, members: names });
  m.getProbeTargets = async () => names;
  m.scheduleValidatedPoolSave = m.persistStickyState = () => {};
  const requests = [];
  let active = 0, peak = 0;
  http.createHttp = () => {
    let owned = false;
    return {
      async request(url, options) {
        const parsed = new URL(url);
        const timeout = Number(parsed.searchParams.get('timeout'));
        const primary = parsed.searchParams.get('url') === PRIMARY_PROBE_URL;
        requests.push({ timeout, readTimeout: options.readTimeout, primary });
        owned = true;
        peak = Math.max(peak, ++active);
        await wait(Math.min(6100, timeout));
        const ok = timeout >= 6100 && !(primaryFails && primary);
        return { responseCode: ok ? 200 : 504, result: ok ? '{"delay":800}' : '' };
      },
      destroy() { if (owned) { owned = false; active--; } }
    };
  };
  return { m, names, requests, peak: () => peak };
}
process.on('beforeExit', () => {
  if (!finished && !process.exitCode) throw Error('slow-chain regression did not finish');
});
(async () => {
  for (const primaryFails of [false, true]) {
    const f = await fixture(1, primaryFails);
    const started = now;
    assert.equal(await complete(f.m.pingNode(f.names[0])), 800);
    assert.equal(now - started, primaryFails ? 12200 : 6100);
    assert.deepEqual(f.requests.map(row => row.timeout), primaryFails ? [8500, 8500] : [8500]);
    assert.ok(f.requests.every(row => row.readTimeout === 9100));
  }
  console.log('PASS slow chained single-node primary and fallback probes retain the full controller budget');
  for (const primaryFails of [false, true]) {
    const f = await fixture(5, primaryFails);
    const plan = await f.m.prepareManualProbeScan(() => false);
    const started = now;
    const results = await complete(Promise.all(plan.remaining.map(name => plan.measure(name))));
    plan.finish();
    assert.deepEqual(results, [800, 800, 800, 800, 800]);
    assert.equal(f.peak(), 4);
    assert.equal(now - started, primaryFails ? 24400 : 12200);
    assert.ok(f.requests.every(row => row.timeout === 8500 && row.readTimeout === 9100));
    assert.equal(f.m.manualProbeResumeText(), '');
  }
  console.log('PASS five slow chained candidates finish across two waves, including secondary URL recovery');
  finished = true;
})().catch(err => { console.error(err.stack); process.exitCode = 1; })
  .finally(() => { NetworkWatcher.stop(); jobs.clear(); });
