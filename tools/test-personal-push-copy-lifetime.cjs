'use strict';

// Run the real queue, registration and panel methods against controlled SDK boundaries.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');
const vm = require('node:vm');
const ts = require(process.argv[2] || path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));

const productionRoot = path.resolve(__dirname, '../entry/src/main/ets');
const sourceRoot = process.env.ARKWEB_PUSH_COPY_SOURCE_ROOT || productionRoot;
const read = name => fs.readFileSync(path.join(sourceRoot, name + '.ets'), 'utf8').replace(/\r\n/g, '\n');
const compile = source => {
  const result = ts.transpileModule(source, {
    reportDiagnostics: true,
    compilerOptions: {
      target: ts.ScriptTarget.ES2021,
      module: ts.ModuleKind.CommonJS,
      experimentalDecorators: true
    }
  });
  assert.deepEqual(result.diagnostics.map(diagnostic => diagnostic.messageText), []);
  return result.outputText;
};
const tokenCode = compile(read('core/notifications/PushTokenStore'));
const personalCode = compile(read('core/notifications/PersonalPush'));
const tokenPolicyCode = compile(fs.readFileSync(
  path.join(productionRoot, 'core/notifications/PushTokenPolicy.ets'), 'utf8'));
const panelSource = read('ui/accounts/PersonalPushPanel');
const panelStart = panelSource.indexOf('export struct PersonalPushPanel {');
const panelEnd = panelSource.indexOf('\n  @Builder', panelStart);
assert.ok(panelStart >= 0 && panelEnd > panelStart, 'Extract real methods before the ArkUI builders');
const panelCode = compile(panelSource.slice(panelStart, panelEnd).replace('export struct', 'class') +
  '\n}\nmodule.exports = PersonalPushPanel;');

const RAW_TOKEN = 'fixture-next-device-token-000000000002';
const PERSONAL_TOKEN = 'fixture-personal-device-token-000000000001';
const OPAQUE_PACKET = Buffer.from('fixture-opaque-registration');
const PACKET = 'V1.' + OPAQUE_PACKET.toString('base64');
const tick = () => new Promise(resolve => setImmediate(resolve));

function load(code, globals = {}, imports = {}) {
  const module = { exports: {} };
  vm.runInNewContext(code, {
    module, exports: module.exports,
    require(name) {
      assert.ok(Object.hasOwn(imports, name), `Unexpected import: ${name}`);
      return imports[name];
    },
    ...globals
  });
  return module.exports;
}

function deferred() {
  let resolve;
  let reject;
  const promise = new Promise((yes, no) => { resolve = yes; reject = no; });
  return { promise, resolve, reject };
}

function observe(promise) {
  let done = false;
  const result = promise.then(
    value => { done = true; return { ok: true, value }; },
    error => { done = true; return { ok: false, error }; }
  );
  return { result, get done() { return done; } };
}

async function succeeded(operation) {
  const result = await operation.result;
  assert.equal(result.ok, true, result.error?.stack);
}

async function failed(operation, pattern = /registration/) {
  const result = await operation.result;
  assert.equal(result.ok, false, 'The operation must reject instead of reporting success');
  assert.match(result.error.message, pattern);
}

function hold(os, hook, when = () => true) {
  const entered = deferred();
  const release = deferred();
  let held = false;
  os.hooks[hook] = async (...args) => {
    if (held || !when(...args)) return;
    held = true;
    entered.resolve();
    await release.promise;
  };
  return {
    started: entered.promise,
    release: () => release.resolve(),
    reject: () => release.reject(new Error('Synthetic SDK preparation failure'))
  };
}

function fixture() {
  const os = {
    hooks: {}, copied: [], attempts: [], permissionChecks: 0, permissionRequests: 0,
    tokenRequests: 0, seals: 0, timerReads: [], permissionEnabled: true, grantPermission: true,
    providerToken: PERSONAL_TOKEN, ownerId: ''
  };
  const context = {
    cacheDir: '/synthetic-personal-push-copy',
    resourceManager: {
      getRawFileContentSync(name) {
        assert.equal(name, 'phone-registration.der');
        return Uint8Array.from([0, 1, 2]);
      }
    }
  };
  const pasteboard = {
    MIMETYPE_TEXT_PLAIN: 'text/plain',
    createData(mime, text) {
      assert.equal(mime, 'text/plain');
      return { text };
    },
    getSystemPasteboard: () => ({
      setData: async data => {
        os.attempts.push(data.text);
        await os.hooks.beforeCopy?.(data.text, os.attempts.length);
        os.copied.push(data.text);
      }
    })
  };
  const notificationManager = {
    isNotificationEnabled: async () => {
      os.permissionChecks++;
      await os.hooks.beforePermissionCheck?.(os.permissionChecks);
      return os.permissionEnabled;
    },
    requestEnableNotification: async () => {
      os.permissionRequests++;
      await os.hooks.beforePermissionRequest?.();
      if (os.grantPermission) os.permissionEnabled = true;
    }
  };
  const pushService = {
    getToken: async () => {
      os.tokenRequests++;
      await os.hooks.beforeToken?.();
      return os.providerToken;
    }
  };
  const prefs = new Map([['cloud_push_device_token', 'fixture-vault:' + RAW_TOKEN]]);
  const CoreServices = {
    isInitialized: true, init: async () => {},
    prefs: {
      getString: (key, fallback) => prefs.get(key) ?? fallback,
      putStringDurable: async (key, value) => { prefs.set(key, value); }
    },
    vault: {
      encryptString: async value => 'fixture-vault:' + value,
      decryptString: async value => {
        assert.ok(value.startsWith('fixture-vault:'));
        return value.slice('fixture-vault:'.length);
      }
    }
  };
  const timerReport = { enabled: false, clean: true, scheduled: false };
  const timers = {
    boundProfile: () => os.ownerId,
    refreshEnabled: async () => {},
    bindInvitation: async () => timerReport,
    changeTimer: async () => timerReport,
    forgetBinding: async () => {},
    readTimer: async (_context, profile) => {
      os.timerReads.push(profile);
      return timerReport;
    }
  };
  const native = {
    '@kit.AbilityKit': {},
    '@kit.BasicServicesKit': { pasteboard },
    '@kit.NotificationKit': { notificationManager },
    '@kit.PushKit': { pushService },
    '@kit.ArkTS': { util: {
      generateRandomUUID: () => '11111111-2222-4333-8444-555555555555',
      TextEncoder: { create: () => ({ encodeInto: text => Buffer.from(text) }) },
      Base64Helper: class {
        encodeToStringSync(data) { return Buffer.from(data).toString('base64'); }
      }
    } },
    // The SDK cipher is an opaque deterministic boundary; the production wrapper runs unchanged.
    '@kit.CryptoArchitectureKit': { cryptoFramework: {
      CryptoMode: { ENCRYPT_MODE: 1 },
      createAsyKeyGenerator: () => ({ convertKey: async () => ({ pubKey: {} }) }),
      createCipher: () => ({
        init: async () => {},
        doFinal: async () => {
          os.seals++;
          await os.hooks.beforeSeal?.();
          return { data: OPAQUE_PACKET };
        }
      })
    } },
    '@kit.CoreFileKit': { fileIo: {} }
  };
  const storage = new Map();
  const globals = {
    AppStorage: {
      get: key => storage.get(key),
      setOrCreate: (key, value) => { storage.set(key, value); }
    }
  };
  const policy = load(tokenPolicyCode, {}, { '@kit.ArkUI': { FrameCallback: class {} } });
  const tokens = load(tokenCode, globals, {
    ...native, '../CoreServices': { CoreServices }, './PushTokenPolicy': policy
  });
  const personal = load(personalCode, globals, {
    ...native, './MuseTimer': timers, './PushTokenStore': tokens
  });
  const watchers = [];
  const noop = () => {};
  const Panel = load(panelCode, {
    ...timers, copyRegistration: personal.copyRegistration,
    State: noop, Prop: noop, StorageProp: () => noop,
    Watch: method => (_prototype, property) => { watchers.push({ property, method }); }
  });

  async function panel() {
    const instance = new Panel();
    instance.profile = 'profile_A';
    instance.getUIContext = () => ({ getHostContext: () => context });
    instance.aboutToAppear();
    await tick();
    assert.equal(instance.busy, false, 'Finish the initial real panel status read');
    assert.equal(instance.feedback, '');
    return instance;
  }

  function changeProfile(instance, profile) {
    if (instance.profile === profile) return;
    instance.profile = profile;
    for (const watcher of watchers) {
      if (watcher.property === 'profile') {
        assert.equal(typeof instance[watcher.method], 'function');
        instance[watcher.method]();
      }
    }
  }

  return { os, context, tokens, personal, panel, changeProfile };
}

test('a registration delayed during sealing cannot overwrite a newer raw Token copy', async () => {
  const f = fixture();
  const gate = hold(f.os, 'beforeSeal');
  const registration = observe(f.personal.copyRegistration(f.context));
  await gate.started;
  const raw = observe(f.tokens.copyDevicePushToken());
  try {
    await tick();
    assert.equal(raw.done, false, 'The later raw copy waits for the entire earlier preparation');
    assert.deepEqual(f.os.copied, []);
  } finally {
    gate.release();
    await Promise.all([registration.result, raw.result]);
  }
  await succeeded(registration);
  await succeeded(raw);
  assert.deepEqual(f.os.copied, [PACKET, RAW_TOKEN]);
});

test('a valid registration retains its V1 envelope before a subsequent raw Token copy', async () => {
  const f = fixture();
  await f.personal.copyRegistration(f.context);
  assert.deepEqual(f.os.copied, [PACKET]);
  await f.tokens.copyDevicePushToken();
  assert.deepEqual(f.os.copied, [PACKET, RAW_TOKEN]);
});

test('a raw clipboard write owns the queue before registration preparation starts', async () => {
  const f = fixture();
  const gate = hold(f.os, 'beforeCopy', (_text, attempt) => attempt === 1);
  const raw = observe(f.tokens.copyDevicePushToken());
  await gate.started;
  const registration = observe(f.personal.copyRegistration(f.context));
  try {
    await tick();
    assert.equal(f.os.permissionChecks, 0, 'Queue permission checks along with token acquisition');
    assert.equal(f.os.tokenRequests, 0);
    assert.equal(f.os.seals, 0);
  } finally {
    gate.release();
    await Promise.all([raw.result, registration.result]);
  }
  await succeeded(raw);
  await succeeded(registration);
  assert.deepEqual(f.os.copied, [RAW_TOKEN, PACKET]);
});

test('an expired queued registration skips preparation and lets later raw copies run', async () => {
  const f = fixture();
  const gate = hold(f.os, 'beforeCopy', (_text, attempt) => attempt === 1);
  const first = observe(f.tokens.copyDevicePushToken());
  await gate.started;
  let current = true;
  const registration = observe(f.personal.copyRegistration(f.context, () => current));
  current = false;
  const last = observe(f.tokens.copyDevicePushToken());
  gate.release();
  await Promise.all([first.result, registration.result, last.result]);
  await succeeded(first);
  await failed(registration);
  await succeeded(last);
  assert.equal(f.os.permissionChecks, 0);
  assert.equal(f.os.tokenRequests, 0);
  assert.equal(f.os.seals, 0);
  assert.deepEqual(f.os.copied, [RAW_TOKEN, RAW_TOKEN]);
});

test('a registration invalidated during preparation never dispatches its clipboard write', async () => {
  const f = fixture();
  const gate = hold(f.os, 'beforeSeal');
  let current = true;
  const registration = observe(f.personal.copyRegistration(f.context, () => current));
  await gate.started;
  current = false;
  const raw = observe(f.tokens.copyDevicePushToken());
  gate.release();
  await Promise.all([registration.result, raw.result]);
  await failed(registration);
  await succeeded(raw);
  assert.deepEqual(f.os.attempts, [RAW_TOKEN], 'Check validity after await read and before setData');
  assert.deepEqual(f.os.copied, [RAW_TOKEN]);
});

test('an already dispatched registration write finishes before the next raw Token write', async () => {
  const f = fixture();
  const gate = hold(f.os, 'beforeCopy', text => text === PACKET);
  let current = true;
  const registration = observe(f.personal.copyRegistration(f.context, () => current));
  await gate.started;
  current = false;
  const raw = observe(f.tokens.copyDevicePushToken());
  try {
    await tick();
    assert.equal(raw.done, false, 'Serialize the in-flight OS write until it settles');
    assert.deepEqual(f.os.attempts, [PACKET]);
  } finally {
    gate.release();
    await Promise.all([registration.result, raw.result]);
  }
  await succeeded(registration);
  await succeeded(raw);
  assert.deepEqual(f.os.copied, [PACKET, RAW_TOKEN]);
});

for (const stage of ['permission-query', 'permission-request', 'permission-recheck', 'token']) {
  test(`a registration invalidated during ${stage} stops before the next preparation stage`, async () => {
    const f = fixture();
    let gate;
    if (stage === 'permission-query') {
      f.os.permissionEnabled = false;
      gate = hold(f.os, 'beforePermissionCheck', count => count === 1);
    } else if (stage === 'permission-request') {
      f.os.permissionEnabled = false;
      gate = hold(f.os, 'beforePermissionRequest');
    } else if (stage === 'permission-recheck') {
      f.os.permissionEnabled = false;
      gate = hold(f.os, 'beforePermissionCheck', count => count === 2);
    } else {
      gate = hold(f.os, 'beforeToken');
    }
    let current = true;
    const registration = observe(f.personal.copyRegistration(f.context, () => current));
    await gate.started;
    current = false;
    const raw = observe(f.tokens.copyDevicePushToken());
    gate.release();
    await Promise.all([registration.result, raw.result]);
    await failed(registration);
    await succeeded(raw);
    assert.equal(f.os.seals, 0, 'Do not prepare an expired registration');
    assert.equal(f.os.tokenRequests, stage === 'token' ? 1 : 0);
    assert.equal(f.os.permissionRequests,
      stage === 'permission-request' || stage === 'permission-recheck' ? 1 : 0);
    assert.equal(f.os.permissionChecks, stage === 'permission-recheck' ? 2 : 1);
    assert.deepEqual(f.os.attempts, [RAW_TOKEN]);
    assert.deepEqual(f.os.copied, [RAW_TOKEN]);
  });
}

for (const stage of ['permission', 'token', 'token-format', 'seal', 'clipboard']) {
  test(`a registration ${stage} failure does not poison the shared clipboard queue`, async () => {
    const f = fixture();
    if (stage === 'permission') {
      f.os.permissionEnabled = false;
      f.os.grantPermission = false;
    } else if (stage === 'token') {
      f.os.hooks.beforeToken = () => { throw new Error('Synthetic Push Kit failure'); };
    } else if (stage === 'token-format') {
      f.os.providerToken = 'invalid-fixture';
    } else if (stage === 'seal') {
      f.os.hooks.beforeSeal = () => { throw new Error('Synthetic SDK preparation failure'); };
    } else {
      f.os.hooks.beforeCopy = text => {
        if (text === PACKET) throw new Error('Synthetic clipboard failure');
      };
    }
    const registration = observe(f.personal.copyRegistration(f.context));
    const raw = observe(f.tokens.copyDevicePushToken());
    await Promise.all([registration.result, raw.result]);
    await failed(registration);
    await succeeded(raw);
    assert.deepEqual(f.os.copied, [RAW_TOKEN]);
  });
}

test('a failed raw clipboard write does not prevent the next registration or raw copy', async () => {
  const f = fixture();
  f.os.hooks.beforeCopy = (_text, attempt) => {
    if (attempt === 1) throw new Error('Synthetic clipboard failure');
  };
  const raw = observe(f.tokens.copyDevicePushToken());
  await failed(raw, /Synthetic clipboard failure/);
  await f.personal.copyRegistration(f.context);
  await f.tokens.copyDevicePushToken();
  assert.deepEqual(f.os.copied, [PACKET, RAW_TOKEN]);
});

for (const outcome of ['resolve', 'reject']) {
  test(`a current panel copy handles ${outcome} and always releases busy`, async () => {
    const f = fixture();
    const panel = await f.panel();
    const gate = hold(f.os, 'beforeSeal');
    const copying = observe(panel.copyDevice());
    await gate.started;
    assert.equal(panel.busy, true);
    if (outcome === 'resolve') gate.release(); else gate.reject();
    await succeeded(copying);
    assert.equal(panel.busy, false);
    assert.equal(panel.feedback, outcome === 'resolve' ?
      '已复制加密的设备信息，仅交给邀请人' : '请允许系统通知后重试');
    assert.deepEqual(f.os.copied, outcome === 'resolve' ? [PACKET] : []);
    panel.aboutToDisappear();
  });

  for (const transition of ['disappear', 'reappear', 'profile', 'profile-ABA']) {
    test(`an old panel ${outcome} stays silent after ${transition} and releases busy`, async () => {
      const f = fixture();
      const panel = await f.panel();
      const gate = hold(f.os, 'beforeSeal');
      const copying = observe(panel.copyDevice());
      await gate.started;
      assert.equal(panel.busy, true);
      if (transition === 'disappear' || transition === 'reappear') {
        panel.aboutToDisappear();
        if (transition === 'reappear') panel.aboutToAppear();
      } else {
        f.changeProfile(panel, 'profile_B');
        if (transition === 'profile-ABA') f.changeProfile(panel, 'profile_A');
      }
      assert.equal(panel.feedback, '');
      if (outcome === 'resolve') gate.release(); else gate.reject();
      await succeeded(copying);
      assert.equal(panel.feedback, '', 'Do not report stale success or failure on the current panel');
      assert.equal(panel.busy, false, 'Release busy even when the epoch or profile has changed');
      assert.deepEqual(f.os.copied, [], 'An expired preparation must not reach the OS clipboard');
      const currentProfile = transition === 'profile' ? 'profile_B' : 'profile_A';
      assert.deepEqual(f.os.timerReads, transition === 'disappear' ?
        ['profile_A'] : ['profile_A', currentProfile],
      'Use the real apply method to refresh only the current visible profile after releasing busy');
      if (transition === 'disappear') {
        panel.aboutToAppear();
        await tick();
      }
      f.os.hooks = {};
      await panel.copyDevice();
      assert.equal(panel.busy, false);
      assert.equal(panel.feedback, '已复制加密的设备信息，仅交给邀请人');
      assert.deepEqual(f.os.copied, [PACKET], 'The currently visible panel remains usable');
      panel.aboutToDisappear();
    });
  }
}

test('a stale copy does not refresh a new profile owned by a different binding', async () => {
  const f = fixture();
  f.os.ownerId = 'profile_A';
  const panel = await f.panel();
  const gate = hold(f.os, 'beforeSeal');
  const copying = observe(panel.copyDevice());
  await gate.started;
  f.changeProfile(panel, 'profile_B');
  gate.release();
  await succeeded(copying);
  assert.equal(panel.busy, false);
  assert.equal(panel.feedback, '');
  assert.deepEqual(f.os.timerReads, ['profile_A']);
  assert.deepEqual(f.os.copied, []);
  panel.aboutToDisappear();
});

test('a copy callback retained after disappearance does not request a Token or write the clipboard', async () => {
  const f = fixture();
  const panel = await f.panel();
  panel.aboutToDisappear();
  await panel.copyDevice();
  assert.equal(panel.busy, false);
  assert.equal(panel.feedback, '');
  assert.equal(f.os.permissionChecks, 0);
  assert.equal(f.os.tokenRequests, 0);
  assert.deepEqual(f.os.copied, []);
});

test('a busy panel ignores a duplicate copy without releasing the operation that owns busy', async () => {
  const f = fixture();
  const panel = await f.panel();
  const gate = hold(f.os, 'beforeSeal');
  const first = observe(panel.copyDevice());
  await gate.started;
  try {
    await panel.copyDevice();
    assert.equal(panel.busy, true);
    assert.equal(f.os.tokenRequests, 1);
  } finally {
    gate.release();
    await first.result;
  }
  await succeeded(first);
  assert.equal(panel.busy, false);
  assert.deepEqual(f.os.copied, [PACKET]);
  panel.aboutToDisappear();
});

test('a panel cancelled while queued skips preparation and finally releases busy', async () => {
  const f = fixture();
  const panel = await f.panel();
  const gate = hold(f.os, 'beforeCopy', (_text, attempt) => attempt === 1);
  const raw = observe(f.tokens.copyDevicePushToken());
  await gate.started;
  const copying = observe(panel.copyDevice());
  assert.equal(panel.busy, true);
  panel.aboutToDisappear();
  gate.release();
  await Promise.all([raw.result, copying.result]);
  await succeeded(raw);
  await succeeded(copying);
  assert.equal(panel.busy, false);
  assert.equal(panel.feedback, '');
  assert.equal(f.os.permissionChecks, 0);
  assert.equal(f.os.tokenRequests, 0);
  assert.equal(f.os.seals, 0);
  assert.deepEqual(f.os.copied, [RAW_TOKEN]);
});
