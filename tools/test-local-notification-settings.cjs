'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');
const vm = require('node:vm');
const ts = require(process.argv[2] || path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));

const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = file => fs.readFileSync(path.join(root, file), 'utf8');
const compile = source => ts.transpileModule(source, {
  compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
}).outputText;

const coordinatorCode = read('app/AppCoordinator.ets');
const ast = ts.createSourceFile('coordinator.ts', coordinatorCode, ts.ScriptTarget.Latest, true);
const coordinator = ast.statements.find(node => ts.isClassDeclaration(node) && node.name?.text === 'AppCoordinator');
const methodNames = ['onLocalChatNotificationSettingChanged', 'stopLocalPushPresence',
  'canPublishLocalNotification', 'queueWebNotification', 'handleWebNotification'];
const methods = methodNames.map(name => {
  const member = coordinator.members.find(item => item.name?.getText(ast) === name);
  assert.ok(member, name);
  return member.getText(ast);
});
const coordinatorJs = compile('class Harness {' + methods.join('\n') + '}\nmodule.exports = Harness;');

const panelSource = read('ui/accounts/LocalNotificationPanel.ets');
const panelStart = panelSource.indexOf('export struct LocalNotificationPanel');
const panelBuild = panelSource.indexOf('\n  build() {', panelStart);
assert.ok(panelStart >= 0 && panelBuild > panelStart, 'find the component outside ArkUI build syntax');
const panelClass = panelSource.slice(panelStart, panelBuild).replace('export struct', 'class');
const panelJs = ts.transpileModule(panelClass + '\n}\nmodule.exports = LocalNotificationPanel;', {
  compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS, experimentalDecorators: true }
}).outputText;

function fixture() {
  const prefs = new Map(), visible = new Map(), cloudProfiles = new Set();
  const state = { failWrite: false, initialized: true };
  const CoreServices = {
    get isInitialized() { return state.initialized; },
    prefs: {
      getString: (key, fallback) => prefs.get(key) ?? fallback,
      putStringDurable: async (key, value) => {
        if (state.failWrite) throw new Error('write failed');
        prefs.set(key, value);
      }
    },
    logger: { info() {}, warn() {} }
  };
  const cloudOwnsChat = id => cloudProfiles.has(id);
  const module = { exports: {} };
  vm.runInNewContext(compile(read('core/notifications/NotificationPreferences.ets')), {
    module, exports: module.exports,
    require(name) {
      if (name === '../CoreServices') return { CoreServices };
      if (name === '../constants/AppConfig') return { PERSONAL_PUSH_MODE: true };
      if (name === './MuseTimer') return { cloudOwnsChat };
      if (name === './DirectPushSettings') return { directPushOwnsChat: () => false };
      throw new Error('Unexpected import: ' + name);
    },
    AppStorage: { setOrCreate: (key, value) => visible.set(key, value) }
  });
  const settings = module.exports;
  vm.runInNewContext(coordinatorJs, {
    module, CoreServices, cloudOwnsChat, PERSONAL_PUSH_MODE: true, TAG: 'test',
    localChatNotificationsEnabled: settings.localChatNotificationsEnabled,
    chatNotificationMode: settings.chatNotificationMode,
    parseBridgePayload: serialized => JSON.parse(serialized),
    formatNotificationDisplay: () => ({ suppress: false }),
    clearInterval
  });
  const value = new module.exports();
  const deliveries = [], published = [], acknowledged = [], completed = [], remembered = [], leases = [];
  const payload = { kind: 'chat', profileId: 'main', sessionId: 's1', source: 'title', body: 'reply' };
  Object.assign(value, {
    context: {}, activeProfile: { id: 'main' }, isCurrentNotificationScope: () => true,
    isAppForeground: () => false, shouldSuppressWebNotification: () => state.actuallyRead === true,
    acknowledgeLocalReply: item => acknowledged.push(item),
    conversationReplies: {
      replyCompleted: item => completed.push(item),
      markRead: item => state.markedRead = item,
      remember: item => remembered.push(item),
      complete() {}
    },
    notificationDelivery: { deliver: async (...args) => { deliveries.push(args); } },
    notificationService: {
      publishPayload: async (_context, item, current) => {
        await state.beforeNativePublish;
        if (!current()) return false;
        published.push(item);
        return true;
      }
    },
    cloudPush: { setLocalReceiver: async (...args) => { leases.push(args); } },
    finishLocalReply: () => { state.tailEnded = true; },
    pollLocalPushReceiver: () => { state.receiverRestarted = true; }
  });
  return { settings, state, visible, cloudProfiles, value, payload, deliveries, published,
    acknowledged, completed, remembered, leases };
}

test('the saved local choice defaults on and survives cloud taking over and stopping', async () => {
  const { settings, state, visible, cloudProfiles } = fixture();
  assert.equal(settings.chatNotificationMode('main'), 'local');
  await settings.saveLocalChatNotifications(false);
  assert.equal(settings.chatNotificationMode('main'), 'off');
  cloudProfiles.add('main');
  assert.equal(settings.chatNotificationMode('main'), 'cloud');
  assert.equal(settings.chatNotificationMode('other'), 'off');
  cloudProfiles.clear();
  assert.equal(settings.chatNotificationMode('main'), 'off');
  state.failWrite = true;
  await assert.rejects(settings.saveLocalChatNotifications(true), /write failed/);
  assert.equal(visible.get(settings.LOCAL_CHAT_NOTIFICATIONS_KEY), false);
  assert.equal(settings.localChatNotificationsEnabled(), false);
});

test('turning local off while publication waits suppresses the card and does not report handled', async () => {
  const { settings, state, value, payload, deliveries, published, acknowledged } = fixture();
  let release;
  state.beforeNativePublish = new Promise(resolve => { release = resolve; });
  value.queueWebNotification(payload, 's1', {});
  const [, , ready, publish] = deliveries[0];
  assert.equal(ready(), true);
  const inFlight = publish(payload);
  await settings.saveLocalChatNotifications(false);
  assert.equal(ready(), false);
  release();
  assert.equal(await inFlight, false);
  assert.equal(published.length, 0);
  assert.equal(acknowledged.length, 0);
  const approval = { ...payload, kind: 'approval' };
  value.queueWebNotification(approval, 'approval', {});
  assert.equal(await deliveries[1][3](approval), true);
  assert.deepEqual(published, [approval]);
});

test('disabled local notifications preserve actual reads and release the cloud receiver lease', async () => {
  const { settings, state, value, payload, leases, acknowledged, completed, remembered } = fixture();
  await settings.saveLocalChatNotifications(false);
  value.handleWebNotification(JSON.stringify(payload), '', 's1', {});
  assert.equal(completed.length, 1);
  assert.equal(remembered.length, 0);
  assert.equal(acknowledged.length, 0);
  assert.equal(state.markedRead, undefined);
  state.actuallyRead = true;
  value.handleWebNotification(JSON.stringify(payload), '', 's1', {});
  assert.equal(acknowledged.length, 1);
  assert.equal(state.markedRead.sessionId, 's1');
  value.localPushPresenceActive = true;
  value.pushPresenceRevision = 4;
  value.pushPresenceTimerId = -1;
  value.onLocalChatNotificationSettingChanged();
  assert.deepEqual(leases, [['', false]]);
  assert.equal(value.pushPresenceRevision, 5);
  assert.equal(state.tailEnded, true);
  await settings.saveLocalChatNotifications(true);
  value.onLocalChatNotificationSettingChanged();
  assert.equal(state.receiverRestarted, true);
});

for (const failWrite of [false, true]) {
  test(`a panel can save again after a ${failWrite ? 'failed' : 'successful'} save finishes while hidden`, async () => {
    const { settings, state } = fixture();
    const module = { exports: {} };
    let finishWrite;
    const pendingWrite = new Promise(resolve => { finishWrite = resolve; });
    const noOpDecorator = () => {};
    vm.runInNewContext(panelJs, {
      module, ...settings, Prop: noOpDecorator, State: noOpDecorator,
      DIRECT_PUSH_REVISION: 'directPushRevision',
      Watch: () => noOpDecorator, StorageProp: () => noOpDecorator,
      saveLocalChatNotifications: async enabled => {
        await pendingWrite;
        await settings.saveLocalChatNotifications(enabled);
      }
    });
    const panel = new module.exports();
    panel.profileId = 'main';
    panel.aboutToAppear();
    state.failWrite = failWrite;
    const saving = panel.change(false);
    assert.equal(panel.saving, true);
    panel.aboutToDisappear();
    finishWrite();
    await saving;
    panel.aboutToAppear();
    assert.equal(panel.saving, false);
    assert.equal(panel.choice, failWrite);
    assert.equal(panel.mode, failWrite ? 'local' : 'off');
    state.failWrite = false;
    await panel.change(!failWrite);
    assert.equal(panel.choice, !failWrite);
    assert.equal(settings.localChatNotificationsEnabled(), !failWrite);
  });
}
