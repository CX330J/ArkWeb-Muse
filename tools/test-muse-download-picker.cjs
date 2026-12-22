const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));
const root = path.join(__dirname, '../entry/src/main/ets');
const source = fs.readFileSync(path.join(root, 'web/WebDownloadService.ets'), 'utf8');
const code = source.slice(source.indexOf('const TAG:'), source.indexOf('@CustomDialog')) +
  source.slice(source.indexOf('const DOWNLOAD_PROGRESS_EVENT_ID:'));
const js = ts.transpileModule(code, { compilerOptions: {
  module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021
} }).outputText;
const deferred = () => { let resolve, reject; const promise = new Promise((a, b) => { resolve = a; reject = b; });
  return { promise, resolve, reject }; };
const flush = async () => { for (let i = 0; i < 12; i++) await new Promise(resolve => setImmediate(resolve)); };

function fixture() {
  const api = {}, events = [], choices = [], notices = [], handles = new Map(), files = new Map(),
    writes = [], timers = new Map(), opened = [];
  let nextFd = 1, nextTimer = 1;
  const f = { gate: true, waiting: false, shortWrite: false, closeFails: false, failOpen: false,
    page: 'https://muse.ai/chat/one', nativeRequests: [], runScript: null, statusCalls: 0,
    writeGates: [], activeWriteGate: null, writeAttempts: 0, scriptCalls: [] };
  class Delegate {
    onBeforeDownload(fn) { this.before = fn; }
    onDownloadUpdated(fn) { this.update = fn; }
    onDownloadFinish(fn) { this.finish = fn; }
    onDownloadFailed(fn) { this.fail = fn; }
  }
  const fileIo = {
    OpenMode: { READ_ONLY: 1, READ_WRITE: 2, CREATE: 4, TRUNC: 8 }, accessSync: () => true,
    async unlink(p) { files.delete(p); },
    async open(p, mode) {
      if (f.failOpen) throw Error('provider refused');
      if (mode & 8) files.set(p, Buffer.alloc(0));
      const file = { fd: nextFd++ }; handles.set(file.fd, { path: p, cursor: 0 }); return file;
    },
    async read(fd, buffer) {
      const h = handles.get(fd), data = files.get(h.path) || Buffer.alloc(0);
      const n = Math.min(buffer.byteLength, data.length - h.cursor);
      new Uint8Array(buffer).set(data.subarray(h.cursor, h.cursor + n)); h.cursor += n; return n;
    },
    async write(fd, buffer, options) {
      const h = handles.get(fd); assert.ok(h, 'never write through a closed descriptor');
      f.writeAttempts++;
      if (f.writeGates.length > 0) {
        f.activeWriteGate = f.writeGates.shift();
        await f.activeWriteGate.promise;
        f.activeWriteGate = null;
      }
      writes.push(options.length); if (f.shortWrite) return options.length - 1;
      const value = Buffer.from(buffer).subarray(0, options.length);
      files.set(h.path, Buffer.concat([files.get(h.path) || Buffer.alloc(0), value])); return value.length;
    },
    async close(file) {
      assert.ok(handles.has(file.fd), 'close each descriptor once'); handles.delete(file.fd);
      if (f.closeFails) throw Error('provider close failed');
    }
  };
  const picker = { DocumentSaveOptions: class {}, DocumentViewPicker: class {
    constructor(context) { assert.equal(context, f.context); }
    save(options) { const pick = deferred(); choices.push({ ...pick, options }); return pick.promise; }
  } };
  const extractHost = url => {
    if (!/^https?:\/\/[^/?#@\\\s]+(?:[/?#].*)?$/i.test(url)) return '';
    return new URL(url).hostname;
  };
  const controller = {
    setDownloadDelegate(value) { f.delegate = value; },
    registerJavaScriptProxy(value, name, methods, asyncMethods, permission) {
      f.bridge = value; f.permission = JSON.parse(permission); assert.equal(name, 'museDownloadBridge');
    },
    runJavaScript(script) {
      f.scriptCalls.push(script);
      if (f.runScript !== null) f.runScript(script);
      return Promise.resolve('');
    },
    deleteJavaScriptRegister() { f.unregistered = true; }, getUrl: () => f.page,
    startDownload(url) { f.nativeRequests.push(url); }
  };
  vm.runInNewContext(js, {
    exports: api, webview: { WebDownloadDelegate: Delegate }, fileIo, picker,
    emitter: { emit: (name, event) => events.push([name, event.data]) },
    util: { Base64Helper: class { decodeSync(value) { return new Uint8Array(Buffer.from(value, 'base64')); } } },
    CoreServices: { logger: { warn() {}, error() {} } }, describeCatchError: String,
    WebEgressGate: { isOpen: () => f.gate, isWaitingForRoute: () => f.waiting },
    SchemeActionKind: { ALLOW_IN_WEB: 0 }, extractWebUrlHost: extractHost,
    evaluateWebViewLoadIntercept: url => ({ action: extractHost(url) ? 0 : 1 }), Want: class {},
    setTimeout(fn) { const id = nextTimer++; timers.set(id, fn); return id; }, clearTimeout: id => timers.delete(id)
  });
  f.context = { cacheDir: '/cache', async startAbility(want) { opened.push(want); } };
  const coordinator = api.createWebDownloadCoordinator(controller, f.context, message => notices.push(message));
  coordinator.attachToController();
  const nativeStatus = f.bridge.status.bind(f.bridge);
  f.bridge.status = id => { f.statusCalls++; return nativeStatus(id); };
  const item = (name, url = 'https://files.example/report.pdf') => ({
    starts: [], cancelled: 0, getUrl: () => url, getGuid: () => name,
    getMimeType: () => 'application/pdf', getSuggestedFileName: () => name, getPercentComplete: () => 51,
    start(p) { this.starts.push(p); }, cancel() { this.cancelled++; if (f.syncCancel) f.delegate.fail(this); }
  });
  return Object.assign(f, { coordinator, api, events, choices, notices, files, writes, handles, opened,
    timers, item, controller, states: () => events.filter(e => e[0] === 'webDownloadState').map(e => e[1]) });
}

async function nativeTests() {
  const f = fixture(), item = f.item('../report.pdf');
  f.delegate.before(item);
  assert.equal(f.choices.length, 1, 'system picker opens when the delegate starts');
  assert.equal(item.starts.length, 0, 'await selected URI before item.start');
  assert.equal(f.choices[0].options.newFileNames[0], '_report.pdf');
  assert.equal(f.choices[0].options.fileSuffixChoices[0], '.pdf');
  f.choices[0].resolve(['content://docs/report.pdf']); await flush();
  assert.equal(item.starts.length, 1);
  const bytes = Buffer.alloc(150123, 91); f.files.set(item.starts[0], bytes);
  f.delegate.update(item); f.delegate.finish(item);
  assert.ok(!f.states().includes(2), 'completion waits for stream copy and close'); await flush();
  assert.deepEqual(f.files.get('content://docs/report.pdf'), bytes);
  assert.ok(f.writes.every(n => n <= 65536)); assert.equal(f.handles.size, 0);
  assert.deepEqual(f.states(), [1, 2]); assert.ok(f.notices.some(value => value.includes('51%')));
  await f.coordinator.openCompletedFile(f.context);
  assert.equal(f.opened[0].uri, 'content://docs/report.pdf'); assert.equal(f.opened[0].type, 'application/pdf');
  assert.equal(f.opened[0].flags, 1); f.coordinator.detach(); assert.equal(f.unregistered, true);
  for (const action of ['cancel', 'reject', 'gate', 'detach', 'short', 'close', 'failure']) {
    const x = fixture(), transfer = x.item(action + '.pdf'); x.delegate.before(transfer);
    if (action === 'cancel') x.choices[0].resolve([]);
    else if (action === 'reject') x.choices[0].reject(Error('picker failed'));
    else {
      if (action === 'gate') x.gate = false;
      if (action === 'detach') x.coordinator.detach(); x.choices[0].resolve(['content://docs/' + action]);
    }
    await flush();
    if (['short', 'close', 'failure'].includes(action)) {
      x.files.set(transfer.starts[0], Buffer.from('test'));
      x.shortWrite = action === 'short'; x.closeFails = action === 'close';
      if (action === 'failure') x.delegate.fail(transfer); else x.delegate.finish(transfer);
      await flush(); assert.ok(x.states().includes(3));
    } else assert.equal(transfer.starts.length, 0);
    assert.ok(!x.states().includes(2), action + ' cannot report success');
    assert.equal(x.handles.size, 0); x.coordinator.detach();
  }
  const race = fixture(), a = race.item('a'), b = race.item('b');
  race.delegate.before(a); race.delegate.before(b); race.choices[0].reject(Error('stale picker')); await flush();
  assert.equal(race.coordinator.currentItem, b, 'stale picker failure cannot clear a new transfer');
  race.choices[1].resolve(['content://docs/b']); await flush(); assert.equal(b.starts.length, 1);
  race.coordinator.detach();
  const cancelled = fixture(); cancelled.syncCancel = true;
  cancelled.delegate.before(cancelled.item('cancel-sync.pdf'));
  cancelled.choices[0].resolve([]); await flush();
  assert.deepEqual(cancelled.states(), [0], 'picker cancellation is neutral even with a synchronous failure callback');
  cancelled.coordinator.detach();
  const gate = fixture(); gate.gate = false;
  gate.delegate.before(gate.item('blocked')); assert.equal(gate.choices.length, 0);
  gate.gate = true; gate.waiting = true; gate.delegate.before(gate.item('handoff')); assert.equal(gate.choices.length, 0);
  gate.waiting = false;
  assert.equal(gate.bridge.download('https://files.example/file', 'name.txt'), true);
  assert.deepEqual(gate.nativeRequests, ['https://files.example/file']);
  gate.coordinator.onDownloadStart('https://files.example/file'); assert.equal(gate.timers.size, 0);
  assert.equal(gate.bridge.download('https://safe.example\\@evil.example/file', 'bad'), false);
  gate.page = 'https://evil.example/';
  assert.equal(gate.bridge.download('https://files.example/file', 'bad'), false);
  assert.equal(gate.bridge.begin('data:text/plain,private', 'bad.txt'), ''); gate.coordinator.detach();
  const busy = fixture(), ninth = busy.item('ninth.pdf');
  for (let i = 0; i < 8; i++) busy.coordinator.activeSavePaths.add('/cache/saving-' + i);
  busy.delegate.before(ninth);
  assert.equal(ninth.cancelled, 1); assert.equal(busy.choices.length, 0, 'bound overlapping save descriptors');
  busy.coordinator.detach();
}

async function localTests() {
  const f = fixture(), id = f.bridge.begin('blob:https://muse.ai/id', 'blob.txt');
  f.choices[0].resolve(['content://docs/blob']); await flush();
  assert.equal(f.bridge.metadata(id, 4, 'text/plain'), true);
  assert.equal(f.bridge.append(id, 1, 'dGVzdA=='), false, 'out-of-order chunks are refused');
  assert.equal(f.bridge.append(id, 0, 'dGVzdA=='), true);
  assert.equal(f.bridge.append(id, 0, 'dGVzdA=='), false, 'only one write may be in flight');
  await flush(); assert.equal(f.bridge.finish(id), true); await flush(); assert.equal(f.bridge.status(id), 'done');
  assert.equal(f.files.get('content://docs/blob').toString(), 'test');
  await f.coordinator.openCompletedFile(f.context); assert.equal(f.opened[0].type, 'text/plain'); f.coordinator.detach();
  for (const action of ['oversize', 'short', 'cancel', 'navigate', 'gate', 'detach', 'close', 'open']) {
    const x = fixture(), token = x.bridge.begin('data:text/plain;base64,dGVzdA==', 'data.txt');
    if (action === 'cancel') x.choices[0].resolve([]);
    else { if (action === 'open') x.failOpen = true; x.choices[0].resolve(['content://docs/data']); }
    await flush();
    if (['cancel', 'open'].includes(action)) { assert.ok(!x.states().includes(2)); x.coordinator.detach(); continue; }
    if (action === 'oversize') assert.equal(x.bridge.metadata(token, 512 * 1024 * 1024 + 1, ''), false);
    else {
      assert.equal(x.bridge.metadata(token, 4, 'text/plain'), true);
      if (action === 'short') x.shortWrite = true;
      if (action === 'navigate') x.page = 'https://muse.ai/chat/other';
      if (action === 'gate') x.gate = false;
      if (action === 'detach') x.coordinator.detach();
      x.bridge.append(token, 0, 'dGVzdA=='); await flush();
      if (action === 'close') { x.closeFails = true; x.bridge.finish(token); } else x.bridge.status(token);
    }
    await flush(); assert.ok(!x.states().includes(2), action + ' cannot report successful saving');
    x.coordinator.detach(); await flush(); assert.equal(x.handles.size, 0, action + ' releases the file');
  }
}

async function scriptTests() {
  const f = fixture(), events = new Map(), fetches = [], delays = [], bytes = Buffer.alloc(140023, 42);
  f.writeGates = [deferred(), deferred(), deferred()];
  class Anchor {
    constructor(href, name = '', hasDownload = name.length > 0) {
      this.href = href; this.download = name; this.hasDownload = hasDownload; this.tagName = 'A';
    }
    hasAttribute(name) { return name === 'download' && this.hasDownload; }
    click() { this.defaultClicks = (this.defaultClicks || 0) + 1; }
    closest() { return this; }
  }
  class Reader {
    readAsDataURL(blob) { blob.arrayBuffer().then(data => {
      this.result = 'data:' + blob.type + ';base64,' + Buffer.from(data).toString('base64'); this.onload();
    }, err => this.onerror(err)); }
  }
  let normalWindows = 0;
  const win = { museDownloadBridge: f.bridge, open() { normalWindows++; return 'popup'; } }; win.top = win;
  const realm = {
    window: win, location: { href: f.page }, HTMLAnchorElement: Anchor, FileReader: Reader,
    document: { addEventListener: (name, fn) => events.set(name, fn) },
    fetch(url) { fetches.push(url); assert.match(url, /^(blob:|data:)/);
      return Promise.resolve({ ok: true, blob: async () => new Blob([bytes], { type: 'application/pdf' }) }); },
    setTimeout(fn, delay) { delays.push(delay); return setTimeout(fn, delay); }
  };
  const context = vm.createContext(realm);
  vm.runInContext(f.api.WEB_DOWNLOAD_BRIDGE_JS, context);
  f.runScript = script => vm.runInContext(script, context);
  const previewAnchor = new Anchor('blob:https://muse.ai/preview');
  previewAnchor.click();
  assert.equal(previewAnchor.defaultClicks, 1, 'blob anchors without download intent keep native navigation');
  assert.equal(fetches.length, 0);
  new Anchor('blob:https://muse.ai/revoked-after-click', 'output.pdf').click();
  assert.equal(fetches.length, 1, 'pin the blob before the caller can immediately revoke its object URL');
  await flush();
  assert.equal(f.statusCalls, 1, 'the picker wait checks once and then waits for a native event');
  assert.deepEqual(delays, [], 'the bridge schedules no status-poll timers');
  f.choices[0].resolve(['content://docs/jsblob']);
  const waitUntil = async predicate => {
    for (let i = 0; i < 500 && !predicate(); i++) {
      vm.runInContext('void 0', context);
      await new Promise(resolve => setTimeout(resolve, 2));
    }
    assert.ok(predicate(), 'expected native download state transition');
  };
  await waitUntil(() => f.writeAttempts === 1);
  assert.equal(f.statusCalls, 2, 'the first chunk performs one acknowledgement check');
  await new Promise(resolve => setTimeout(resolve, 80));
  assert.equal(f.statusCalls, 2, 'a slow native write does not trigger repeated status calls');
  assert.ok(f.activeWriteGate); f.activeWriteGate.resolve();
  await waitUntil(() => f.writeAttempts === 2);
  assert.equal(f.statusCalls, 3);
  assert.ok(f.activeWriteGate); f.activeWriteGate.resolve();
  await waitUntil(() => f.writeAttempts === 3);
  assert.equal(f.statusCalls, 4);
  assert.ok(f.activeWriteGate); f.activeWriteGate.resolve();
  await waitUntil(() => f.states().includes(2));
  assert.deepEqual(f.files.get('content://docs/jsblob'), bytes); assert.equal(f.writes.length, 3);
  assert.equal(f.statusCalls, 5, 'each transfer phase performs at most one race-closing status check');
  assert.deepEqual(delays, [], 'the complete chunked transfer remains event-driven');
  const anchor = new Anchor('https://files.example/archive.zip', 'archive.zip'); let prevented = false;
  events.get('click')({ target: anchor, preventDefault() { prevented = true; }, stopImmediatePropagation() {} });
  assert.equal(prevented, true); assert.equal(f.nativeRequests.at(-1), anchor.href);
  assert.equal(win.open('https://accounts.example/login'), 'popup'); assert.equal(normalWindows, 1);
  assert.equal(win.open('data:application/pdf;base64,AAAA'), 'popup'); assert.equal(normalWindows, 2);
  assert.equal(f.choices.length, 1, 'window.open of a data URL is not treated as a download');
  new Anchor('data:application/pdf;base64,AAAA', 'inline.pdf').click();
  assert.equal(f.choices.length, 2, 'explicit data downloads still use the native save flow');
  f.choices[1].resolve([]); await flush(); f.coordinator.detach();
  assert.ok(f.permission.javascriptProxyPermission.urlPermissionList.every(rule =>
    rule.scheme === 'https' && ['muse.ai', 'www.muse.ai', 'app.muse.ai'].includes(rule.host)));
}

(async () => {
  await nativeTests(); await localTests(); await scriptTests();
  const host = fs.readFileSync(path.join(root, 'web/MuseWebHost.ets'), 'utf8');
  const popup = fs.readFileSync(path.join(root, 'web/WebOAuthSheet.ets'), 'utf8');
  assert.match(host, /\.onDownloadStart\(/);
  // 5440d9e appends the download scripts inside the cached document-start set.
  assert.match(host, /private documentStartScriptsForLoad\(\): Array<ScriptItem> \{[\s\S]*?for \(let i: number = 0; i < this\.downloadScripts\.length; i\+\+\) \{\s*result\.push\(this\.downloadScripts\[i\]\);[\s\S]*?this\.cachedDocumentStartLoadScripts = result;/);
  assert.match(host, /\.runJavaScriptOnDocumentStart\(this\.documentStartScriptsForLoad\(\)\)/);
  const rules = host.match(/private readonly downloadScripts[\s\S]*?scriptRules:\s*(\[[^\]]+\])/)[1];
  for (const rule of vm.runInNewContext(rules)) assert.equal(new URL(rule).origin, rule,
    'ArkWeb ScriptItem rules use origins, not URL path globs');
  assert.ok(popup.indexOf('this.onSheetWebAttached(this.popupController)') < popup.indexOf('this.loadPopupUrl();',
    popup.indexOf('.onControllerAttached(')), 'popup delegate binds before its explicit first load');
  console.log('PASS Muse picker: native/proxy, blob/data chunks, JS links/windows, save/open, cancellation, stale callbacks and I/O failure');
})().catch(err => { console.error(err); process.exitCode = 1; });
