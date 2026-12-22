'use strict';
/* P1-1: the account-switch IndexedDB / CacheStorage purge fails CLOSED.
 * Runs the shipped SessionIsolator against an in-memory WebSandboxOps mock and
 * executes the real injected purge / probe / poll scripts inside a fake page
 * (node:vm). No device, network, cookie jar or account data is involved.
 * Usage: node tools/test-account-switch-fail-closed.cjs [path/to/typescript.js]
 */
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const Module = require('node:module');
const ts = require(process.argv[2] ||
  path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio', 'tools/ohpm/node_modules/typescript/lib/typescript.js'));

require.extensions['.ets'] = (module, filename) => {
  const out = ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText;
  module._compile(out, filename);
};
const webStorageCalls = [];
let getOriginsImpl = async () => [];
const webviewMock = {
  WebStorage: {
    getOrigins: () => getOriginsImpl(),
    deleteOrigin: origin => { webStorageCalls.push(origin); }
  }
};
const originalLoad = Module._load;
Module._load = function (name, parent, isMain) {
  if (name === '@kit.ArkWeb') return { webview: webviewMock };
  if (name === '@kit.BasicServicesKit') return {};
  return originalLoad.call(this, name, parent, isMain);
};
const root = path.resolve(__dirname, '../entry/src/main/ets');
const iso = require(path.join(root, 'profiles/SessionIsolator.ets'));
const { SessionIsolator, ArkWebSandboxOps, isPurgeOriginCovered, isNetworkStorageOrigin,
  buildOriginGuardedPurgeScript, PURGE_POLL_TIMEOUT_MS, PURGE_SCRIPT_TIMEOUT_MS,
  ORIGIN_STORAGE_LIST_TIMEOUT_MS, PURGE_JS_WATCHDOG_MS } = iso;

const logs = [];
const logger = {
  debug() {}, info(tag, msg) { logs.push(msg); }, warn(tag, msg) { logs.push(msg); },
  error(tag, msg) { logs.push(msg); }, errorObject() {}
};
const repo = { loadVault: async () => null, saveVault: async () => {} };

const DESTRUCTIVE = ['clearAll', 'clearSession', 'deleteAll', 'deleteAuth', 'save', 'deleteOrigin'];
function mockOps(options = {}) {
  const events = [];
  return {
    events,
    destructive: () => events.filter(e => DESTRUCTIVE.includes(e.split(':')[0])),
    fetchAllCookies: async () => [],
    configCookieSync() { events.push('config'); },
    saveCookieSync() { events.push('save'); },
    clearAllCookiesSync() { events.push('clearAll'); },
    clearSessionCookieSync() { events.push('clearSession'); },
    deleteAllStorageData() { events.push('deleteAll'); },
    deleteHttpAuthCredentials() { events.push('deleteAuth'); },
    existCookie() { return options.residual === true; },
    listStorageOrigins() {
      events.push('list');
      if (options.list) return options.list();
      return Promise.resolve(options.origins || ['https://muse.ai', 'https://auth.muse.ai',
        'resource://rawfile', 'https://cdn.example']);
    },
    deleteStorageOrigin(origin) {
      if (options.deleteThrows === origin) throw new Error('17100011');
      events.push('deleteOrigin:' + origin);
    }
  };
}

/** A fake renderer document. `settle: false` keeps every IndexedDB delete
 * pending forever (no onsuccess/onerror/onblocked) to model a hung store. */
function page(origin, { settle = true, dbs = ['chat-cache', 'app-state'], caches = ['v1'] } = {}) {
  const state = { origin, deletedDbs: [], deletedCaches: [], scripts: [], cleared: 0 };
  const sandbox = {
    setTimeout, clearTimeout, Promise, JSON, String,
    location: { get origin() { return state.origin; } },
    localStorage: { clear() { state.cleared++; } },
    sessionStorage: { clear() { state.cleared++; } },
    caches: {
      keys: () => Promise.resolve(caches.slice()),
      delete: key => { state.deletedCaches.push(key); return Promise.resolve(true); }
    },
    indexedDB: {
      databases: () => Promise.resolve(dbs.map(name => ({ name }))),
      deleteDatabase(name) {
        state.deletedDbs.push(name);
        const req = {};
        if (settle) Promise.resolve().then(() => req.onsuccess && req.onsuccess());
        return req;
      }
    }
  };
  sandbox.window = sandbox;
  const ctx = vm.createContext(sandbox);
  state.runJs = async script => {
    state.scripts.push(script);
    const value = vm.runInContext(script, ctx);
    // ArkWeb runJavaScript hands strings back JSON-quoted.
    return typeof value === 'string' ? JSON.stringify(value) : '{}';
  };
  return state;
}

let count = 0;
async function test(name, body) {
  logs.length = 0;
  webStorageCalls.length = 0;
  await body();
  count++;
  console.log('PASS ' + name);
}
const clearCache = () => true;

(async () => {
  await test('origin coverage credits only exact Muse HTTPS origins', () => {
    for (const ok of ['https://muse.ai', 'https://app.muse.ai', 'https://auth.muse.ai']) {
      assert.equal(isPurgeOriginCovered(ok), true, ok);
    }
    for (const bad of ['', 'null', 'about:blank', 'https://muse.ai/', 'https://MUSE.ai',
      'https://muse.ai:443', 'http://muse.ai', 'https://muse.ai.evil.example', 'https://evil.example',
      'resource://rawfile', 'file://', '"https://muse.ai"', undefined, null]) {
      assert.equal(isPurgeOriginCovered(bad), false, String(bad));
    }
    assert.equal(isNetworkStorageOrigin('https://cdn.example'), true);
    assert.equal(isNetworkStorageOrigin('resource://rawfile'), false);
    assert.ok(PURGE_JS_WATCHDOG_MS > PURGE_POLL_TIMEOUT_MS,
      'a watchdog-forced done can never arrive before the native poll fails closed');
  });

  await test('a confirmed Muse page purge plus the native origin sweep certifies the wipe', async () => {
    const p = page('https://muse.ai');
    const ops = mockOps();
    const clean = await new SessionIsolator(repo, logger, ops).sanitizeWebSandbox(clearCache, p.runJs);
    assert.equal(clean, true);
    assert.deepEqual(p.deletedDbs.sort(), ['app-state', 'chat-cache']);
    assert.deepEqual(p.deletedCaches, ['v1']);
    assert.equal(p.cleared, 2);
    assert.deepEqual(ops.events, ['list', 'deleteOrigin:https://muse.ai', 'deleteOrigin:https://auth.muse.ai',
      'deleteOrigin:https://cdn.example', 'clearAll', 'clearSession', 'deleteAll', 'deleteAuth', 'save'],
      'page purge, then per-origin backstop, then the cookie/WebStorage wipe; local resource origins skipped');
    assert.ok(p.scripts[1].includes('window.location.origin!=="https://muse.ai"'),
      'the purge re-checks the origin in the same task that starts it');
  });

  for (const [label, origin] of [['about:blank', 'null'], ['a torn-down renderer', ''],
    ['the local error page', 'resource://rawfile'], ['a third-party sign-in page', 'https://accounts.example']]) {
    await test('purge on ' + label + ' aborts before any destructive call', async () => {
      const p = page(origin);
      const ops = mockOps();
      const clean = await new SessionIsolator(repo, logger, ops).sanitizeWebSandbox(clearCache, p.runJs);
      assert.equal(clean, false);
      assert.deepEqual(ops.events, [], 'no native list/delete/cookie call: the outgoing jar stays intact');
      assert.deepEqual(p.deletedDbs, [], 'no purge credited or executed on the wrong partition');
      assert.equal(p.scripts.length, 1, 'only the read-only origin probe ran');
    });
  }

  await test('an unmounted WebView (runJs resolves empty) refuses the switch', async () => {
    const ops = mockOps();
    let calls = 0;
    const clean = await new SessionIsolator(repo, logger, ops).sanitizeWebSandbox(clearCache,
      async () => { calls++; return ''; });
    assert.equal(clean, false);
    assert.equal(calls, 1);
    assert.deepEqual(ops.destructive(), []);
  });

  await test('a throwing or rejecting runJs fails closed', async () => {
    for (const runJs of [() => { throw new Error('controller detached'); },
      () => Promise.reject(new Error('renderer gone'))]) {
      const ops = mockOps();
      assert.equal(await new SessionIsolator(repo, logger, ops).sanitizeWebSandbox(clearCache, runJs), false);
      assert.deepEqual(ops.destructive(), []);
    }
  });

  await test('a navigation between the probe and the purge is rejected in-page', async () => {
    const p = page('https://muse.ai');
    const run = p.runJs;
    let n = 0;
    p.runJs = script => { if (++n === 2) p.origin = 'https://evil.example'; return run(script); };
    const ops = mockOps();
    assert.equal(await new SessionIsolator(repo, logger, ops).sanitizeWebSandbox(clearCache, p.runJs), false);
    assert.deepEqual(p.deletedDbs, [], 'the guarded script returned wrong-origin before purging');
    assert.deepEqual(ops.destructive(), []);
  });

  await test('a hostile origin string cannot break out of the guard literal', () => {
    const script = buildOriginGuardedPurgeScript('x"+(globalThis.pwned=1)+"', 'tok');
    const sandbox = { location: { origin: 'https://muse.ai' } };
    sandbox.window = sandbox;
    assert.equal(vm.runInNewContext(script, sandbox), 'wrong-origin');
    assert.equal(sandbox.pwned, undefined);
  });

  await test('a purge that never confirms completion times out and fails closed', async () => {
    const p = page('https://muse.ai', { settle: false });
    const ops = mockOps();
    const startedAt = Date.now();
    const clean = await new SessionIsolator(repo, logger, ops).sanitizeWebSandbox(clearCache, p.runJs);
    const elapsed = Date.now() - startedAt;
    assert.equal(clean, false);
    assert.ok(elapsed >= PURGE_POLL_TIMEOUT_MS - 50 && elapsed < PURGE_POLL_TIMEOUT_MS + 1500, String(elapsed));
    assert.deepEqual(ops.destructive(), []);
    assert.ok(logs.some(line => line.includes('completion timed out; aborting')));
  });

  await test('a hung renderer IPC is bounded and fails closed', async () => {
    const ops = mockOps();
    const startedAt = Date.now();
    const clean = await new SessionIsolator(repo, logger, ops).sanitizeWebSandbox(clearCache,
      () => new Promise(() => {}));
    assert.equal(clean, false);
    assert.ok(Date.now() - startedAt < PURGE_SCRIPT_TIMEOUT_MS + 1000);
    assert.deepEqual(ops.destructive(), []);
  });

  await test('a hung completion poll is bounded by the purge deadline', async () => {
    const p = page('https://muse.ai');
    const run = p.runJs;
    p.runJs = script => script.includes('__musePurge_') && !script.includes('indexedDB') ?
      new Promise(() => {}) : run(script);
    const ops = mockOps();
    const startedAt = Date.now();
    assert.equal(await new SessionIsolator(repo, logger, ops).sanitizeWebSandbox(clearCache, p.runJs), false);
    assert.ok(Date.now() - startedAt < PURGE_POLL_TIMEOUT_MS + 1000);
    assert.deepEqual(ops.destructive(), []);
  });

  await test('the native origin sweep fails closed on list failure, hang or delete error', async () => {
    const cases = [
      [{ list: () => Promise.reject(new Error('17100001')) }, []],
      [{ list: () => Promise.resolve(null) }, []],
      [{ deleteThrows: 'https://auth.muse.ai' }, ['deleteOrigin:https://muse.ai']]
    ];
    for (const [options, expected] of cases) {
      const ops = mockOps(options);
      assert.equal(await new SessionIsolator(repo, logger, ops).sanitizeWebSandbox(clearCache,
        page('https://muse.ai').runJs), false);
      assert.deepEqual(ops.destructive(), expected, 'cookies and WebStorage are never cleared');
    }
    const hung = mockOps({ list: () => new Promise(() => {}) });
    const startedAt = Date.now();
    assert.equal(await new SessionIsolator(repo, logger, hung).sanitizeWebSandbox(clearCache,
      page('https://muse.ai').runJs), false);
    assert.ok(Date.now() - startedAt < ORIGIN_STORAGE_LIST_TIMEOUT_MS + 1000);
    assert.deepEqual(hung.destructive(), []);
  });

  await test('residual cookies and a failed cache wipe still fail closed after a good purge', async () => {
    assert.equal(await new SessionIsolator(repo, logger, mockOps({ residual: true }))
      .sanitizeWebSandbox(clearCache, page('https://muse.ai').runJs), false);
    assert.equal(await new SessionIsolator(repo, logger, mockOps())
      .sanitizeWebSandbox(() => false, page('https://muse.ai').runJs), false);
  });

  await test('the cold-start incognito wipe without runJs keeps its legacy contract', async () => {
    const ops = mockOps();
    assert.equal(await new SessionIsolator(repo, logger, ops).sanitizeWebSandbox(undefined, undefined), true);
    assert.equal(ops.events.includes('list'), false, 'no WebStorage origin call before any Web component loads');
    assert.deepEqual(ops.events, ['clearAll', 'clearSession', 'deleteAll', 'deleteAuth', 'save']);
  });

  await test('a concurrent wipe is refused while the first is in flight', async () => {
    const p = page('https://muse.ai');
    const ops = mockOps();
    const isolator = new SessionIsolator(repo, logger, ops);
    const first = isolator.sanitizeWebSandbox(clearCache, p.runJs);
    assert.equal(await isolator.sanitizeWebSandbox(clearCache, p.runJs), false);
    assert.equal(await first, true);
    assert.equal(ops.events.filter(e => e === 'clearAll').length, 1);
  });

  await test('ArkWebSandboxOps maps getOrigins outcomes and forwards deleteOrigin', async () => {
    const ops = new ArkWebSandboxOps();
    getOriginsImpl = async () => [{ origin: 'https://muse.ai', usage: 1, quota: 2 }];
    assert.deepEqual(await ops.listStorageOrigins(), ['https://muse.ai']);
    getOriginsImpl = async () => { throw { code: 17100012 }; };
    assert.deepEqual(await ops.listStorageOrigins(), [], '17100012 means no origin holds storage');
    getOriginsImpl = async () => { throw { code: 401 }; };
    await assert.rejects(ops.listStorageOrigins());
    getOriginsImpl = async () => [{ origin: 'https://muse.ai' }, null];
    await assert.rejects(ops.listStorageOrigins(), 'an unreadable entry is never skipped');
    getOriginsImpl = async () => 'not-an-array';
    await assert.rejects(ops.listStorageOrigins());
    ops.deleteStorageOrigin('https://muse.ai');
    assert.deepEqual(webStorageCalls, ['https://muse.ai']);
    const forwardDelete = webviewMock.WebStorage.deleteOrigin;
    webviewMock.WebStorage.deleteOrigin = () => { throw { code: 17100011 }; };
    try {
      assert.throws(() => ops.deleteStorageOrigin('https://muse.ai'), /origin delete failed/,
        'a rejected deleteOrigin propagates so the sweep fails closed');
    } finally {
      webviewMock.WebStorage.deleteOrigin = forwardDelete;
    }
  });

  await test('the coordinator refuses the switch before restoring when the wipe is not clean', () => {
    const coordinator = fs.readFileSync(path.join(root, 'app/AppCoordinator.ets'), 'utf8');
    const wipe = coordinator.slice(coordinator.indexOf('  private wipeSandbox('),
      coordinator.indexOf('  listBackupAccounts('));
    assert.match(wipe, /\(script: string\): Promise<string> => this\.runJs\(script\)/,
      'every coordinator wipe hands the live page to the isolator');
    assert.match(coordinator, /private runJs\(script: string\): Promise<string> \{\s*const controller: webview\.WebviewController \| null = this\.controller;\s*if \(controller === null\) \{\s*return Promise\.resolve\(''\);/,
      'a missing controller yields an empty origin, which the isolator rejects');
    for (const name of ['async switchProfile(', 'async openIncognitoSession(', 'async clearProfileSession(']) {
      const start = coordinator.indexOf(name);
      const body = coordinator.slice(start, coordinator.indexOf('\n  async ', start + name.length));
      const wiped = body.indexOf('await this.wipeSandbox(isolator);');
      const refused = body.indexOf('if (!clean) {', wiped);
      const abort = body.indexOf('return;', refused);
      assert.ok(wiped > 0 && refused > wiped && abort > refused, name + ' checks the wipe result');
      for (const later of ['restoreProfileSession(', 'remountWebHost()', 'clearVault(']) {
        const at = body.indexOf(later);
        assert.ok(at < 0 || at > abort, name + ' cannot reach ' + later + ' on a dirty sandbox');
      }
    }
  });

  await test('session preference persistence cannot hold the remounted navigation gate closed', () => {
    const coordinator = fs.readFileSync(path.join(root, 'app/AppCoordinator.ets'), 'utf8');
    for (const [name, marker] of [
      ['async switchProfile(', 'await this.persistLastSessionIncognito(false);'],
      ['async openIncognitoSession(', 'await this.persistLastSessionIncognito(true);']
    ]) {
      const start = coordinator.indexOf(name);
      const end = coordinator.indexOf('\n  async ', start + name.length);
      const body = coordinator.slice(start, end);
      assert.ok(start >= 0, name + ' exists');
      assert.ok(body.indexOf(marker) >= 0, name + ' persists the session mode');
      assert.ok(body.indexOf(marker) < body.indexOf('this.remountWebHost();'),
        name + ' finishes asynchronous preference I/O before mounting the new page');
    }
  });

  console.log('Account-switch fail-closed:', count, 'groups passed.');
})().catch(error => { console.error(error && error.stack || error); process.exitCode = 1; });
