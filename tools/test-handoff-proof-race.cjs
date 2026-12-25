// Run the real boot plan, selector, readback and proof logic with deterministic
// controller I/O. No account data or external requests.
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const file = path.join(__dirname, 'test-network-handoff.cjs');
const harness = new Module(file, module);
harness.filename = file;
harness.paths = Module._nodeModulePaths(__dirname);
harness._compile(fs.readFileSync(file, 'utf8').split('(async () => {')[0] +
  '\nmodule.exports = { ProxyManagerImpl, ProxyRuntimeState, ProxyMode, environment, log };', file);
const { ProxyManagerImpl, ProxyRuntimeState: State, ProxyMode: Mode, environment: env, log } = harness.exports;
const { NetworkWatcher } = require(path.join(path.resolve(__dirname, '../entry/src/main/ets'), 'proxy/core/NetworkWatcher.ets'));
NetworkWatcher.waitForDefaultNetworkValidation = async () => true;
let now = 1000, timer = 0, done = false;
const jobs = new Map();
Date.now = () => now;
global.setTimeout = (fn, ms) => { jobs.set(++timer, { at: now + ms, fn }); return timer; };
global.clearTimeout = id => jobs.delete(id);
const wait = ms => new Promise(resolve => setTimeout(resolve, ms));
async function advance(ms) {
  const end = now + ms;
  for (let n = 0; n < 200; n++) {
    await new Promise(resolve => setImmediate(resolve));
    const next = [...jobs].filter(([, j]) => j.at <= end).sort((a, b) => a[1].at - b[1].at)[0];
    if (!next) { now = end; return; }
    jobs.delete(next[0]); now = next[1].at; next[1].fn();
  }
  throw Error('unbounded timer chain');
}
function fixture(options = {}) {
  jobs.clear();
  Object.assign(env, { netId: 4, bearer: 1, ssid: 'fixture' });
  if (options.crossBearer) Object.assign(env, { netId: 8, bearer: 2, ssid: '' });
  const m = new ProxyManagerImpl(log);
  const names = options.names || ['A', 'B', 'C'];
  const writes = [], reads = [], probes = [], samples = [], web = [], schedules = [];
  const start = now;
  let active = '', inProof = false;
  m.mode = options.mode ?? Mode.STANDARD;
  m.state = m.snapshot.state = State.RUNNING;
  m.lifecycleGeneration = 7;
  m.networkObservationSettled = true;
  m.autoSwitchEnabled = true;
  Object.assign(m.snapshot, { activeGroup: 'G', activeNode: '', networkTransitionPending: true, verifiedExitReady: false });
  m.rememberedVerifiedNetworkKey = 'wifi:fixture';
  m.bootPlanCache = { targetGroup: 'G', candidates: names };
  m.preferredBootChainName = m.preferredBootPlainNode = () => options.preferred || '';
  m.stickyHealth.getLastGoodNode = () => options.remembered ?? names[0];
  m.stickyHealth.getLastGoodNodes = () => options.remembered === '' ? [] : [names[0]];
  m.stickyHealth.eligible = name => !(options.backoff || []).includes(name);
  m.recordMeasuredDelay = (name, rtt) => samples.push([name, rtt]);
  m.persistStickyState = m.schedulePostBootPoolReplenish = m.schedulePostBootSilentWarmup = noop;
  m.schedulePendingLifecycleDrain = noop;
  m.scheduleStickyHeartbeat = ms => schedules.push(ms);
  m.stickyHeartbeatActive = true;
  m.appForeground = !options.background;
  m.stickyTimerId = 67;
  m.stickyHeartbeatDueAt = now + 60000;
  m.putSelection = async (group, name) => {
    assert.equal(group, 'G');
    assert.equal(inProof, false, 'never change a group during a proof');
    assert.equal(m.snapshot.verifiedExitReady, false);
    writes.push([name, now - start]);
    active = name;
    return { ok: options.reject !== name };
  };
  m.fetchGroupNow = async () => {
    reads.push(active);
    return options.mismatch && reads.length === options.mismatch ? 'other' : active;
  };
  m.probeWebRoute = async () => {
    assert.equal(m.snapshot.verifiedExitReady, false);
    assert.equal(inProof, false);
    inProof = true; web.push(active);
    const [ms, result] = (options.web || {})[active] || [180, 180];
    await wait(ms);
    inProof = false;
    return result;
  };
  const destroyed = [];
  const failures = [], delayRequests = new Map(), delayReleases = [];
  if (options.realHead) {
    // Keep the production write / read / HTTP proof / read chain intact.
    // The losing network request may complete long after destruction.
    delete m.probeWebRoute;
    const { http } = require('@kit.NetworkKit');
    http.RequestMethod.HEAD = 'HEAD';
    http.HttpDataType = { STRING: 0 };
    m.snapshot.mixedPort = 7891;
    m.stickyHealth.recordChainProbe = (name, delay) => failures.push([name, delay]);
    http.createHttp = () => {
      const node = active;
      let requestName;
      return {
        async request(url, request) {
          if (options.nativeDelays && request.method === 'GET') {
            assert.equal(request.usingProxy, false);
            const match = url.match(/\/proxies\/([A-Z])\/delay\?/);
            assert.ok(match);
            requestName = match[1];
            return new Promise(resolve => delayRequests.set(requestName, ms =>
              resolve({responseCode:200,result:JSON.stringify({delay:ms})})));
          }
          assert.equal(request.method, 'HEAD');
          assert.equal(request.usingCache, false);
          assert.equal(request.reuseConnections, false);
          assert.equal(request.usingProxy.host, '127.0.0.1');
          assert.equal(request.usingProxy.port, 7891);
          assert.ok(!inProof, 'reserve cannot preempt a write or overlap proofs');
          web.push(node); inProof = true;
          const [ms, code] = options.realHead[node] || [260, 204];
          await wait(Math.min(ms, request.readTimeout));
          if (ms > request.readTimeout) throw Error('simulated read timeout');
          return { responseCode: code, connectionExtraInfo: options.connectionInfo };
        },
        destroy() {
          if (requestName) { delayReleases.push([requestName, now - start]); return; }
          destroyed.push([node, now - start]); inProof = false;
        }
      };
    };
  }
  const endpoints = [];
  m.probeDelay = async (name, url, remaining, cache) => {
    assert.equal(cache, false);
    assert.ok(remaining > 0 && remaining <= 8500);
    probes.push([name, now - start]);
    endpoints.push(url);
    if (options.recoverAtAlternate && endpoints[0] !== url) {
      await wait(120);
      return name === 'B' ? 55 : -1;
    }
    const [ms, rtt] = (options.delays || {})[name] || [90, 90];
    await wait(ms);
    return rtt;
  };
  if (options.nativeDelays) delete m.probeDelay;
  if (options.history) {
    const nodes=names.map((name,i)=>({name,type:'ss',airport:'fixture',lines:[],server:'fixture.test',port:8000+i}));
    m.getLoadedNodes=()=>nodes;
    for(const node of nodes) {
      const delay=options.history[node.name];
      if(delay>0)m.validatedPool.record(node,node.name,delay,'old-radio',m.mode,m.poolTopologyFingerprint(),now);
    }
  }
  let result, at;
  const first = m.tryPipelinedRememberedBoot(7);
  const promise = (options.full ? first.then(ok => ok || m.verifyAndSelectInitialExit(7)) : first)
    .then(value => { result = value; at = now - start; });
  return { m, writes, reads, web, samples, probes, schedules, failures, destroyed, endpoints,
    delayRequests, delayReleases, promise, result: () => result, at: () => at };
}
function noop() {}
function blocked(f) {
  assert.equal(f.m.snapshot.verifiedExitReady, false);
  assert.equal(f.m.snapshot.networkTransitionPending, true);
}
process.on('beforeExit', () => { if (!done && !process.exitCode) throw Error('unresolved test'); });
(async () => {
  {
    const f = fixture({crossBearer:true,remembered:'',history:{B:120,C:33},web:{A:[2200,-1],C:[180,180]}});
    await advance(24); assert.deepEqual(f.probes, []); blocked(f);
    await advance(1); assert.deepEqual(f.probes, [['B', 25], ['A', 25]]);
    await advance(154); blocked(f); assert.equal(f.result(),undefined);
    assert.deepEqual(f.writes,[['C',0]]);assert.deepEqual(f.reads,['C']);assert.deepEqual(f.web,['C']);
    assert.deepEqual(f.samples, []);assert.equal(f.m.getMeasuredDelays().size,0);
    await advance(1);await f.promise;assert.equal(f.result(),true);
    assert.deepEqual(f.reads,['C','C']);assert.equal(f.at(),180);assert.deepEqual(f.samples,[['C',180]]);blocked(f);
    console.log('PASS a cross-radio success can earn the first 180ms proof but not bypass either selection read');
  }
  {
    const f = fixture({crossBearer:true}); await advance(180); await f.promise;
    assert.equal(f.result(), true); assert.equal(f.at(), 180);
    assert.deepEqual(f.reads, ['A', 'A']); assert.deepEqual(f.web, ['A']);
    assert.deepEqual(f.samples, [['A', 180]]); assert.deepEqual(f.probes, [['B', 25], ['C', 25]]);
    assert.deepEqual(f.schedules, [5000]); assert.equal(jobs.size, 0); blocked(f);
    console.log('PASS only the verified 180 ms exit contributes a measured sample');
  }
  {
    const f = fixture({ crossBearer:true, web: { A: [520, 520] }, delays: { B: [1900, 45], C: [1400, 50] } });
    await advance(520); await f.promise;
    assert.equal(f.at(), 520); assert.deepEqual(f.writes, [['A', 0]]); blocked(f);
    await advance(4000); assert.equal(f.m.snapshot.activeNode, 'A');
    assert.deepEqual(f.samples, [['A', 520]]); assert.deepEqual(f.probes, [['B', 25], ['C', 25]]);
    console.log('PASS a healthy proof opens immediately while early reserves are canceled without side effects');
  }
  {
    const f = fixture({ web: { A: [1400, -1], B: [380, 380] }, delays: { B: [900, 45], C: [800, 155] } });
    await advance(74); assert.deepEqual(f.probes, []);
    await advance(1325); assert.equal(f.result(), undefined); blocked(f);
    await advance(1); assert.deepEqual(f.writes, [['A', 0], ['B', 1400]]); blocked(f);
    await advance(380); await f.promise;
    assert.equal(f.result(), true); assert.equal(f.at(), 1780);
    assert.deepEqual(f.probes, [['B', 75], ['C', 75]]);
    assert.deepEqual(f.web, ['A', 'B']); assert.deepEqual(f.reads, ['A', 'B', 'B']);
    assert.deepEqual(f.samples, [['B', 380]]); blocked(f);
    console.log('PASS 1400 ms failed primary plus 380 ms proof finishes in 1780 ms without rescanning');
  }
  for (const change of [m => m.lifecycleGeneration++, m => m.networkHandoffEpoch++,
    () => env.netId++, () => { env.ssid = 'replacement'; }, m => m.manualSelectionRevision++,
    m => { m.networkObservationSettled = false; }, m => { m.mode = Mode.DIRECT; },
    m => { m.poolTasksStopped = true; }, m => { m.autoSwitchEnabled = false; }]) {
    const f = fixture({ web: { A: [600, 500] } });
    await advance(399); change(f.m); await advance(3000); await f.promise;
    assert.equal(f.result(), false); assert.equal(f.m.snapshot.activeNode, '');
    assert.deepEqual(f.samples, []); assert.deepEqual(f.schedules, []); blocked(f);
  }
  console.log('PASS stale network, lifecycle, automation and manual changes revoke pending proofs');
  for (const options of [
    { web: { A: [1000, -1], B: [300, -1] }, delays: { B: [60, 43], C: [60, -1] } },
    { mismatch: 3, web: { A: [800, -1] }, delays: { B: [60, 43], C: [60, -1] } },
    { reject: 'A', delays: { B: [60, -1], C: [60, -1] } },
    { preferred: 'B' }, { mode: Mode.DIRECT }
  ]) {
    const f = fixture(options); await advance(5000); await f.promise;
    assert.equal(f.result(), false); assert.deepEqual(f.samples, []); blocked(f);
    if (options.preferred || options.mode === Mode.DIRECT) assert.deepEqual(f.writes, []);
  }
  console.log('PASS controller mismatch, delay-only success, rejected choices and DIRECT cannot authorize traffic');
  for (const connectionInfo of [
    { isProxyConnection: true, isCacheHit: true },
    { isProxyConnection: true, isReusedConnection: true },
    { isProxyConnection: false }
  ]) {
    const f = fixture({ realHead: { A: [40, 204] }, connectionInfo,
      delays: { B: [60, -1], C: [60, -1] } });
    await advance(2000); await f.promise;
    assert.equal(f.result(), false);
    assert.deepEqual(f.web, ['A', 'A']);
    assert.deepEqual(f.destroyed, [['A', 40], ['A', 80]]);
    assert.deepEqual(f.samples, []); blocked(f);
  }
  console.log('PASS cached, reused or non-proxy HTTP 204 responses fail both proof endpoints');
  {
    const f = fixture({ crossBearer: true, realHead: { A: [2750, 204] },
      delays: { B: [2000, -1], C: [2000, -1] } });
    await advance(1799); assert.equal(f.result(), undefined); blocked(f);
    await advance(1); await f.promise;
    assert.equal(f.result(), false); assert.equal(f.at(), 1800);
    assert.deepEqual(f.destroyed, [['A', 1800]]);
    await advance(2000); assert.deepEqual(f.samples, []); blocked(f);
  }
  console.log('PASS cross-bearer proof without a reserve closes at 1800 ms');
  {
    const f = fixture({ names: ['A', 'DIRECT', 'REJECT', 'B', 'C', 'D', 'E', 'F', 'G', 'H'],
      backoff: ['A'], web: { B: [900, 450] } });
    await advance(4000); await f.promise;
    assert.equal(f.result(), true);
    assert.ok(f.probes.length <= 3);
    assert.ok([...f.web, ...f.probes.map(row => row[0])].every(n => !['DIRECT', 'REJECT', 'A'].includes(n)));
    blocked(f);
  }
  console.log('PASS no built-in or backed-off routes, with at most three reserves');
  {
    const chain = '落地出口 | fixture | route-a';
    const f = fixture({ mode: Mode.CHAINED, names: ['DIRECT', '前置 | fixture | route-a', chain], remembered: '' });
    await advance(3000); await f.promise;
    assert.equal(f.result(), true); assert.deepEqual(f.web, [chain]); assert.deepEqual(f.probes, []); blocked(f);
  }
  console.log('PASS chained mode can only prove a complete landing route from the active plan');
  {
    const f = fixture({ realHead: { A: [1750, 204] }, delays: { B: [3900, -1], C: [3900, -1] } });
    await advance(1501); assert.equal(f.result(), undefined); blocked(f);
    await advance(249); await f.promise;
    assert.equal(f.result(), true);
    assert.equal(f.at(), 1750);
    assert.deepEqual(f.reads, ['A', 'A']); assert.deepEqual(f.destroyed, [['A', 1750]]);
    assert.deepEqual(f.samples, [['A', 1750]]); assert.deepEqual(f.failures, []);
    await advance(5000); assert.equal(jobs.size, 0); blocked(f);
    console.log('PASS with no spare, a 1750 ms proof survives the 1500 ms soft deadline');
  }
  {
    const f = fixture({ realHead: { A: [6000, 204] }, delays: { B: [550, 44], C: [700, 104] } });
    await advance(1499); assert.deepEqual(f.writes, [['A', 0]]); blocked(f);
    await advance(1); assert.deepEqual(f.writes, [['A', 0], ['B', 1500]]);
    assert.deepEqual(f.destroyed, [['A', 1500]]);
    await advance(260); await f.promise;
    assert.equal(f.result(), true); assert.equal(f.at(), 1760);
    assert.deepEqual(f.destroyed, [['A', 1500], ['B', 1760]]);
    assert.deepEqual(f.failures, [['A', -1]]);
    assert.deepEqual(f.samples, [['B', 260]]);
    await advance(3500); assert.equal(f.m.snapshot.activeNode, 'B');
    assert.equal(f.m.pendingNetworkProbes.size, 0); assert.equal(jobs.size, 0); blocked(f);
    console.log('PASS ready spare keeps the short deadline and only its fresh proof can confirm failover');
  }
  {
    const f = fixture({ realHead: { A: [6000, 204] }, delays: { B: [2350, 85], C: [2250, -1] } });
    await advance(1899); assert.equal(f.result(), undefined); blocked(f);
    await advance(1); await f.promise;
    assert.equal(f.result(), false); assert.equal(f.at(), 1900);
    await advance(3000);
    assert.deepEqual(f.writes, [['A', 0]]);
    assert.deepEqual(f.probes, [['B', 75], ['C', 75]]);
    assert.deepEqual(f.samples, []); blocked(f);
    console.log('PASS a 2350 ms reserve cannot revive an expired proof');
  }
  {
    const f = fixture({ realHead: { A: [6000, 204], B: [300, 503] }, delays: { B: [300, 18], C: [330, -1] } });
    await advance(5000); await f.promise;
    assert.equal(f.result(), false); assert.deepEqual(f.failures, []); assert.deepEqual(f.samples, []);
    assert.equal(f.m.snapshot.activeNode, ''); blocked(f);
    console.log('PASS a failed backup cannot authorize traffic or penalize the primary during a shared outage');
  }
  {
    const f = fixture({ realHead: { A: [6000, 204] }, delays: { B: [4000, -1], C: [4500, -1] } });
    await advance(1900); assert.deepEqual(f.destroyed, [['A', 1900]]);
    await advance(3000); await f.promise;
    assert.equal(f.result(), false); assert.deepEqual(f.failures, []); blocked(f);
    assert.equal(f.m.pendingNetworkProbes.size, 0); assert.equal(jobs.size, 0);
    console.log('PASS no live reserve: the 1900 ms wall limit cannot become an unbounded wait');
  }
  {
    const f = fixture({ realHead: { A: [6000, 204] } });
    await advance(770);
    f.m.networkHandoffEpoch++;
    f.m.cancelNetworkProbes();
    await advance(5000); await f.promise;
    assert.equal(f.result(), false); assert.deepEqual(f.web, ['A']);
    assert.deepEqual(f.destroyed, [['A', 770]]);
    assert.deepEqual(f.failures, []); assert.equal(jobs.size, 0); blocked(f);
    console.log('PASS a second network change revokes both deadline and candidate ownership');
  }
  {
    const f = fixture({ full: true, recoverAtAlternate: true, realHead: { A: [6000, 204] },
      delays: { A: [4000, -1], B: [4000, -1], C: [4500, -1] } });
    await advance(6000); await f.promise;
    assert.equal(f.result(), true);
    assert.deepEqual(f.web, ['A', 'B']);
    assert.deepEqual(f.reads, ['A', 'B', 'B']);
    assert.equal(f.probes.length, 5);
    assert.notEqual(f.endpoints[2], f.endpoints[0]);
    assert.equal(f.at(), 2280);
    blocked(f);
    console.log('PASS an exhausted cohort changes the delay endpoint and still requires a full web proof');
  }
  {
    const f = fixture({ full: true, realHead: { A: [6000, 204] },
      delays: { A: [4000, -1], B: [4000, -1], C: [4500, -1] } });
    await advance(20000); await f.promise;
    assert.equal(f.result(), false); assert.equal(f.probes.length, 5);
    assert.ok(f.at() <= 10000, 'the startup race remains bounded by its shared wall deadline: elapsed=' + f.at());
    assert.deepEqual(f.failures, []);
    blocked(f);
    console.log('PASS full outage spends one shared budget rather than retrying an identical first wave');
  }
  {
    const names = ['A', 'B', 'C', 'D', 'E', 'F', 'G'];
    const f = fixture({ full: true, names, realHead: { A: [6000, 204] },
      delays: Object.fromEntries(names.map(n => [n, n === 'G' ? [200, 77] : [2500, -1]])) });
    await advance(8000); await f.promise;
    assert.equal(f.result(), true); assert.deepEqual(f.web, ['A', 'G']);
    assert.deepEqual(f.probes.map(r => r[0]), ['B', 'C', 'D', 'E', 'F', 'G']);
    assert.ok(f.endpoints.every(e => e === f.endpoints[0]));
    blocked(f);
    console.log('PASS an untried node is measured before failed routes can be retried');
  }
  for (const latency of [399, 401, 1891]) {
    const f = fixture({ realHead: { A: [6000, 204], B: [latency, 204] },
      delays: { B: [1424, 73], C: [5000, -1] } });
    await advance(1499); assert.deepEqual(f.writes, [['A', 0]]); blocked(f);
    await advance(6000); await f.promise;
    const timely = latency < 400;
    assert.equal(f.result(), timely);
    assert.deepEqual(f.writes, [['A', 0], ['B', 1500]]);
    assert.equal(f.at(), timely ? 1899 : 1900);
    assert.deepEqual(f.reads, timely ? ['A', 'B', 'B'] : ['A', 'B']);
    assert.deepEqual(f.web, ['A', 'B']);
    assert.deepEqual(f.samples, timely ? [['B', latency]] : []); blocked(f);
  }
  console.log('PASS a last-millisecond reserve still needs a fresh proof inside the 400 ms remainder');
  {
    const f = fixture({ names: ['A', 'B', 'C', 'D'], realHead: { A: [6000, 204] },
      delays: { B: [1300, 280], C: [1380, 46], D: [5000, -1] } });
    await advance(5000); await f.promise;
    assert.equal(f.result(), true); assert.deepEqual(f.samples, [['C', 260]]);
    assert.deepEqual(f.writes, [['A', 0], ['C', 1500]]); blocked(f);
    console.log('PASS the faster near-simultaneous reserve wins before the short deadline');
  }
  {
    const f = fixture({realHead:{A:[720,204]},nativeDelays:true});
    await advance(300);
    const external=f.m.probeDelay('Z',undefined,3500,false);
    await advance(1);
    assert.deepEqual([...f.delayRequests.keys()].sort(), ['B','C','Z']);
    await advance(419); await f.promise; await advance(0);
    assert.equal(f.result(),true); assert.equal(f.at(),720);
    console.log('MEASURE after primary success outstanding=' + f.m.pendingNetworkProbes.size +
      ' released=' + f.delayReleases.length);
    assert.deepEqual(f.delayReleases, [['B',720],['C',720]]);
    assert.equal(f.m.pendingNetworkProbes.size,1,'only an unrelated probe is left');
    f.delayRequests.get('B')(21); f.delayRequests.get('C')(13); f.delayRequests.get('Z')(77);
    assert.equal(await external,77); await advance(4000);
    assert.deepEqual(f.delayReleases, [['B',720],['C',720],['Z',720]]);
    assert.equal(f.m.pendingNetworkProbes.size,0);assert.equal(jobs.size,0);
    assert.deepEqual(f.samples,[['A',720]]);assert.deepEqual(f.web,['A']);blocked(f);
    console.log('PASS completed handoff releases its own delay readers once without affecting unrelated requests');
  }
  {
    const f=fixture({realHead:{A:[6000,204]},nativeDelays:true});
    await advance(500); f.delayRequests.get('B')(45); await advance(350);
    assert.deepEqual(f.delayReleases,[['B',500],['C',850]]);
    assert.deepEqual(f.destroyed,[],'closing a comparison must not cancel the primary HEAD');
    await advance(1700);await f.promise;
    assert.equal(f.result(),true);assert.deepEqual(f.reads,['A','B','B']);
    assert.deepEqual(f.destroyed,[['A',1500],['B',1760]]);
    assert.deepEqual(f.samples,[['B',260]]);assert.equal(f.m.pendingNetworkProbes.size,0);blocked(f);
    console.log('PASS a closed comparison drains slow delay sockets before proof completion');
  }
  {
    const f = fixture({ full: true, crossBearer: true,
      realHead: { A: [5000, 204], B: [180, 204] },
      delays: { A: [2200, -1], B: [90, 45], C: [140, 70] } });
    await advance(1099); assert.deepEqual(f.writes, [['A', 0]]); blocked(f);
    await advance(1); assert.deepEqual(f.writes, [['A', 0], ['B', 1100]]);
    await advance(180);
    await f.promise;
    assert.equal(f.result(), true);
    assert.equal(f.at(), 1280, 'a fresh reserve can replace a stalled primary after its short window');
    assert.deepEqual(f.samples, [['B', 180]]);
    assert.deepEqual(f.probes.slice(0, 2), [['B', 25], ['C', 25]],
      'reserve probes start early without changing the selected route');
    assert.deepEqual(f.writes.map(row => row[0]), ['A', 'B']);
    assert.equal(f.m.snapshot.activeNode, 'B');
    blocked(f);
    await advance(4000);
    assert.equal(f.m.snapshot.activeNode, 'B', 'late primary completion cannot replace the proven reserve');
    assert.deepEqual(f.writes.map(row => row[0]), ['A', 'B']);
    assert.deepEqual(f.web, ['A', 'B']);
    blocked(f);
    console.log('PASS cross-bearer race verifies a warm winner before the uncancelled remembered probe times out');
  }
  // Four apps may see the same handoff, only one is on screen. Background
  // work must still prove a route even when no reserve has been started.
  {
    const names = ['A', 'B', 'C', 'D', 'E', 'F'];
    const f = fixture({ names, background: true, realHead: { A: [800, 204] } });
    let warmups = 0;
    f.m.schedulePostBootPoolReplenish = f.m.schedulePostBootSilentWarmup = () => { warmups++; };
    await advance(4000); await f.promise;
    console.log('MEASURE hidden 800ms proof: reserves=' + f.probes.length + ', warmups=' + warmups);
    assert.equal(f.result(), true); assert.equal(f.at(), 800);
    assert.deepEqual(f.probes, []); assert.deepEqual(f.schedules, []);
    assert.deepEqual(f.web, ['A']); assert.deepEqual(f.reads, ['A', 'A']);
    assert.equal(warmups, 0); assert.equal(jobs.size, 0); blocked(f);
  }
  {
    const names = ['A', 'B', 'C', 'D', 'E', 'F'];
    const f = fixture({ names, background: true, realHead: { A: [6000, 204] },
      delays: { B: [360, 280], C: [390, 86] } });
    await advance(1499); assert.deepEqual(f.writes, [['A', 0]]); blocked(f);
    await advance(4000); await f.promise;
    assert.equal(f.result(), true); assert.equal(f.at(), 1760);
    assert.deepEqual(f.probes, [['B', 1000], ['C', 1000]]);
    assert.deepEqual(f.web, ['A', 'C']); assert.deepEqual(f.reads, ['A', 'C', 'C']);
    assert.deepEqual(f.samples, [['C', 260]]); assert.equal(jobs.size, 0); blocked(f);
    console.log('PASS slow hidden proof uses two reserves and preserves the original soft deadline');
  }
  {
    const names = ['A', 'B', 'C', 'D', 'E', 'F'];
    const f = fixture({ names, background: true, full: true, realHead: { A: [6000, 204] },
      delays: { B: [4100, -1], C: [4300, -1], D: [60, 49], E: [90, 155], F: [130, 205] } });
    await advance(1899); assert.deepEqual(f.probes, [['B', 1000], ['C', 1000]]);
    await advance(6500); await f.promise;
    assert.deepEqual(f.probes.slice(2), [['D', 1900], ['E', 1900], ['F', 1960]]);
    assert.deepEqual(f.web, ['A', 'D']);
    assert.equal(f.result(), true, 'expanded startup coverage reaches an untried healthy chained candidate');
    assert.equal(f.m.snapshot.verifiedExitReady,false);
    assert.ok(f.at() <= 9000,'retry remains bounded when a saturated candidate cohort expires');
    assert.ok(new Set(f.endpoints).size >= 1); blocked(f);
    console.log('PASS delayed batch retains its original deadline and keeps untested routes eligible');
  }
  {
    const f = fixture({ background: true, realHead: { A: [120, 503], B: [230, 204] } });
    await advance(2000); await f.promise;
    assert.deepEqual(f.web, ['A', 'A', 'B']);
    assert.deepEqual(f.probes, [['B', 240], ['C', 240]]);
    assert.equal(f.result(), true); assert.equal(f.at(), 560); blocked(f);
    console.log('PASS explicit primary failure skips the hidden reserve delay');
  }
  {
    const f = fixture({ background: true, realHead: { A: [1499, 204] } });
    await advance(350); f.m.setAppForeground(true); await advance(3000); await f.promise;
    assert.deepEqual(f.probes, [['B', 350], ['C', 350]]);
    assert.equal(f.result(), true); assert.deepEqual(f.web, ['A']);
    assert.equal(jobs.size, 0); blocked(f);
    console.log('PASS returning to the foreground expedites a pending background comparison once');
  }
  done = true;
})().catch(error => { console.error(error.stack); process.exitCode = 1; });
