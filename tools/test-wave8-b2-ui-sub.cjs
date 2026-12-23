'use strict';

// Execute production declarations with platform boundaries mocked, without I/O.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.env.ARKWEB_TYPESCRIPT ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = file => fs.readFileSync(path.join(root, file), 'utf8');
const transpile = source => ts.transpileModule(source, { compilerOptions: {
  target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
} }).outputText;

function declarations(file, names, globals = {}) {
  const source = read(file);
  const tree = ts.createSourceFile(file, source, ts.ScriptTarget.Latest, true);
  const wanted = new Set(names);
  const parts = [];
  for (const node of tree.statements) {
    const declared = ts.isVariableStatement(node)
      ? node.declarationList.declarations.map(item => item.name.getText(tree))
      : node.name ? [node.name.getText(tree)] : [];
    if (declared.some(name => wanted.has(name))) {
      parts.push(node.getText(tree));
      declared.forEach(name => wanted.delete(name));
    }
  }
  assert.equal(wanted.size, 0, 'missing declarations: ' + [...wanted]);
  return vm.runInNewContext(transpile(parts.join('\n') + '\nconst selected = { '
    + names.join(', ') + ' };') + '\nselected;', { exports: {}, ...globals });
}

function methods(file, owner, names, globals = {}) {
  const source = read(file).replace(/\bstruct\b/g, 'class');
  const tree = ts.createSourceFile(file, source, ts.ScriptTarget.Latest, true);
  const declaration = tree.statements.find(node => ts.isClassDeclaration(node)
    && node.name.text === owner);
  assert.ok(declaration, owner + ' exists');
  const parts = names.map(name => {
    const member = declaration.members.find(node => node.name?.getText(tree) === name);
    assert.ok(member, owner + '.' + name + ' exists');
    return member.getText(tree);
  });
  return vm.runInNewContext(transpile('class Subject {\n' + parts.join('\n')
    + '\n}') + '\nSubject;', globals);
}

function testJunkBoundaries() {
  const config = declarations('proxy/config/ConfigBuilder.ets', [
    'INFO_JUNK_KEYWORDS', 'INFO_JUNK_URL_MARKERS', 'INFO_JUNK_GROUP_RE',
    'INFO_JUNK_TELEGRAM_RE', 'PLACEHOLDER_SERVERS', 'stripPoolAnnotation',
    'isInfoOrJunkText', 'isInfoOrJunkNode', 'filterRealProxyNodes',
    'isRecoverableProxyNode', 'containsWhitespace'
  ]);
  const good = ['Tokyo集群 01', 'channel.example.com', 'edge-channel.example.com',
    'channel-01', 'mychannel', 'Tokyo群 01', 'Tokyo频道 01',
    '[通知群机场] Tokyo集群 01'];
  for (const name of good) {
    assert.equal(config.isInfoOrJunkText(name), false, 'real node/host: ' + name);
  }
  for (const name of ['TG通知群', 'TG群', 'Telegram Channel', '官网', '剩余流量',
    '到期时间', 't.me/channel', 'https://t.me/channel', '交流群', '【频道】', 'Channel']) {
    assert.equal(config.isInfoOrJunkText(name), true, 'banner: ' + name);
  }
  const real = good.map(name => ({ name, server: 'channel.example.com', port: 443 }));
  const banner = { name: 'TG通知群', server: '203.0.113.4', port: 443 };
  assert.equal(config.filterRealProxyNodes(real), real, 'all-real fast path stays allocation-free');
  assert.deepEqual(Array.from(config.filterRealProxyNodes([...real, banner])), real,
    'mixed pools retain legitimate cluster nodes and drop banners');
  assert.deepEqual(Array.from(config.filterRealProxyNodes([
    { name: '官网', server: '', port: 0 }
  ])), [], 'unusable all-banner pools still fail closed');
  console.log('PASS B2 junk keyword, group and hostname boundaries');
}

testJunkBoundaries();

function testBackgroundDuration() {
  const storage = new Map();
  let heals = 0;
  let hardFreezes = 0;
  const Subject = methods('app/AppCoordinator.ets', 'AppCoordinator',
    ['onAbilityForeground', 'onPageShow'], {
      AppStorage: { get: key => storage.get(key), setOrCreate: (key, value) => storage.set(key, value) },
      Date: { now: () => 20000 },
      BACKGROUND_SOCKET_RECOVERY_MS: 2000, BACKGROUND_SOCKET_HARD_FREEZE_MS: 12000,
      ProxyRuntimeState: { IDLE: 'idle', RUNNING: 'running' },
      CoreServices: { logger: { info() { hardFreezes++; } } }, TAG: 'test'
    });
  const subject = new Subject();
  Object.assign(subject, {
    disposed: false, initialized: true, foregroundLifecycleStarted: false,
    pageVisible: true, pageHiddenAtMs: 0, backgroundHiddenAtMs: 0,
    lastNetworkResumeAt: 19900, pendingCloudDeliveryId: '', cloudPushWarmupDone: false,
    proxySnapshot: { state: 'running' }, automationConfig: { enabled: false },
    proxyManager: { reconcileNetwork() {}, setAppForeground() {} },
    healKernelOnForeground() { heals++; }
  });
  for (const name of ['cancelBackgroundTail', 'resumeBfCacheRelax', 'scheduleCloudPushWarmup',
    'refreshProxyData', 'refreshGateView', 'rearmDeferredSilentUpdateCheck', 'syncTrafficRefresh',
    'releaseKeeperIfIdle', 'markVisibleConversationRead', 'publish', 'maybeAutoUpdateSubscriptions']) {
    subject[name] = () => {};
  }
  function run(stored, explicit, hidden = 0, ability = false) {
    heals = 0;
    hardFreezes = 0;
    Object.assign(subject, { foregroundLifecycleStarted: false, pageVisible: true,
      pageHiddenAtMs: hidden, backgroundHiddenAtMs: 0, lastNetworkResumeAt: 19900 });
    storage.set('muse_background_duration_ms', stored);
    subject[ability ? 'onAbilityForeground' : 'onPageShow'](explicit);
    assert.equal(storage.get('muse_background_duration_ms'), 0, 'duration consumed once');
    return [heals, hardFreezes];
  }
  assert.deepEqual(run(1999), [0, 0]);
  assert.deepEqual(run(2000), [1, 0]);
  assert.deepEqual(run(12000), [1, 1]);
  assert.deepEqual(run(0), [0, 0], 'previous long stay is not replayed');
  assert.deepEqual(run(12000, 500), [0, 0], 'explicit argument takes precedence');
  assert.deepEqual(run(12000, 0), [0, 0], 'explicit zero is not a storage fallback');
  assert.deepEqual(run(500, undefined, 8000), [1, 1], 'page timestamp takes precedence');
  assert.deepEqual(run(12000, undefined, 0, true), [1, 1], 'Ability without timestamps reaches fallback');
  assert.deepEqual(run(0, 12000, 0, true), [1, 1], 'Ability forwards explicit duration');
  for (const invalid of [undefined, NaN, -1, Infinity]) assert.deepEqual(run(invalid), [0, 0]);
  assert.match(read('entryability/EntryAbility.ets'), /coordinator\.onAbilityForeground\(backgroundDurationMs\)/,
    'EntryAbility passes the measured duration');
  console.log('PASS B2 Ability/page/storage duration precedence, thresholds and one-shot consumption');
}

testBackgroundDuration();

async function testAutoRefreshPool() {
  const now = 48 * 3600000;
  const { SubscriptionUpdater } = declarations('proxy/subscription/SubscriptionUpdater.ets', [
    'DEFAULT_INTERVAL_HOURS', 'SUBSCRIPTION_CHECK_IDLE_TTL_MS', 'CHECK_THROTTLE_MS',
    'CHECK_RETRY_BACKOFF_MS', 'LAST_CHECKED_AT_KEY', 'subscriptionDue', 'SubscriptionUpdater'
  ], { Date: { now: () => now }, appLogger: { warn() {} }, redactUrlSecrets: text => text });
  const Subject = methods('app/AppCoordinator.ets', 'AppCoordinator', [
    'reloadKernelAfterSubscriptionUpdate', 'maybeAutoUpdateSubscriptions'
  ], {
    SubscriptionUpdater, ProxyRuntimeState: { RUNNING: 'running' },
    PROXY_LANE_POOL: 'pool', ProxyBusyPolicy: { QUEUE_RETRY: 'queue' },
    ProxyTransitionPriority: { BACKGROUND: 'background' }, proxyTransitionDone: () => ({}),
    CoreServices: { prefs: { getNumber: () => 0, async putNumber() {} }, logger: { warn() {} } }, TAG: 'test'
  });
  async function round(result, state = 'running', changed = true, disposeDuringFetch = false) {
    SubscriptionUpdater.lastCheckAt = 0;
    let digest = 'old';
    let reloads = 0;
    let publishes = 0;
    const toasts = [];
    const subject = new Subject();
    Object.assign(subject, {
      disposed: false, initialized: true, proxySnapshot: { state, verifiedExitReady: true },
      subs: {
        async init() {}, list: () => [{ id: 'sub', name: 'Fixture', updatedAt: 1, updateIntervalHours: 1 }],
        hasRefreshableSource: () => true, getActiveId: () => 'sub',
        async refreshSubscription() {
          if (result.ok && result.fromCache !== true && changed) digest = 'new';
          if (disposeDuringFetch) subject.disposed = true;
          return result;
        }
      },
      proxyManager: {
        getLoadedConfigDigest: () => digest,
        async notifyPoolChanged() { reloads++; return true; }
      },
      lifecycleQueue: { async enqueue(lane, label, callback) { await callback(1); } },
      isKernelBusy: () => false, refreshProxyData() {}, publish() { publishes++; },
      toast: text => toasts.push(text)
    });
    subject.maybeAutoUpdateSubscriptions();
    await SubscriptionUpdater.inFlight;
    await Promise.resolve();
    return { reloads, publishes, toasts };
  }
  const pending = await round({ ok: true });
  assert.equal(pending.reloads, 0, 'verified tunnel is preserved');
  assert.equal(pending.publishes, 1, 'fresh local pool is published');
  assert.match(pending.toasts[0], /重新开启代理后生效/, 'pending apply is visible');
  for (const result of [{ ok: true, fromCache: true, error: 'cache' }, { ok: false, error: 'fetch' }]) {
    assert.deepEqual(await round(result), { reloads: 0, publishes: 0, toasts: [] });
  }
  const same = await round({ ok: true }, 'running', false);
  assert.equal(same.reloads, 0);
  assert.equal(same.toasts.length, 0, 'identical pools do not claim pending changes');
  assert.equal((await round({ ok: true }, 'idle')).reloads, 1, 'other runtimes use queued pool sync');
  assert.deepEqual(await round({ ok: true }, 'running', true, true),
    { reloads: 0, publishes: 0, toasts: [] }, 'disposed coordinator cannot publish stale updates');
  console.log('PASS B2 fresh/cache/unchanged auto-refresh, queued sync and pending-apply notification');
}

function testActiveNodeIdentity() {
  const chain = declarations('proxy/chain/ChainModel.ets',
    ['NAME_DELIMITER', 'TRANSIT_ROLE', 'parseStructuredName']);
  const model = declarations('ui/proxy/NodeListModel.ets', [
    'activeNodeMatchKeys', 'nodeMatchesActiveKeys', 'isNodeMatchingActive'
  ], { parseStructuredName: chain.parseStructuredName });
  for (const role of ['落地出口', '203.0.113.7', 'Custom landing']) {
    const active = role + ' | Airport | Tokyo | ISP';
    assert.deepEqual(Array.from(model.activeNodeMatchKeys(active)), [active, 'Tokyo | ISP']);
    for (const name of [active, 'Tokyo | ISP']) assert.equal(model.isNodeMatchingActive(name, active), true);
    for (const name of [role, 'Airport', 'Tokyo', 'ISP', 'Airport | Tokyo | ISP']) {
      assert.equal(model.isNodeMatchingActive(name, active), false, 'fragment is not a node ID: ' + name);
    }
  }
  assert.equal(model.isNodeMatchingActive('Plain | Name', 'Plain | Name'), true);
  assert.equal(model.isNodeMatchingActive('Name', 'Plain | Name'), false);
  assert.equal(model.isNodeMatchingActive('Tokyo', 'Landing | Airport | Tokyo'), true);
  assert.equal(model.isNodeMatchingActive('Tokyo', 'Landing|Airport|Tokyo'), false,
    'bare pipes are not structured-name delimiters');
  assert.equal(model.isNodeMatchingActive('', ''), false);
  console.log('PASS B2 exact chain and complete leaf identity without token highlights');
}

function testExplorerEmptyState() {
  const Subject = methods('ui/proxy/NodeExplorerView.ets', 'NodeExplorerView', [
    'hasActiveExplorerFilter', 'isFilterEmptyState', 'emptyStateTitle', 'emptyStateHint',
    'runRecoveryAction', 'showAllNodes'
  ], { animateAt120Hz: (context, duration, curve, callback) => callback(),
    CHIP_ANIM_MS: 1, curves: { responsiveSpringMotion() {} } });
  const subject = new Subject();
  let subscriptionRequests = 0;
  Object.assign(subject, {
    nodes: [{ name: 'Tokyo' }], countryKey: 'all', debouncedSearch: '', searchText: '',
    availableOnly: false, resultCount: 0, timedOutRows: [], lifecycleEpoch: 1, disposed: false,
    getUIContext() {}, clearSearchDebounce() {},
    onRequestAutoScreen() { subscriptionRequests++; }
  });
  for (const filter of [{ countryKey: 'US' }, { debouncedSearch: 'missing', searchText: 'missing' },
    { availableOnly: true }]) {
    Object.assign(subject, { countryKey: 'all', searchText: '', debouncedSearch: '', availableOnly: false }, filter);
    assert.equal(subject.isFilterEmptyState(), true);
    assert.equal(subject.emptyStateTitle(), '无匹配节点');
    assert.match(subject.emptyStateHint(), /清空筛选/);
    subject.runRecoveryAction();
    assert.equal(subject.countryKey, 'all');
    assert.equal(subject.searchText, '');
    assert.equal(subject.debouncedSearch, '');
    assert.equal(subject.availableOnly, false);
  }
  assert.equal(subscriptionRequests, 0, 'clearing a filter never opens subscriptions or runs a scan');
  subject.nodes = [];
  assert.equal(subject.isFilterEmptyState(), false);
  assert.match(subject.emptyStateHint(), /订阅/);
  subject.runRecoveryAction();
  assert.equal(subscriptionRequests, 1, 'truly empty pools keep subscription recovery');
  assert.match(read('ui/proxy/NodeExplorerView.ets'),
    /Button\(this\.hasActiveExplorerFilter\(\) \? '清空筛选'[\s\S]*?\.onClick\(\(\) => this\.showAllNodes\(\)\)/,
    'visible clear-filter CTA reaches the tested reset handler');
  console.log('PASS B2 search/region/availability empty states and clear-filter action');
}

testActiveNodeIdentity();
testExplorerEmptyState();
testAutoRefreshPool().catch(error => { console.error(error); process.exitCode = 1; });
