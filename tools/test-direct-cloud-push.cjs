'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');
const vm = require('node:vm');
const ts = require(process.argv[2] || path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));

const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = name => fs.readFileSync(path.join(root, name + '.ets'), 'utf8');
const notification = name => 'core/notifications/' + name;
const compile = source => ts.transpileModule(source, {
  compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS, experimentalDecorators: true }
}).outputText;

function load(code, bindings = {}, imports = {}) {
  const module = { exports: {} };
  vm.runInNewContext(code, {
    module, exports: module.exports,
    require(name) {
      assert.ok(Object.hasOwn(imports, name), `Unexpected import: ${name}`);
      return imports[name];
    },
    ...bindings
  });
  return module.exports;
}

function statements(source, names) {
  const file = ts.createSourceFile('fixture.ts', source, ts.ScriptTarget.Latest, true);
  return names.map(name => {
    const statement = file.statements.find(node => node.name?.text === name ||
      (ts.isVariableStatement(node) && node.declarationList.declarations.some(item => item.name.getText(file) === name)));
    assert.ok(statement, `Missing production declaration: ${name}`);
    return statement.getText(file);
  }).join('\n');
}

function methods(source, className, names) {
  const file = ts.createSourceFile('fixture.ts', source, ts.ScriptTarget.Latest, true);
  const klass = file.statements.find(node => ts.isClassDeclaration(node) && node.name?.text === className);
  assert.ok(klass, `Missing production class: ${className}`);
  return names.map(name => {
    const member = klass.members.find(node => node.name?.getText(file) === name);
    assert.ok(member, `Missing production method: ${name}`);
    return member.getText(file);
  }).join('\n');
}

const code = Object.fromEntries([
  'DirectPushPolicy', 'DirectPushSettings', 'NotificationModeLock', 'NotificationModels',
  'NotificationPreferences', 'PushTokenPolicy', 'PushTokenStore'
].map(name => [name, compile(read(notification(name)))]));
if (process.env.ARKWEB_DIRECT_PUSH_SETTINGS_SOURCE_FILE) {
  code.DirectPushSettings = compile(fs.readFileSync(process.env.ARKWEB_DIRECT_PUSH_SETTINGS_SOURCE_FILE, 'utf8'));
}
const appConfig = load(compile(read('core/constants/AppConfig')));
const policy = load(code.DirectPushPolicy);
const models = load(code.NotificationModels, {}, { '../constants/AppConfig': appConfig });
const STATE = policy.DIRECT_PUSH_STATE_KEY;
const PENDING = policy.DIRECT_PUSH_PENDING_KEY;
const context = { cacheDir: 'unused-fake-cache' };
const profileId = 'profile_A';
const extraProfileId = 'profile_B';
const token = 'fixture-device-token-abcdefghijklmnopqrstuvwxyz';
const newToken = 'fixture-next-device-token-abcdefghijklmnopqrstuvwxyz';
const personalProfileKey = 'fixture.personal.profile';
const timerCode = compile(statements(read(notification('MuseTimer')), [
  'CHAT_MODE', 'LAST_CHECK', 'CAP_FILE', 'RENEW_AFTER', 'serial', 'single', 'boundProfile',
  'requireOwner', 'cloudOwnsChat', 'recordMode', 'remember', 'changeTimer', 'refreshEnabled'
]));
const timerConstants = load(compile(statements(read(notification('MuseTimer')), ['CHAT_MODE']) +
  '\nexports.CHAT_MODE = CHAT_MODE;'));
const timerModeKey = timerConstants.CHAT_MODE;

const abilitySource = read('entryability/EntryAbility');
const abilityMethods = [
  'onCreate', 'onNewWant', 'registerNotificationWant', 'extractNotificationRoute',
  'extractAllowedDeepLink', 'readWantString', 'readWantNumber', 'hasOversizedWantField'
];
const abilityCode = compile(statements(abilitySource, ['MAX_WANT_NUMBER', 'MAX_WANT_NONCE', 'parseBoundedWantNumber']) +
  '\nexport class Harness {\n' + methods(abilitySource, 'EntryAbility', abilityMethods) + '\n}');
const deliveryCode = compile('export class Harness {\n' + methods(read('app/AppCoordinator'), 'AppCoordinator',
  ['canPublishLocalNotification', 'queueWebNotification']) + '\n}');
const navigationCode = compile('export class Harness {\n' + methods(read('app/AppCoordinator'), 'AppCoordinator',
  ['advanceNotificationRoute', 'releaseNotificationRoute']) + '\n}');
const navigationHelpers = load(compile(statements(read('app/CoordinatorHelpers'),
  ['resolveNotificationTargetProfile'])));

const panelSource = read('ui/accounts/DirectPushPanel');
const panelStart = panelSource.indexOf('export struct DirectPushPanel');
const panelBuild = panelSource.indexOf('\n  build() {', panelStart);
assert.ok(panelStart >= 0 && panelBuild > panelStart, 'Find the component outside ArkUI declarative syntax');
const panelCode = compile(panelSource.slice(panelStart, panelBuild).replace('export struct', 'class') +
  '\n}\nmodule.exports = DirectPushPanel;');

function deferred() {
  let finish;
  const promise = new Promise(resolve => { finish = resolve; });
  return { promise, finish };
}

const tick = () => new Promise(resolve => setImmediate(resolve));
const plain = value => JSON.parse(JSON.stringify(value));
const channel = digit => `arkweb.muse.direct.v1.${digit.repeat(32)}`;

function device(durable = new Map(), bindings = new Set()) {
  return { durable, bindings, calls: [], copied: [], nextUuid: 0, hooks: {},
    timerActive: false, timerLeaseEnabled: false, providerToken: token };
}

function runtime(os = device()) {
  const appStorage = new Map();
  const globals = {
    AppStorage: { get: key => appStorage.get(key), setOrCreate: (key, value) => appStorage.set(key, value) }
  };
  const CoreServices = {
    isInitialized: true,
    init: async () => {},
    prefs: {
      getString: (key, fallback) => os.durable.get(key) ?? fallback,
      putString: async (key, value) => {
        await os.hooks.beforeWrite?.(key, value);
        os.durable.set(key, value);
      },
      putStringDurable: async (key, value) => {
        await os.hooks.beforeWrite?.(key, value);
        os.durable.set(key, value);
      }
    },
    vault: {
      encryptString: async value => {
        await os.hooks.beforeEncrypt?.(value);
        return `fixture-sealed:${value}`;
      },
      decryptString: async sealed => {
        await os.hooks.beforeDecrypt?.(sealed);
        return sealed.slice('fixture-sealed:'.length);
      }
    }
  };
  const modes = load(code.NotificationModeLock);
  const native = {
    '@kit.AbilityKit': {},
    '@kit.ArkTS': { util: { generateRandomUUID(random) {
      assert.equal(random, true);
      return `00000000-0000-4000-8000-${(++os.nextUuid).toString(16).padStart(12, '0')}`;
    } } },
    '@kit.BasicServicesKit': { pasteboard: {
      MIMETYPE_TEXT_PLAIN: 'text/plain', createData: (_type, text) => text,
      getSystemPasteboard: () => ({ setData: async text => {
        await os.hooks.beforeCopy?.(text);
        os.copied.push(text);
      } })
    } },
    '@kit.NotificationKit': { notificationManager: {
      isNotificationEnabled: async () => true, requestEnableNotification: async () => {}
    } },
    '@kit.PushKit': {
      pushCommon: { AppProfileType: { PROFILE_TYPE_APPLICATION_ACCOUNT: 'fixture-application' } },
      pushService: {
        getToken: async () => os.providerToken,
        bindAppProfileId: async (type, id) => {
          assert.equal(type, 'fixture-application');
          os.calls.push(['bind', id]);
          await os.hooks.beforeBind?.(id);
          os.bindings.add(id);
          await os.hooks.afterBind?.(id);
        },
        unbindAppProfileId: async id => {
          os.calls.push(['unbind', id]);
          await os.hooks.beforeUnbind?.(id);
          os.bindings.delete(id);
        }
      }
    },
    '../CoreServices': { CoreServices },
    './DirectPushPolicy': policy,
    './NotificationModeLock': modes
  };
  const tokenPolicy = load(code.PushTokenPolicy, {}, { '@kit.ArkUI': { FrameCallback: class {} } });
  const tokens = load(code.PushTokenStore, globals, { ...native, './PushTokenPolicy': tokenPolicy });
  let timer;
  const timerImport = { cloudOwnsChat: id => timer.cloudOwnsChat(id) };
  const settings = load(code.DirectPushSettings, globals, {
    ...native, './MuseTimer': timerImport, './PushTokenStore': tokens
  });
  timer = load(timerCode, {
    ...globals, ...policy, ...modes, ...settings, CoreServices,
    PERSONAL_PROFILE: personalProfileKey,
    notificationManager: native['@kit.NotificationKit'].notificationManager,
    fs: {
      accessSync: () => false,
      OpenMode: { CREATE: 1, TRUNC: 2, WRITE_ONLY: 4 },
      openSync: () => ({ fd: 1 }), writeSync() {}, closeSync() {}
    },
    ensureGrant: async () => ({}),
    invoke: async (_grant, verb) => {
      os.calls.push(['timer', verb]);
      await os.hooks.beforeTimer?.(verb);
      if (verb === 'enable' || verb === 'disable') {
        os.timerActive = os.timerLeaseEnabled = verb === 'enable';
      }
      if (verb === 'renew') os.timerActive = os.timerLeaseEnabled = true;
      return { state: 'confirmed', enabled: os.timerActive || os.timerLeaseEnabled,
        scheduled: os.timerActive, clean: !os.timerActive && !os.timerLeaseEnabled,
        revision: 'a'.repeat(24), renewed: 0, serverTime: 1770000000 };
    }
  });
  const preferences = load(code.NotificationPreferences, globals, {
    ...native, '../constants/AppConfig': appConfig, './MuseTimer': timerImport, './DirectPushSettings': settings
  });
  return { os, appStorage, settings, tokens, timer, preferences };
}

const enable = ({ settings }) => settings.changeDirectPush(context, profileId, true);
const disable = ({ settings }) => settings.changeDirectPush(context, profileId, false);
const recover = ({ settings }) => settings.reconcileDirectPush(context);
const pending = ({ os }) => JSON.parse(os.durable.get(PENDING) || 'null');

function navigationHarness(runtime, activeProfileId = extraProfileId) {
  const navigated = [], switched = [], cancelled = [], toasts = [];
  let resumed = 0;
  const { Harness } = load(navigationCode, {
    ...appConfig, ...policy, ...models, ...navigationHelpers, ...runtime.settings,
    PERSONAL_PROFILE: personalProfileKey, PERSONAL_TARGET: '_personal_phone_',
    TAG: 'test', CoreServices: { logger: { warn() {} } }
  });
  const coordinator = new Harness();
  const host = {
    navigate: url => { navigated.push(url); return true; },
    resumeInitialLoad: () => { resumed++; }
  };
  const route = {
    profileId, sessionId: 's-123', mainConversation: false,
    url: 'https://muse.ai/thread/s-123', notificationId: 0,
    action: policy.DIRECT_PUSH_ACTION
  };
  Object.assign(coordinator, {
    context, activeProfile: { id: activeProfileId }, profiles: [
      { id: profileId, isIncognito: false }, { id: extraProfileId, isIncognito: false }
    ],
    pendingNotificationRoute: route, proxyGateReady: true,
    toast: value => toasts.push(value),
    getLiveNotificationHost: () => host,
    clearNotificationRouteRetry() {},
    scheduleNotificationRouteRetry() { assert.fail('A ready host must not need a retry'); },
    switchForNotification: async (_route, id) => { switched.push(id); },
    refreshCloudPush() {},
    notificationService: { cancelByTag: async (...args) => { cancelled.push(args); } }
  });
  return { coordinator, route, navigated, switched, cancelled, toasts,
    resumed: () => resumed };
}

function assertDirectTapBlocked(runtime) {
  const view = navigationHarness(runtime);
  view.coordinator.advanceNotificationRoute(view.route);
  assert.deepEqual(view.navigated, []);
  assert.deepEqual(view.switched, []);
  assert.deepEqual(view.cancelled, []);
  assert.equal(view.coordinator.pendingNotificationRoute, null);
  assert.equal(view.resumed(), 1);
  assert.equal(view.toasts.length, 1);
}

function assertOff({ os, settings }) {
  assert.deepEqual([...os.bindings], []);
  assert.equal(settings.directPushState().profileId, '');
  assert.equal(settings.directPushNeedsRecovery(), false);
}

test('a first journal flush failure touches neither Huawei nor local ownership', async () => {
  const r = runtime();
  r.os.hooks.beforeWrite = key => { if (key === PENDING) throw Error('fixture persistence unavailable'); };
  await assert.rejects(enable(r));
  assert.deepEqual(r.os.calls, []);
  assertOff(r);
  assert.equal(r.preferences.chatNotificationMode(profileId), 'local');
});

test('an SDK error after actually binding rolls back the same pending channel', async () => {
  const r = runtime();
  r.os.hooks.afterBind = () => { throw Error('fixture SDK lost response'); };
  await assert.rejects(enable(r));
  assertOff(r);
  assert.deepEqual(r.os.calls.map(call => call[0]), ['bind', 'unbind']);
  assert.equal(r.os.calls[0][1], r.os.calls[1][1]);
});

test('a failed STATE flush returns to off when rollback succeeds', async () => {
  const r = runtime();
  r.os.hooks.beforeWrite = (key, value) => {
    if (key === STATE && JSON.parse(value).profileId === profileId) throw Error('fixture STATE flush failed');
  };
  await assert.rejects(enable(r));
  assertOff(r);
  assert.equal(r.preferences.chatNotificationMode(profileId), 'local');
});

test('a failed SDK rollback keeps both sides tracked and blocks timer and export until restart recovery', async () => {
  const os = device(new Map([[personalProfileKey, profileId], [timerModeKey, 'local:' + profileId]]));
  const r = runtime(os);
  os.hooks.beforeWrite = (key, value) => {
    if (key === STATE && JSON.parse(value).profileId === profileId) throw Error('fixture STATE failure');
  };
  os.hooks.beforeUnbind = () => { throw Error('fixture offline during rollback'); };
  await assert.rejects(enable(r));
  const journal = pending(r);
  assert.equal(journal.rollback, true);
  assert.equal(journal.previous.profileId, '');
  assert.equal(journal.next.profileId, profileId);
  assert.deepEqual([...os.bindings], [journal.next.pushProfileId]);
  assert.equal(r.preferences.chatNotificationMode(profileId), 'cloud');
  await assert.rejects(r.settings.copyDirectPushConfiguration(profileId));
  await assert.rejects(r.timer.changeTimer(context, true, profileId), /direct-push-active/);
  assert.equal(os.timerActive, false);
  os.hooks = {};
  const restarted = runtime(os);
  await recover(restarted);
  assertOff(restarted);
  assert.equal(restarted.preferences.chatNotificationMode(profileId), 'local');
});

test('if committing a rollback marker fails, restart finishes the original requested change', async () => {
  const r = runtime();
  r.os.hooks.beforeWrite = (key, value) => {
    if (key === STATE || (key === PENDING && value && JSON.parse(value).rollback)) {
      throw Error('fixture storage unavailable after bind');
    }
  };
  await assert.rejects(enable(r));
  const journal = pending(r);
  assert.equal(journal.rollback, false);
  assert.equal(r.settings.directPushState().profileId, '');
  await assert.rejects(r.settings.copyDirectPushConfiguration(profileId));
  r.os.hooks = {};
  const restarted = runtime(r.os);
  await recover(restarted);
  assert.equal(restarted.settings.directPushNeedsRecovery(), false);
  assert.equal(restarted.settings.directPushState().pushProfileId, journal.next.pushProfileId);
  assert.deepEqual([...r.os.bindings], [journal.next.pushProfileId]);
});

test('failed final journal cleanup after a durable off never rebinds the revoked channel', async () => {
  const r = runtime();
  await enable(r);
  const revoked = r.settings.directPushState().pushProfileId;
  r.os.calls.length = 0;
  r.os.hooks.beforeWrite = (key, value) => {
    if (key === PENDING && value === '') throw Error('fixture cleanup write failed');
  };
  await disable(r).catch(() => {});
  assert.equal(r.settings.directPushState().profileId, '');
  assert.equal(pending(r).rollback, false);
  assert.equal(pending(r).previous.pushProfileId, revoked);
  assert.equal(r.os.bindings.has(revoked), false);
  assert.deepEqual(r.os.calls, [['unbind', revoked]]);
  r.os.hooks = {};
  const restarted = runtime(r.os);
  await recover(restarted);
  assertOff(restarted);
  assert.ok(!r.os.calls.some(([op, id]) => op === 'bind' && id === revoked));
});

test('an uncommitted enable suppresses local delivery but the actual coordinator rejects its tap', async () => {
  const r = runtime();
  const started = deferred(), release = deferred();
  r.os.hooks.beforeBind = () => { started.finish(); return release.promise; };
  const enabling = enable(r);
  await started.promise;
  try {
    assert.equal(r.settings.directPushState().profileId, '');
    assert.equal(r.settings.directPushOwnsChat(profileId), true);
    assert.equal(r.preferences.chatNotificationMode(profileId), 'cloud');
    assertDirectTapBlocked(r);
  } finally {
    release.finish();
    await enabling;
  }
  const confirmed = navigationHarness(r, profileId);
  confirmed.coordinator.advanceNotificationRoute(confirmed.route);
  assert.deepEqual(confirmed.navigated, [confirmed.route.url]);
  assert.deepEqual(confirmed.switched, []);
  assert.equal(confirmed.cancelled.length, 1);
  assert.equal(confirmed.coordinator.pendingNotificationRoute, null);
  assert.equal(confirmed.resumed(), 0);
  assert.deepEqual(confirmed.toasts, []);
});

test('a pending rollback cannot open or switch an account through the actual coordinator', async () => {
  const r = runtime();
  r.os.hooks.beforeWrite = (key, value) => {
    if (key === STATE && JSON.parse(value).profileId === profileId) throw Error('fixture STATE failure');
  };
  r.os.hooks.beforeUnbind = () => { throw Error('fixture rollback unavailable'); };
  await assert.rejects(enable(r));
  assert.equal(pending(r).rollback, true);
  assert.equal(r.os.bindings.size, 1);
  assert.equal(r.settings.directPushOwnsChat(profileId), true);
  assertDirectTapBlocked(r);
});

test('a committed off with failed journal cleanup rejects taps without reactivating the old channel', async () => {
  const r = runtime();
  await enable(r);
  const revoked = r.settings.directPushState().pushProfileId;
  r.os.calls.length = 0;
  r.os.hooks.beforeWrite = (key, value) => {
    if (key === PENDING && value === '') throw Error('fixture cleanup failed');
  };
  await assert.rejects(disable(r));
  assert.equal(r.settings.directPushState().profileId, '');
  assert.equal(pending(r).previous.pushProfileId, revoked);
  assert.equal(r.settings.directPushOwnsChat(profileId), true);
  assert.equal(r.preferences.chatNotificationMode(profileId), 'cloud');
  assertDirectTapBlocked(r);
  assert.deepEqual([...r.os.bindings], []);
  assert.deepEqual(r.os.calls, [['unbind', revoked]]);
});

test('restart resolves an interrupted transition between two channels in either direction', async () => {
  for (const rollback of [false, true]) {
    const previous = { profileId, pushProfileId: channel('a') };
    const next = { profileId, pushProfileId: channel('b') };
    const os = device(new Map([
      [STATE, JSON.stringify(previous)], [PENDING, JSON.stringify({ previous, next, rollback })]
    ]), new Set([previous.pushProfileId, next.pushProfileId]));
    const expected = rollback ? previous : next;
    const r = runtime(os);
    await recover(r);
    assert.deepEqual(plain(r.settings.directPushState()), expected);
    assert.deepEqual([...os.bindings], [expected.pushProfileId]);
    assert.equal(r.settings.directPushNeedsRecovery(), false);
  }
});

test('a restart keeps the channel; turning off and on rotates it and disables the old config', async () => {
  const r = runtime();
  await enable(r);
  const first = r.settings.directPushState().pushProfileId;
  assert.match(first, /^arkweb\.muse\.direct\.v1\.[a-f0-9]{32}$/);
  const restarted = runtime(r.os);
  await recover(restarted);
  await recover(restarted);
  await enable(restarted);
  assert.equal(restarted.settings.directPushState().pushProfileId, first);
  assert.equal(r.os.nextUuid, 1);
  await disable(restarted);
  assertOff(restarted);
  await enable(restarted);
  const replacement = restarted.settings.directPushState().pushProfileId;
  assert.notEqual(replacement, first);
  assert.deepEqual([...r.os.bindings], [replacement]);
});

test('export only addresses its bound account and completes before a queued off', async () => {
  const r = runtime();
  await enable(r);
  const channelId = r.settings.directPushState().pushProfileId;
  await assert.rejects(r.settings.copyDirectPushConfiguration(extraProfileId));
  assert.deepEqual(r.os.copied, []);
  const clipboardStarted = deferred();
  const clipboardRelease = deferred();
  r.os.hooks.beforeCopy = () => { clipboardStarted.finish(); return clipboardRelease.promise; };
  const copying = r.settings.copyDirectPushConfiguration(profileId);
  await clipboardStarted.promise;
  const off = disable(r);
  await tick();
  assert.ok(r.os.bindings.has(channelId));
  clipboardRelease.finish();
  await copying;
  await off;
  assertOff(r);
  assert.deepEqual(r.os.copied.map(value => JSON.parse(value)), [{
    version: 1, app: 'muse', token, pushProfileId: channelId, profileId, serviceId: 'muse'
  }]);
  await assert.rejects(r.settings.copyDirectPushConfiguration(profileId));
});

test('a token update arriving during decryption wins before exporting the cloud configuration', async () => {
  const r = runtime();
  await enable(r);
  const decryptStarted = deferred();
  const releaseDecrypt = deferred();
  r.os.hooks.beforeDecrypt = sealed => {
    if (sealed === `fixture-sealed:${token}`) {
      decryptStarted.finish();
      return releaseDecrypt.promise;
    }
  };
  const copying = r.settings.copyDirectPushConfiguration(profileId);
  await decryptStarted.promise;
  await r.tokens.saveDevicePushToken(context, newToken);
  releaseDecrypt.finish();
  await copying;
  assert.equal(JSON.parse(r.os.copied[0]).token, newToken);
  assert.equal(JSON.parse(r.os.copied[0]).pushProfileId, r.settings.directPushState().pushProfileId);
});

test('a same-tick read waits for a newly queued token encryption before returning a token', async () => {
  const r = runtime();
  await r.tokens.saveDevicePushToken(context, token);
  const started = deferred(), release = deferred();
  r.os.hooks.beforeEncrypt = value => {
    if (value === newToken) { started.finish(); return release.promise; }
  };
  let returned = false;
  const reading = r.tokens.readDevicePushToken().then(value => {
    returned = true;
    return value;
  });
  const saving = r.tokens.saveDevicePushToken(context, newToken);
  await started.promise;
  try {
    await tick();
    assert.equal(returned, false, 'The prior token cannot escape while a new save is pending');
  } finally {
    release.finish();
    await saving;
  }
  assert.equal(await reading, newToken);
});

test('the raw Token and the configuration share one clipboard write queue', async () => {
  const r = runtime();
  await enable(r);
  const started = deferred();
  const release = deferred();
  const copyAttempts = [];
  r.os.hooks.beforeCopy = value => {
    copyAttempts.push(value);
    if (value === token) { started.finish(); return release.promise; }
  };
  const raw = r.tokens.copyDevicePushToken();
  await started.promise;
  const config = r.settings.copyDirectPushConfiguration(profileId);
  await tick();
  assert.deepEqual(copyAttempts, [token]);
  release.finish();
  await Promise.all([raw, config]);
  assert.equal(r.os.copied.length, 2);
  assert.equal(r.os.copied[0], token);
  assert.equal(JSON.parse(r.os.copied[1]).profileId, profileId);
});

test('a configuration reserves its clipboard position while an earlier setting is pending',
  { timeout: 2000 }, async () => {
    const r = runtime();
    const started = deferred(), release = deferred();
    r.os.hooks.beforeBind = () => { started.finish(); return release.promise; };
    const enabling = enable(r);
    await started.promise;
    const config = r.settings.copyDirectPushConfiguration(profileId);
    const raw = r.tokens.copyDevicePushToken();
    try {
      await tick();
      assert.deepEqual(r.os.copied, [], 'The later raw copy cannot pass the reserved configuration');
    } finally {
      release.finish();
      await Promise.all([enabling, config, raw]);
    }
    assert.equal(r.os.copied.length, 2);
    assert.equal(JSON.parse(r.os.copied[0]).pushProfileId, r.settings.directPushState().pushProfileId);
    assert.equal(r.os.copied[1], token);
  });

test('multiple configurations queued behind a setting finish before raw without a dependency cycle',
  { timeout: 2000 }, async () => {
    const r = runtime();
    const started = deferred(), release = deferred();
    r.os.hooks.beforeBind = () => { started.finish(); return release.promise; };
    const enabling = enable(r);
    await started.promise;
    const first = r.settings.copyDirectPushConfiguration(profileId);
    const second = r.settings.copyDirectPushConfiguration(profileId);
    const raw = r.tokens.copyDevicePushToken();
    try {
      await tick();
      assert.deepEqual(r.os.copied, []);
    } finally {
      release.finish();
      await Promise.all([enabling, first, second, raw]);
    }
    assert.equal(r.os.copied.length, 3);
    for (const value of r.os.copied.slice(0, 2)) {
      assert.equal(JSON.parse(value).pushProfileId, r.settings.directPushState().pushProfileId);
      assert.equal(JSON.parse(value).profileId, profileId);
    }
    assert.equal(r.os.copied[2], token);
  });

test('a preceding off rejects the reserved configuration and releases both queues for later work',
  { timeout: 2000 }, async () => {
    const r = runtime();
    await enable(r);
    const started = deferred(), release = deferred();
    r.os.hooks.beforeUnbind = () => { started.finish(); return release.promise; };
    const off = disable(r);
    await started.promise;
    const rejectedConfig = assert.rejects(r.settings.copyDirectPushConfiguration(profileId), /开启云端直推/);
    const raw = r.tokens.copyDevicePushToken();
    try {
      await tick();
      assert.deepEqual(r.os.copied, [], 'A rejected configuration still keeps its invocation order');
    } finally {
      release.finish();
      await Promise.all([off, rejectedConfig, raw]);
    }
    assertOff(r);
    assert.deepEqual(r.os.copied, [token]);
    r.os.hooks = {};
    await enable(r);
    await r.settings.copyDirectPushConfiguration(profileId);
    assert.equal(r.os.copied.length, 2);
    assert.equal(JSON.parse(r.os.copied[1]).profileId, profileId);
  });

test('a failed preceding setting does not block reserved copies or later settings',
  { timeout: 2000 }, async () => {
    const r = runtime();
    const started = deferred(), release = deferred();
    r.os.hooks.beforeBind = async () => {
      started.finish();
      await release.promise;
      throw new Error('fixture SDK unavailable');
    };
    const failedSetting = assert.rejects(enable(r), /状态未确认/);
    await started.promise;
    const rejectedConfig = assert.rejects(r.settings.copyDirectPushConfiguration(profileId), /开启云端直推/);
    const raw = r.tokens.copyDevicePushToken();
    try {
      await tick();
      assert.deepEqual(r.os.copied, [], 'A pending failed setting must not let raw bypass a reserved copy');
    } finally {
      release.finish();
      await Promise.all([failedSetting, rejectedConfig, raw]);
    }
    assertOff(r);
    assert.deepEqual(r.os.copied, [token]);
    r.os.hooks = {};
    await enable(r);
    await r.settings.copyDirectPushConfiguration(profileId);
    assert.equal(r.os.copied.length, 2);
    assert.equal(JSON.parse(r.os.copied[1]).profileId, profileId);
  });

test('direct push and the personal timer cannot both win when either setting starts first', async () => {
  for (const directFirst of [true, false]) {
    const os = device(new Map([[personalProfileKey, profileId], [timerModeKey, 'local:' + profileId]]));
    const a = runtime(os);
    const started = deferred();
    const resume = deferred();
    if (directFirst) {
      os.hooks.beforeBind = () => { started.finish(); return resume.promise; };
    } else {
      os.hooks.beforeTimer = verb => {
        if (verb === 'enable') { started.finish(); return resume.promise; }
      };
    }
    const timerOn = () => a.timer.changeTimer(context, true, profileId);
    const first = directFirst ? enable(a) : timerOn();
    await started.promise;
    const second = assert.rejects(directFirst ? timerOn() : enable(a), directFirst ?
      /direct-push-active/ : /定时/);
    await tick();
    assert.equal(os.calls.some(([operation]) => operation === (directFirst ? 'timer' : 'bind')), false);
    resume.finish();
    await first;
    await second;
    assert.equal(os.timerActive, !directFirst);
    assert.equal(os.bindings.size, directFirst ? 1 : 0);
  }
});

for (const directFirst of [true, false]) {
  test(`lease renewal and direct enable share the mode lock with ${directFirst ? 'direct' : 'renew'} first`, async () => {
    const os = device(new Map([[personalProfileKey, profileId], [timerModeKey, 'local:' + profileId]]));
    // A server-confirmed lease can be enabled before its schedule is active.
    // recordMode intentionally considers only scheduled ownership.
    os.timerLeaseEnabled = true;
    const r = runtime(os);
    const started = deferred(), release = deferred();
    if (directFirst) {
      os.hooks.beforeWrite = (key, value) => {
        if (key === PENDING && value) { started.finish(); return release.promise; }
      };
    } else {
      os.hooks.beforeTimer = verb => {
        if (verb === 'renew') { started.finish(); return release.promise; }
      };
    }
    const renewing = () => r.timer.refreshEnabled(context, true);
    const first = directFirst ? enable(r) : renewing();
    await started.promise;
    const second = directFirst ? renewing() : assert.rejects(enable(r));
    try {
      await tick();
      assert.equal(os.calls.some(([operation]) =>
        operation === (directFirst ? 'timer' : 'bind')), false);
    } finally {
      release.finish();
      await first;
      await second;
    }
    assert.equal(os.timerActive, !directFirst);
    assert.equal(os.bindings.size, directFirst ? 1 : 0);
    assert.equal(os.calls.filter(([operation, verb]) =>
      operation === 'timer' && verb === 'renew').length, directFirst ? 0 : 1);
  });
}

test('a direct binding suppresses only its local chat and restores the saved local choice on off', async () => {
  const r = runtime();
  await r.preferences.saveLocalChatNotifications(false);
  await enable(r);
  assert.equal(r.preferences.chatNotificationMode(profileId), 'cloud');
  assert.equal(r.preferences.chatNotificationMode(extraProfileId), 'off');
  await r.preferences.saveLocalChatNotifications(true);
  assert.equal(r.preferences.chatNotificationMode(profileId), 'cloud');
  assert.equal(r.preferences.chatNotificationMode(extraProfileId), 'local');
  await disable(r);
  assert.equal(r.preferences.chatNotificationMode(profileId), 'local');
});

test('enabling cloud while local publication awaits the OS does not publish a duplicate card', async () => {
  const r = runtime();
  const deliveries = [], publications = [], receipts = [];
  const waiting = deferred();
  const release = deferred();
  const { Harness } = load(deliveryCode, {
    PERSONAL_PUSH_MODE: true, TAG: 'test',
    CoreServices: { logger: { info() {}, warn() {} } }, chatNotificationMode: r.preferences.chatNotificationMode
  });
  const harness = new Harness();
  Object.assign(harness, {
    context,
    isCurrentNotificationScope: () => true,
    notificationDelivery: { deliver: async (...args) => deliveries.push(args) },
    shouldSuppressWebNotification: () => false,
    notificationService: {
      publishPayload: async (_context, value, canPublish) => {
        waiting.finish();
        await release.promise;
        if (!canPublish()) return false;
        publications.push(value);
        return true;
      }
    },
    conversationReplies: { complete() {} },
    activeProfile: { id: profileId },
    localReplyLimit: -1,
    acknowledgeLocalReply: value => receipts.push(value)
  });
  const payload = { kind: 'chat', profileId, sessionId: 's1', source: 'websocket', body: 'fixture' };
  harness.queueWebNotification(payload, 's1', {});
  const [delivery] = deliveries;
  const [, , ready, publish] = delivery;
  assert.equal(ready(), true);
  const publishPending = publish(payload);
  await waiting.promise;
  await enable(r);
  assert.equal(ready(), false);
  release.finish();
  assert.equal(await publishPending, false);
  assert.deepEqual(publications, []);
  assert.deepEqual(receipts, []);
  await disable(r);
  assert.equal(ready(), true);
  assert.equal(await publish(payload), true);
  assert.deepEqual(publications, [payload]);
  assert.deepEqual(receipts, [payload]);
});

function abilityHarness() {
  const written = new Map(), routes = [];
  const { Harness } = load(abilityCode, {
    ...appConfig, ...policy, ...models,
    AppStorage: { get: key => written.get(key), setOrCreate: (key, value) => written.set(key, value) },
    emitter: { on() {} }, canIUse: () => false,
    appLogger: { warn() {}, info() {}, errorObject() {} },
    TAG: 'test', WEB_THEME_EVENT: 'test.theme', IME_HEIGHT_VP: 'test.ime', DEEP_LINK_URL: 'test.deepLink',
    ConfigurationConstant: { ColorMode: { COLOR_MODE_NOT_SET: 0 } },
    isPersonalTap: () => false, getCloudPushDeliveryId: () => '',
    AppCoordinator: {
      preloadForAbility() {},
      acquireShared: () => ({ queueNotificationRoute: value => routes.push(JSON.parse(value)) })
    }
  });
  const ability = new Harness();
  Object.assign(ability, {
    context: { getApplicationContext: () => ({ setColorMode() {} }) },
    resolveLaunchAnchorMs: () => 1, publishDarkMode() {}, applyUsLocale() {}
  });
  return { ability, routes, written };
}

function cloudWant(values = {}) {
  const input = {
    'muse.action': 'cloud-chat', 'muse.profileId': profileId, 'muse.serviceId': 'muse',
    'muse.sessionId': 's-123', 'muse.url': 'https://muse.ai/thread/s-123',
    'muse.mainConversation': 'false', 'muse.nonce': '1770000000000', ...values
  };
  return { parameters: input };
}

test('actual EntryAbility cold and warm callbacks both queue the same direct route', () => {
  const { ability, routes } = abilityHarness();
  ability.onCreate(cloudWant(), {});
  ability.onNewWant(cloudWant({ 'muse.nonce': '1770000000001' }), {});
  ability.onNewWant(cloudWant({
    'muse.sessionId': '', 'muse.url': 'https://muse.ai/', 'muse.mainConversation': 'true',
    'muse.nonce': '1770000000002'
  }), {});
  assert.equal(routes.length, 3);
  assert.deepEqual(routes.slice(0, 2).map(({ nonce, ...route }) => route), Array(2).fill({
    profileId, sessionId: 's-123', mainConversation: false, url: 'https://muse.ai/thread/s-123',
    action: 'cloud-chat', notificationId: 0
  }));
  assert.deepEqual(routes.map(route => route.nonce), [1770000000000, 1770000000001, 1770000000002]);
  assert.equal(routes[2].mainConversation, true);
  assert.equal(routes[2].url, 'https://muse.ai/');
});

test('malformed direct routes never degrade into opening or switching an account', () => {
  const { ability, routes, written } = abilityHarness();
  for (const values of [
    { 'muse.profileId': '' }, { 'muse.url': 'https://muse.ai/thread/other' },
    { 'muse.url': 'https://muse.ai/thread/s-123?code=c' }, { 'muse.url': 'https://muse.ai:443/thread/s-123' },
    { 'muse.url': 'https://outside.example/thread/s-123' }, { 'muse.serviceId': 'chatgpt' },
    { 'muse.mainConversation': '0' }, { 'muse.mainConversation': 'true' },
    { 'muse.nonce': '' }, { 'muse.nonce': '9007199254740992' }
  ]) {
    ability.onCreate(cloudWant(values), {});
    ability.onNewWant(cloudWant(values), {});
  }
  assert.equal(written.get('test.deepLink'), '');
  assert.deepEqual(routes, []);
  ability.onCreate({ ...cloudWant({ 'muse.url': 'https://outside.example/thread/s-123' }),
    uri: 'musearkweb://thread/fallback' }, {});
  ability.onNewWant({ ...cloudWant({ 'muse.url': 'https://outside.example/thread/s-123' }),
    uri: 'musearkweb://thread/fallback' }, {});
  assert.equal(written.get('test.deepLink'), '',
    'an invalid direct-push Want must consume its URI fallback');
});

for (const fail of [true, false]) {
  test(`a reopened panel clears the busy state after a ${fail ? 'failed' : 'successful'} hidden save`, async () => {
    const r = runtime();
    const noop = () => {};
    const Panel = load(panelCode, {
      ...policy, ...r.settings, Prop: noop, State: noop, Watch: () => noop, StorageProp: () => noop
    });
    const panel = new Panel();
    panel.profileId = profileId;
    panel.onChange = on => r.settings.changeDirectPush(context, profileId, on);
    const sdkStarted = deferred();
    const releaseSdk = deferred();
    r.os.hooks.beforeBind = async () => {
      sdkStarted.finish();
      await releaseSdk.promise;
      if (fail) throw Error('fixture unavailable');
    };
    panel.aboutToAppear();
    const first = panel.act('change', true);
    await sdkStarted.promise;
    assert.equal(panel.busy, true);
    panel.aboutToDisappear();
    panel.aboutToAppear();
    releaseSdk.finish();
    await first;
    assert.equal(panel.busy, false);
    assert.equal(panel.feedback, '');
    assert.equal(panel.pushEnabled, !fail);
    r.os.hooks = {};
    await panel.act('change', fail);
    assert.equal(panel.pushEnabled, fail);
  });
}

test('a clipboard write from the previous account does not report success on the new account panel', async () => {
  const r = runtime();
  await enable(r);
  const noop = () => {};
  const Panel = load(panelCode, {
    ...policy, ...r.settings, Prop: noop, State: noop, Watch: () => noop, StorageProp: () => noop
  });
  const panel = new Panel();
  const waiting = deferred();
  const release = deferred();
  r.os.hooks.beforeCopy = () => { waiting.finish(); return release.promise; };
  panel.profileId = profileId;
  panel.onCopy = () => r.settings.copyDirectPushConfiguration(panel.profileId);
  panel.aboutToAppear();
  const first = panel.act('copy');
  await waiting.promise;
  panel.profileId = extraProfileId;
  panel.refresh();
  release.finish();
  await first;
  assert.equal(panel.busy, false);
  assert.equal(panel.feedback, '');
  assert.equal(panel.pushEnabled, false);
  assert.equal(panel.otherAccount, true);
});
