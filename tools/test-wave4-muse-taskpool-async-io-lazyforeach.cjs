'use strict';
// Production parsers and registry run with controllable OS boundaries. No network/device data.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const vm = require('node:vm');
const ts = require(process.env.ARKWEB_TYPESCRIPT || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript');
const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = file => fs.readFileSync(path.join(root, file + '.ets'), 'utf8');
const deferred = () => {
  let resolve;
  const promise = new Promise(done => { resolve = done; });
  return { promise, resolve };
};
const disk = new Map();
const io = {
  OpenMode: { CREATE: 1, READ_WRITE: 2, TRUNC: 4 },
  async access(file) { return disk.has(file); },
  async mkdir(file) { disk.set(file, ''); },
  async open(file) { return { fd: file }; },
  async write(file, text) { disk.set(file, text); return Buffer.byteLength(text); },
  async readText(file) { if (!disk.has(file)) throw Error('ENOENT'); return disk.get(file); },
  async fsync() {}, async close() {},
  async rename(from, to) { assert(disk.has(from)); disk.set(to, disk.get(from)); disk.delete(from); },
  async unlink(file) { disk.delete(file); }
};
const gate = { protected: true, open: true, waiting: false,
  generation() { return 1; },
  isProtected() { return this.protected; }, isOpen() { return this.open; },
  isWaitingForRoute() { return this.waiting; } };
const yaml = 'proxies:\n  - name: Tokyo\n    type: ss\n    server: node.example.test\n    port: 443\n';
let ingressPort = 31999, creates = 0, destroyed = 0;
let response = () => ({ responseCode: 200, header: {}, result: yaml });
let normalize = input => ({ ok: true, yaml: input.body, providers: [] });
const requests = [];
let tasks = [], rejectTask = false;
const taskpool = {
  Priority: { HIGH: 1 },
  GenericsTask: class { constructor(fn, ...args) { this.fn = fn; this.args = args; } },
  async execute(task, priority) {
    assert.equal(priority, this.Priority.HIGH);
    tasks.push(task);
    if (rejectTask) throw Error('worker rejected');
    // Re-evaluate in a separate global environment: captured locals are unavailable.
    const context = vm.createContext({
      SubscriptionLoader_1: loader,
      Subscriptions_1: subscriptionsModule,
      parseSubscriptionYaml: loader.parseSubscriptionYaml,
      parseSubscriptionTextFallback: loader.parseSubscriptionTextFallback
    });
    const fn = vm.runInContext('(' + task.fn.toString() + ')', context);
    return structuredClone(fn(...structuredClone(task.args)));
  }
};
const arkts = { taskpool };
const log = { debug() {}, info() {}, warn() {}, error() {} };
const originalLoad = Module._load;
Module._load = function(name, parent, main) {
  if (name === '@kit.CoreFileKit') return { fileIo: io };
  if (name === '@kit.ArkTS') return arkts;
  if (name === '@kit.NetworkKit') return { http: {
    RequestMethod: { GET: 'GET' }, HttpDataType: { STRING: 1 },
    createHttp() {
      creates++;
      return { async request(url, options) {
        requests.push({ url, options });
        assert.deepEqual(options.usingProxy, { host: '127.0.0.1', port: 31999, exclusionList: [] });
        return response(url);
      }, destroy() { destroyed++; } };
    }
  } };
  if (name === 'libmihomo.so') return { default: { webEgressPort: () => ingressPort } };
  if (name.endsWith('/WebEgressGate')) return { WebEgressGate: gate };
  if (name.endsWith('/MihomoCore')) return { MihomoCore: {
    async normalizeSubscriptionAsync(text) { return JSON.stringify(normalize(JSON.parse(text))); }
  } };
  if (name.endsWith('/SafeLogger')) return { appLogger: log };
  if (name.endsWith('/FrameRateHelper')) return { DisplaySync120HzBooster: class { stop() {} } };
  if (name.endsWith('/ProxyUiWidgets') || name.endsWith('/DesignTokens') || name === '@kit.ArkUI') return {};
  return originalLoad.call(this, name, parent, main);
};
require.extensions['.ets'] = (module, file) => {
  let text = fs.readFileSync(file, 'utf8').replace(/^@Concurrent\s*$/gm, '').replace(/^@Observed\s*$/gm, '');
  if (file.endsWith('NodeExplorerView.ets')) {
    text = text.replace(/\r\n/g, '\n').replace(/@Reusable\n@Component\nstruct NodeExplorerLazyRow[\s\S]*?\n}/, '')
      .replace('@Component\nexport struct NodeExplorerView', 'export class NodeExplorerView')
      .replace(/@(Prop|Watch|StorageProp|State)\b(?:\([^)]*\))?/g, '')
      .replace(/new Scroller\(\)/g, '{}').replace('= isProxyUiDark();', '= false;')
      .split('  @Builder')[0] + '\n}';
  }
  module._compile(ts.transpileModule(text, {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, file);
};
const load = file => require(path.join(root, file + '.ets'));
const loader = load('proxy/subscription/SubscriptionLoader');
const { SubscriptionLoader: Loader } = loader;
const subscriptionsModule = load('proxy/subscription/Subscriptions');
const { Subscriptions } = subscriptionsModule;
const view = load('ui/proxy/NodeExplorerView');
const { ProxySettingsStore } = load('proxy/core/ProxySettings');
const cases = [];
const test = (name, run) => cases.push({ name, run });

test('async-only storage surfaces and memory-only diagnostic UI reads', () => {
  for (const file of ['profiles/ProfileRepository', 'proxy/core/ProxyDiagnostics', 'proxy/subscription/Subscriptions']) {
    assert.doesNotMatch(read(file), /fileIo\.\w+Sync\s*\(/, file);
  }
  const diagnostics = read('proxy/core/ProxyDiagnostics');
  for (const method of ['list', 'count', 'exportText']) {
    const body = diagnostics.match(new RegExp('^  ' + method + '\\([\\s\\S]*?^  }', 'm'));
    assert(body, method);
    assert.doesNotMatch(body[0], /fileIo|flush\(|loadFromDisk/);
  }
});

test('64 KiB threshold, isolated concurrent entries, clone parity and Node fallback', async () => {
  tasks = [];
  const expected = Loader.parseYaml(yaml);
  assert.deepEqual(await loader.parseSubscriptionYamlAsync(yaml), expected);
  assert.equal(tasks.length, 0);
  const large = yaml + '# ' + 'x'.repeat(loader.SUBSCRIPTION_PARSE_OFFLOAD_CHARS);
  const largeExpected = Loader.parseYaml(large);
  assert.deepEqual(await loader.parseSubscriptionYamlAsync(large), largeExpected);
  assert.equal(tasks.length, 1);
  const worker = load('proxy/subscription/ProxyParserTask');
  assert.deepEqual(await worker.parseLargeFallback(large), loader.parseSubscriptionTextFallback(large));
  const source = read('proxy/subscription/ProxyParserTask');
  for (const body of source.matchAll(/@Concurrent\s+export function[^]*?\n}/g)) {
    assert.doesNotMatch(body[0], /\bthis\b|=>|taskpool|fileIo|AppStorage|UIContext/);
  }
  assert.doesNotMatch(source, /from ['"][^'"]*(?:ui\/|WebEgressGate|ProxyManager)/);
  assert.doesNotMatch(source, /\bthis\b|new Subscriptions\b/);
  arkts.taskpool = undefined;
  assert.deepEqual(await worker.parseLargeYaml(large), largeExpected);
  arkts.taskpool = taskpool;
  rejectTask = true;
  await assert.rejects(worker.parseLargeYaml(large), /worker rejected/);
  rejectTask = false;
});

test('P0-3 closed, unprotected, handoff and invalid ingress reject before creating HTTP', async () => {
  for (const state of [{ open: false }, { waiting: true }]) {
    Object.assign(gate, { open: true, protected: true, waiting: false }, state);
    const before = creates;
    assert.equal((await Loader.fetchAndParse('https://public.example.test/list')).ok, false);
    assert.equal(creates, before);
  }
  Object.assign(gate, { open: true, protected: true, waiting: false });
  for (const port of [0, -1, 65536, NaN, 1.5]) {
    ingressPort = port;
    const before = creates;
    assert.equal((await Loader.fetchAndParse('https://public.example.test/list')).ok, false);
    assert.equal(creates, before);
  }
  ingressPort = 31999;
});

test('large cache codecs and pool merges match pure results without leaking mutable registry objects', async () => {
  const worker = load('proxy/subscription/ProxyParserTask');
  const data = Loader.parseYaml(yaml);
  const json = await worker.serializeLargeCache(yaml, data);
  assert.equal(json, subscriptionsModule.serializeParsedSubscriptionCache(yaml, data));
  assert.deepEqual(await worker.deserializeLargeCache(json, yaml), data);
  assert.equal(await worker.deserializeLargeCache(json, yaml + '# changed'), null);
  assert.equal(await worker.deserializeLargeCache('{partial', yaml), null);
  const inputs = [{ subscriptionName: 'first', data }, { subscriptionName: 'second', data }];
  const before = structuredClone(inputs);
  assert.deepEqual(await worker.mergeLargePool(inputs), subscriptionsModule.mergeSubscriptionPools(inputs));
  assert.deepEqual(inputs, before, 'workers do not mutate their source pools');
  const subs = new Subscriptions(null, '/large-cache', log);
  await subs.init();
  subs.records = [{ id: 'one', name: 'fixture', url: '', enabled: true }];
  subs.activeId = 'one';
  const large = yaml + '# ' + 'x'.repeat(loader.SUBSCRIPTION_PARSE_OFFLOAD_CHARS);
  disk.set(subs.cachePath('one'), large);
  const count = tasks.length;
  assert.equal((await subs.getActiveData()).proxies.length, 1);
  assert(tasks.length >= count + 2, 'large YAML parse and cache serialization execute in tasks');
  subs.dataCache.clear();
  const warm = tasks.length;
  assert.equal((await subs.getActiveData()).proxies.length, 1);
  assert.equal(tasks.length, warm + 1, 'large cache hit offloads its JSON decode and fingerprint validation');
});

test('P0-3 every successful request uses ingress and failure text never exposes URL secrets', async () => {
  const before = destroyed;
  assert.equal((await Loader.fetchAndParse('https://public.example.test/list')).ok, true);
  assert.equal(destroyed, before + 1);
  response = () => { throw Error('https://private.example.test/path?credential=fixture'); };
  const failed = await Loader.fetchAndParse('https://public.example.test/list');
  assert.equal(failed.ok, false);
  assert.doesNotMatch(failed.error, /private|credential|fixture/);
  assert.equal(destroyed, before + 2);
  response = () => ({ responseCode: 200, header: {}, result: yaml });
});

test('provider SSRF/IP rejection precedes dispatch and provider handoff stays closed', async () => {
  for (const url of ['http://127.0.0.1/x', 'http://10.0.0.1/x', 'http://localhost/x',
    'http://2130706433/x', 'http://[::ffff:127.0.0.1]/x', 'http://[fe80::1]/x', 'file:///local']) {
    normalize = () => ({ ok: true, yaml: '', providers: [{ name: 'fixture', url }] });
    const before = creates;
    const result = await Loader.parsePasted(yaml);
    assert.equal(result.ok, false, url);
    assert.match(result.error, /url rejected/);
    assert.equal(creates, before);
  }
  normalize = () => {
    gate.waiting = true;
    return { ok: true, yaml: '', providers: [{ name: 'fixture', url: 'https://public.example.test/provider' }] };
  };
  const before = creates;
  assert.equal((await Loader.parsePasted(yaml)).ok, false);
  assert.equal(creates, before);
  gate.waiting = false;
  normalize = input => input.providers.length ? { ok: true, yaml, providers: [] } :
    { ok: true, yaml: '', providers: [{ name: 'fixture', url: 'https://public.example.test/provider' }] };
  assert.equal((await Loader.parsePasted(yaml)).ok, true);
  assert.equal(creates, before + 1);
  normalize = input => ({ ok: true, yaml: input.body, providers: [] });
});

async function removableSubscription(directory) {
  const stored = new Map();
  const subs = new Subscriptions({ getString: (key, fallback) => stored.get(key) ?? fallback,
    async putStringDurable(key, value) { stored.set(key, value); } }, directory, log);
  await subs.init();
  subs.records = [{ id: 'one', name: 'fixture', url: '', enabled: true }];
  subs.activeId = 'one';
  return subs;
}

test('remove during disk read cannot publish data, resurrect files or warm a parsed sibling', async () => {
  const subs = await removableSubscription('/fixture');
  const path = subs.cachePath('one');
  disk.set(path, yaml);
  const pending = deferred(), entered = deferred(), readText = io.readText;
  io.readText = async file => {
    if (file === path) { entered.resolve(); return pending.promise; }
    return readText(file);
  };
  const read = subs.getActiveData();
  await entered.promise;
  await subs.remove('one');
  pending.resolve(yaml);
  assert.equal(await read, null);
  assert.equal(subs.dataCache.size, 0);
  assert.equal(disk.has(path), false);
  assert.equal(disk.has(subs.parsedCachePath('one')), false);
  io.readText = readText;
});

test('independent port saves start together and settle only after both writes', async () => {
  const waits = [deferred(), deferred()], calls = [];
  const store = new ProxySettingsStore({ putNumber(key, value) {
    calls.push([key, value]); return waits[calls.length - 1].promise;
  } }, log);
  let finished = false;
  const save = store.savePorts(7890, 9090).then(() => { finished = true; });
  assert.equal(calls.length, 2);
  waits[0].resolve(); await Promise.resolve();
  assert.equal(finished, false);
  waits[1].resolve(); await save;
  assert.equal(store.getCached().mixedPort, 7890);
  assert.equal(store.getCached().controllerPort, 9090);
});

test('remove waits for an in-flight rename and cannot leave a late raw or parsed file', async () => {
  const subs = await removableSubscription('/rename-race');
  subs.beginRequest('one');
  const entered = deferred(), pending = deferred(), rename = io.rename;
  const path = subs.cachePath('one');
  io.rename = async (from, to) => {
    if (to === path) { entered.resolve(); await pending.promise; }
    return rename(from, to);
  };
  try {
    const write = subs.writeRawYaml('one', yaml, Loader.parseYaml(yaml));
    await entered.promise;
    const removal = subs.remove('one');
    await Promise.resolve();
    pending.resolve();
    await Promise.all([write, removal]);
    for (const file of [path, path + '.tmp', subs.parsedCachePath('one'), subs.parsedCachePath('one') + '.tmp']) {
      assert.equal(disk.has(file), false, file);
    }
    assert.equal(subs.dataCache.size, 0);
    assert.equal(subs.fileWrites.size, 0, 'settled queues retain no subscription paths');
  } finally { io.rename = rename; }
});

test('short async writes preserve the last-known-good file and release the writer queue', async () => {
  const subs = new Subscriptions(null, '/short-write', log);
  await subs.init();
  subs.beginRequest('one');
  const path = subs.cachePath('one');
  disk.set(path, 'previous');
  const write = io.write;
  io.write = async (file, text) => { disk.set(file, text.slice(0, 3)); return 3; };
  assert.equal(await subs.writeRawYaml('one', yaml), false);
  assert.equal(disk.get(path), 'previous');
  assert.equal(disk.has(path + '.tmp'), false);
  io.write = write;
  assert.equal(await subs.writeRawYaml('one', yaml), true);
  assert.equal(disk.get(path), yaml);
  assert.equal(subs.fileWrites.size, 0);
});

function explorerFixture() {
  const explorer = new view.NodeExplorerView();
  explorer.getUIContext = () => ({ postFrameCallback() {} });
  const base = Loader.parseYaml(yaml).proxies[0];
  explorer.nodes = [10, 20, 30, 0].map((delayMs, index) => ({ ...base, delayMs,
    name: 'n' + index, alive: delayMs > 0, lines: ['private fixture'] }));
  explorer.activeNodeName = 'n0';
  explorer.rebuildDataSource(true);
  return explorer;
}

test('view coalesces transient states across both windows without filtering or replacing rows', async () => {
  const explorer = explorerFixture();
  const { primarySource: main, timeoutSource: drawer } = explorer;
  const before = [main.getData(0), main.getData(1), main.getData(2), drawer.getData(0)];
  const detached = before.map(row => row.node);
  const displays = before.map(row => row.display);
  const changes = [];
  for (const source of [main, drawer]) {
    source.replaceAll = () => assert.fail('no membership rebuild');
    source.registerDataChangeListener({ onDataReloaded() { assert.fail('no reload'); },
      onDataChange(index) { changes.push(source.getData(index).node.name); } });
  }
  explorer.rebuildDataSource = () => assert.fail('no structural rebuild');
  const window = explorer.visibleRows;
  const buckets = explorer.bucketRows;
  explorer.pingingNodeNames = ['n1', 'n3'];
  explorer.scheduleRowRefresh();
  explorer.scheduleRowRefresh();
  await Promise.resolve();
  assert.deepEqual(changes.splice(0), ['n1', 'n3']);
  assert.equal(before[1].display.pinging, true);
  assert.equal(before[3].display.pinging, true);
  assert.equal(before[0].node, detached[0]);
  assert.equal(before[2].display, displays[2]);
  explorer.activeNodeName = 'n1';
  explorer.onActiveNodeChanged();
  await Promise.resolve();
  assert.deepEqual(changes.splice(0), ['n0', 'n1']);
  assert.equal(before[0].display.visual.active, false);
  assert.equal(before[1].display.visual.active, true);
  explorer.pendingActiveId = view.nodeExplorerIdentity(explorer.nodes[3]);
  explorer.scheduleRowRefresh();
  await Promise.resolve();
  assert.deepEqual(changes.splice(0), ['n1', 'n3']);
  explorer.activeNodeName = 'n3';
  explorer.onActiveNodeChanged();
  await Promise.resolve();
  assert.equal(explorer.pendingActiveId, '');
  assert.deepEqual(changes, [], 'host echo does not repaint the optimistic state');
  assert.equal(before[2].node, detached[2]);
  for (const field of ['batchTesting', 'darkMode']) {
    explorer[field] = true;
    explorer.scheduleRowRefresh();
    await Promise.resolve();
    assert.deepEqual(changes.splice(0), ['n0', 'n1', 'n2', 'n3']);
    assert.ok(before.every(row => row.display[field]));
    explorer.scheduleRowRefresh();
    await Promise.resolve();
    assert.deepEqual(changes, []);
  }
  assert.equal(window, explorer.visibleRows);
  assert.equal(buckets, explorer.bucketRows);
  assert.equal(main.getData(2), before[2]);
  assert.equal(drawer.getData(0), before[3]);
  explorer.pingingNodeNames = [];
  explorer.scheduleRowRefresh();
  explorer.lifecycleEpoch++;
  await Promise.resolve();
  assert.deepEqual(changes, [], 'an unmounted generation never repaints');
  for (const field of ['pingingNodeName', 'pingingNodeNames', 'batchTesting', 'darkMode', 'pendingActiveId']) {
    assert.match(read('ui/proxy/NodeExplorerView'), new RegExp(`@Watch\\('scheduleRowRefresh'\\) (?:private )?${field}:`));
  }
});

test('measured changes bypass sorting when order holds; reordering and availability still repartition', () => {
  const explorer = explorerFixture();
  const source = explorer.primarySource;
  const before = source.slice(0, 3);
  const changes = [];
  let reloads = 0;
  source.registerDataChangeListener({ onDataChange(index) { changes.push(index); }, onDataReloaded() { reloads++; } });
  const initialPartition = explorer.primaryRowsAll;
  const initialBuckets = explorer.bucketRows;
  const originalReplace = source.replaceAll.bind(source);
  source.replaceAll = () => assert.fail('stable measurements must not diff all keys');
  explorer.nodes[1].delayMs = 21;
  explorer.rebuildDataSource(false);
  assert.equal(source.getData(1).node.delayMs, 21);
  assert.equal(source.getData(1).display.visual.delayText, '21 ms');
  assert.equal(explorer.lastNodesSource[1].delayMs, 21);
  assert.equal(explorer.visibleRows[1].delayMs, 21);
  assert.equal(explorer.primaryRowsAll, initialPartition);
  assert.equal(explorer.bucketRows, initialBuckets);
  assert.equal(source.getData(0).node, before[0]);
  assert.equal(source.getData(2).node, before[2]);
  explorer.nodes = explorer.nodes.map(node => ({ ...node }));
  explorer.rebuildDataSource(false);
  assert.deepEqual(changes, [1]);
  assert.equal(reloads, 0);
  source.replaceAll = originalReplace;
  explorer.nodes[1].delayMs = 8;
  explorer.rebuildDataSource(false);
  assert.deepEqual(source.slice(0, 3).map(node => node.name), ['n1', 'n0', 'n2']);
  assert.equal(source.getData(1).node, before[0]);
  explorer.nodes[1].delayMs = 0;
  explorer.rebuildDataSource(false);
  assert.equal(source.totalCount(), 2);
  assert.equal(explorer.timeoutSource.totalCount(), 2);
  assert.equal(reloads, 2);
});

test('5000-node view model retains 39/40 node and display references and defers off-page measurements', async () => {
  const explorer = explorerFixture();
  const base = explorer.nodes[0];
  explorer.nodes = Array.from({ length: 5000 }, (_, index) => ({ ...base,
    name: 'Node ' + index, delayMs: 10 + 3 * index, regionCode: index % 2 ? 'JP' : 'US' }));
  const apply = explorer.applyRebuiltPartition.bind(explorer);
  await new Promise(resolve => {
    explorer.applyRebuiltPartition = (...args) => { apply(...args); resolve(); };
    explorer.rebuildDataSource(true);
  });
  const source = explorer.primarySource;
  assert.equal(explorer.resultCount, 5000);
  assert.equal(source.totalCount(), 40);
  const nodes = source.slice(0, 40);
  const displays = nodes.map((_, index) => source.getData(index).display);
  const changes = [];
  source.registerDataChangeListener({ onDataChange(index) { changes.push(index); }, onDataReloaded() {} });
  explorer.rebuildDataSourceInBatches = () => assert.fail('no filter batches for stable measurements');
  explorer.applyRebuiltPartition = () => assert.fail('no partition for stable measurements');
  explorer.nodes[7].delayMs++;
  explorer.nodes[60].delayMs++;
  explorer.nodes[4999].delayMs++;
  explorer.rebuildDataSource(false);
  assert.deepEqual(changes, [7]);
  assert.equal(nodes.filter((node, index) => node === source.getData(index).node).length, 39);
  assert.equal(displays.filter((display, index) => display === source.getData(index).display).length, 39);
  assert.equal(explorer.primaryRowsAll[4999].delayMs, explorer.nodes[4999].delayMs);
  explorer.expandVisibleRows();
  assert.equal(source.getData(60).node.delayMs, explorer.nodes[60].delayMs);
  explorer.nodes[60].delayMs++;
  assert.notEqual(source.getData(60).node.delayMs, explorer.nodes[60].delayMs, 'caller mutation is detached');
});

test('stable updates match a fresh view across filtered, tied, untested and timeout rows', () => {
  const explorer = explorerFixture();
  const base = explorer.nodes[0];
  const original = Array.from({ length: 90 }, (_, index) => ({ ...base, name: 'N' + index,
    delayMs: index % 7 === 0 ? -1 : index % 11 === 0 ? 0 : 10 + index, regionCode: index % 2 ? 'JP' : 'US' }));
  for (const country of ['all', 'JP']) {
    for (const available of [true, false]) {
      explorer.nodes = original.map(node => ({ ...node }));
      explorer.countryKey = country;
      explorer.availableOnly = available;
      explorer.rebuildDataSource(true);
      for (const [index, delayMs] of [[38, 49], [4, 12], [2, 12], [7, 8], [33, 57], [31, 0], [0, 1], [6, -1]]) {
        explorer.nodes[index].delayMs = delayMs;
        explorer.nodes[index].alive = delayMs > 0;
        explorer.rebuildDataSource(false);
        const rebuilt = explorerFixture();
        Object.assign(rebuilt, { countryKey: country, availableOnly: available, nodes: explorer.nodes });
        rebuilt.rebuildDataSource(true);
        for (const key of ['primaryRowsAll', 'visibleRows', 'timedOutRows', 'bucketRows']) {
          assert.deepEqual(explorer[key], rebuilt[key], country + '/' + available + '/' + key);
        }
        assert.deepEqual(explorer.primarySource.slice(0, 40), rebuilt.primarySource.slice(0, 40));
      }
    }
  }
});

test('scrolling reverts a transient structural patch even if the feed returns to its last snapshot', async () => {
  const explorer = explorerFixture();
  const stable = explorer.visibleRows[2];
  explorer.listScrolling = true;
  explorer.nodes[0].delayMs = 70;
  explorer.rebuildDataSource(false);
  assert.equal(explorer.visibleRows[0].delayMs, 70);
  assert.equal(explorer.visibleRows[2], stable);
  explorer.nodes[0].delayMs = 10;
  explorer.onNodeListScrollStop();
  await Promise.resolve();
  assert.equal(explorer.primarySource.getData(0).node.delayMs, 10);
  assert.equal(explorer.visibleRows[0].delayMs, 10);
});

test('scroll-time measurements never borrow a duplicate endpoint from the other window', () => {
  const explorer = explorerFixture();
  const first = explorer.nodes[0];
  explorer.nodes = [first, { ...first, delayMs: 0, alive: false }];
  explorer.rebuildDataSource(true);
  explorer.listScrolling = true;
  explorer.nodes = [{ ...first, delayMs: 100 }];
  explorer.rebuildDataSource(false);
  assert.equal(explorer.primarySource.getData(0).node.delayMs, 10);
  assert.equal(explorer.timeoutSource.getData(0).node.delayMs, 0);
});

test('row actions reject stale, ambiguous and disposed endpoints without misdirecting a tap', () => {
  const explorer = explorerFixture();
  const row = explorer.primarySource.getData(1).node;
  const actions = [];
  explorer.onSelectNode = name => actions.push('select ' + name);
  explorer.onPingNode = name => actions.push('ping ' + name);
  const act = () => { explorer.selectNode(row); explorer.pingRow(row); };
  explorer.nodes[1].delayMs++;
  act();
  assert.deepEqual(actions.splice(0), ['select n1', 'ping n1']);
  assert.ok(explorer.pendingActiveId);
  explorer.nodes.push({ ...explorer.nodes[1], port: 80 });
  explorer.refreshActiveRow();
  assert.equal(explorer.pendingActiveId, '');
  assert.equal(explorer.pendingActiveTimer, -1);
  act();
  explorer.nodes[1] = explorer.nodes.pop();
  act();
  explorer.nodes[1] = { ...row };
  explorer.disposed = true;
  act();
  assert.deepEqual(actions, []);
});

test('presentation-only changes invalidate exactly one observed row and keep keys', () => {
  const source = new view.NodeExplorerDataSource();
  const base = Loader.parseYaml(yaml).proxies[0];
  const nodes = ['a', 'b', 'c'].map(name => ({ ...base, name, lines: ['private fixture'] }));
  source.replaceAll(nodes, ['a', 'b', 'c']);
  const before = nodes.map((_, index) => source.getData(index).node);
  const key = source.getData(1).key;
  const changes = [];
  source.registerDataChangeListener({ onDataReloaded() { assert.fail('no reload'); },
    onDataChange(index) { changes.push(index); } });
  const ping = node => node.name === 'b' ? 'b:ping' : node.name;
  source.refreshPresentation(ping);
  source.refreshPresentation(ping);
  assert.deepEqual(changes, [1]);
  assert.equal(source.getData(1).key, key);
  assert.equal(source.getData(0).node, before[0]);
  assert.notEqual(source.getData(1).node, before[1]);
  assert.equal(source.getData(2).node, before[2]);
  source.replaceAll(nodes);
  assert.doesNotMatch(source.getData(0).snapshot, /private fixture/);
  assert.match(read('ui/proxy/NodeExplorerView'), /@Reusable\s+@Component\s+struct NodeExplorerLazyRow/);
});

test('5000 lazy rows use unique stable identities and observed equal-count updates', () => {
  const { NodeExplorerDataSource: Source, nodeExplorerIdentity, nodeExplorerKeyParts } = view;
  const base = Loader.parseYaml(yaml).proxies[0];
  const nodes = Array.from({ length: 5000 }, (_, i) => ({ ...base, server: 'n' + i + '.example.test' }));
  nodes[1] = { ...nodes[0] };
  const component = read('ui/proxy/NodeExplorerView');
  const source = new Source();
  let reloads = 0, changes = 0;
  const listener = { onDataReloaded() { reloads++; }, onDataChange() { changes++; } };
  source.registerDataChangeListener(listener); source.registerDataChangeListener(listener);
  source.replaceAll(nodes);
  assert.equal(source.totalCount(), 5000);
  assert.equal(new Set(Array.from({ length: 5000 }, (_, i) => source.getData(i).key)).size, 5000);
  const retained = source.getData(2), key = retained.key;
  const unchangedNode = retained.node;
  source.replaceAll(nodes.map(node => ({ ...node })));
  assert.equal(retained.node, unchangedNode);
  assert.equal(changes, 0, 'unchanged observed rows emit no onDataChange notifications');
  source.replaceAll(nodes.map(node => ({ ...node, delayMs: 42, alive: true })));
  assert.equal(source.getData(2), retained);
  assert.equal(retained.key, key);
  assert.equal(retained.node.delayMs, 42);
  assert.notEqual(nodeExplorerIdentity(nodes[0]), nodeExplorerIdentity(nodes[2]),
    'same-name nodes on different endpoints have distinct business identities');
  assert.equal(reloads, 1, 'equal visible keys update retained rows without a full reload');
  assert.equal(changes, 5000, 'changed row states notify by index');
  source.replaceAll([nodes[2]]);
  assert.equal(source.getData(0), retained, 'filter/reorder keeps the retained row object');
  assert.equal(source.getData(0).key, key, 'filter/reorder retains business identity');
  assert.equal(reloads, 2, 'filtered membership publishes a reload while retaining its row');
  source.replaceAll([nodes[3]]);
  assert.equal(source.getData(0).node.server, nodes[3].server, 'equal counts notify new membership');
  assert.equal(reloads, 3);
  source.unregisterDataChangeListener(listener);
  source.replaceAll([]);
  assert.equal(reloads, 3);
  const delimitersA = { ...base, airport: 'a|b', name: 'c' };
  const delimitersB = { ...base, airport: 'a', name: 'b|c' };
  assert.notEqual(nodeExplorerIdentity(delimitersA), nodeExplorerIdentity(delimitersB),
    'length-prefixed identities cannot collide on embedded delimiters');
  assert.notEqual(nodeExplorerKeyParts(['1', '23']), nodeExplorerKeyParts(['12', '3']));
  assert.notEqual(nodeExplorerKeyParts([1, null, undefined]), nodeExplorerKeyParts(['1', 'null', 'undefined']),
    'typed nullish and non-string values remain distinct');
  source.replaceAll([delimitersA, delimitersA, delimitersB]);
  assert.equal(new Set(Array.from({ length: 3 }, (_, i) => source.getData(i).key)).size, 3,
    'duplicate identities receive unique ordinal row keys');
  assert.match(component, /listener\.onDataChange\(changedIndices\[i\]\)/);
  const identityBody = component.match(/export function nodeExplorerIdentity\([\s\S]*?\n}/)[0];
  const replaceBody = component.match(/replaceAll\(next: Array<ProxyNode>[\s\S]*?\n  }/)[0];
  assert.doesNotMatch(identityBody, /JSON\.stringify/);
  assert.doesNotMatch(replaceBody, /JSON\.stringify/);
  assert.match(component, /patchRowsByIdentity/);
  assert.doesNotMatch(component, /latestByName|patchRowsByName/);
  assert.doesNotMatch(component, /onRowVisualChanged/);
  assert.equal((component.match(/LazyForEach\(this\.(?:primarySource|timeoutSource)/g) || []).length, 2);
  assert.equal((component.match(/\.cachedCount\(8\)/g) || []).length, 2);
  assert.match(component, /@ObjectLink model: NodeExplorerRowState/);
  assert.match(component, /scrollToIndex\(index, true, ScrollAlign.CENTER\)/);
  assert.match(component, /this\.publishVisibleWindows\(\)/);
  assert.match(component, /DisplaySync120HzBooster/);
  assert.match(component, /FRAME_BOOST_SCROLL_MS/);
  assert.match(component, /FRAME_BOOST_SCROLL_COALESCE_MS/);
  assert.match(component, /shouldAllowScrollBoost\(this\.appForeground, this\.scrollVisibleRatio\)/);
  assert.match(component, /aboutToDisappear\(\): void \{\s*this\.scrollBooster\.stop\(\)/);
  assert.equal((component.match(/\.onDidScroll\(\(\) => this\.boostForInnerScroll\(\)\)/g) || []).length, 1,
    'the horizontal chip scroll requests the coalesced boost directly');
  assert.equal((component.match(/\.onDidScroll\(\(\) => this\.onNodeListDidScroll\(\)\)/g) || []).length, 2,
    'both node lists request the coalesced boost and defer structural rebuilds');
  assert.equal((component.match(/\.onScrollStop\(\(\) => this\.scrollBooster\.stop\(\)\)/g) || []).length, 1);
  assert.equal((component.match(/\.onScrollStop\(\(\) => this\.onNodeListScrollStop\(\)\)/g) || []).length, 2);
});

let finished = false;
process.on('beforeExit', () => { if (!finished && !process.exitCode) throw Error('Wave 4 fixture did not settle'); });
(async () => {
  try {
    for (const { name, run } of cases) { await run(); console.log('PASS ' + name); }
    finished = true;
    console.log('Wave 4 Muse: ' + cases.length + ' behavioral checks passed.');
  } finally { Module._load = originalLoad; }
})().catch(error => { console.error(error.stack); process.exitCode = 1; });
