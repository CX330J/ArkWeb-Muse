// Selection writes and readbacks consume the handoff proof's absolute budget.
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');

const source = path.join(__dirname, 'test-network-handoff.cjs');
const harness = new Module(source, module);
harness.filename = source;
harness.paths = Module._nodeModulePaths(__dirname);
harness._compile(fs.readFileSync(source, 'utf8').split('(async () => {')[0] +
  '\nmodule.exports = { ProxyManagerImpl, ProxyRuntimeState, ProxyMode, WebEgressGate, log };', source);
const { ProxyManagerImpl, ProxyRuntimeState: State, ProxyMode: Mode, WebEgressGate: gate, log } = harness.exports;
const { http } = require('@kit.NetworkKit');
const root = path.resolve(__dirname, '../entry/src/main/ets');
const { HandoffProofDeadline } = require(path.join(root, 'proxy/core/HandoffProofDeadline.ets'));
const { PRIMARY_PROBE_URL, FALLBACK_PROBE_URL, WEB_ROUTE_PROOF_URL } =
  require(path.join(root, 'proxy/core/ProxyConstants.ets'));
http.RequestMethod = { GET: 'GET', PUT: 'PUT', HEAD: 'HEAD' };
http.HttpDataType = { STRING: 0 };
assert.equal(PRIMARY_PROBE_URL, 'https://1.1.1.1/cdn-cgi/trace',
  'primary probe must use the literal Cloudflare IP endpoint');
assert.equal(WEB_ROUTE_PROOF_URL, PRIMARY_PROBE_URL,
  'route proof must reuse the primary probe endpoint');

let now = 1000;
let timerId = 0;
const timers = new Map();
Date.now = () => now;
global.setTimeout = (callback, delay) => {
  const id = ++timerId;
  timers.set(id, { callback, at: now + Math.max(0, delay) });
  return id;
};
global.clearTimeout = id => timers.delete(id);

async function flush() {
  for (let i = 0; i < 10; i++) await Promise.resolve();
  await new Promise(resolve => setImmediate(resolve));
}

async function advance(ms) {
  const end = now + ms;
  for (let i = 0; i < 300; i++) {
    await flush();
    const next = [...timers].filter(([, item]) => item.at <= end)
      .sort((left, right) => left[1].at - right[1].at)[0];
    if (!next) {
      now = end;
      await flush();
      return;
    }
    timers.delete(next[0]);
    now = next[1].at;
    next[1].callback();
  }
  throw Error('unbounded handoff deadline timer chain');
}

function fixture(options = {}) {
  timers.clear();
  const manager = new ProxyManagerImpl(log);
  manager.state = manager.snapshot.state = State.RUNNING;
  manager.mode = Mode.STANDARD;
  manager.lifecycleGeneration = 7;
  manager.networkHandoffEpoch = 3;
  manager.routeCurrent = () => true;
  manager.publish = () => {};
  manager.snapshot.activeGroup = 'G';
  manager.snapshot.activeNode = options.oldNode || 'Old';
  manager.snapshot.mixedPort = 7891;
  manager.snapshot.controllerPort = 9091;
  manager.snapshot.verifiedExitReady = options.approved === true;
  manager.secret = 'local-only';
  const requests = [];
  let active = options.oldNode || 'Old';
  let getCount = 0;
  http.createHttp = () => {
    const record = { destroys: 0 };
    return {
      request(url, requestOptions) {
        record.url = url;
        record.options = requestOptions;
        record.method = requestOptions.method;
        requests.push(record);
        const kind = record.method === 'PUT' ? 'put' : record.method === 'HEAD' ? 'head' : 'get';
        if (kind === 'put') {
          active = JSON.parse(requestOptions.extraData).name;
        }
        if (kind === 'get') getCount++;
        const shouldStall = options.stall === kind &&
          (options.stallGetNumber === undefined || options.stallGetNumber === getCount);
        if (options.expireBeforeWait) now += 2;
        return new Promise((resolve, reject) => {
          record.resolve = resolve;
          record.reject = reject;
          if (!shouldStall) {
            setTimeout(() => resolve({
              responseCode: kind === 'head' ? (options.headCode || 204) : 200,
              result: kind === 'get' ? JSON.stringify({ now: active }) : '{}',
              connectionExtraInfo: kind === 'head' ? {
                isReusedConnection: options.reused === true,
                isProxyConnection: options.unproxied !== true,
                isCacheHit: options.cached === true
              } : undefined
            }), options.responseDelay || 5);
          }
        });
      },
      destroy() {
        record.destroys++;
        if (options.rejectOnDestroy && record.reject) {
          record.reject(new Error('request destroyed'));
        }
      }
    };
  };
  return { manager, requests };
}

function deadline(ms) {
  return new HandoffProofDeadline(now, ms, ms);
}

let complete = false;
process.on('beforeExit', () => {
  if (!complete && !process.exitCode) throw Error('unsettled handoff deadline test');
});

(async () => {
  {
    const { manager, requests } = fixture({ stall: 'put' });
    const limit = deadline(300);
    const pending = manager.writeRoute('G', 'New', 7, 3, 1, 500, limit);
    await flush();
    assert.equal(requests.length, 1);
    assert.equal(requests[0].method, 'PUT');
    assert.ok(requests[0].options.readTimeout <= 300);
    assert.ok(requests[0].options.connectTimeout <= 300);
    await advance(299);
    let settled = false;
    pending.then(() => { settled = true; });
    await flush();
    assert.equal(settled, false);
    await advance(1);
    assert.equal(await pending, -1);
    assert.equal(limit.expired, true);
    assert.deepEqual(requests.map(item => item.destroys), [1]);
    requests[0].resolve({ responseCode: 200, result: '{}' });
    await flush();
    assert.deepEqual(requests.map(item => item.destroys), [1]);
    assert.equal(requests.length, 1, 'a late PUT cannot start a stale readback');
    console.log('PASS a stalled selection PUT is destroyed at the absolute budget and late success is ignored');
  }
  {
    const { manager, requests } = fixture({ expireBeforeWait: true, rejectOnDestroy: true });
    const limit = deadline(1);
    const unhandled = [];
    const onUnhandled = error => unhandled.push(error);
    process.on('unhandledRejection', onUnhandled);
    try {
      const result = await manager.control('/configs', http.RequestMethod.GET, '',
        false, undefined, undefined, limit);
      await flush();
      assert.equal(result.ok, false);
      assert.deepEqual(requests.map(item => item.destroys), [1]);
      assert.equal(unhandled.length, 0,
        'a destroy-triggered late rejection is consumed after the deadline early return');
    } finally {
      process.removeListener('unhandledRejection', onUnhandled);
      limit.finish();
    }
    console.log('PASS an already-expired controller request consumes destroy-triggered rejection');
  }
  {
    const { manager, requests } = fixture({ stall: 'get' });
    const limit = deadline(300);
    const pending = manager.writeRoute('G', 'New', 7, 3, 1, 500, limit);
    await advance(5);
    await flush();
    assert.deepEqual(requests.map(item => item.method), ['PUT', 'GET']);
    await advance(295);
    assert.equal(await pending, -1);
    assert.equal(limit.expired, true);
    assert.deepEqual(requests.map(item => item.destroys), [1, 1]);
    requests[1].resolve({ responseCode: 200, result: '{"now":"New"}' });
    await flush();
    assert.equal(requests.length, 2, 'a late group readback cannot start the HEAD proof');
    console.log('PASS a stalled selection readback stays ordered, deadline-bounded, and cannot revive the route');
  }
  {
    const { manager, requests } = fixture({ stall: 'head', approved: true });
    const limit = deadline(300);
    const pending = manager.selectVerifiedRoute('G', 'New', 7, 3, 1, 500, limit);
    await advance(10);
    assert.deepEqual(requests.map(item => item.method), ['PUT', 'GET', 'HEAD']);
    await advance(290);
    assert.equal(await pending, -1);
    assert.equal(limit.expired, true);
    assert.deepEqual(requests.map(item => item.method), ['PUT', 'GET', 'HEAD'],
      'rollback must not issue an unbounded PUT after the proof budget expires');
    assert.deepEqual(requests.map(item => item.destroys), [1, 1, 1]);
    console.log('PASS an expired route proof cannot launch an unbounded rollback request');
  }
  {
    const { manager, requests } = fixture();
    const limit = deadline(300);
    const pending = manager.writeRoute('G', 'New', 7, 3, 1, 500, limit);
    await advance(20);
    assert.ok(await pending > 0);
    assert.deepEqual(requests.map(item => item.method), ['PUT', 'GET', 'HEAD', 'GET']);
    assert.deepEqual(requests.map(item => item.destroys), [1, 1, 1, 1]);
    assert.equal(limit.expired, false);
    assert.equal(timers.size, 0, 'completed ordered proof releases all deadline timers');
    limit.finish();
    console.log('PASS successful write, both readbacks, and HEAD proof share one deadline without premature closure');
  }
  for (const code of [200, 204, 301, 302, 403, 404]) {
    const { manager, requests } = fixture({ headCode: code });
    const proof = manager.probeWebRoute();
    await advance(20);
    assert.ok(await proof > 0, '2xx-4xx (non-auth/throttle) response ' + code + ' is valid exit proof');
    assert.equal(requests[0].url, WEB_ROUTE_PROOF_URL);
    assert.equal(requests[0].url, PRIMARY_PROBE_URL,
      'the route proof reuses the lightweight Google endpoint');
    assert.notEqual(requests[0].url, FALLBACK_PROBE_URL);
    assert.equal(requests[0].method, 'HEAD');
    assert.equal(requests[0].options.usingCache, false);
    assert.equal(requests[0].options.reuseConnections, false);
    assert.equal(requests[0].options.usingProxy.host, '127.0.0.1');
  }
  for (const options of [{ reused: true }, { unproxied: true }, { cached: true }]) {
    const { manager } = fixture(options);
    const proof = manager.probeWebRoute();
    await advance(20);
    assert.equal(await proof, -1, 'a successful response must prove a fresh connection through the current proxy');
  }
  console.log('PASS route proof disables pooling and rejects reused, unproxied or cached 2xx responses');
  for (const code of [407, 408, 429, 500]) {
    const { manager } = fixture({ headCode: code });
    const proof = manager.probeWebRoute();
    await advance(20);
    assert.equal(await proof, -1, 'auth/throttle/error response ' + code + ' cannot prove exit');
  }
  console.log('PASS exit proof accepts 2xx-4xx except 407/408/429 and rejects those and 5xx');
  complete = true;
})().catch(error => {
  console.error(error.stack);
  process.exitCode = 1;
});
