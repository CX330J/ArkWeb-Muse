'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { test } = require('node:test');
const ts = require(process.env.ARKWEB_TYPESCRIPT ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.join(__dirname, '../entry/src/main/ets');

// Execute shipped modules with explicit platform boundaries, without global hooks.
function load(relative, imports = {}, globals = {}) {
  const source = fs.readFileSync(path.join(root, relative + '.ets'), 'utf8');
  const result = ts.transpileModule(source, { reportDiagnostics: true, compilerOptions: {
    module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021
  } });
  assert.deepEqual(result.diagnostics.filter(row => row.category === ts.DiagnosticCategory.Error), []);
  const api = {};
  Function('require', 'exports', ...Object.keys(globals), result.outputText)(name => {
    assert.ok(Object.hasOwn(imports, name), 'unexpected import: ' + name);
    return imports[name];
  }, api, ...Object.values(globals));
  return api;
}

function deferred() {
  let resolve;
  const promise = new Promise(yes => { resolve = yes; });
  return { promise, resolve };
}

function portsFixture(plans = {}) {
  const sockets = [], events = [];
  function construct(kind) {
    const plan = (plans[kind] || []).shift() || {};
    events.push(kind + ':create');
    if (plan.createError) throw plan.createError;
    const instance = {
      kind, bound: false, closes: 0, finished: false,
      async bind(address) {
        assert.equal(address.address, '127.0.0.1');
        assert.equal(address.family, 1);
        events.push(kind + ':bind');
        if (plan.bindGate) await plan.bindGate;
        if (plan.bindError) throw plan.bindError;
        this.bound = true;
        this.port = plan.port === undefined ? address.port || 31000 : plan.port;
      },
      async getLocalAddress() {
        assert.equal(this.bound, true);
        if (plan.addressError) throw plan.addressError;
        return { port: this.port };
      },
      async close() {
        this.closes++;
        assert.equal(this.bound, true, 'never close a failed or unbound native socket');
        assert.equal(this.closes, 1, 'one close owner per socket');
        events.push(kind + ':close');
        if (plan.closeGate) await plan.closeGate;
        this.finished = true;
        if (plan.closeError) throw plan.closeError;
      }
    };
    sockets.push(instance);
    return instance;
  }
  const api = load('proxy/core/ProxyListenerPorts', {
    '@kit.NetworkKit': { socket: {
      constructTCPSocketInstance: () => construct('tcp'),
      constructUDPSocketInstance: () => construct('udp')
    } },
    './ProxyConstants': { DEFAULT_MIXED_PORT: 17890, DEFAULT_CONTROLLER_PORT: 19090 },
    './ProxySettings': { KEY_MIXED_PORT: 'mixed', KEY_CONTROLLER_PORT: 'control' }
  });
  return { ...api, sockets, events };
}
const pair = { mixedPort: 17890, controllerPort: 19090 };

test('listener sockets have one close owner and await bind/close completion', async () => {
  const bind = deferred(), close = deferred();
  const fixture = portsFixture({ udp: [{ bindGate: bind.promise, closeGate: close.promise }] });
  let settled = false;
  const pending = fixture.checkListenerPair(pair, false).then(value => { settled = true; return value; });
  await new Promise(setImmediate);
  assert.ok(fixture.sockets.every(row => row.closes === 0));
  bind.resolve();
  await new Promise(setImmediate);
  assert.equal(settled, false);
  assert.equal(fixture.sockets.length, 2, 'controller probe waits for mixed probe cleanup');
  assert.equal(fixture.sockets[0].closes, 0, 'UDP cleanup completes before TCP cleanup');
  close.resolve();
  assert.deepEqual(await pending, pair);
  assert.ok(fixture.sockets.every(row => row.closes === 1 && row.finished));
});

test('failed binds and constructors never close invalid fds; other owners still release', async () => {
  for (const kind of ['tcp', 'udp']) {
    for (const failure of ['createError', 'bindError', 'addressError']) {
      const fixture = portsFixture({ [kind]: [{ [failure]: { code: 201 } }] });
      await assert.rejects(fixture.checkListenerPair(pair, false));
      for (const instance of fixture.sockets) {
        assert.equal(instance.closes, instance.bound ? 1 : 0, kind + ' ' + failure);
      }
    }
  }
});

test('occupied retries release bound sockets once before allocating the next attempt', async () => {
  const close = deferred();
  const fixture = portsFixture({ tcp: [{ closeGate: close.promise }],
    udp: [{ bindError: { code: 2301098 } }] });
  const pending = fixture.checkListenerPair(pair, true);
  await new Promise(setImmediate);
  assert.equal(fixture.sockets.length, 2);
  assert.equal(fixture.sockets[1].closes, 0);
  close.resolve();
  assert.deepEqual(await pending, { mixedPort: 31000, controllerPort: pair.controllerPort });
  for (const instance of fixture.sockets) assert.equal(instance.closes, instance.bound ? 1 : 0);
  const exhausted = portsFixture({ tcp: Array.from({ length: 6 }, () => ({ bindError: { code: 2303198 } })) });
  await assert.rejects(exhausted.checkListenerPair(pair, true));
  assert.equal(exhausted.sockets.length, 6);
  assert.ok(exhausted.sockets.every(row => row.closes === 0));
});

test('close rejection, address mismatch and overlapping probes preserve socket ownership', async () => {
  const fixture = portsFixture({ udp: [{ closeError: Error('close failed') }] });
  await Promise.all([fixture.checkListenerPair(pair, false), fixture.checkListenerPair(pair, false)]);
  assert.ok(fixture.sockets.every(row => row.closes === 1));
  for (const plans of [{ tcp: [{ port: pair.controllerPort }] },
    { tcp: [{ port: 0 }] }, { udp: [{ port: 19091 }] }]) {
    const mismatch = portsFixture(plans);
    await assert.rejects(mismatch.checkListenerPair(pair, false));
    assert.ok(mismatch.sockets.every(row => row.closes === 1));
  }
});

const composer = load('proxy/chain/FallbackComposer', {
  '../core/ProxyConstants': { DEFAULT_CANDIDATE_POOL_SIZE: 12, DEFAULT_MAX_SLOTS_PER_HOST: 4 }
});
function row(isNear, i, overrides = {}) {
  return { name: (isNear ? 'near-' : 'far-') + i, server: (isNear ? 'near-' : 'far-') + i,
    port: 443, country: isNear ? 'HK' : 'US', isNear, isTrojan: true,
    healthScore: 20, degraded: false, airport: i % 2 ? 'a' : 'b', ...overrides };
}
const near = Array.from({ length: 80 }, (_, i) => row(true, i));
const far = Array.from({ length: 80 }, (_, i) => row(false, i));

test('fallback pools reserve far diversity for every size 6..60', () => {
  for (let size = 6; size <= 60; size++) {
    const rows = [...near, ...far], original = JSON.stringify(rows);
    const selected = composer.composeFallbackOrder(rows, size, 4, near[0].name);
    const expectedFar = size >= 10 ? Math.max(2, Math.floor(size * 0.2)) : 1;
    assert.equal(selected.length, size);
    assert.equal(selected.filter(row => !row.isNear).length, expectedFar, 'size ' + size);
    assert.ok(selected.slice(0, size - expectedFar).every(row => row.isNear));
    assert.equal(selected[0].name, near[0].name);
    assert.deepEqual(composer.composeFallbackOrder(rows.slice().reverse(), size, 4, near[0].name), selected);
    assert.equal(JSON.stringify(rows), original);
  }
});

test('fallback scarcity and host caps backfill live near seats before dead rows', () => {
  for (const size of [10, 12, 20, 30, 60]) {
    for (const spares of [[], far.slice(0, 1), far.slice(0, 2),
      far.map(row => ({ ...row, server: 'shared-far' }))]) {
      const selected = composer.composeFallbackOrder([...near, ...spares,
        row(true, 999, { healthScore: composer.POOL_SCORE_DEAD })], size, 4);
      assert.equal(selected.length, size);
      assert.ok(selected.every(row => row.healthScore !== composer.POOL_SCORE_DEAD));
      const firstFar = selected.findIndex(row => !row.isNear);
      if (firstFar >= 0) assert.ok(selected.slice(firstFar).every(row => !row.isNear));
      assert.equal(selected.filter(row => !row.isNear).length,
        spares.length > 2 ? 1 : spares.length);
    }
    assert.ok(composer.composeFallbackOrder(near, size).every(row => row.isNear));
    assert.ok(composer.composeFallbackOrder(far, size).every(row => !row.isNear));
    const farChampion = composer.composeFallbackOrder([...near, ...far], size, 4, far[0].name);
    assert.ok(farChampion[0].isNear, 'far champion cannot displace healthy near lead');
  }
});

const LandingProtocol = { HTTP: 'http', SOCKS5: 'socks5', VLESS: 'vless', TROJAN: 'trojan' };
const validator = load('proxy/chain/ChainValidator', { '../../contracts/ProxyContracts': { LandingProtocol } });
function chainPair(transitName, chainName, transitTarget = '', landingTarget = transitName) {
  return { transitName, chainName,
    transitYamlLines: ['- name: ' + JSON.stringify(transitName), '  type: trojan',
      ...(transitTarget ? ['  dialer-proxy: ' + JSON.stringify(transitTarget)] : [])],
    landingYamlLines: ['- name: ' + JSON.stringify(chainName),
      '  dialer-proxy: ' + JSON.stringify(landingTarget)] };
}
function validate(pairs) {
  return validator.validateChainPool({ pairs, landingProtocol: LandingProtocol.HTTP,
    landingServer: 'fixture.invalid', landingPort: 443, strictProtocolGate: true,
    emittedProxyNames: pairs.flatMap(pair => [pair.transitName, pair.chainName]) });
}

test('validator rejects self, two-hop, long and disconnected dialer cycles', () => {
  const cases = [
    [chainPair('a', 'landing', 'a')],
    [chainPair('a', 'b', 'b')],
    [chainPair('a', 'la', 'b'), chainPair('b', 'lb', 'c'), chainPair('c', 'lc', 'a')],
    [chainPair('prefix', 'lp', 'a'), chainPair('a', 'la', 'b'), chainPair('b', 'lb', 'a'),
      chainPair('x', 'lx', 'y'), chainPair('y', 'ly', 'x')],
    [chainPair('quoted-"a', 'la', 'back\\b'), chainPair('back\\b', 'lb', 'quoted-"a')]
  ];
  const expected = [['a'], ['a', 'b'], ['a', 'b', 'c'], ['a', 'b', 'x', 'y'], ['quoted-"a', 'back\\b']];
  cases.forEach((pairs, i) => {
    const cycles = validate(pairs).filter(issue => issue.code === validator.ISSUE_DIALER_PROXY_CYCLE);
    assert.deepEqual(cycles.map(issue => issue.subject).sort(), expected[i].sort());
    assert.ok(cycles.every(issue => issue.severity === 'error'));
  });
});

test('validator retains depth/dangling checks and handles long acyclic graphs without recursion', () => {
  assert.deepEqual(validate([chainPair('a', 'la'), chainPair('b', 'lb')]), []);
  const missing = validate([chainPair('a', 'la', '', 'missing')]);
  assert.ok(missing.some(issue => issue.code === validator.ISSUE_DANGLING_DIALER_PROXY));
  const pairs = Array.from({ length: 10000 }, (_, i) =>
    chainPair('t' + i, 'l' + i, i < 9999 ? 't' + (i + 1) : ''));
  const issues = validate(pairs);
  assert.equal(issues.filter(issue => issue.code === validator.ISSUE_DIALER_PROXY_CYCLE).length, 0);
  assert.equal(issues.filter(issue => issue.code === validator.ISSUE_DEPTH_3).length, 9999);
  pairs[9999] = chainPair('t9999', 'l9999', 't5000');
  assert.equal(validate(pairs).filter(issue => issue.code === validator.ISSUE_DIALER_PROXY_CYCLE).length, 5000);
});

function diagnosticsFixture() {
  const files = new Map();
  const fileIo = {
    OpenMode: { CREATE: 1, READ_WRITE: 2, TRUNC: 4 },
    async open(file) { return { fd: file }; },
    async write(fd, data) { files.set(fd, data); return Buffer.byteLength(data); },
    async close() {}, async fsync() {},
    async readText(file) { if (!files.has(file)) throw Error('ENOENT'); return files.get(file); },
    async unlink(file) { files.delete(file); },
    async rename(from, to) { files.set(to, files.get(from)); files.delete(from); }
  };
  // No real timers or disk IO; flush still executes the real persistence queue.
  return { files, ...load('proxy/core/ProxyDiagnostics', { '@kit.CoreFileKit': { fileIo } },
    { setTimeout: () => 1, clearTimeout() {} }) };
}

test('diagnostic stages accept only anonymous policy tags with conservative aliases', () => {
  const { classifyDiagStage } = diagnosticsFixture();
  for (const stage of ['DNS', 'TRANSIT_DIAL', 'LANDING_CONNECT', 'TARGET_TLS',
    'BUDGET_EXHAUSTED', 'CANCELED', 'OFFLINE']) {
    assert.equal(classifyDiagStage(stage), stage);
    assert.equal(classifyDiagStage(' ' + stage.toLowerCase() + ' '), stage);
  }
  assert.equal(classifyDiagStage('FRONT_FAIL'), 'TRANSIT_DIAL');
  assert.equal(classifyDiagStage('EXIT_OR_TRANSIT_FAIL'), 'LANDING_CONNECT');
  assert.equal(classifyDiagStage('cancelled'), 'CANCELED');
  for (const raw of ['', 'unknown', 'timeout', 'TLS', 'TRANSIENT', 'OK', 'my-node',
    'DNS https://user:credential@fixture.invalid', 'TARGET_TLS password=fixture-value',
    'OFFLINE\nprivate-node', '203.0.113.7', 'TRANSIT_DIAL:my-node']) {
    assert.equal(classifyDiagStage(raw), undefined, 'never infer from private or ambiguous text');
  }
});

test('diagnostic stages survive record/list/export/persist/hydrate without leaking raw hints', async () => {
  const fixture = diagnosticsFixture();
  const { ProxyDiagnostics: store, files, PROXY_DIAG_FILENAME: filename } = fixture;
  await store.configure('/fixture');
  const stages = ['DNS', 'TRANSIT_DIAL', 'LANDING_CONNECT', 'TARGET_TLS',
    'BUDGET_EXHAUSTED', 'CANCELED', 'OFFLINE'];
  for (const stage of stages) {
    store.record('control_fail', false, -1, 10, 'https://user:credential@fixture.invalid', stage);
  }
  store.record('control_fail', false, -1, 0, '', 'private-node');
  store.record('control_fail', false, -1, 0, '', 'TARGET_TLS password=fixture-value');
  store.record('control_fail', false, -1, 0, 'offline');
  assert.equal(store.list()[0].stage, 'OFFLINE', 'legacy policy-tag callers are classified');
  assert.equal(store.list()[1].stage, undefined);
  assert.equal(store.list()[2].stage, undefined);
  const exported = store.exportText();
  for (const stage of stages) assert.ok(exported.includes('stage=' + stage));
  assert.doesNotMatch(exported, /fixture\.invalid|credential|private-node|password/);
  const snapshot = store.list();
  await store.flush();
  const disk = files.get('/fixture' + filename);
  assert.doesNotMatch(disk, /fixture\.invalid|credential|private-node|password/);
  assert.deepEqual(JSON.parse(disk.split('\n')[0]).stage, 'DNS');
  await store.configure('');
  await store.configure('/fixture');
  assert.deepEqual(store.list(), snapshot);
  const legacy = JSON.stringify({ ts: 1, event: 'control_fail', ok: false, detail: 'offline' });
  const tampered = JSON.stringify({ ts: 2, event: 'control_fail', ok: false, detail: '',
    stage: 'DNS https://credential@fixture.invalid' });
  const nonString = JSON.stringify({ ts: 3, event: 'control_fail', ok: false, stage: { raw: 'private' } });
  files.set('/legacy' + filename, [legacy, tampered, nonString].join('\n'));
  await store.configure('/legacy');
  assert.deepEqual(store.list().map(row => row.stage), [undefined, undefined, 'OFFLINE']);
  store.record('control_fail', false);
  await store.flush();
  assert.doesNotMatch(files.get('/legacy' + filename), /credential|fixture\.invalid|private/);
});
