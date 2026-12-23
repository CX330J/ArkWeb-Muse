'use strict';
// Exercise the production code in memory. No device, real HTTP or file I/O by the app.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2] || path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));
const root = path.resolve(__dirname, '../entry/src/main/ets');
const source = name => fs.readFileSync(path.join(root, name + '.ets'), 'utf8');
const logger = { info() {}, warn() {}, error() {}, errorObject() {} };
const tick = () => new Promise(resolve => setImmediate(resolve));
const tests = [];
const test = (name, run) => tests.push({ name, run });
function deferred() {
  let resolve, reject;
  const promise = new Promise((yes, no) => { resolve = yes; reject = no; });
  return { promise, resolve, reject };
}

function load(name, mocks = {}, globals = {}, text = source(name)) {
  const cache = new Map();
  function compile(id, code) {
    const api = {};
    cache.set(id, api);
    const { outputText } = ts.transpileModule(code, { compilerOptions: {
      target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
    } });
    vm.runInNewContext(outputText, { exports: api, ...globals, require(dep) {
      if (Object.hasOwn(mocks, dep)) return mocks[dep];
      if (dep.endsWith('/SafeLogger')) return { appLogger: logger };
      if (dep.endsWith('/MihomoCore')) return { MihomoCore: {} };
      if (!dep.startsWith('.')) throw Error('Unexpected dependency ' + dep);
      const key = path.posix.join(path.posix.dirname(id), dep);
      return cache.get(key) || compile(key, source(key));
    } }, { filename: id + '.ets' });
    return api;
  }
  return compile(name, text);
}

test('override errors, throws, timeout and late callbacks keep ingress closed until a fresh acknowledgement', async () => {
  const callbacks = [], timers = new Map();
  let blocks = 0, routes = 0, failSync = false, seq = 0;
  const native = { webEgressPort: () => 31000, webEgressBlock() { blocks++; },
    webEgressRoute() { routes++; return true; } };
  class ProxyConfig { clearImplicitRules() {} insertProxyRule(rule) { this.rule = rule; } }
  const ProxyController = { applyProxyOverride(config, callback) {
    callbacks.push(callback);
    if (failSync) throw Error('IPC failure');
  } };
  // c711263: a proxy route opens only after MyAbilityStage has enabled the
  // ArkWeb advanced-security backstops; this fixture models that process.
  let advancedSecurity = true;
  const AppStorage = { get: key => key === 'muse_advanced_security_udp_disabled' ? advancedSecurity : undefined };
  const { WebEgressGate: gate } = load('proxy/core/WebEgressGate', {
    '@kit.ArkWeb': { webview: { ProxyConfig, ProxyController } }, 'libmihomo.so': { default: native }
  }, { AppStorage, setTimeout(fn) { timers.set(++seq, fn); return seq; }, clearTimeout(id) { timers.delete(id); } });
  function closed() {
    assert.equal(gate.isProtected(), false);
    assert.equal(gate.open(true, 31000, 1, 'cycle16-route'), false);
    assert.equal(gate.open(false, 0, 1), false);
    assert.equal(gate.isOpen(), false);
    assert.equal(routes, 0);
  }
  const first = gate.initialize();
  assert.equal(first, gate.initialize());
  closed();
  callbacks[0]({ code: 401 });
  await assert.rejects(first);
  // The native route is blocked once before applyProxyOverride. A failed
  // acknowledgement leaves it blocked (no second redundant block needed).
  assert.ok(blocks >= 1);
  assert.equal(timers.size, 0);
  callbacks[0]();
  closed();
  failSync = true;
  await assert.rejects(gate.initialize());
  failSync = false;
  const timed = gate.initialize();
  timers.get(seq)();
  await assert.rejects(timed);
  const retry = gate.initialize();
  callbacks[1](); callbacks[2]();
  closed();
  callbacks[3]();
  await retry;
  assert.equal(gate.isProtected(), true);
  advancedSecurity = false;
  assert.equal(gate.open(true, 31000, 1, 'cycle16-route'), false, 'protected ingress still needs advanced security');
  assert.equal(routes, 0);
  advancedSecurity = true;
  assert.equal(gate.open(true, 31000, 1, 'cycle16-route'), true);
  assert.equal(routes, 1);
});

test('provider host validation handles DNS roots, numeric variants, IPv6 prefixes and embedded IPv4', () => {
  const { isAllowedProviderUrl: allow } = load('proxy/subscription/SubscriptionLoader', { '@kit.NetworkKit': {} });
  for (const host of ['localhost.', 'a.LOCALHOST.:80', 'a.localhost', 'localhost%2e', '127.0.0.1\\@public.test',
    '127.0.0.1.', '127.1', '0x7f.0.0.1', '0177.0.0.1', '2130706433', '10.1.2.3', '172.31.1.1', '169.254.1.2',
    '[::]', '[0:0:0:0:0:0:0:0]', '[::1]', '[0:0:0:0:0:0:0:0001]', '[0:0::0:1]:80', '[fe80::1]',
    '[febf:0:0:0:0:0:0:1]', '[fe90::1%25zone]', '[fc00::1]', '[fdff:1:2:3:4:5:6:7]', '[::ffff:127.0.0.1]',
    '[::ffff:7f00:1]', '[0:0:0:0:0:FFFF:c0a8:0101]', '[::ffff:ac10:1]', '[0::ffff:10.1.1.1]',
    '[::ffff:a9fe:1]', '[::ffff:0:0]', '::1', '[::1]junk', '[1::2::3]', '[::ffff:127.1]', 'public.test:65536']) {
    assert.equal(allow('https://' + host + '/feed'), false, host);
  }
  for (const host of ['example.org.', 'fcbarcelona.example.org', 'fe80.example.org', 'localhost.example.org',
    'u@public.test:8443', '8.8.8.8', 'cdn.test:443', '[2001:4860:4860::8888]:443', '[2606:4700:4700:0:0:0:0:1111]',
    '[::ffff:8.8.8.8]', '[0:0:0:0:0:ffff:808:808]']) {
    assert.equal(allow('HTTP://' + host + '/feed?format=yaml&path=%2Fa#section'), true, host);
  }
  assert.equal(allow('file:///feed'), false);
});

test('ordinary and durable writes share each pass until the last snapshot including deletions', async () => {
  const state = new Map(), passes = [];
  const store = { putSync: (key, value) => state.set(key, value), deleteSync: key => state.delete(key),
    flush() {
      const pass = { ...deferred(), snapshot: new Map(state) };
      passes.push(pass);
      return pass.promise;
    } };
  const { PreferencesStore } = load('core/storage/PreferencesStore', {
    '@kit.ArkData': { preferences: { getPreferencesSync: () => store } }
  });
  const prefs = new PreferencesStore();
  await prefs.init({});
  let settled = false;
  const first = prefs.putStringDurable('a', 'on').then(() => { settled = true; });
  const sibling = prefs.putNumber('b', 1);
  await tick();
  assert.equal(passes.length, 1);
  const during = [prefs.remove('a'), prefs.putBoolean('c', true), prefs.putNumberDurable('b', 2)];
  await tick();
  assert.equal(passes.length, 1);
  passes[0].resolve();
  await tick();
  assert.equal(passes.length, 2);
  assert.deepEqual([...passes[1].snapshot], [['b', 2], ['c', true]]);
  const last = prefs.remove('b');
  passes[1].resolve();
  await tick();
  assert.equal(settled, false);
  assert.equal(passes.length, 3);
  assert.deepEqual([...passes[2].snapshot], [['c', true]]);
  passes[2].resolve();
  await Promise.all([first, sibling, ...during, last]);
  const good = prefs.putStringDurable('before', 'ok');
  await tick();
  const failed = assert.rejects(prefs.putNumberDurable('after', 3));
  passes[3].resolve();
  await tick();
  passes[4].reject(Error('disk failure'));
  await Promise.all([good, failed]);
});

test('cancel, copy errors and short writes allow retry while superseded saves release only their file', async () => {
  const id = 'web/WebDownloadService', text = source(id);
  const events = [], deleted = [], copied = [];
  let delegate, choice, mode, reads;
  class Delegate {
    onBeforeDownload(fn) { this.before = fn; }
    onDownloadUpdated(fn) { this.update = fn; }
    onDownloadFinish(fn) { this.finish = fn; }
    onDownloadFailed(fn) { this.fail = fn; }
  }
  const fileIo = { accessSync: () => true, unlink: async value => deleted.push(value), OpenMode: {},
    async open(value) { reads = 0; return { fd: value }; },
    async read() { return [4, 2, 0][reads++]; },
    async write(fd, data, options) {
      if (mode === 'error') throw Error('copy');
      if (mode === 'short') return 1;
      copied.push(options.length);
      return options.length;
    },
    async close(file) { if (file.fd === 'dest' && mode === 'close') throw Error('close'); } };
  const picker = { DocumentSaveOptions: class {}, DocumentViewPicker: class { save() { return choice; } } };
  const { WebDownloadCoordinator } = load(id, {}, { picker, fileIo, webview: { WebDownloadDelegate: Delegate },
    CoreServices: { logger }, describeCatchError: String,
    WebEgressGate: { isOpen: () => true, isWaitingForRoute: () => false },
    SchemeActionKind: { ALLOW_IN_WEB: 'allow_in_web' },
    extractWebUrlHost: () => 'fixture.test',
    evaluateWebViewLoadIntercept: () => ({ action: 'allow_in_web' }),
    emitter: { emit(key, value) { events.push([key, value.data]); } }
  }, text.slice(text.indexOf('const TAG:'), text.indexOf('@CustomDialog')) +
    text.slice(text.indexOf('const DOWNLOAD_PROGRESS_EVENT_ID:')));
  const transfer = new WebDownloadCoordinator({ setDownloadDelegate(d) { delegate = d; } }, '/cache');
  transfer.attachToController();
  function start(name) {
    const item = { getGuid: () => name, getSuggestedFileName: () => name,
      getUrl: () => 'https://fixture.test/' + name, start(p) { this.path = p; }, cancel() {} };
    delegate.before(item); delegate.finish(item);
    return item;
  }
  const first = start('retry.txt');
  for (mode of ['cancel', 'error', 'short', 'close']) {
    choice = mode === 'cancel' ? [] : ['dest'];
    events.length = 0;
    await transfer.saveCompletedFile({});
    delegate.fail(first);
    assert.deepEqual(deleted, []);
    assert.equal(transfer.hasActiveDownload(), true);
    assert.deepEqual(events, [['webDownloadName', 'retry.txt'], ['webDownloadState', 2]]);
  }
  mode = 'success'; copied.length = 0;
  await transfer.saveCompletedFile({});
  assert.deepEqual(copied, [4, 2]);
  assert.deepEqual(deleted, [first.path]);
  assert.equal(transfer.hasActiveDownload(), false);
  const old = start('old'), pending = deferred();
  choice = pending.promise;
  const saving = transfer.saveCompletedFile({});
  const next = start('next');
  pending.resolve(['dest']);
  await saving;
  assert.deepEqual(copied, [4, 2]);
  assert.equal(deleted.at(-1), old.path);
  transfer.cancelQuietly();
  assert.equal(deleted.at(-1), next.path);
  const final = start('last');
  transfer.detach();
  assert.equal(deleted.at(-1), final.path);
});

test('gallery request enforces 20 MiB, destroys handles on every exit and retains proxy policy', async () => {
  const id = 'web/WebContextMenu', text = source(id);
  let destroyed = 0, response, decoded = 0, options;
  const http = { RequestMethod: { GET: 1 }, HttpDataType: { ARRAY_BUFFER: 2 }, ResponseCode: { OK: 200 },
    createHttp: () => ({ async request(url, opts) { options = opts; return response(); }, destroy() { destroyed++; } }) };
  const image = { createImageSource() { decoded++; throw Error('decode'); } };
  const { saveNetworkImageToGallery: save } = load(id, {}, {
    http, image, appLogger: logger, describeCatchError: String,
    WebEgressGate: { isOpen: () => true, isWaitingForRoute: () => false }
  },
    text.slice(text.indexOf('const TAG:'), text.indexOf('@Component')).replace(/^@SuppressWarnings.*$/m, ''));
  const limit = 20 * 1024 * 1024;
  assert.equal(await save('image', {}, 0, true), false);
  assert.equal(destroyed, 0);
  for (response of [() => { throw Error('offline'); }, () => ({ responseCode: 404 }),
    () => ({ responseCode: 200, result: { byteLength: limit + 1 } }),
    () => ({ responseCode: 200, result: { byteLength: limit } })]) {
    assert.equal(await save('image', {}, 31000, true, true), false);
    assert.equal(options.maxLimit, limit);
    assert.equal(options.usingProxy.port, 31000);
    assert.equal(options.usingCache, false);
    assert.equal(options.reuseConnections, false);
  }
  assert.equal(decoded, 1);
  assert.equal(destroyed, 4);
});

function fingerprintRealm() {
  const { buildFingerprintDocumentStartScript } = load('fingerprint/FingerprintScriptBuilder');
  const script = buildFingerprintDocumentStartScript({ brands: [], languages: ['en'], seed: 23,
    fingerprintHash: 'fixture', userAgent: 'test', maxTouchPoints: 1, hardwareConcurrency: 4,
    deviceMemory: 4, screenWidth: 400, screenHeight: 800, devicePixelRatio: 2, timezone: 'UTC',
    timezoneOffsetMinutes: 0, locale: 'en', canvasNoiseEnabled: true, webglNoiseEnabled: true });
  const realm = vm.createContext({});
  vm.runInContext(`
    var window = globalThis, document = { createElement: () => new HTMLCanvasElement() };
    class CanvasRenderingContext2D {
      constructor(canvas) { this.canvas = canvas; }
      drawImage(src) { this.canvas.data = src.data.slice(); this.canvas.tainted = src.tainted; }
      getImageData(x, y, width, height) {
        if (this.canvas.tainted) throw Error('tainted');
        return { data: this.canvas.data.slice(), width, height };
      }
      putImageData(image) { this.canvas.writes++; this.canvas.data = image.data; }
    }
    class Surface {
      constructor(width = 1, height = 1) {
        this.width = width; this.height = height; this.reads = this.writes = 0;
        this.data = new Uint8ClampedArray([100, 105, 110, 199]);
      }
      getContext(type) { this.reads++; return type === '2d' ? new CanvasRenderingContext2D(this) : {}; }
    }
    class HTMLCanvasElement extends Surface {
      toDataURL() { if (this.tainted) throw Error('tainted'); return this.data.join(','); }
      toBlob(callback, type, quality) { callback([this.data.join(','), type, quality]); }
    }
    class OffscreenCanvas extends Surface {
      async convertToBlob(opts) { return [this.data.join(','), opts.type]; }
    }
    class WebGLRenderingContext { readPixels() { return 42; } }
    class WebGL2RenderingContext { readPixels() { return 42; } }
  `, realm);
  vm.runInContext(script, realm);
  return code => vm.runInContext(code, realm);
}

test('canvas encoders use a fresh copy, preserve arguments and leave the live context and pixels alone', async () => {
  const run = fingerprintRealm();
  const original = run('var canvas = new HTMLCanvasElement(); canvas.data.join(",")');
  const noisy = run('canvas.toDataURL()');
  assert.notEqual(noisy, original);
  assert.equal(run('canvas.toDataURL()'), noisy);
  assert.deepEqual([...run('var result; canvas.toBlob(v => result = v, "jpeg", 0.9); result')], [noisy, 'jpeg', 0.9]);
  assert.equal(run('canvas.reads + canvas.writes'), 0);
  assert.equal(run('canvas.data.join(",")'), original);
  assert.equal(run('canvas.getContext("2d").getImageData(0,0,1,1).data.join(",")'), noisy);
  assert.equal(run('canvas.data.join(",")'), original);
  assert.deepEqual([...(await run('var off = new OffscreenCanvas(); off.convertToBlob({type:"png"})'))], [noisy, 'png']);
  assert.equal(run('off.reads + off.writes'), 0);
  assert.equal(run('off.data.join(",")'), original);
  assert.throws(() => run('canvas.tainted = true; canvas.toDataURL()'), /tainted/);
});

test('WebGL byte noise respects offsets and preserves float, wider, signed and buffer-offset readbacks', () => {
  const run = fingerprintRealm();
  for (const gl of ['WebGLRenderingContext', 'WebGL2RenderingContext']) {
    run(`var gl = new ${gl}()`);
    for (const kind of ['Uint8Array', 'Uint8ClampedArray', 'Uint16Array', 'Uint32Array', 'Float32Array', 'Int8Array', 'Int16Array']) {
      const before = [...run(`var data = new ${kind}([0,100,110,255,500,-10]); data`)];
      assert.equal(run('gl.readPixels(0,0,1,1,0,0,data,2)'), 42);
      const after = [...run('data')];
      if (kind === 'Uint8Array' || kind === 'Uint8ClampedArray') {
        assert.equal(after[1], before[1]);
        assert.equal(Math.abs(after[2] - before[2]), 1);
        assert.equal(after[3], 255);
      } else {
        assert.deepEqual(after, before, kind);
      }
    }
    assert.equal(run('gl.readPixels(0,0,1,1,0,0,128)'), 42);
  }
});

const proxy = name => ({ name, lines: ['- name: ' + name, '  type: ss'], type: 'ss', server: 'test.example',
  port: 443, airport: '', regionCode: 'US', regionTier: 0, regionLabel: 'US', alive: false, delayMs: -1 });
const group = (name, ...members) => ({ name, type: 'select', members, now: '' });
const pool = (names, groups) => ({ subscriptionName: 'P', data: { proxies: names.map(proxy), groups } });

test('pool merge retains order, handles preoccupied suffixes and prunes deep dangling groups in linear work', () => {
  let checks = 0;
  class CountedSet extends Set { has(key) { checks++; return super.has(key); } }
  const { mergeSubscriptionPools: merge } = load('proxy/subscription/Subscriptions', {
    '@kit.CoreFileKit': {}, '@kit.NetworkKit': {}
  }, { Set: CountedSet });
  const chain = Array.from({ length: 64 }, (_, i) => group('g' + i, 'g' + (i - 1)));
  const inputs = [pool(['A', '[P #2] A', 'DIRECT'], [group('X', 'A', 'A', 'DIRECT', 'g63'), ...chain]),
    pool(['A'], [group('X', 'A', 'REJECT'), group('Y', 'X')]), pool(['A'], [group('X', 'A')])];
  const original = JSON.stringify(inputs);
  const result = merge(inputs);
  assert.equal(JSON.stringify(inputs), original);
  assert.deepEqual(Array.from(result.proxies, p => p.name), ['A', '[P #2] A', '[P] A', '[P #3] A']);
  assert.equal(result.proxies[3].lines[0], '- name: "[P #3] A"');
  assert.deepEqual(Array.from(result.groups, g => [g.name, ...g.members]), [['X', 'A', '[P] A', 'REJECT', '[P #3] A'], ['Y', 'X']]);
  function measure(n) {
    checks = 0;
    const merged = merge(Array.from({ length: n }, (_, i) => pool(['A'], [group('X', 'A', 'A'), group('G' + i, 'X')])));
    assert.equal(merged.groups.length, n + 1);
    assert.equal(merged.groups[0].members.length, n);
    assert.equal(merged.proxies.at(-1).name, '[P #' + (n - 1) + '] A');
    return checks;
  }
  const small = measure(512), large = measure(1024);
  assert.ok(small > 0 && large <= small * 2.1, `set lookups grew from ${small} to ${large}`);
  assert.doesNotMatch(source('proxy/subscription/Subscriptions'), /\bfindGroup\(|\.members\.indexOf\(/);
});

test('zero delay qualifies, rejected probes are isolated and offline nodes skip the fallback', async () => {
  const { ScreeningPipeline } = load('proxy/filter/ScreeningPipeline');
  const { defaultFilterConfig } = load('proxy/filter/FilterEngine');
  const config = defaultFilterConfig();
  const calls = new Map();
  const pipeline = new ScreeningPipeline(config, async name => {
    calls.set(name, 1 + (calls.get(name) || 0));
    if (name === 'offline') return -2;
    if (name === 'bad' || (name === 'retry' && calls.get(name) === 1)) throw Error('delay');
    return name === 'fast' ? 0 : 20;
  }, undefined, async () => { throw Error('Muse'); }, () => { throw Error('purity'); });
  const report = await pipeline.run(['fast', 'bad', 'offline', 'retry'].map(proxy), []);
  assert.deepEqual(Array.from(report.evaluated, v => [v.node.name, v.node.delayMs]), [['fast', 0], ['retry', 20]]);
  assert.equal(calls.get('offline'), 1);
  assert.equal(calls.get('bad'), 2);
  assert.equal((await pipeline.run([proxy('bad')], [proxy('old')])).preservedPrevious, true);
  config.enableMultiVerify = true;
  let count = 0;
  const multi = new ScreeningPipeline(config, async () => {
    if (++count === 2) throw Error('one lost sample');
    return 0;
  });
  assert.equal((await multi.run([proxy('fast')], [])).evaluated.length, 1);
  assert.equal(count, 4);
});

test('handoff accepts HTTP(S) queries with and without a path, preserves ports and rejects invalid authorities', () => {
  const { HandoffNavigation } = load('web/HandoffNavigation');
  for (const prefix of ['http://muse.ai:8080', 'https://muse.ai:443', 'https://muse.ai']) {
    for (const tail of ['?a=1&b=%2F', '/chat?x=a:b', '/?next=https://example.org/']) {
      const nav = new HandoffNavigation(), url = prefix + tail;
      nav.request(url, 4, undefined, true);
      assert.equal(nav.requestedUrl(), url);
      assert.equal(nav.canReplay(), true);
      assert.equal(nav.matches(prefix + (tail.startsWith('?') ? '/' : '') + tail + '#fragment'), true);
      assert.equal(nav.acceptsError(url, 4), true);
      assert.equal(nav.matches(url + 'x'), false);
      for (const invalid of ['https://muse.ai:65536/', 'https://muse.ai:bad/', 'https://u@muse.ai/', 'https://?q=1']) {
        nav.request(invalid, 5);
        assert.equal(nav.requestedUrl(), url);
      }
    }
  }
});

(async () => {
  const watchdog = setTimeout(() => { throw Error('Cycle 16 test stalled'); }, 30000);
  try {
    for (const { name, run } of tests) {
      await run();
      console.log('PASS ' + name);
    }
    console.log(`Cycle 16 passed ${tests.length} tests`);
  } finally { clearTimeout(watchdog); }
})().catch(error => { console.error(error); process.exitCode = 1; });
