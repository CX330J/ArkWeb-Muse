'use strict';

// Wave 10 focused guards: notification bookkeeping bounds, download failure
// cleanup, dialog listener idempotence, and the two shell/web reactivity fixes.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const Module = require('node:module');
const ts = require(process.argv[2] || path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));
const { root, payload } = require('./test-notification-content.cjs');

const logger = { debug() {}, info() {}, warn() {}, error() {}, errorObject() {} };
let cancelled = [];
const notifications = {
  SlotType: { SOCIAL_COMMUNICATION: 1, SERVICE_INFORMATION: 2, CONTENT_INFORMATION: 3, OTHER: 4 },
  ContentType: { NOTIFICATION_CONTENT_BASIC_TEXT: 1, NOTIFICATION_CONTENT_LONG_TEXT: 2 },
  publish: async () => {},
  setBadgeNumber: async () => {},
  cancel: async id => { cancelled.push(id); },
  cancelGroup: async () => {},
  getActiveNotifications: async () => [],
  getActiveNotificationCount: async () => 0,
  getNotificationParameters: async () => ({})
};
const previousLoad = Module._load;
Module._load = function (name, parent, main) {
  if (name === '@kit.NotificationKit') return { notificationManager: notifications };
  if (name === '@kit.PerformanceAnalysisKit') return { hilog: logger };
  if (name === '@kit.AbilityKit') return {
    wantAgent: { getWantAgent: async () => ({}), OperationType: { START_ABILITY: 1 },
      WantAgentFlags: { UPDATE_PRESENT_FLAG: 1 } }
  };
  return previousLoad.call(this, name, parent, main);
};

(async () => {
  const { AppNotificationService } = require(path.join(root, 'core/notifications/AppNotificationService.ets'));
  const context = { abilityInfo: { name: 'EntryAbility', bundleName: 'fixture' } };

  const service = new AppNotificationService();
  for (let i = 0; i < 400; i++) {
    const ok = await service.publishPayload(context, payload({
      kind: 'task', sessionId: 's' + i, eventId: 'e' + i, messageId: 'm' + i, body: 'fixture'
    }));
    assert.equal(ok, true);
  }
  const tracked = service.trackedIds.get('p1');
  assert.ok(tracked !== undefined && tracked.length <= 256, 'per-profile tracked ids stay bounded');
  assert.ok(service.sessionIds.size <= 256, 'session alias map stays bounded');
  assert.equal(service.sessionIds.has('p1:s399'), true, 'newest session alias is retained');
  assert.equal(service.sessionIds.has('p1:s0'), false, 'oldest session alias is evicted');

  const single = new AppNotificationService();
  cancelled = [];
  assert.equal(await single.publishPayload(context, payload({ body: 'fixture' })), true);
  const publishedId = single.trackedIds.get('p1')[0];
  await single.cancelByTag('p1', 's1');
  assert.ok(cancelled.includes(publishedId), 'published notification id is cancelled');
  assert.equal(single.trackedIds.size, 0, 'empty tracked-id bucket is pruned');
  assert.equal(single.sessionIds.size, 0, 'session aliases are cleared');

  // Download coordinator + dialog lifecycle with the real pure module code.
  const source = fs.readFileSync(path.join(root, 'web/WebDownloadService.ets'), 'utf8');
  const code = source.slice(source.indexOf('const TAG:'), source.indexOf('@CustomDialog')) +
    source.slice(source.indexOf('export struct DownloadConfirmDialog'), source.indexOf('  build() {'))
      .replace('export struct', 'export class').replaceAll('@State ', '') + '}\n' +
    source.slice(source.indexOf('const DOWNLOAD_PROGRESS_EVENT_ID:'));
  const events = [], listeners = [], deletions = [], api = {};
  const emitter = {
    on(name, fn) { listeners.push({ name, fn }); },
    off(name, fn) {
      const index = listeners.findIndex(entry => entry.name === name && entry.fn === fn);
      assert.ok(index >= 0, 'emitter.off must use the exact registered listener');
      listeners.splice(index, 1);
    },
    emit(name, event) { events.push([name, event.data]); }
  };
  class Delegate {
    onBeforeDownload(fn) { this.before = fn; }
    onDownloadUpdated(fn) { this.update = fn; }
    onDownloadFinish(fn) { this.finish = fn; }
    onDownloadFailed(fn) { this.fail = fn; }
  }
  vm.runInNewContext(ts.transpileModule(code, { compilerOptions: {
    module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021
  } }).outputText, { exports: api, webview: { WebDownloadDelegate: Delegate }, emitter,
    fileIo: { accessSync: () => true, mkdirSync() {}, unlink: async value => { deletions.push(value); } },
    describeCatchError: String, CoreServices: { logger },
    WebEgressGate: { isOpen: () => true, isWaitingForRoute: () => false },
    SchemeActionKind: { ALLOW_IN_WEB: 'allow_in_web' }, extractWebUrlHost: () => 'fixture.test',
    evaluateWebViewLoadIntercept: () => ({ action: 'allow_in_web' }) });
  let delegate;
  const coordinator = new api.WebDownloadCoordinator({ setDownloadDelegate(d) { delegate = d; } }, '/cache');
  coordinator.attachToController();
  let failedPath = '';
  const failing = { getGuid: () => 'g1', getSuggestedFileName: () => 'fail.bin', getUrl: () => 'https://fixture.test/fail',
    getPercentComplete: () => 0, cancel() {},
    start(value) { failedPath = value; throw new Error('disk full'); } };
  delegate.before(failing);
  assert.deepEqual(events.at(-1), ['webDownloadState', 3]);
  assert.equal(coordinator.hasActiveDownload(), false, 'failed start clears the active session');
  assert.equal(coordinator.currentTempPath, '', 'failed start clears the temp path');
  assert.equal(deletions.includes(failedPath), true, 'failed start removes its temp file');

  const dialog = new api.DownloadConfirmDialog();
  dialog.readState = () => null;
  dialog.aboutToAppear();
  dialog.aboutToAppear();
  assert.equal(listeners.length, 2, 're-appearing dialog does not stack emitter listeners');
  dialog.aboutToDisappear();
  assert.equal(listeners.length, 0, 'dialog disappear removes every listener');

  const contextMenu = fs.readFileSync(path.join(root, 'web/WebContextMenu.ets'), 'utf8');
  assert.match(contextMenu, /@State private cachedItems: Array<ContextMenuItem> = \[\];/);
  const pill = fs.readFileSync(path.join(root, 'ui/shell/EdgeControlPill.ets'), 'utf8');
  assert.doesNotMatch(pill, /pillWidthVp/);
  assert.match(pill, /Text\(this\.currentModeSubtitle\(\)\)/);

  console.log('PASS Wave 10 bounds, teardown and shell hygiene checks');
})().catch(err => {
  console.error(err);
  process.exit(1);
});
