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
  async function round(result, state = 'running', changed = true, invalidateAt = '') {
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
          if (invalidateAt === 'dispose-fetch') subject.disposed = true;
          if (invalidateAt === 'replace-fetch' || invalidateAt === 'replace-reenter') {
            subject.subs = { async init() {}, list: () => [] };
            if (invalidateAt === 'replace-reenter') subject.maybeAutoUpdateSubscriptions();
          }
          return result;
        }
      },
      proxyManager: {
        getLoadedConfigDigest: () => digest,
        async notifyPoolChanged() {
          reloads++;
          if (invalidateAt === 'dispose-reload') subject.disposed = true;
          if (invalidateAt === 'replace-reload') subject.subs = null;
          return true;
        }
      },
      lifecycleQueue: { async enqueue(lane, label, callback) {
        if (invalidateAt === 'replace-queued') subject.subs = null;
        await callback(1);
      } },
      isKernelBusy: () => false, refreshProxyData() {}, publish() { publishes++; },
      toast: text => toasts.push(text)
    });
    subject.maybeAutoUpdateSubscriptions();
    await SubscriptionUpdater.inFlight;
    assert.equal(SubscriptionUpdater.inFlightOwner, null);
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
  assert.deepEqual(await round({ ok: true }, 'idle'), { reloads: 1, publishes: 1, toasts: [] });
  for (const stage of ['dispose-fetch', 'replace-fetch', 'replace-reenter', 'replace-queued']) {
    assert.deepEqual(await round({ ok: true }, stage === 'replace-queued' ? 'idle' : 'running', true, stage),
      { reloads: 0, publishes: 0, toasts: [] }, stage);
  }
  for (const stage of ['dispose-reload', 'replace-reload']) {
    assert.deepEqual(await round({ ok: true }, 'idle', true, stage),
      { reloads: 1, publishes: 0, toasts: [] }, stage);
  }
  console.log('PASS B2 fresh/cache/unchanged auto-refresh, queued sync and pending-apply notification');
}

function testActiveNodeIdentity() {
  const chain = declarations('proxy/chain/ChainModel.ets',
    ['NAME_DELIMITER', 'TRANSIT_ROLE', 'parseStructuredName']);
  const model = declarations('ui/proxy/NodeListModel.ets', [
    'activeNodeMatchKeys', 'nodeMatchesActiveKeys', 'isNodeMatchingActive', 'resolveActiveNodeRow'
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
  const raw = 'Landing | A | Tokyo | ISP';
  const first = { name: 'Tokyo | ISP', airport: 'A' };
  const other = { ...first, airport: 'B' };
  const composite = { name: raw, airport: 'A' };
  assert.equal(model.resolveActiveNodeRow([other, first], raw), first);
  assert.equal(model.resolveActiveNodeRow([other], raw), undefined);
  assert.equal(model.resolveActiveNodeRow([first, composite], raw), composite);
  assert.equal(model.resolveActiveNodeRow([first, { ...first }], raw), undefined);
  assert.equal(model.resolveActiveNodeRow([first, other], first.name), undefined);
  assert.equal(model.resolveActiveNodeRow([first], 'ISP'), undefined);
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
  subject.nodes = [{ name: 'test' }];
  subject.timedOutRows = subject.nodes;
  assert.equal(subject.isFilterEmptyState(), false);
  assert.match(subject.emptyStateHint(), /超时/);
  subject.nodes = [];
  subject.timedOutRows = [];
  subject.countryKey = 'US';
  subject.availableOnly = true;
  assert.equal(subject.emptyStateTitle(), '暂无节点');
  assert.equal(subject.isFilterEmptyState(), false);
  assert.match(subject.emptyStateHint(), /订阅/);
  subject.runRecoveryAction();
  assert.equal(subscriptionRequests, 1, 'truly empty pools keep subscription recovery');
  assert.match(read('ui/proxy/NodeExplorerView.ets'),
    /this\.nodes\.length > 0 && this\.hasActiveExplorerFilter\(\)[\s\S]*?Button\('清空筛选'[\s\S]*?\.onClick\(\(\) => this\.showAllNodes\(\)\)/,
    'visible clear-filter CTA reaches the tested reset handler');
  console.log('PASS B2 search/region/availability empty states and clear-filter action');
}

testActiveNodeIdentity();
testExplorerEmptyState();

async function testSubscriptionSheet() {
  const logic = declarations('ui/proxy/SubscriptionSheetLogic.ets', [
    'SUBSCRIPTION_REFRESH_TIMEOUT_MS', 'requiresSubscriptionReimport',
    'subscriptionRefreshActionLabel'
  ]);
  assert.ok(logic.SUBSCRIPTION_REFRESH_TIMEOUT_MS >= 22000);
  const urlRecord = { id: 'url', name: 'Fixture', url: 'https://example.test/sub', nodeCount: 5, updatedAt: 100 };
  const pasted = { ...urlRecord, id: 'paste', url: '', source: 'paste' };
  assert.equal(logic.subscriptionRefreshActionLabel(urlRecord), '刷新');
  assert.equal(logic.subscriptionRefreshActionLabel(pasted), '重新导入');
  assert.equal(logic.subscriptionRefreshActionLabel(pasted, true), '导入');
  assert.equal(logic.subscriptionRefreshActionLabel(urlRecord, true), '刷新');
  assert.equal(logic.requiresSubscriptionReimport({ ...pasted, url: ' ' }), true);

  let now = 0;
  let timerId = 0;
  const timers = new Map();
  let requests = 0;
  const pending = [];
  let scrolls = 0;
  const frames = [];
  class DisplaySync120HzBooster {
    dispose() { this.disposed = true; }
    isDisposed() { return this.disposed === true; }
  }
  const Subject = methods('ui/proxy/SubscriptionSheet.ets', 'SubscriptionSheet', [
    'beginRefresh', 'onSubscriptionsChanged', 'clearRefreshTimer', 'finishRefresh', 'setErrorText',
    'hasImportTarget', 'clearImportForm', 'aboutToAppear', 'aboutToDisappear',
    'clearOptimisticTimer', 'clearPoolOptimisticTimer'
  ], {
    ...logic, REFRESH_SPINNER_TIMEOUT_MS: logic.SUBSCRIPTION_REFRESH_TIMEOUT_MS,
    DisplaySync120HzBooster,
    AddSourceKind: { PASTE: 'paste' }, Edge: { Bottom: 'bottom' }, PILL_ANIM_MS: 1,
    animateAt120Hz: (context, duration, curve, callback) => callback(),
    curves: { responsiveSpringMotion() {} },
    setTimeout(callback, delay) { timers.set(++timerId, { at: now + delay, callback }); return timerId; },
    clearTimeout(id) { timers.delete(id); }
  });
  function advance(ms) {
    now += ms;
    for (const [id, timer] of [...timers]) {
      if (timer.at <= now) { timers.delete(id); timer.callback(); }
    }
  }
  const subject = new Subject();
  Object.assign(subject, {
    disposed: false, submitting: false, refreshingId: '', refreshEpoch: 0, lifecycleEpoch: 0,
    reimportId: '', inputPaste: '', inputUrl: '', refreshError: '', refreshTimer: -1, subscriptions: [urlRecord],
    getUIContext() { return { postFrameCallback(frame) { frames.push(frame); } }; },
    formScroller: { scrollEdge() { scrolls++; } }, onRefreshSubscription() {
      requests++;
      return new Promise((resolve, reject) => pending.push({ resolve, reject }));
    }
  });
  const first = subject.beginRefresh(urlRecord);
  assert.equal(subject.refreshingId, 'url');
  const staleCallback = [...timers.values()][0].callback;
  subject.beginRefresh({ ...urlRecord, id: 'other' });
  assert.equal(requests, 1, 'repeated taps cannot replace an in-flight operation');
  advance(6000);
  assert.equal(subject.refreshingId, 'url', 'spinner survives the old six-second cutoff');
  subject.onSubscriptionsChanged();
  assert.equal(subject.refreshingId, 'url', 'unchanged metadata is not completion');
  advance(14500);
  assert.equal(subject.refreshingId, 'url', 'spinner survives the twenty-second loader timeout');
  for (const delta of [{ updatedAt: 101 }, { nodeCount: 6 }, { updatedAt: 102, nodeCount: 7 }]) {
    subject.subscriptions = [{ ...urlRecord, ...delta }];
    subject.onSubscriptionsChanged();
    assert.equal(subject.refreshingId, 'url', 'unrelated metadata cannot acknowledge this operation');
    assert.equal(timers.size, 1);
  }
  pending.shift().resolve();
  await first;
  assert.equal(subject.refreshingId, '', 'completion releases changed and unchanged rows alike');
  assert.equal(timers.size, 0, 'completion clears the safety timer');

  const slow = subject.beginRefresh(urlRecord);
  staleCallback();
  assert.equal(subject.refreshingId, 'url', 'old timeout cannot clear a newer operation');
  advance(logic.SUBSCRIPTION_REFRESH_TIMEOUT_MS);
  assert.equal(subject.refreshingId, '', 'failure or no host update ends at the safety ceiling');
  assert.match(subject.refreshError, /超时/);
  const retry = subject.beginRefresh(urlRecord);
  pending.shift().reject(new Error('old failure'));
  await slow;
  assert.equal(subject.refreshingId, 'url', 'a late rejection cannot retire a retry');
  assert.equal(subject.refreshError, '');
  pending.shift().reject(new Error('private fixture'));
  await retry;
  assert.equal(subject.refreshingId, '');
  assert.equal(timers.size, 0);
  assert.match(subject.refreshError, /失败/);
  assert.doesNotMatch(subject.refreshError, /private fixture/);
  const deleted = subject.beginRefresh(urlRecord);
  subject.subscriptions = [];
  subject.onSubscriptionsChanged();
  assert.equal(subject.refreshingId, '', 'deleted row releases its spinner');
  pending.shift().resolve();
  await deleted;

  const requestsBeforePaste = requests;
  subject.subscriptions = [pasted];
  subject.errorText = 'old error';
  await subject.beginRefresh(pasted);
  assert.equal(scrolls, 0, 'wait for the new paste form to be laid out');
  frames.shift().onIdle();
  assert.equal(requests, requestsBeforePaste, 'paste action never invokes network refresh');
  assert.equal(subject.addSource, 'paste');
  assert.equal(subject.inputName, pasted.name);
  assert.equal(subject.reimportId, pasted.id);
  const Form = methods('ui/proxy/SubscriptionSheet.ets', 'SubscriptionSheet', [
    'validateAndSubmit', 'setErrorText', 'clearImportForm', 'hasImportTarget'
  ], { ...logic, AddSourceKind: { URL: 'url' }, sanitizeSubscriptionErrorText: value => value });
  const form = Object.assign(new Form(), subject, { inputPaste: '  fixture', onAddSubscription: async (...args) => {
    assert.deepEqual(args, [pasted.name, '', '  fixture', pasted.id]);
    return 'failed';
  } });
  await form.validateAndSubmit();
  assert.equal(form.inputPaste, '  fixture');
  assert.equal(form.reimportId, pasted.id);
  form.onAddSubscription = async () => '';
  await form.validateAndSubmit();
  assert.equal(form.reimportId, '');
  assert.equal(form.inputPaste, '');
  assert.equal(subject.inputUrl, '');
  assert.equal(subject.errorText, '');
  assert.equal(scrolls, 1, 're-import brings the paste form into view');
  subject.inputPaste = 'draft';
  await subject.beginRefresh(pasted);
  assert.equal(subject.inputPaste, 'draft');
  await subject.beginRefresh({ ...pasted, id: 'other' });
  assert.equal(subject.reimportId, pasted.id, 'another card cannot retarget a draft');
  assert.equal(subject.inputPaste, 'draft');
  subject.subscriptions = [];
  subject.onSubscriptionsChanged();
  assert.match(subject.errorText, /已不存在/);
  let submits = 0;
  Object.assign(form, subject, { onAddSubscription: async () => { submits++; return ''; } });
  await form.validateAndSubmit();
  form.subscriptions = [{ ...urlRecord, id: pasted.id }];
  await form.validateAndSubmit();
  assert.equal(form.inputPaste, 'draft');
  form.subscriptions = [pasted];
  form.inputPaste = '  \n ';
  await form.validateAndSubmit();
  assert.equal(submits, 0, 'deleted, converted or whitespace-only imports never reach storage');
  subject.clearImportForm();
  subject.subscriptions = [pasted];
  await subject.beginRefresh(pasted);
  subject.clearImportForm();
  const beforeCancel = scrolls;
  frames.shift().onIdle();
  assert.equal(scrolls, beforeCancel, 'cancelling before layout prevents a stale scroll');
  assert.equal(timers.size, 0);
  const sheet = read('ui/proxy/SubscriptionSheet.ets');
  const stateFields = new Set([...sheet.matchAll(/@State\s+(?:private\s+)?(\w+):/g)].map(match => match[1]));
  assert.ok(stateFields.has('inputPaste') && stateFields.has('refreshingId'));
  Object.assign(subject, {
    subscriptions: [urlRecord], poolEnabledIds: [], optimisticTimer: -1, poolOptimisticTimer: -1,
    scrollBooster: new DisplaySync120HzBooster()
  });
  const previous = subject.beginRefresh(urlRecord);
  Object.assign(subject, { inputPaste: 'draft', inputUrl: 'draft', inputName: 'draft', reimportId: pasted.id });
  const closing = new Proxy(subject, {
    set(target, key, value) {
      assert.equal(stateFields.has(key), false, 'state write during teardown: ' + key);
      return Reflect.set(target, key, value);
    }
  });
  closing.aboutToDisappear();
  assert.equal(timers.size, 0);
  assert.equal(subject.scrollBooster.isDisposed(), true);
  subject.aboutToAppear();
  assert.equal(subject.scrollBooster.isDisposed(), false);
  assert.deepEqual([subject.inputPaste, subject.inputUrl, subject.inputName, subject.reimportId], ['', '', '', '']);
  const reopened = subject.beginRefresh(urlRecord);
  pending.shift().reject(Error('late rejection'));
  await previous;
  assert.equal(subject.refreshingId, urlRecord.id);
  assert.equal(subject.refreshError, '');
  pending.shift().resolve();
  await reopened;
  assert.equal(subject.refreshingId, '');
  assert.equal(timers.size, 0);
  assert.match(sheet, /\.accessibilityText\('关闭订阅管理'\)\s*\.onClick\(\(\) => \{\s*this\.clearImportForm\(\);\s*this\.onClose\(\);/);
  assert.match(sheet, /Text\(subscriptionRefreshActionLabel\(record, true\)\)/);
  assert.match(sheet, /\.accessibilityText\(subscriptionRefreshActionLabel\(record\) \+ '订阅 '/);
  assert.match(sheet, /\.onClick\(\(\) => this\.beginRefresh\(record\)\)/);
  assert.match(sheet, /Scroll\(this\.formScroller\)/);
  console.log('PASS B2 refresh completion, 25-second safety, stale timers and paste re-import UX');
}

async function testManualRefreshResults() {
  const { summarizeBatchResults } = declarations('proxy/subscription/Subscriptions.ets', ['summarizeBatchResults']);
  const fresh = { ok: true };
  const cached = { ok: true, fromCache: true };
  const volatile = { ok: true, memoryOnly: true, error: 'disk' };
  const summary = summarizeBatchResults(['fresh', 'cached', 'volatile'], [fresh, cached, volatile]);
  assert.equal(summary.succeeded, 1);
  assert.equal(summary.memoryOnly, 1);
  assert.equal(summary.failed, 2);
  const warnings = [];
  const Subject = methods('app/AppCoordinator.ets', 'AppCoordinator', [
    'publishRefreshedPool', 'refreshSubscription', 'refreshActiveSubscription'
  ], {
    ...declarations('app/CoordinatorHelpers.ets', ['isSubscriptionCacheFallback', 'formatSubscriptionRefreshToast']),
    ...declarations('proxy/core/ProxyRecoveryPolicy.ets', ['formatBatchRefreshSummary']),
    redactUrlSecrets: value => value ? 'redacted' : '', DEFAULT_REFRESH_CONCURRENCY: 3,
    TAG: 'test', CoreServices: { logger: { warn: (tag, text) => warnings.push(text) } }
  });
  const messages = [];
  let notified = 0;
  let published = 0;
  let prewarmed = 0;
  const subject = Object.assign(new Subject(), {
    subs: { hasRefreshableSource: () => true, list: () => [{ id: 'one' }, { id: 'two' }],
      refreshAllSubscriptions: async () => summary },
    proxyManager: { ensureCoreLoaded: () => true }, toast: message => messages.push(message),
    refreshProxyData() {}, notifyPoolChangedSafe() { notified++; }, publish() { published++; },
    async kickStandbyPoolScreenQuiet() { prewarmed++; }
  });
  for (const [result, text, expected] of [[cached, /保留本地缓存/, 0], [{ ok: false, error: 'private' }, /失败/, 0],
    [volatile, /本次运行/, 1], [fresh, /已更新/, 2]]) {
    subject.subs.refreshSubscription = async () => result;
    await subject.refreshSubscription('one');
    assert.match(messages.at(-1), text);
    assert.equal(published, expected);
    assert.equal(notified, expected);
  }
  assert.equal(prewarmed, 0, 'per-card refresh does not request standby warming');
  await subject.refreshActiveSubscription();
  assert.match(messages.at(-1), /1\/3.*仅本次更新 1/);
  assert.equal(notified, 3);
  assert.equal(prewarmed, 1);
  subject.subs.refreshAllSubscriptions = async () => { throw Error('private'); };
  await subject.refreshActiveSubscription();
  assert.match(messages.at(-1), /失败/);
  assert.equal(prewarmed, 1);
  subject.subs.refreshAllSubscriptions = async () => ({ total: 2, succeeded: 0, failed: 2 });
  await subject.refreshActiveSubscription();
  assert.match(messages.at(-1), /失败/);
  assert.equal(prewarmed, 1);
  subject.subs.refreshAllSubscriptions = async () => ({ total: 2, succeeded: 2, registrySaveFailed: true });
  await subject.refreshActiveSubscription();
  assert.match(messages.at(-1), /节点缓存已更新 2\/2，订阅信息保存失败/);
  assert.equal(prewarmed, 2);
  subject.subs.list = () => [{ id: 'one' }];
  for (const result of [cached, { ok: true, error: 'private' }, { ok: false, error: 'private' }]) {
    subject.subs.refreshSubscription = async () => result;
    await subject.refreshActiveSubscription();
    assert.equal(prewarmed, 2, 'cached and failed requests do not schedule a fresh-pool probe');
  }
  subject.subs.refreshSubscription = async () => { throw Error('private'); };
  await subject.refreshActiveSubscription();
  assert.match(messages.at(-1), /失败/);
  assert.equal(prewarmed, 2);
  subject.proxyManager.ensureCoreLoaded = () => false;
  await subject.refreshActiveSubscription();
  assert.match(messages.at(-1), /内核加载失败/);
  assert.equal(prewarmed, 2);
  subject.proxyManager.ensureCoreLoaded = () => true;
  subject.subs.refreshSubscription = async () => ({ ok: true, registrySaveFailed: true });
  await subject.refreshActiveSubscription();
  assert.match(messages.at(-1), /节点缓存已更新，订阅信息保存失败/);
  assert.equal(prewarmed, 3);
  subject.subs.hasRefreshableSource = () => false;
  await subject.refreshActiveSubscription();
  assert.match(messages.at(-1), /重新导入/);
  assert.equal(notified, 5);
  assert.equal(published, 5);
  assert.equal(prewarmed, 3);
  subject.subs.hasRefreshableSource = () => true;
  const requested = [];
  for (const result of [fresh, volatile]) {
    subject.subs.refreshSubscription = async id => { requested.push(id); return result; };
    await subject.refreshActiveSubscription();
  }
  assert.deepEqual(requested, ['one', 'one']);
  assert.deepEqual([published, notified, prewarmed], [7, 7, 5]);
  const messageCount = messages.length;
  for (const batch of [false, true]) {
    for (const dispose of [false, true]) {
      const original = subject.subs;
      original.list = () => batch ? [{ id: 'one' }, { id: 'two' }] : [{ id: 'one' }];
      original.refreshSubscription = original.refreshAllSubscriptions = async () => {
        if (dispose) subject.disposed = true;
        else subject.subs = {};
        return batch ? { total: 2, succeeded: 2 } : fresh;
      };
      await subject.refreshActiveSubscription();
      subject.disposed = false;
      subject.subs = original;
    }
  }
  assert.deepEqual([published, notified, prewarmed, messages.length], [7, 7, 5, messageCount]);
  subject.subs.list = () => [];
  await subject.refreshActiveSubscription();
  assert.match(messages.at(-1), /请先添加/);
  assert.deepEqual([published, notified, prewarmed], [7, 7, 5]);
  subject.subs.list = () => [{ id: 'one' }];
  subject.subs.refreshSubscription = async () => fresh;
  subject.kickStandbyPoolScreenQuiet = async () => { throw Error('private'); };
  await subject.refreshActiveSubscription();
  assert.match(messages.at(-1), /已更新/);
  assert.equal(warnings.length, 1);
  assert.doesNotMatch(warnings[0], /private/);
  assert.doesNotMatch(messages.join(''), /private/);
  console.log('PASS explicit cache fallback, memory-only, batch and paste-only outcomes');
}

async function testSubscriptionDeletion() {
  const Subject = methods('app/AppCoordinator.ets', 'AppCoordinator', ['deleteSubscription']);
  for (const state of ['current', 'disposed', 'replaced']) {
    for (const fail of [false, true]) {
      const events = [];
      const subject = Object.assign(new Subject(), {
        subs: { async remove(id) {
          events.push('remove:' + id);
          if (state === 'disposed') subject.disposed = true;
          if (state === 'replaced') subject.subs = {};
          if (fail) throw Error('private');
        } },
        refreshProxyData() { events.push('refresh'); },
        notifyPoolChangedSafe() { events.push('notify'); },
        publish() { events.push('publish'); },
        toast(message) { events.push(message); }
      });
      await subject.deleteSubscription('one');
      if (state !== 'current') {
        assert.deepEqual(events, ['remove:one']);
      } else if (fail) {
        assert.deepEqual(events, ['remove:one', '订阅删除失败，请重试']);
      } else {
        assert.deepEqual(events.filter(event => event !== 'refresh'), ['remove:one', 'notify', '订阅已删除', 'publish']);
        assert.ok(events.includes('refresh'));
      }
    }
  }
  console.log('PASS rejected deletions stay local and stale completions never update the replacement UI');
}

async function testQuietPrewarmLifecycle() {
  const Subject = methods('app/AppCoordinator.ets', 'AppCoordinator', ['kickStandbyPoolScreenQuiet'], {
    ProxyRuntimeState: { IDLE: 'idle' }
  });
  async function run(change = () => {}, stage = 'ready') {
    const actions = [];
    const subject = Object.assign(new Subject(), {
      subs: {}, pageVisible: true, disposed: false, policy: true, directPrewarmGeneration: 1,
      proxySnapshot: { state: 'idle' }, runKey: 'current',
      shouldStartDirectPrewarm() { return this.policy && this.proxySnapshot.state === 'idle'; },
      proxyManager: {
        async ensureStandbyProbeKernelReady() {
          actions.push('ready');
          if (stage === 'ready') change(subject);
          return true;
        },
        screeningRunKey: () => subject.runKey,
        async triggerSilentPoolScreenNow() {
          actions.push('probe');
          if (stage === 'probe') change(subject);
          return 1;
        }
      },
      refreshProxyData() { actions.push('refresh'); }, publish() { actions.push('publish'); }
    });
    if (stage === 'start') change(subject);
    await subject.kickStandbyPoolScreenQuiet();
    return actions;
  }
  assert.deepEqual(await run(), ['ready', 'probe', 'refresh', 'publish']);
  for (const change of [subject => { subject.disposed = true; }, subject => { subject.pageVisible = false; },
    subject => { subject.proxySnapshot.state = 'running'; }, subject => { subject.policy = false; }]) {
    assert.deepEqual(await run(change, 'start'), []);
    assert.deepEqual(await run(change), ['ready']);
  }
  for (const change of [subject => { subject.subs = {}; }, subject => { subject.directPrewarmGeneration++; },
    subject => { subject.proxySnapshot.activeSubscriptionId = 'other'; }]) {
    assert.deepEqual(await run(change), ['ready']);
    assert.deepEqual(await run(change, 'probe'), ['ready', 'probe']);
  }
  assert.deepEqual(await run(subject => { subject.runKey = ''; }), ['ready']);
  assert.deepEqual(await run(subject => { subject.runKey = 'other'; }, 'probe'), ['ready', 'probe']);
  console.log('PASS quiet prewarm respects lifecycle, policy, registry replacement and late probe ownership');
}

async function testLateNodeProbe() {
  const Subject = methods('app/AppCoordinator.ets', 'AppCoordinator', ['pingSingleNode'], {
    ...declarations('app/CoordinatorHelpers.ets', ['sameNodeEndpoint', 'uniqueProbeTarget', 'copyProxyNode']),
    PROBE_OFFLINE: -2, STICKY_PROBE_BUDGET_EXHAUSTED: -3
  });
  let current = 'initial';
  let applied = 0;
  let synced = 0;
  const subject = Object.assign(new Subject(), {
    nodes: [{ name: 'same', airport: 'one', type: 'ss', server: 'server', port: 443 }],
    proxySnapshot: { activeSubscriptionId: 'initial' },
    pingingNodeNames: new Set(), pingingNodeName: '', ensureProbeAdmission: async () => true,
    publish() {}, toast() {}, applyNodeDelay() { applied++; },
    proxyManager: {
      acceptsTransitNode: () => true, isAutoSelecting: () => false, screeningRunKey: () => current,
      async pingNode() { current = 'replacement'; return 72; }, syncDelayFromExternalProbe() { synced++; }
    }
  });
  await subject.pingSingleNode('same');
  assert.deepEqual([applied, synced, subject.pingingNodeNames.size], [0, 0, 0]);
  await subject.pingSingleNode('same');
  assert.deepEqual([applied, synced, subject.pingingNodeNames.size], [1, 1, 0]);
  let dispatched = 0;
  const initial = { ...subject.nodes[0] };
  for (const change of [{ airport: 'two' }, { type: 'http' }, { server: 'other' }, { port: 80 }]) {
    subject.nodes = [{ ...initial }];
    subject.proxyManager.pingNode = async () => {
      dispatched++;
      Object.assign(subject.nodes[0], change);
      return 100;
    };
    await subject.pingSingleNode('same');
    assert.deepEqual([applied, synced, subject.pingingNodeNames.size], [1, 1, 0]);
  }
  subject.nodes = [initial, { ...initial }];
  await subject.pingSingleNode('same');
  subject.nodes = [initial];
  subject.ensureProbeAdmission = async () => { subject.nodes = [{ ...initial, port: 80 }]; return true; };
  await subject.pingSingleNode('same');
  assert.equal(dispatched, 4, 'ambiguous targets and changes during admission are not probed');
  subject.ensureProbeAdmission = async () => true;
  subject.proxyManager.pingNode = async () => { subject.proxySnapshot.activeSubscriptionId = 'other'; return 10; };
  await subject.pingSingleNode('same');
  subject.proxyManager.pingNode = async () => NaN;
  await subject.pingSingleNode('same');
  assert.deepEqual([applied, synced, subject.pingingNodeNames.size], [1, 1, 0]);
  console.log('PASS late probe cannot paint or persist a badge after a run change');
}

let complete = false;
process.once('beforeExit', () => {
  if (!complete && !process.exitCode) throw Error('subscription UI fixtures did not settle');
});
Promise.all([testSubscriptionSheet(), testAutoRefreshPool(), testManualRefreshResults(),
  testSubscriptionDeletion(), testQuietPrewarmLifecycle(), testLateNodeProbe()])
  .then(() => { complete = true; })
  .catch(error => { console.error(error); process.exitCode = 1; });
