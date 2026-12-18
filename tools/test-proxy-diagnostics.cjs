const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const pendingTimers = new Map();
let timerId = 0;
global.setTimeout = (callback, delay) => {
  const id = ++timerId;
  pendingTimers.set(id, { callback, delay });
  return id;
};
global.clearTimeout = id => pendingTimers.delete(id);

require.extensions['.ets'] = (m, f) => {
  m._compile(ts.transpileModule(fs.readFileSync(f, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, f);
};

let failWrite = false;
let writeCount = 0;
const files = new Map();
const fakeFileIo = {
  OpenMode: { CREATE: 1, READ_WRITE: 2, TRUNC: 4 },
  async open(filePath) {
    if (failWrite) throw new Error('disk full');
    return { fd: filePath };
  },
  async write(fd, data) { writeCount++; files.set(fd, String(data)); return data.length; },
  async close() {}, async fsync() {},
  async readText(filePath) {
    if (!files.has(filePath)) throw new Error('ENOENT');
    return files.get(filePath);
  },
  async unlink(filePath) { files.delete(filePath); },
  async rename(from, to) { files.set(to, files.get(from)); files.delete(from); }

};

const origLoad = Module._load;
Module._load = function (name, parent, main) {
  if (name === '@kit.CoreFileKit') return { fileIo: fakeFileIo };
  return origLoad.call(this, name, parent, main);
};

const {
  ProxyDiagnostics,
  PROXY_DIAG_FILENAME,
  PROXY_DIAG_MAX_ENTRIES,
  PROXY_DIAG_MAX_BYTES,
  classifyControlRoute,
  sanitizeDiagDetail
} = require(path.resolve(__dirname, '../entry/src/main/ets/proxy/core/ProxyDiagnostics.ets'));

const managerSource = fs.readFileSync(path.resolve(__dirname,
  '../entry/src/main/ets/proxy/core/ProxyManager.ets'), 'utf8');
const shutdownStart = managerSource.indexOf('shutdown(): void {');
const shutdownEnd = managerSource.indexOf('// IProxyManager surface', shutdownStart);
assert.ok(shutdownStart >= 0 && shutdownEnd > shutdownStart, 'manager shutdown is present');
const shutdownBody = managerSource.slice(shutdownStart, shutdownEnd);
assert.ok(shutdownBody.indexOf('ProxyDiagnostics.flush()') >= 0,
  'manager shutdown explicitly flushes diagnostics');
assert.ok(shutdownBody.indexOf('ProxyDiagnostics.flush()') < shutdownBody.indexOf('MihomoCore.stop()'),
  'diagnostics flush precedes native teardown');

(async () => {
try {
  // 1. Privacy & sanitization
  assert.equal(classifyControlRoute('/proxies/%E9%A6%99%E6%B8%AF01/delay?url=https://x'), 'delay');
  assert.equal(classifyControlRoute('/proxies/%E9%A6%99%E6%B8%AF01'), 'proxies');
  assert.equal(classifyControlRoute('/configs?force=false'), 'configs');
  assert.equal(sanitizeDiagDetail('https://secret.example.com/sub?token=abc'), 'redacted');
  assert.equal(sanitizeDiagDetail('node 203.0.113.7 failed'), 'redacted');
  assert.equal(sanitizeDiagDetail('Bearer supersecret'), 'redacted');
  assert.equal(sanitizeDiagDetail('香港节点 01 rollback_put'), '01 rollback_put');

  // 2. Persistence & reload
  const dir = path.join(os.tmpdir(), 'diag-sim');
  await ProxyDiagnostics.configure(dir);
  ProxyDiagnostics.clear();
  ProxyDiagnostics.record('hot_reload_start', true, 0, 12, 'bg');
  ProxyDiagnostics.record('hot_reload_fail', false, 3, 450, 'rollback_put');
  ProxyDiagnostics.record('evil_unlisted_event', false, 500, 10, 'https://leak.invalid');
  assert.equal(ProxyDiagnostics.count(), 3);
  const rows = ProxyDiagnostics.list(10);
  assert.equal(rows[0].event, 'unknown');
  assert.equal(rows[0].detail, 'redacted');
  assert.equal(rows[1].event, 'hot_reload_fail');
  assert.equal(rows[1].code, 3);

  await ProxyDiagnostics.flush();
  // Reload from disk after simulated restart
  await ProxyDiagnostics.configure('');
  await ProxyDiagnostics.configure(dir);
  assert.equal(ProxyDiagnostics.count(), 3);
  const text = ProxyDiagnostics.exportText(10);
  assert.ok(text.includes('hot_reload_fail code=3 450ms (rollback_put)'));
  assert.ok(!text.includes('leak.invalid'));

  // 3. Capacity & byte caps
  for (let i = 0; i < PROXY_DIAG_MAX_ENTRIES + 80; i++) {
    ProxyDiagnostics.record('control_fail', false, 500, 100 + i, 'configs');
  }
  assert.ok(ProxyDiagnostics.count() <= PROXY_DIAG_MAX_ENTRIES);
  await ProxyDiagnostics.flush();
  const stored = files.get(dir + PROXY_DIAG_FILENAME) || '';
  assert.ok(stored.length <= PROXY_DIAG_MAX_BYTES);

  // 4. Storage failure resilience
  failWrite = true;
  assert.doesNotThrow(() => ProxyDiagnostics.record('handoff_start', true, 1, 0, 'raw'));
  const failedWriteTimer = pendingTimers.values().next().value;
  assert.ok(failedWriteTimer, 'record schedules a bounded persistence attempt');
  pendingTimers.clear();
  assert.doesNotThrow(() => failedWriteTimer.callback(), 'a failed deferred disk write stays isolated');
  await ProxyDiagnostics.flush();
  failWrite = false;

  // 5. UI reads never cause persistence; an explicit async flush coalesces the burst.
  ProxyDiagnostics.clear();
  await ProxyDiagnostics.flush();
  writeCount = 0;
  for (let i = 0; i < 100; i++) {
    ProxyDiagnostics.record('control_fail', false, 500, i + 1, 'proxies');
  }
  assert.equal(writeCount, 0, 'recording a burst must not synchronously rewrite the journal');
  assert.equal(pendingTimers.size, 1, 'one fixed timer owns the entire burst');
  assert.equal(ProxyDiagnostics.count(), 100);
  ProxyDiagnostics.list(); ProxyDiagnostics.exportText();
  assert.equal(writeCount, 0, 'UI reads perform no disk I/O');
  await ProxyDiagnostics.flush();
  assert.equal(writeCount, 1, 'one async flush persists the bounded snapshot');
  assert.equal(pendingTimers.size, 0, 'flush releases its timer');
  await ProxyDiagnostics.configure('');
  await ProxyDiagnostics.configure(dir);
  assert.equal(ProxyDiagnostics.count(), 100, 'the persisted burst reloads all 100 entries');
  assert.ok((files.get(dir + PROXY_DIAG_FILENAME) || '').length <= PROXY_DIAG_MAX_BYTES);

  // 6. Explicit shutdown flush cancels the debounce and persists immediately.
  ProxyDiagnostics.record('handoff_fail', false, 1, 20, 'rollback');
  assert.equal(pendingTimers.size, 1, 'a new record is deferred before shutdown');
  await ProxyDiagnostics.flush();
  assert.equal(writeCount, 2, 'explicit flush drains the deferred write asynchronously');
  assert.equal(pendingTimers.size, 0, 'explicit flush cancels the pending debounce timer');
  await ProxyDiagnostics.configure('');
  await ProxyDiagnostics.configure(dir);
  assert.equal(ProxyDiagnostics.count(), 101, 'the explicit flush is present after a simulated restart');

  // 7. Clear cancels a pending write and removes the journal.
  ProxyDiagnostics.record('handoff_start', true);
  assert.equal(pendingTimers.size, 1);
  ProxyDiagnostics.clear();
  assert.equal(ProxyDiagnostics.count(), 0);
  assert.equal(pendingTimers.size, 1, 'clear coalesces behind pending persistence');
  await ProxyDiagnostics.flush();
  assert.equal(pendingTimers.size, 0);
  assert.equal(files.has(dir + PROXY_DIAG_FILENAME), false);

  // Hydration merges early records; a clear invalidates the pending historical read.
  const history = JSON.stringify({ts: 1, event: 'enable_ok', ok: true, code: 0, durationMs: 0, detail: 'old'});
  files.set('/early' + PROXY_DIAG_FILENAME, history);
  const ready = ProxyDiagnostics.configure('/early');
  ProxyDiagnostics.record('handoff_start', true);
  await ready;
  assert.equal(ProxyDiagnostics.count(), 2);
  await ProxyDiagnostics.flush();
  files.set('/early-clear' + PROXY_DIAG_FILENAME, history);
  const cleared = ProxyDiagnostics.configure('/early-clear');
  ProxyDiagnostics.clear();
  ProxyDiagnostics.record('handoff_ok', true);
  await cleared;
  assert.equal(ProxyDiagnostics.count(), 1);
  // Reconfigure before hydration resolves: the old session still persists both generations.
  files.set('/switch' + PROXY_DIAG_FILENAME, history);
  const switching = ProxyDiagnostics.configure('/switch');
  ProxyDiagnostics.record('disable_ok', true);
  const switched = ProxyDiagnostics.configure('/next');
  await Promise.all([switching, switched, ProxyDiagnostics.flush()]);
  assert.equal(files.get('/switch' + PROXY_DIAG_FILENAME).split('\n').length, 2);
  console.log('Proxy diagnostics: privacy, bounds, coalescing, hydration, clear and path-switch races passed.');
} finally {
  Module._load = origLoad;
}

})().catch(error => { console.error(error.stack); process.exitCode = 1; });
