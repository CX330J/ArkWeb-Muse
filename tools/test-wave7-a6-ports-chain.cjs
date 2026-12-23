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
