'use strict';

// Real production methods, synthetic profiles only; no device/native/on-disk writes.
// Run: node tools/test-coordinator-state-contract.cjs
// SOURCE_COMMIT=<SHA> reads every production source through read-only git show.
// --expect-red requires the frozen pre-fix commit below and its exact failure set.
// TYPESCRIPT_PATH (or the first positional argument) selects installed TypeScript.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { execFileSync } = require('node:child_process');
const ts = require(process.env.TYPESCRIPT_PATH ||
  process.argv.slice(2).find(argument => !argument.startsWith('--')) ||
  path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
    'tools/ohpm/node_modules/typescript/lib/typescript.js'));
const repoRoot = path.resolve(__dirname, '..');
const baselineCommit = '3ae90f3f76adbed5a5a8f8d7aef1dc3bb4abd580';
const selectedCommit = process.env.SOURCE_COMMIT || '';
assert.ok(!selectedCommit || /^[0-9a-f]{7,40}$/i.test(selectedCommit),
  'SOURCE_COMMIT must be a commit SHA');
const sourceCommit = selectedCommit ? execFileSync('git', ['rev-parse', `${selectedCommit}^{commit}`], {
  cwd: repoRoot, encoding: 'utf8', windowsHide: true
}).trim() : '';
const expectRed = process.argv.includes('--expect-red');
assert.ok(!expectRed || sourceCommit === baselineCommit,
  `--expect-red requires SOURCE_COMMIT=${baselineCommit}`);
let passed = 0;
let failed = 0;
const results = [];
const observations = [];
const logger = { info() {}, warn() {}, error() {} };
const loadedSources = [];

function read(relative) {
  const full = 'entry/src/main/ets/' + relative;
  loadedSources.push(full);
  if (sourceCommit) {
    return execFileSync('git', ['show', sourceCommit + ':' + full], {
      cwd: repoRoot, encoding: 'utf8', windowsHide: true, maxBuffer: 2 * 1024 * 1024
    });
  }
  return fs.readFileSync(path.join(repoRoot, full), 'utf8');
}

function methods(source, className, names) {
  const ast = ts.createSourceFile(className + '.ets', source, ts.ScriptTarget.Latest, true);
  const declarations = ast.statements.filter(node => ts.isClassDeclaration(node) && node.name?.text === className);
  assert.equal(declarations.length, 1, 'unique production class ' + className);
  const declaration = declarations[0];
  return names.map(name => {
    const members = declaration.members.filter(node => node.name?.getText(ast) === name);
    assert.equal(members.length, 1, 'unique production member ' + className + '.' + name);
    assert.ok(members[0].body, 'complete production method body ' + className + '.' + name);
    return members[0].getText(ast);
  }).join('\n');
}

function functions(source, names) {
  const ast = ts.createSourceFile('factories.ets', source, ts.ScriptTarget.Latest, true);
  return names.map(name => {
    const declarations = ast.statements.filter(node => ts.isFunctionDeclaration(node) && node.name?.text === name);
    assert.equal(declarations.length, 1, 'unique production function ' + name);
    assert.ok(declarations[0].body, 'complete production function body ' + name);
    return declarations[0].getText(ast);
  }).join('\n');
}

function compile(source, globals = {}) {
  const result = ts.transpileModule(source, { reportDiagnostics: true, compilerOptions: {
    target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
  } });
  assert.deepEqual(result.diagnostics.map(item => item.messageText), []);
  const module = { exports: {} };
  vm.runInNewContext(result.outputText, {
    ...globals, Error, module, exports: module.exports, console, setTimeout, clearTimeout, clearInterval
  });
  return module.exports;
}

const turn = () => new Promise(resolve => setImmediate(resolve));
async function settleTurns() { await turn(); await turn(); }
function deferred() {
  let resolve, reject;
  const promise = new Promise((yes, no) => { resolve = yes; reject = no; });
  return { promise, resolve, reject };
}
async function until(condition) {
  for (let attempt = 0; attempt < 12 && !condition(); attempt++) await Promise.resolve();
  assert.equal(condition(), true, 'controlled async boundary reached');
}
async function test(id, name, run) {
  try {
    await run();
    passed++;
    results.push({ id, pass: true });
    console.log('PASS ' + name);
  } catch (error) {
    failed++;
    results.push({ id, pass: false, message: error.message });
    console.error('FAIL ' + name + ': ' + error.message);
  }
}

async function main() {
  const appSource = read('app/AppCoordinator.ets');
  const repoSource = read('profiles/ProfileRepository.ets');
  const globals = {
    CoreServices: { logger }, TAG: 'synthetic-contract', redactSensitiveText: value => value,
    BackgroundKeeper: { release: async () => {} },
    ProxyRuntimeState: { IDLE: 'IDLE' }, ProxyMode: { DIRECT: 'DIRECT' },
    HopAttributionStatus: { UNKNOWN: 'UNKNOWN' },
    LandingProtocol: { VLESS: 'VLESS' }, TransitSelectionMode: { AUTO_FALLBACK_POOL: 'AUTO_FALLBACK_POOL' },
    SwitchProgressStage: { IDLE: 'IDLE' }, ScreeningPhase: { IDLE: 'IDLE' },
    DEFAULT_MIXED_PORT: 10001, DEFAULT_CONTROLLER_PORT: 10002,
    DEFAULT_CANDIDATE_POOL_SIZE: 12,
    DEFAULT_AUTO_PROBE_INTERVAL_SEC: 30, DEFAULT_AUTO_SWITCH_COOLDOWN_SEC: 180,
    DEFAULT_AUTO_GAIN_MS: 50, DEFAULT_APP_VERSION: 'synthetic-version',
    defaultFilterConfig: () => ({}), mapAutomationConfig: () => ({}),
    createDefaultAutomationConfig: () => ({}), buildDefaultAppUpdateState: () => ({})
  };
  const appFactories = functions(appSource, [
    'buildPlaceholderProfile', 'buildDefaultProxySnapshot', 'buildDefaultChainConfig',
    'buildIdleSwitchProgress', 'buildIdleScreeningProgress', 'buildHiddenDownloadState',
    'buildOfflineEnv', 'buildAuditState', 'buildDefaultAppUiSnapshot'
  ]);
  const App = compile(appFactories + '\nclass AppCoordinator { static memoryLevelSink = null;\n' +
    methods(appSource, 'AppCoordinator', [
      'buildSnapshot', 'getSnapshot', 'subscribe', 'publish', 'dispose', 'cancelCloudPushWarmup',
      'renameProfile', 'refreshProfiles', 'errText'
    ]) + '\n}\nmodule.exports = { AppCoordinator, buildDefaultAppUiSnapshot };', globals);
  const Repository = compile('class ProfileRepository {\n' + methods(repoSource, 'ProfileRepository', [
    'assertInitialized', 'serialize', 'updateProfileMeta', 'updateProfileMetaLocked',
    'findEntry', 'flushIndex', 'listProfiles', 'entryToProfile', 'getActiveProfile'
  ]) + '\n}\nmodule.exports = ProfileRepository;', {
    TAG: 'synthetic-repository',
    normalizeAndValidateFingerprint: value => value,
    backfillMobileUsFingerprint: value => value
  });
  const panelSource = read('app/ShellPanels.ets');
  const callback = [...panelSource.replace(/\r\n/g, '\n').matchAll(
    /^      onRenameProfile: (\(profileId: string, newName: string\): void => \{[^]*?^      }),?$/gm)];
  assert.equal(callback.length, 1, 'unique complete production account host rename callback');
  const hostLogs = [];
  const hostLogger = Object.fromEntries(['info', 'warn', 'error'].map(level =>
    [level, (...args) => hostLogs.push({ level, args })]));
  const Host = compile('class Host { callback() { return ' + callback[0][1] + '; } }\nmodule.exports = Host;',
    { appLogger: hostLogger });
  const tabSource = read('ui/accounts/AccountTabView.ets').replace(/\r\n/g, '\n');
  const tabMethods = ['commitRename', 'hideRenameBar'].map(name => {
    const matches = [...tabSource.matchAll(new RegExp('^  private ' + name + '\\([^]*?^  }$', 'gm'))];
    assert.equal(matches.length, 1, 'unique complete production AccountTabView.' + name);
    return matches[0][0];
  }).join('\n');
  const Tab = compile('class Tab {\n' + tabMethods + '\n}\nmodule.exports = Tab;', { DROPDOWN_ANIM_MS: 180 });

  function profile(id, name) {
    return { id, name, badgeText: id, accentColor: 'blue', createdAt: 1, lastUsedAt: 11,
      cookieCount: 0, lastUrl: '', isIncognito: false,
      fingerprint: { isMobile: true, webrtcProtectionEnabled: true, fingerprintHash: 'synthetic-fingerprint' } };
  }
  function fixture() {
    const repo = new Repository();
    repo.initialized = true;
    repo.storageTail = Promise.resolve();
    repo.logger = logger;
    repo.indexPath = '/synthetic-only/profile-index.json';
    repo.index = { version: 1, activeProfileId: 'p1', nextBadgeNumber: 3,
      profiles: [profile('p1', 'Old first'), profile('p2', 'Old second')] };
    let disk = JSON.stringify(repo.index);
    let failNext = false;
    let writeGate = null;
    const metrics = { writes: 0, writeHistory: [], refreshes: 0, publishCalls: 0,
      publishes: 0, toasts: [], shutdowns: 0 };
    repo.writeFileAtomic = async (_filename, content) => {
      assert.equal(_filename, '/synthetic-only/profile-index.json');
      metrics.writes++;
      metrics.writeHistory.push(JSON.parse(content));
      if (writeGate) await writeGate.promise;
      if (failNext) { failNext = false; throw new Error('Synthetic metadata EIO'); }
      disk = content;
    };
    const c = new App.AppCoordinator();
    Object.assign(c, App.buildDefaultAppUiSnapshot(), {
      disposed: false, repo, profileTransferBusy: false, listeners: [],
      notificationRetryTimer: -1, cloudPushWarmupTimerId: -1, conversationReplies: new Map(), screeningToken: null,
      pushPresenceTimerId: -1, cloudPush: { setLocalReceiver: async () => {} },
      proxyUnsubscribe: null, lifecycleQueue: { dispose() {} },
      proxyManager: { shutdown() { metrics.shutdowns++; }, manualProbeResumeText: () => '' },
      context: null, downloadProgressListener: null, downloadStateListener: null,
      downloadNameListener: null, downloadCoordinator: null,
      ownMemoryLevelSink() {}, lastSanitizeClean: true,
      toast: value => metrics.toasts.push(value)
    });
    for (const name of ['cancelBackgroundTail', 'clearNotificationRouteRetry', 'clearCloudLinkRetry',
      'clearUpdateCheckTimer', 'cancelDirectPrewarm', 'clearBfCacheRelax', 'clearIdlePrefetch',
      'stopTrafficRefresh']) c[name] = () => {};
    c.refreshProfiles();
    const refresh = c.refreshProfiles;
    c.refreshProfiles = (...args) => { metrics.refreshes++; return refresh.apply(c, args); };
    const publish = c.publish;
    c.publish = (...args) => { metrics.publishCalls++; return publish.apply(c, args); };
    c.snapshot = c.buildSnapshot();
    c.listeners.push(() => { metrics.publishes++; });
    return {
      c, repo, metrics,
      disk: () => JSON.parse(disk),
      rejectNextWrite() { failNext = true; },
      holdWrites() { writeGate = deferred(); return writeGate; }
    };
  }

  await test('rename-success', 'successful rename trims input and updates repository, durable JSON and published snapshot together', async () => {
    const f = fixture();
    const before = f.c.getSnapshot();
    await f.c.renameProfile('p1', '  New first  ');
    assert.equal(f.repo.listProfiles()[0].name, 'New first');
    assert.equal(f.disk().profiles[0].name, 'New first');
    assert.equal(f.c.getSnapshot().profiles[0].name, 'New first');
    assert.equal(f.c.getSnapshot().activeProfile.name, 'New first');
    assert.equal(before.profiles[0].name, 'Old first', 'published snapshots are detached metadata values');
    assert.equal(f.metrics.writes, 1);
    assert.equal(f.metrics.publishCalls, 1);
    assert.equal(f.metrics.publishes, 1);
  });

  await test('repository-three-field-rollback', 'repository write rejection preserves name, accent, timestamp and durable JSON', async () => {
    const f = fixture();
    const before = JSON.stringify(f.repo.index);
    const durable = f.disk();
    f.rejectNextWrite();
    await assert.rejects(f.repo.updateProfileMeta('p1', 'Rejected first', 'red'));
    observations.push({ case: 'failed-metadata-state', memory: f.repo.listProfiles()[0], disk: f.disk().profiles[0] });
    assert.equal(JSON.stringify(f.repo.index), before, 'all modified metadata must roll back or be staged');
    assert.deepEqual(f.disk(), durable);
  });

  await test('no-failed-value-revival', 'a failed rename cannot be persisted by a later unrelated successful metadata update', async () => {
    const f = fixture();
    f.rejectNextWrite();
    await assert.rejects(f.repo.updateProfileMeta('p1', 'Rejected first', ''));
    await f.repo.updateProfileMeta('p2', '', 'green');
    observations.push({ case: 'later-unrelated-write', firstDiskName: f.disk().profiles[0].name });
    assert.equal(f.disk().profiles[0].name, 'Old first');
    assert.equal(f.disk().profiles[1].accentColor, 'green');
  });

  await test('queue-recovers-after-rejection', 'the repository queue accepts a later rename after an earlier write rejects', async () => {
    const f = fixture();
    f.rejectNextWrite();
    const bad = f.repo.updateProfileMeta('p1', 'Rejected first', '').then(
      () => 'resolved', () => 'rejected');
    const good = f.repo.updateProfileMeta('p1', 'Final first', '');
    assert.equal(await bad, 'rejected');
    assert.equal((await good).name, 'Final first');
    assert.equal(f.repo.listProfiles()[0].name, 'Final first');
    assert.equal(f.disk().profiles[0].name, 'Final first');
  });

  await test('rollback-before-next-queued-write', 'rollback completes inside the queue before a concurrent tail update serializes its JSON', async () => {
    const f = fixture();
    const originalFirst = { ...f.repo.index.profiles[0] };
    const gate = f.holdWrites();
    f.rejectNextWrite();
    const bad = f.repo.updateProfileMeta('p1', 'Rejected first', 'red').then(
      () => 'resolved', () => 'rejected');
    await until(() => f.metrics.writes === 1);
    const good = f.repo.updateProfileMeta('p2', '', 'green');
    await settleTurns();
    assert.equal(f.metrics.writes, 1, 'the tail job cannot enter the paused write');
    assert.equal(f.disk().profiles[0].name, 'Old first', 'paused write is not durable yet');
    gate.resolve();
    assert.equal(await bad, 'rejected', 'repository rejection is still visible to its caller');
    assert.equal((await good).accentColor, 'green');
    assert.equal(f.metrics.writes, 2);
    const secondWrite = f.metrics.writeHistory[1];
    observations.push({ case: 'queued-rollback', firstAttempt: f.metrics.writeHistory[0].profiles[0],
      secondAttempt: secondWrite.profiles[0] });
    for (const field of ['name', 'accentColor', 'lastUsedAt']) {
      assert.equal(secondWrite.profiles[0][field], originalFirst[field], field + ' restored before tail flush');
      assert.equal(f.repo.index.profiles[0][field], originalFirst[field]);
      assert.equal(f.disk().profiles[0][field], originalFirst[field]);
    }
    assert.equal(secondWrite.profiles[1].accentColor, 'green');
    await f.repo.updateProfileMeta('p1', 'Final first', '');
    assert.equal(f.metrics.writes, 3, 'queue remains usable after failed head and successful tail');
    assert.equal(f.disk().profiles[0].name, 'Final first');
    assert.equal(f.disk().profiles[1].accentColor, 'green');
  });

  await test('coordinator-consumes-storage-failure', 'coordinator handles failed rename, gives feedback and preserves its published name', async () => {
    const f = fixture();
    const before = f.c.getSnapshot();
    f.rejectNextWrite();
    const outcome = await f.c.renameProfile('p1', 'Rejected first').then(
      () => 'resolved', () => 'rejected');
    observations.push({ case: 'coordinator-failure', outcome, memoryName: f.repo.listProfiles()[0].name,
      diskName: f.disk().profiles[0].name, snapshotName: f.c.getSnapshot().profiles[0].name });
    assert.equal(outcome, 'resolved', 'UI callback must not inherit a storage rejection');
    assert.equal(f.metrics.toasts.length, 1, 'a live UI receives one failure feedback');
    assert.equal(f.metrics.refreshes, 0);
    assert.equal(f.metrics.publishCalls, 0);
    assert.equal(f.metrics.publishes, 0);
    assert.equal(f.c.getSnapshot(), before);
    assert.equal(f.c.getSnapshot().profiles[0].name, 'Old first');
    assert.equal(f.repo.listProfiles()[0].name, 'Old first');
    assert.equal(f.disk().profiles[0].name, 'Old first');
  });

  await test('real-ui-storage-failure-chain', 'the actual rename bar/host callback chain never leaves a rejected promise unhandled', async () => {
    const f = fixture();
    const unhandled = [];
    const listener = error => unhandled.push(error.message);
    const host = Object.assign(new Host(), { coordinator: f.c });
    const tab = Object.assign(new Tab(), {
      disposed: false, renamingProfileId: 'p1', renameDraftText: 'Rejected first',
      animateState(_duration, update) { update(); }, onRenameProfile: host.callback()
    });
    process.on('unhandledRejection', listener);
    try {
      f.rejectNextWrite();
      tab.commitRename();
      assert.equal(tab.renamingProfileId, '');
      assert.equal(tab.renameDraftText, '', 'rename bar closes in the initiating turn');
      await settleTurns();
      observations.push({ case: 'host-rejection', unhandled: unhandled.slice(), toasts: f.metrics.toasts.length });
      assert.deepEqual(unhandled, []);
    } finally {
      process.removeListener('unhandledRejection', listener);
    }
  });

  await test('host-consumes-independent-rejection', 'the real host consumes an independently rejected coordinator promise and logs only a fixed operation', async () => {
    const unhandled = [];
    const listener = error => unhandled.push(error.message);
    const calls = [];
    const host = Object.assign(new Host(), { coordinator: {
      renameProfile(profileId, name) {
        calls.push({ profileId, name });
        return Promise.reject(new Error('Synthetic callback rejection'));
      }
    } });
    const tab = Object.assign(new Tab(), {
      disposed: false, renamingProfileId: 'synthetic-independent-profile',
      renameDraftText: '  Synthetic independent rename  ',
      animateState(_duration, update) { update(); }, onRenameProfile: host.callback()
    });
    const logStart = hostLogs.length;
    process.on('unhandledRejection', listener);
    try {
      tab.commitRename();
      assert.equal(tab.renamingProfileId, '');
      assert.equal(tab.renameDraftText, '', 'bar closes in the initiating turn');
      assert.deepEqual(calls, [{
        profileId: 'synthetic-independent-profile', name: 'Synthetic independent rename'
      }]);
      await settleTurns();
      assert.deepEqual(unhandled, []);
      const entries = hostLogs.slice(logStart);
      assert.equal(entries.length, 1, 'the host logs one fixed failure operation');
      assert.ok(entries[0].args.every(value => typeof value === 'string'));
      assert.match(entries[0].args.join(' '), /rename|重命名/i);
      assert.doesNotMatch(JSON.stringify(entries), /Synthetic callback rejection|synthetic-independent-profile|Synthetic independent rename/);
    } finally {
      process.removeListener('unhandledRejection', listener);
    }
  });

  await test('empty-and-busy-do-not-write', 'empty name and backup-busy entry paths do not write metadata', async () => {
    const f = fixture();
    await f.c.renameProfile('p1', '   ');
    f.c.profileTransferBusy = true;
    await f.c.renameProfile('p1', 'Blocked first');
    assert.equal(f.metrics.writes, 0);
    assert.equal(f.metrics.refreshes, 0);
    assert.equal(f.metrics.publishes, 0);
    assert.equal(f.metrics.toasts.length, 1, 'busy feedback is preserved');
  });

  await test('dispose-replaces-default-snapshot', 'dispose releases its last snapshot graph without mutating an already-published snapshot', async () => {
    const f = fixture();
    f.c.nodes = Array.from({ length: 10000 }, (_, i) => ({ name: 'synthetic-node-' + i }));
    f.c.documentStartScripts = [{ script: 'synthetic-only '.repeat(131072) }];
    f.c.subscriptions = [{ id: 'synthetic-subscription', nodes: f.c.nodes }];
    f.c.snapshot = f.c.buildSnapshot();
    const before = f.c.getSnapshot();
    const oldNodes = before.nodes;
    const beforeJson = JSON.stringify(before);
    f.c.dispose();
    const after = f.c.getSnapshot();
    observations.push({ case: 'disposed-snapshot', sameSnapshot: after === before,
      liveNodes: f.c.nodes.length, snapshotNodes: after.nodes.length });
    assert.notEqual(after, before, 'coordinator releases its old snapshot reference');
    const expectedDefault = App.buildDefaultAppUiSnapshot();
    assert.match(after.webMountKey, /^boot_\d+$/, 'disposed snapshot has a fresh boot mount key');
    expectedDefault.webMountKey = after.webMountKey;
    assert.deepEqual(after, expectedDefault, 'disposed snapshot is the real default factory value');
    for (const field of ['profiles', 'nodes', 'subscriptions', 'documentStartScripts',
      'enabledSubscriptionIds', 'purityEntries', 'chainedEligibleNames', 'screeningTopNodes']) {
      assert.equal(after[field].length, 0, field + ' is empty after disposal');
    }
    assert.equal(before.nodes, oldNodes);
    assert.equal(before.nodes.length, 10000, 'external snapshot owners retain their immutable view');
    assert.equal(before.documentStartScripts.length, 1);
    assert.equal(before.subscriptions.length, 1);
    assert.equal(JSON.stringify(before), beforeJson, 'no field of the external old snapshot is mutated');
    assert.equal(f.metrics.publishCalls, 0);
    assert.equal(f.metrics.publishes, 0, 'disposal does not publish into old listeners');
    f.c.dispose();
    assert.equal(f.c.getSnapshot(), after, 'repeat disposal is idempotent');
    assert.equal(f.metrics.shutdowns, 1);
  });

  await test('post-dispose-rename-is-inert', 'rename called after disposal does not write, toast or repopulate disposed state', async () => {
    const f = fixture();
    f.c.dispose();
    const disposedSnapshot = f.c.getSnapshot();
    f.c.profileTransferBusy = true;
    const writes = f.metrics.writes;
    await f.c.renameProfile('p1', 'Too late');
    assert.equal(f.metrics.writes, writes);
    assert.equal(f.metrics.refreshes, 0);
    assert.equal(f.metrics.publishCalls, 0);
    assert.equal(f.metrics.publishes, 0);
    assert.equal(f.metrics.toasts.length, 0);
    assert.equal(f.c.profiles.length, 0);
    assert.equal(f.c.getSnapshot(), disposedSnapshot);
  });

  await test('accepted-success-after-dispose', 'an accepted successful write may finish after disposal without refreshing or publishing the dead UI', async () => {
    const f = fixture();
    const gate = f.holdWrites();
    const rename = f.c.renameProfile('p1', 'Accepted first');
    await until(() => f.metrics.writes === 1);
    const pendingSnapshotName = f.c.getSnapshot().profiles[0].name;
    observations.push({ case: 'pending-write-visibility', repositoryName: f.repo.listProfiles()[0].name,
      snapshotName: pendingSnapshotName, diskName: f.disk().profiles[0].name });
    assert.equal(pendingSnapshotName, 'Old first');
    assert.equal(f.disk().profiles[0].name, 'Old first');
    f.c.dispose();
    const disposedSnapshot = f.c.getSnapshot();
    gate.resolve();
    await rename;
    assert.equal(f.disk().profiles[0].name, 'Accepted first', 'already accepted persistence is not cancelled');
    assert.equal(f.metrics.refreshes, 0);
    assert.equal(f.metrics.publishCalls, 0);
    assert.equal(f.metrics.publishes, 0);
    assert.equal(f.metrics.toasts.length, 0);
    assert.equal(f.c.profiles.length, 0, 'late success cannot repopulate cleared UI data');
    assert.equal(f.c.getSnapshot(), disposedSnapshot, 'late completion cannot replace the disposed snapshot');
    const expectedDisposedDefault = App.buildDefaultAppUiSnapshot();
    expectedDisposedDefault.webMountKey = disposedSnapshot.webMountKey;
    assert.deepEqual(disposedSnapshot, expectedDisposedDefault);
  });

  await test('accepted-failure-after-dispose', 'an accepted failed write after disposal settles quietly and keeps prior durable/in-memory metadata', async () => {
    const f = fixture();
    const gate = f.holdWrites();
    f.rejectNextWrite();
    const rename = f.c.renameProfile('p1', 'Rejected late').then(
      () => 'resolved', () => 'rejected');
    await until(() => f.metrics.writes === 1);
    f.c.dispose();
    const disposedSnapshot = f.c.getSnapshot();
    gate.resolve();
    assert.equal(await rename, 'resolved');
    assert.equal(f.disk().profiles[0].name, 'Old first');
    assert.equal(f.repo.listProfiles()[0].name, 'Old first');
    assert.equal(f.metrics.refreshes, 0);
    assert.equal(f.metrics.publishCalls, 0);
    assert.equal(f.metrics.publishes, 0);
    assert.equal(f.metrics.toasts.length, 0, 'a discarded UI receives no failure toast');
    assert.equal(f.c.profiles.length, 0);
    assert.equal(f.c.getSnapshot(), disposedSnapshot);
    const expectedDisposedDefault = App.buildDefaultAppUiSnapshot();
    expectedDisposedDefault.webMountKey = disposedSnapshot.webMountKey;
    assert.deepEqual(disposedSnapshot, expectedDisposedDefault);
  });
}

main().catch(error => {
  failed++;
  console.error('FAIL setup: ' + error.stack);
}).finally(() => {
  const expectedFailed = [
    'repository-three-field-rollback', 'no-failed-value-revival',
    'rollback-before-next-queued-write', 'coordinator-consumes-storage-failure',
    'real-ui-storage-failure-chain', 'host-consumes-independent-rejection',
    'dispose-replaces-default-snapshot', 'post-dispose-rename-is-inert',
    'accepted-success-after-dispose', 'accepted-failure-after-dispose'
  ].sort();
  const actualFailed = results.filter(result => !result.pass).map(result => result.id).sort();
  const expectedFailureSetMatches = results.length === 13 &&
    JSON.stringify(expectedFailed) === JSON.stringify(actualFailed);
  console.log('OBSERVATIONS ' + JSON.stringify(observations));
  console.log('CONTRACT ' + JSON.stringify({
    source: sourceCommit || 'working-tree', results, loadedSources,
    ...(expectRed ? { expectedFailureSetMatches } : {}),
    limits: 'Synthetic metadata and extracted production functions only; no ArkTS type/platform, device, real EIO or frame-timing claim.'
  }));
  console.log('RESULT passed=' + passed + ' failed=' + failed +
    ' total=' + (passed + failed) + ' skipped=0 source=' + (sourceCommit || 'working-tree'));
  if (expectRed ? !expectedFailureSetMatches : failed > 0) process.exitCode = 1;
});
