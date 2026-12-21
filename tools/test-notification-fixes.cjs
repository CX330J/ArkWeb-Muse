const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const vm = require('node:vm');
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const { fixture, payload, models, done, root } = require('./test-notification-content.cjs');
let count = 0;
async function test(name, body) { await body(); count++; console.log('PASS ' + name); }
const logger = { debug() {}, info() {}, warn() {}, error() {}, errorObject() {} };
let flushFails = false, putFails = false, publishFails = false;
const requests = [], badges = [], deletions = [], downloadEvents = [], wantRequests = [], cancellations = [];
let activeNotifications = [], parameterReads = [], activeReadFails = false;
const activeParameters = new Map();
let pickerResolve;
const delegate = class {
  onBeforeDownload(fn) { this.before = fn; }
  onDownloadUpdated(fn) { this.updated = fn; }
  onDownloadFailed(fn) { this.failed = fn; }
  onDownloadFinish(fn) { this.finished = fn; }
};
const notifications = {
  SlotType: { SOCIAL_COMMUNICATION: 1, SERVICE_INFORMATION: 2, CONTENT_INFORMATION: 3, OTHER: 4 },
  ContentType: { NOTIFICATION_CONTENT_BASIC_TEXT: 1, NOTIFICATION_CONTENT_LONG_TEXT: 2 },
  publish: async request => { if (publishFails) throw { code: 1600001 }; requests.push(request); },
  setBadgeNumber: async count => { badges.push(count); },
  cancel: async id => { cancellations.push(id); }, cancelGroup: async () => {},
  getActiveNotifications: async () => {
    if (activeReadFails) throw { code: 1600003 };
    return activeNotifications;
  },
  getActiveNotificationCount: async () => {
    if (activeReadFails) throw { code: 1600003 };
    return activeNotifications.length;
  },
  getNotificationParameters: async id => {
    parameterReads.push(id);
    const value = activeParameters.get(id);
    if (value instanceof Error) throw value;
    return value || {};
  }
};
const previousLoad = Module._load;
Module._load = function (name, parent, main) {
  if (name === '@kit.PerformanceAnalysisKit') return { hilog: logger };
  if (name === '@kit.ArkWeb') return { webview: { WebDownloadDelegate: delegate } };
  if (name === '@kit.ArkTS') return { util: { Base64Helper: class {
    decodeSync(value) { return new Uint8Array(Buffer.from(value, 'base64')); }
  } } };
  if (name.endsWith('/WebEgressGate')) return { WebEgressGate: { isOpen: () => true, isWaitingForRoute: () => false } };
  if (name.endsWith('/WebSchemeRouter')) return {
    SchemeActionKind: { ALLOW_IN_WEB: 'allow_in_web' },
    extractWebUrlHost: () => 'fixture.test', evaluateWebViewLoadIntercept: () => ({ action: 'allow_in_web' })
  };
  if (name === '@kit.ArkData') return { preferences: { getPreferencesSync: () => ({
    putSync() { if (putFails) throw new Error('fixture write failed'); },
    flush: async () => { if (flushFails) throw new Error('fixture flush failed'); }
  }) } };
  if (name === '@kit.NotificationKit') return { notificationManager: notifications };
  if (name === '@kit.AbilityKit') return {
    wantAgent: { getWantAgent: async info => { wantRequests.push(info); return {}; }, OperationType: { START_ABILITY: 1 },
      WantAgentFlags: { UPDATE_PRESENT_FLAG: 1 } }
  };
  if (name === '@kit.BasicServicesKit') return {
    emitter: { emit: (name, value) => downloadEvents.push({ name, value }) }
  };
  if (name === '@kit.CoreFileKit') return {
    fileIo: { accessSync: () => true, unlink: async value => { deletions.push(value); },
      mkdirSync() {}, openSync: () => ({ fd: 1 }), closeSync() {}, readSync: () => 0 },
    picker: { DocumentSaveOptions: class {}, DocumentViewPicker: class {
      save() { return new Promise(resolve => { pickerResolve = resolve; }); }
    } }
  };
  if (name === '../core/CoreServices') return { CoreServices: { logger } };
  return previousLoad.call(this, name, parent, main);
};
(async () => {
  await test('a healthy same-chat document or pending same-chat load is reused', () => {
    const chat = 'https://muse.ai/chat/fixture';
    const other = 'https://muse.ai/chat/other';
    assert.equal(models.canReuseNotificationTarget(chat, chat, '', true, false), true);
    assert.equal(models.canReuseNotificationTarget(chat, other, chat, false, true), true);
    assert.equal(models.canReuseNotificationTarget(chat, chat, other, true, true), false);
    assert.equal(models.canReuseNotificationTarget(chat, chat, '', false, false), false);
    assert.equal(models.canReuseNotificationTarget(chat, other, '', true, false), false);
  });
  await test('native background with document visible keeps reply prefix', () => {
    const f = fixture({ hidden: false, foreground: false });
    f.ws.frame({ event: 'delta.text_append',
      payload: { session_id: 's1', message_id: 'm1', text_append: '回复开头' } });
    f.ws.frame(done('m1'));
    assert.equal(f.emitted[0].body, '回复开头');
  });
  await test('lifecycle pushes update background state without per-token native IPC', () => {
    const f = fixture({ hidden: false, foreground: true });
    const start = f.reads.foreground;
    for (let i = 0; i < 1000; i++) f.ws.frame({
      event: 'delta.text_append', payload: { session_id: 's1', message_id: 'm0', text_append: 'x' }
    });
    assert.equal(f.reads.foreground, start);
    f.setNativeForeground(false);
    f.ws.frame({ event: 'delta.text_append',
      payload: { session_id: 's1', message_id: 'm1', text_append: '后台回复' } });
    f.ws.frame(done('m1'));
    assert.equal(f.emitted[0].body, '后台回复');
  });
  await test('other-session route targets event session instead of current page', () => {
    const f = fixture();
    f.ws.frame(done('m2', { session_id: 's2', summary: 'fixture' }));
    assert.equal(f.emitted[0].url, 'https://muse.ai/chat/s2');
  });
  await test('a reply received outside chat opens the canonical side-chat route', () => {
    const f = fixture(); f.location.href = 'https://muse.ai/library';
    f.ws.frame(done('m2', { session_id: 's2', summary: 'fixture' }));
    assert.equal(f.emitted[0].url, 'https://muse.ai/thread/s2');
  });
  await test('explicit invalid navigation target is dropped', () => {
    const f = fixture();
    f.ws.frame(done('m1', { summary: 'fixture', url: 'https://other.example/chat/s1' }));
    assert.equal(f.emitted[0].url, '');
  });
  await test('final and safety replacement supersede preview; late preview cannot revert', () => {
    const gate = new models.NotificationThrottle();
    assert.equal(gate.allowPayload('', payload({ body: 'early', contentStage: 'preview' }), 1), true);
    const final = payload({ eventId: 'done', body: 'final', contentStage: 'final' });
    assert.equal(gate.allowPayload('', final, 60000), true);
    assert.equal(final.isUpdate, true);
    const replacement = payload({ eventId: 'safe', body: 'safe', contentStage: 'replacement' });
    assert.equal(gate.allowPayload('', replacement, 60001), true);
    assert.equal(gate.allowPayload('', payload({ body: 'old', contentStage: 'preview' }), 60002), false);
    assert.equal(gate.allowPayload('', replacement, 60003), false);
  });
  await test('empty safety replacement clears earlier text instead of preserving it', () => {
    const gate = new models.NotificationThrottle();
    gate.allowPayload('', payload({ body: 'old' }), 1);
    const replacement = payload({ contentStage: 'replacement' });
    assert.equal(gate.allowPayload('', replacement, 2), true);
    assert.equal(replacement.body, '');
  });
  await test('late name enrichment preserves final body and stage', () => {
    const gate = new models.NotificationThrottle();
    gate.allowPayload('', payload({ body: 'final', contentStage: 'final' }), 1);
    const named = payload({ body: 'old', agentName: 'Agent', contentStage: 'preview' });
    assert.equal(gate.allowPayload('', named, 2), true);
    assert.equal(named.body, 'final'); assert.equal(named.contentStage, 'final');
  });
  await test('same session/tag/event IDs are isolated between accounts', () => {
    const gate = new models.NotificationThrottle();
    assert.equal(gate.allowPayload('tag', payload(), 1000), true);
    assert.equal(gate.allowPayload('tag', payload({ profileId: 'p2' }), 1001), true);
  });
  await test('failed system publication leaves event eligible for immediate retry', async () => {
    const queue = new models.NotificationDeliveryQueue(new models.NotificationThrottle());
    let attempts = 0;
    const publish = async () => ++attempts > 1;
    assert.equal(await queue.deliver('', payload(), () => true, publish), false);
    assert.equal(await queue.deliver('', payload(), () => true, publish), true);
    assert.equal(attempts, 2);
  });
  await test('concurrent duplicates serialize to one successful publication', async () => {
    const queue = new models.NotificationDeliveryQueue(new models.NotificationThrottle());
    let attempts = 0;
    const publish = async () => { attempts++; return true; };
    const results = await Promise.all([
      queue.deliver('', payload(), () => true, publish),
      queue.deliver('', payload(), () => true, publish)
    ]);
    assert.deepEqual(results, [true, false]); assert.equal(attempts, 1);
  });
  await test('stale native account/mount/switch/disposal scopes are rejected', () => {
    const scope = new models.NotificationHostScope('p1', 'mount1');
    assert.equal(models.isCurrentNotificationHost(scope, 'p1', 'mount1', false, false), true);
    for (const args of [
      [scope, 'p2', 'mount1', false, false], [scope, 'p1', 'mount2', false, false],
      [scope, 'p1', 'mount1', true, false], [scope, 'p1', 'mount1', false, true],
      [undefined, 'p1', 'mount1', false, false]
    ]) assert.equal(models.isCurrentNotificationHost(...args), false);
  });
  await test('queued stale events are discarded before system publication', async () => {
    const queue = new models.NotificationDeliveryQueue(new models.NotificationThrottle());
    let calls = 0;
    assert.equal(await queue.deliver('', payload(), () => false, async () => { calls++; return true; }), false);
    assert.equal(calls, 0);
  });
  const { SessionIsolator } = require(path.join(root, 'profiles/SessionIsolator.ets'));
  await test('durable account switch aborts before wipe when vault save fails', async () => {
    const isolator = new SessionIsolator({
      loadVault: async () => null, saveVault: async () => { throw new Error('fixture'); }
    }, logger, { fetchAllCookies: async () => [] });
    let wiped = false;
    await assert.rejects(async () => {
      await isolator.captureActiveProfile('fixture', 'https://muse.ai',
        async () => JSON.stringify({ origin: 'https://muse.ai', localStorage: [],
          sessionStorage: [], capturedAt: 1 }), true, true);
      wiped = true;
    }, /保存失败/);
    assert.equal(wiped, false);
  });
  await test('durable capture rejects missing page snapshot and failed cookie read', async () => {
    let saves = 0;
    const repo = { loadVault: async () => null, saveVault: async () => { saves++; } };
    const isolator = new SessionIsolator(repo, logger, { fetchAllCookies: async () => [] });
    await assert.rejects(isolator.captureActiveProfile('p', 'https://muse.ai',
      async () => '', true, true), /尚未可靠保存/);
    const failedRead = new SessionIsolator(repo, logger,
      { fetchAllCookies: async () => { throw new Error('fixture'); } });
    await assert.rejects(failedRead.captureActiveProfile('p', 'https://muse.ai',
      async () => '', true, true), /读取当前账号/);
    assert.equal(saves, 0);
  });
  await test('failed or partial restore never certifies a healthy cookie jar', async () => {
    const failed = new SessionIsolator({ loadVault: async () => { throw new Error('fixture'); } },
      logger, {});
    assert.equal(await failed.restoreProfileSession('p'), null);
    assert.equal(failed.isLastRestoreHealthy(), false);
    const fresh = new SessionIsolator({ loadVault: async () => null }, logger, {});
    assert.equal(await fresh.restoreProfileSession('p'), null);
    assert.equal(fresh.isLastRestoreHealthy(), true);
    const partial = new SessionIsolator({ loadVault: async () => ({
      profileId: 'p', cookies: [{ name: 'fixture', value: 'fixture', domain: 'muse.ai',
        path: '/', secure: true, httpOnly: true, session: false, expires: 1900000000 }],
      storage: { origin: 'https://muse.ai', localStorage: [], sessionStorage: [], capturedAt: 1 },
      lastUrl: 'https://muse.ai', savedAt: 1
    }) }, logger, { configCookieSync() { throw new Error('fixture'); }, saveCookieSync() {} });
    await partial.restoreProfileSession('p');
    assert.equal(partial.isLastRestoreHealthy(), false);
  });
  const { PreferencesStore } = require(path.join(root, 'core/storage/PreferencesStore.ets'));
  await test('durable preference writes reject uninitialized, write, and flush failures', async () => {
    const prefs = new PreferencesStore();
    await assert.rejects(prefs.putStringDurable('fixture', 'dirty'), /尚未就绪/);
    await prefs.init({});
    putFails = true;
    await assert.rejects(prefs.putStringDurable('fixture', 'dirty'), /保存失败/);
    putFails = false; flushFails = true;
    await assert.rejects(prefs.putNumberDurable('fixture', 2), /保存失败/);
    flushFails = false;
    await prefs.putStringDurable('fixture', 'dirty');
  });
  const { AppNotificationService } = require(path.join(root, 'core/notifications/AppNotificationService.ets'));
  const context = { abilityInfo: { name: 'EntryAbility', bundleName: 'fixture' } };
  await test('returning to main clears its published reply after process recreation and keeps side replies', async () => {
    const service = new AppNotificationService();
    activeNotifications = [11, 12, 13, 14].map(id => ({ id }));
    activeParameters.set(11, { wantParameters: { 'muse.profileId': 'p1',
      'muse.sessionId': 'main-session', 'muse.mainConversation': true } });
    activeParameters.set(12, { wantParameters: { 'muse.profileId': 'p1',
      'muse.sessionId': 'side-session', 'muse.mainConversation': false } });
    activeParameters.set(13, { wantParameters: { 'muse.profileId': 'p2',
      'muse.sessionId': 'other-main', 'muse.mainConversation': true } });
    activeParameters.set(14, { wantParameters: { 'muse.profileId': 'p1',
      'muse.sessionId': 'page-title', 'muse.mainConversation': false } });
    let start = cancellations.length;
    await service.cancelVisibleConversation('p1', 'https://muse.ai/', () => true);
    assert.deepEqual(cancellations.slice(start).sort(), [11, 14]);
    start = cancellations.length;
    await service.cancelVisibleConversation('p1', 'https://muse.ai/thread/side-session', () => true);
    assert.deepEqual(cancellations.slice(start), [12]);
    activeNotifications = []; activeParameters.clear();
  });
  await test('visible notification cleanup stops when native foreground scope changes', async () => {
    const service = new AppNotificationService();
    activeNotifications = [{ id: 21 }, { id: 22 }];
    activeParameters.set(21, { wantParameters: { 'muse.profileId': 'p1',
      'muse.sessionId': 'main-session', 'muse.mainConversation': true } });
    activeParameters.set(22, new Error('parameters unavailable'));
    const start = cancellations.length;
    let checks = 0;
    await service.cancelVisibleConversation('p1', 'https://muse.ai/', () => ++checks < 3);
    assert.equal(cancellations.length, start, 'an async query cannot clear after Home or account switch');
    await service.cancelVisibleConversation('p1', 'https://untrusted.example/', () => true);
    assert.equal(cancellations.length, start);
    activeReadFails = true;
    await service.cancelVisibleConversation('p1', 'https://muse.ai/', () => true);
    activeReadFails = false;
    activeNotifications = []; activeParameters.clear();
  });
  await test('task status cannot overwrite a chat reply from the same session', async () => {
    const service = new AppNotificationService();
    const chat = payload({ body: 'Current reply', mainConversation: true, url: 'https://muse.ai/' });
    const task = payload({ kind: 'task', eventId: 'task:completed', body: 'Task completed' });
    const start = requests.length, agents = wantRequests.length;
    await service.publishPayload(context, chat);
    await service.publishPayload(context, task);
    await service.publishPayload(context, payload({ ...task, eventId: 'task:updated' }));
    const sent = requests.slice(start);
    assert.notEqual(sent[0].id, sent[1].id, 'independent notification categories need independent IDs');
    assert.equal(sent[1].id, sent[2].id, 'task updates keep their stable ID');
    assert.equal(sent[0].id, models.notificationIdForSession(chat.profileId, chat.sessionId));
    assert.notEqual(wantRequests[agents].requestCode, wantRequests[agents + 1].requestCode,
      'a later task must not replace the chat WantAgent');
    const cancelled = cancellations.length;
    await service.cancelByTag(chat.profileId, chat.sessionId);
    assert.deepEqual(new Set(cancellations.slice(cancelled)), new Set([sent[0].id, sent[1].id]));
    assert.equal(service.sessionIds.size, 0, 'cancellation removes every alias of the published IDs');
  });
  await test('category cancellation retains unrelated sessions and accounts', async () => {
    const service = new AppNotificationService();
    const start = requests.length;
    for (const patch of [{ kind: 'task', sessionId: '' }, { kind: 'system', sessionId: '' },
      { kind: 'approval', sessionId: 'other' }, { kind: 'task', profileId: 'p2' }]) {
      assert.equal(await service.publishPayload(context, payload({ body: 'fixture', ...patch })), true);
    }
    const sent = requests.slice(start);
    assert.equal(new Set(sent.map(request => request.id)).size, 4);
    let cancelled = cancellations.length;
    await service.cancelByTag('p1', 'task');
    assert.deepEqual(cancellations.slice(cancelled), [sent[0].id]);
    cancelled = cancellations.length;
    await service.cancelByTag('p1', '');
    assert.deepEqual(cancellations.slice(cancelled), [sent[1].id]);
    cancelled = cancellations.length;
    await service.cancelByTag('p2', 's1');
    assert.deepEqual(cancellations.slice(cancelled), [sent[3].id]);
    cancelled = cancellations.length;
    await service.cancelByTag('p1', 'other');
    assert.deepEqual(cancellations.slice(cancelled), [sent[2].id]);
    assert.equal(service.sessionIds.size, 0);
  });
  await test('native WantAgent and Ability round-trip preserve the main chat route', async () => {
    const service = new AppNotificationService();
    await service.publishPayload(context, payload({ mainConversation: true,
      body: 'Main reply', url: 'https://muse.ai/' }));
    const want = wantRequests.at(-1).wants[0];
    assert.equal(want.parameters['muse.mainConversation'], true);
    const source = fs.readFileSync(path.join(root, 'entryability/EntryAbility.ets'), 'utf8');
    const ast = ts.createSourceFile('Ability.ts', source, ts.ScriptTarget.Latest, true);
    const ability = ast.statements.find(node => ts.isClassDeclaration(node) && node.name?.text === 'EntryAbility');
    const names = ['extractNotificationRoute', 'readWantString', 'readWantNumber', 'hasOversizedWantField'];
    const methods = names.map(name => ability.members.find(member => member.name?.getText(ast) === name).getText(ast));
    const bounded = ast.statements.find(node => ts.isFunctionDeclaration(node) && node.name?.text === 'parseBoundedWantNumber');
    const sandbox = { module: { exports: {} }, Number, serializeNotificationRoute: models.serializeNotificationRoute,
      DIRECT_PUSH_ACTION: 'cloud-chat',
      ...require(path.join(root, 'core/notifications/DirectPushPolicy.ets')),
      ...require(path.join(root, 'core/constants/AppConfig.ets')),
      MAX_WANT_NUMBER: 2147483647, MAX_WANT_NONCE: Number.MAX_SAFE_INTEGER,
      MAX_NOTIFICATION_ROUTE_FIELD_LENGTH: models.MAX_NOTIFICATION_ROUTE_FIELD_LENGTH };
    vm.runInNewContext(ts.transpileModule(bounded.getText(ast).replace(/^export /, '') +
      '\nclass Harness {' + methods.join('\n') + '} module.exports = Harness;', {
      compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
    }).outputText, sandbox);
    const route = models.parseNotificationRoute(new sandbox.module.exports().extractNotificationRoute(want));
    assert.equal(route.url, 'https://muse.ai/');
    assert.equal(route.mainConversation, true);
    assert.equal(route.sessionId, 's1');
  });
  await test('notification content updates do not increment badge; absolute counts stay absolute', async () => {
    const service = new AppNotificationService();
    const beforeBadges = badges.length;
    await service.publishPayload(context, payload({ body: 'fixture', unreadCount: 3 }));
    await service.publishPayload(context, payload({ body: 'final', isUpdate: true, silent: true }));
    assert.deepEqual(requests.slice(-2).map(request => request.badgeNumber), [0, 0]);
    assert.deepEqual(badges.slice(beforeBadges), [3]);
    assert.equal(requests.at(-1).notificationSlotType, notifications.SlotType.CONTENT_INFORMATION);
  });
  await test('five fresh replies re-alert on the same session ID while enrichment stays silent', async () => {
    const service = new AppNotificationService();
    const gate = new models.NotificationThrottle();
    const start = requests.length;
    for (let round = 0; round < 5; round++) {
      const fresh = payload({ eventId: 'reply:' + round, messageId: 'message:' + round,
        body: 'reply ' + round, contentStage: 'final', silent: false, unreadCount: 0 });
      assert.equal(gate.allowPayload('', fresh, 10000 + round * 6000), true);
      assert.equal(await service.publishPayload(context, fresh), true);
      const enriched = payload({ ...fresh, eventId: 'enriched:' + round, agentName: 'Named agent' });
      assert.equal(gate.allowPayload('', enriched, 10001 + round * 6000), true);
      assert.equal(enriched.isUpdate, true);
      assert.equal(enriched.silent, true);
      assert.equal(await service.publishPayload(context, enriched), true);
    }
    const sent = requests.slice(start);
    assert.equal(new Set(sent.map(request => request.id)).size, 1, 'one shade entry per conversation');
    for (let index = 0; index < sent.length; index++) {
      const enrichment = index % 2 === 1;
      assert.equal(sent[index].isAlertOnce, enrichment, 'fresh replies must retain configured alert behavior');
      assert.equal(sent[index].notificationSlotType, enrichment
        ? notifications.SlotType.CONTENT_INFORMATION : notifications.SlotType.SOCIAL_COMMUNICATION);
      assert.equal(sent[index].badgeNumber, enrichment ? 0 : 1);
    }
  });
  await test('native publish failure is observable to delivery queue', async () => {
    const service = new AppNotificationService(); publishFails = true;
    assert.equal(await service.publishPayload(context, payload()), false);
    publishFails = false;
  });
  await test('pending old download save cannot clear a newer transfer', async () => {
    const filename = path.join(root, 'web/WebDownloadService.ets');
    const source = fs.readFileSync(filename, 'utf8');
    const pure = source.slice(0, source.indexOf('@CustomDialog')) +
      source.slice(source.indexOf('const DOWNLOAD_PROGRESS_EVENT_ID:'));
    const testModule = new Module(filename, module);
    testModule.filename = filename;
    testModule.paths = module.paths;
    testModule._compile(ts.transpileModule(pure, {
      compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021 }
    }).outputText, filename);
    let bound;
    const coordinator = new testModule.exports.WebDownloadCoordinator(
      { setDownloadDelegate(value) { bound = value; } }, 'fixture-cache');
    coordinator.attachToController();
    const item = () => ({ cancel() {}, getUrl: () => 'https://fixture.test/file', start(value) { this.path = value; } });
    const first = item(), second = item();
    bound.before(first);
    const save = coordinator.saveCompletedFile(context);
    bound.before(second);
    assert.notEqual(first.path, second.path);
    assert.equal(deletions.includes(first.path), false);
    pickerResolve([]);
    await save;
    assert.equal(coordinator.currentItem, second);
    assert.equal(coordinator.currentTempPath, second.path);
    assert.equal(deletions.includes(first.path), true);
    coordinator.detach();
    const eventsBefore = downloadEvents.length;
    bound.finished(second); bound.failed(second);
    assert.equal(downloadEvents.length, eventsBefore);
  });
  console.log('Copy-only fixes: ' + count + ' tests passed.');
})().catch(error => { console.error(error.stack); process.exitCode = 1; });
