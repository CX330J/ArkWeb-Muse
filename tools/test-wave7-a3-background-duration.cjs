'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2] ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.resolve(__dirname, '../entry/src/main/ets');
const source = fs.readFileSync(path.join(root, 'entryability/EntryAbility.ets'), 'utf8');

let now = 1000;
const storage = new Map();
const writes = [];
const events = [];
const coordinator = {
  onAbilityForeground() { events.push('foreground'); },
  onAbilityBackground() { events.push('background'); },
  hasPendingBackgroundTail() { return false; },
  cancelBackgroundTail() { events.push('cancel-tail'); }
};
const modules = {
  '@kit.AbilityKit': {
    UIAbility: class {}, AbilityConstant: {}, Configuration: {},
    ConfigurationConstant: { ColorMode: { COLOR_MODE_DARK: 0, COLOR_MODE_LIGHT: 1 } }
  },
  '@kit.ArkWeb': { webview: { WebviewController: { resumeAllTimers() {}, pauseAllTimers() {} } } },
  '@kit.ArkUI': {
    KeyboardAvoidMode: { NONE: 4, RESIZE: 1 },
    display: {}, window: { AvoidAreaType: { TYPE_KEYBOARD: 1 } }
  },
  '@kit.BasicServicesKit': { BusinessError: class {}, deviceInfo: {}, emitter: { on() {}, off() {} } },
  '@kit.LocalizationKit': { i18n: {} },
  '@kit.PushKit': { pushService: {} },
  '../core/notifications/PushTokenStore': {
    initializeDevicePushToken() {}, releaseDevicePushTokenContext() {}, saveDevicePushToken() {}
  },
  '../core/notifications/PushTokenPolicy': {
    PushTokenFrameCallback: class {}, shouldStartPushTokenRequest: () => false
  },
  '@kit.BackgroundTasksKit': { backgroundTaskManager: {
    getTransientTaskInfo: async () => ({ remainingQuota: 0, transientTasks: [] }),
    requestSuspendDelay: () => ({ requestId: 1 }), cancelSuspendDelay() {}
  } },
  '../core/CoreServices': { CoreServices: {} },
  '../app/AppCoordinator': { AppCoordinator: { acquireShared: () => coordinator } },
  '../core/logging/SafeLogger': { appLogger: { info() {}, warn() {}, errorObject() {} } },
  '../core/constants/AppConfig': { extractStrictMuseHttpsUrl: () => '' },
  '../core/notifications/CloudPushService': {
    getCloudPushDeliveryId: () => 0, NOTIFY_PAIRED_PROFILE_KEY: '',
    validNotifyPairedProfileId: () => false
  },
  '../core/constants/StorageKeys': {
    INSET_TOP_VP: 'top', INSET_BOTTOM_VP: 'bottom', SCREEN_WIDTH_VP: 'width',
    SCREEN_HEIGHT_VP: 'height', IME_HEIGHT_VP: 'imeVp', IS_DARK_MODE: 'dark',
    DEEP_LINK_URL: 'deeplink', STAGE_STARTED_AT_MS: 'stage', US_LOCALE_FORCE_ENABLED: 'us',
    CLOUD_PUSH_NOTIFY_PROFILE_ID: 'cloud'
  },
  '../core/notifications/NotificationModels': {
    APP_FOREGROUND_KEY: 'foreground', MAX_NOTIFICATION_ROUTE_FIELD_LENGTH: 0,
    NotificationRoute: class {}, serializeNotificationRoute: () => ''
  },
  '../web/WebFileChooser': { isFilePickerActive: () => false },
  '../web/WebLifecycle': {
    WEB_BACKGROUND_TIMER_ACTIVITY: {
      reportPicker() {}, reportDownloadPicker() {}, reportBackgroundWork() {},
      snapshot() { return {}; }
    },
    pauseAllWebTimersIfIdle(background, snapshot, callback) { callback(); },
    resumeAllWebTimers(callback) { callback(); }
  }
};
const abilityModule = { exports: {} };
const output = ts.transpileModule(source, { compilerOptions: {
  target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
} }).outputText;
vm.runInNewContext(output, {
  exports: abilityModule.exports, require: name => modules[name] || {},
  AppStorage: {
    get: key => storage.get(key),
    setOrCreate: (key, value) => { writes.push([key, value]); storage.set(key, value); }
  },
  Date: { now: () => now },
  setTimeout: (callback) => { callback(); return 1; },
  clearTimeout() {},
  console
});
const EntryAbility = abilityModule.exports.default;
assert.equal(abilityModule.exports.BACKGROUND_DURATION_MS_KEY, 'muse_background_duration_ms',
  'background duration AppStorage key is exported and stable');

const ability = new EntryAbility();
ability.abilityVisible = true;
ability.mainWindow = null;
ability.contentLoaded = false;

ability.onForeground();
assert.deepEqual(writes.filter(([key]) => key === 'muse_background_duration_ms').at(-1),
  ['muse_background_duration_ms', 0],
  'a foreground without a recorded background publishes zero');

now = 1000;
ability.onBackground();
assert.equal(ability.lastBackgroundAtMs, 1000, 'background stores a monotonic timestamp');
assert.equal(ability.abilityVisible, false);

now = 11000;
ability.onBackground();
assert.equal(ability.lastBackgroundAtMs, 1000, 'a duplicate onBackground does not reset the timestamp');

now = 13000;
ability.onForeground();
const clearance = writes.filter(([key]) => key === 'muse_background_duration_ms').at(-1);
assert.equal(clearance[1], 12000, 'foreground computes the real background duration');
assert.equal(ability.lastBackgroundDurationMs, 12000);
assert.equal(ability.lastBackgroundAtMs, 0, 'foreground clears the background timestamp');
assert.equal(ability.abilityVisible, true);

now = 14000;
ability.onForeground();
assert.deepEqual(writes.filter(([key]) => key === 'muse_background_duration_ms').at(-1),
  ['muse_background_duration_ms', 0], 'an immediate re-foreground publishes zero');
assert.ok(events.includes('foreground') && events.includes('background'),
  'coordinator lifecycle hooks still run unchanged');
console.log('PASS wave7 A3 background duration: timestamp, 12 s duration, duplicate guards and AppStorage exposure');
