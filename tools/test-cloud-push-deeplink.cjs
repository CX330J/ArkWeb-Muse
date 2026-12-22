const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));

const root = path.resolve(__dirname, '..');
const read = (file) => fs.readFileSync(path.join(root, file), 'utf8');
const routeSource = read('entry/src/main/ets/core/notifications/PushTokenPolicy.ets');
const ability = read('entry/src/main/ets/entryability/EntryAbility.ets');
const panel = read('entry/src/main/ets/ui/accounts/CloudPushPanel.ets');
const tokenStore = read('entry/src/main/ets/core/notifications/PushTokenStore.ets');
const coordinator = read('entry/src/main/ets/app/AppCoordinator.ets');
const cloudService = read('entry/src/main/ets/core/notifications/CloudPushService.ets');
const moduleText = read('entry/src/main/module.json5');
const setup = read('docs/CLOUD-PUSH-SETUP.md');

const methodStart = ability.indexOf('private extractAllowedDeepLink(');
const methodEnd = ability.indexOf('private startPushTokenInitialization(', methodStart);
assert.ok(methodStart >= 0 && methodEnd > methodStart);
const Harness = load('export class Harness {\n' + ability.slice(methodStart, methodEnd) + '\n}', {}, {
  extractStrictMuseHttpsUrl: () => '', TAG: 'test', appLogger: { warn() {} }
}).Harness;
const route = uri => new Harness().extractAllowedDeepLink({ uri });
assert.equal(route('musearkweb://main'), 'https://muse.ai/');
assert.equal(route('musearkweb://main/'), 'https://muse.ai/');
assert.equal(route('musearkweb://thread/abc_123-X'), 'https://muse.ai/thread/abc_123-X');
assert.equal(route('musearkweb://thread/abc.def~z'), 'https://muse.ai/thread/abc.def~z');
for (const uri of [
  'musearkweb://thread/', 'musearkweb://thread/.ab', 'musearkweb://thread/a%2Fb',
  'musearkweb://thread/abc?x=1', 'musearkweb://thread/abc#part',
  'musearkweb://thread/abc/extra', 'musearkweb://main/extra', 'https://evil.example/thread/a'
  , 'musearkweb://thread/a\n', 'musearkweb://thread/a\r\n', 'musearkweb://thread/..',
  'musearkweb://main/?q=1', 'musearkweb://thread/' + 'a'.repeat(129)
]) assert.equal(route(uri), '', 'rejects ' + uri);
assert.equal(route('musearkweb://thread/' + 'a'.repeat(128)), 'https://muse.ai/thread/' + 'a'.repeat(128));
assert.match(ability, /onCreate\([\s\S]*?this\.extractAllowedDeepLink\(want\)/);
assert.match(ability, /onNewWant\([\s\S]*?this\.extractAllowedDeepLink\(want\)/);
assert.match(coordinator, /const host: NotificationNavigationHost \| null = this\.getLiveNotificationHost\(\);[\s\S]*?host\.navigate\(target\)/);
assert.doesNotMatch(ability + coordinator, /NotificationHistoryStore|recordNotificationHistory|openNotificationHistoryThread/);
assert.equal(fs.existsSync(path.join(root, 'entry/src/main/ets/core/notifications/NotificationHistoryStore.ets')), false);

assert.match(routeSource, /shouldStartPushTokenRequest\([\s\S]+return supported && firstFrameReady && !inFlight/);
assert.match(ability, /shouldStartPushTokenRequest\(canIUse\('SystemCapability\.Push\.PushService'\), this\.contentLoaded/);
assert.match(ability, /initializeDevicePushToken\(this\.context\)/);
assert.match(ability, /saveDevicePushToken\(this\.context, token\)/);
assert.match(tokenStore, /pushService\.getToken\(\)/);
assert.match(tokenStore, /vault\.encryptString\(token\)/);
assert.match(tokenStore, /vault\.decryptString\(encrypted\)/);
assert.match(panel, /复制给 Muse|生成新连接码并复制给 Muse/);
assert.match(panel, /notifyPrompt/);
assert.match(panel, /BUTTON_COMPACT_HEIGHT[\s\S]*?BUTTON_COMPACT_RADIUS[\s\S]*?COMPACT_INSETS/);
assert.doesNotMatch(panel, /DropdownIndicator|expanded|Toggle\(|通知历史/);
assert.match(cloudService, /result\.notifyEnabled = true;\s*result\.notifyShowBody = true;/);
assert.match(cloudService, /JSON\.stringify\(\{ pushToken: token, enabled: true, showBody: true \}\)/);
assert.doesNotMatch(cloudService, /NOTIFY_ENABLED_KEY|NOTIFY_SHOW_BODY_KEY|setNotifyPreferences/);
assert.match(moduleText, /"name": "client_id"[\s\S]*?"value": "\d{16,20}"/);
assert.doesNotMatch(moduleText, /YOUR_AGC_CLIENT_ID/);
assert.match(moduleText, /"host": "thread"[\s\S]*?"host": "main"/);
assert.match(setup, /HarmonyOS NEXT Developer Beta2[\s\S]*?无需配置 Client ID 或公钥指纹/);
assert.match(setup, /`@kit\.PushKit`/);
assert.match(setup, /HUAWEI_SERVICE_ACCOUNT_JSON/);
assert.match(setup, /HMAC 共享密钥/);

function load(source, imports, globals = {}) {
  const api = {};
  vm.runInNewContext(ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
  } }).outputText, { exports: api, require: id => imports[id] || {}, ...globals });
  return api;
}
const policy = load(routeSource, { '@kit.ArkUI': { FrameCallback: class {} } });
for (const supported of [false, true]) for (const ready of [false, true]) for (const flight of [false, true]) {
  assert.equal(policy.shouldStartPushTokenRequest(supported, ready, flight), supported && ready && !flight);
}
let starts = 0;
const frame = new policy.PushTokenFrameCallback(() => starts++);
assert.equal(starts, 0);
frame.onIdle(10); frame.onIdle(20);
assert.equal(starts, 1, 'post-frame callback executes only once');
assert.equal(policy.maskPushToken('fixture-token-abcdefghijklmnop'), '••••mnop');
assert.equal(policy.maskPushToken('short'), '••••');

// ---------------------------------------------------------------------------
// Account-scoped notify binding + bound background-push deep-link routing
// ---------------------------------------------------------------------------
const config = load(read('entry/src/main/ets/core/constants/AppConfig.ets'), {});
const models = load(read('entry/src/main/ets/core/notifications/NotificationModels.ets'),
  { '../constants/AppConfig': config });
const notifyRuleSource = cloudService.slice(
  cloudService.indexOf('export const NOTIFY_PAIRED_PROFILE_KEY'),
  cloudService.indexOf('export class CloudPushService'));
const notifyRules = load(notifyRuleSource, {}, {
  CLOUD_SERVICES_ENABLED: true, canIUse: () => true
});
const boundPrefs = new Map();
const BoundHarness = load('export class Harness {\n' + ability.slice(methodStart, methodEnd) + '\n}',
  {}, {
    extractStrictMuseHttpsUrl: config.extractStrictMuseHttpsUrl,
    TAG: 'test', appLogger: { warn() {} },
    CoreServices: { prefs: { getString: (key, fallback = '') =>
      boundPrefs.has(key) ? boundPrefs.get(key) : fallback } },
    NOTIFY_PAIRED_PROFILE_KEY: notifyRules.NOTIFY_PAIRED_PROFILE_KEY,
    validNotifyPairedProfileId: notifyRules.validNotifyPairedProfileId,
    serializeNotificationRoute: models.serializeNotificationRoute
  }).Harness;
assert.equal(notifyRules.NOTIFY_PAIRED_PROFILE_KEY, 'cloud_push_notify_profile_id');
assert.equal(notifyRules.validNotifyPairedProfileId('M1'), 'M1');
assert.equal(notifyRules.validNotifyPairedProfileId(' a_1-B '), 'a_1-B');
for (const bad of ['', '  ', 'incognito-abc', 'bad/id', 'a'.repeat(129), 'a b']) {
  assert.equal(notifyRules.validNotifyPairedProfileId(bad), '', 'rejects profile id ' + JSON.stringify(bad));
}
const boundAbility = new BoundHarness();
assert.equal(boundAbility.extractBoundDeepLinkRoute({ uri: 'musearkweb://main' }), '');
boundPrefs.set(notifyRules.NOTIFY_PAIRED_PROFILE_KEY, 'incognito-temp');
assert.equal(boundAbility.extractBoundDeepLinkRoute({ uri: 'musearkweb://main' }), '');
boundPrefs.set(notifyRules.NOTIFY_PAIRED_PROFILE_KEY, 'M1');
const mainBound = models.parseNotificationRoute(
  boundAbility.extractBoundDeepLinkRoute({ uri: 'musearkweb://main' }));
assert.equal(mainBound.profileId, 'M1');
assert.equal(mainBound.url, 'https://muse.ai/');
assert.equal(mainBound.mainConversation, true);
assert.equal(mainBound.action, 'open');
const threadBound = models.parseNotificationRoute(
  boundAbility.extractBoundDeepLinkRoute({ uri: 'musearkweb://thread/abc_123-X' }));
assert.equal(threadBound.profileId, 'M1');
assert.equal(threadBound.url, 'https://muse.ai/thread/abc_123-X');
assert.equal(threadBound.mainConversation, false);
for (const uri of ['musearkweb://main/extra', 'musearkweb://thread/a%2Fb',
  'musearkweb://thread/abc?x=1', 'musearkweb://push/' + 'a'.repeat(32),
  'https://muse.ai/thread/abc', 'javascript:alert(1)', undefined]) {
  assert.equal(boundAbility.extractBoundDeepLinkRoute({ uri }), '', 'not a bound deep link: ' + String(uri));
}
const onCreateBody = ability.slice(ability.indexOf('onCreate('), ability.indexOf('onNewWant('));
assert.match(onCreateBody, /AppStorage\.setOrCreate\(CLOUD_PUSH_NOTIFY_PROFILE_ID, this\.boundNotifyProfileId\(\)\)/);
assert.ok(onCreateBody.indexOf('preloadForAbility(') >= 0);
assert.ok(onCreateBody.indexOf('preloadForAbility(') <
  onCreateBody.indexOf('registerNotificationWant(want'), 'preload precedes bound-profile read');
const registerBody = ability.slice(ability.indexOf('private registerNotificationWant('),
  ability.indexOf('private extractNotificationRoute('));
assert.match(registerBody, /!hasNotificationAction[\s\S]*?extractBoundDeepLinkRoute\(want\)[\s\S]*?queueNotificationRoute\(boundRoute\)/);
assert.match(ability, /private boundNotifyProfileId\(\): string[\s\S]*?validNotifyPairedProfileId\([\s\S]*?CoreServices\.prefs\.getString\(NOTIFY_PAIRED_PROFILE_KEY, ''\)/);

async function notifyBindingCases() {
  const prefs = new Map([
    ['cloud_push_notify_installation', 'b'.repeat(32)]
  ]);
  const core = { CoreServices: {
    prefs: {
      getString: (key, fallback = '') => prefs.has(key) ? prefs.get(key) : fallback,
      putStringDurable: async (key, value) => { prefs.set(key, value); }
    },
    vault: {
      decryptString: async value => value.slice('encrypted:'.length),
      encryptString: async value => 'encrypted:' + value
    },
    logger: { warn() {} }
  } };
  const serviceModule = load(cloudService, {
    '@kit.AbilityKit': {},
    '@kit.ArkTS': { util: { generateRandomUUID: () => 'c'.repeat(32) } },
    '@kit.NetworkKit': { connection: {}, http: { RequestMethod: { GET: 'GET', POST: 'POST', PUT: 'PUT', DELETE: 'DELETE' } } },
    'libmihomo.so': {},
    '../../proxy/core/WebEgressGate': { WebEgressGate: {} },
    '@kit.NotificationKit': { notificationManager: { isNotificationEnabled: async () => true } },
    '@kit.PushKit': { pushCommon: {}, pushService: { getToken: async () => 'fixture-token-abcdefghijklmnop' } },
    '../CoreServices': core,
    '../constants/AppConfig': config,
    './NotificationModels': models,
    './PushTokenStore': { readDevicePushToken: async () => 'fixture-token-abcdefghijklmnop' },
    './PushPresenceModels': {}
  }, { canIUse: () => true });
  const KEY = serviceModule.NOTIFY_PAIRED_PROFILE_KEY;
  const pairedReply = { registered: true, paired: true, enabled: true, showBody: true };
  const unpairedReply = { registered: true, paired: false, enabled: true, showBody: true };
  const make = (reply) => {
    const service = new serviceModule.CloudPushService();
    service.isConfigured = () => true;
    service.requirePermission = async () => {};
    service.notifyInstallCredential = async () => 'a'.repeat(64);
    service.currentNotifyToken = async () => 'fixture-token-abcdefghijklmnop';
    service.requestNotifyPairing = async () => ({
      code: 'ABCD-EFGH', expiresAt: Math.floor(Date.now() / 1000) + 600
    });
    if (typeof reply === 'function') { service.request = reply; }
    return service;
  };

  prefs.delete(KEY);
  const pairing = make();
  await pairing.createNotifyPairing({}, 'M1');
  assert.equal(prefs.get(KEY), 'M1', 'pairing persists the bound account');
  await pairing.createNotifyPairing({}, 'incognito-x');
  assert.equal(prefs.get(KEY), 'M1', 'incognito pairing cannot steal the binding');
  await pairing.createNotifyPairing({});
  assert.equal(prefs.get(KEY), 'M1', 'profile-less pairing keeps the stored binding');

  const viewing = make(async () => pairedReply);
  const statusM1 = await viewing.refreshNotifyStatus('M1');
  assert.equal(statusM1.paired, true);
  assert.equal(statusM1.pairedProfileId, 'M1');
  const viewM1 = await viewing.view('M1');
  assert.equal(viewM1.notifyPaired, true);
  assert.equal(viewM1.notifyPairedProfileId, 'M1');
  const viewM2 = await viewing.view('M2');
  assert.equal(viewM2.notifyPaired, false, 'an unbound account never reports paired');
  assert.equal(viewM2.notifyPairedProfileId, 'M1');
  const statusM2 = await viewing.refreshNotifyStatus('M2');
  assert.equal(statusM2.pairedProfileId, 'M1', 'refreshing M2 keeps the bound M1 account');
  assert.equal(prefs.get(KEY), 'M1');

  prefs.set(KEY, '');
  const upgraded = make(async () => pairedReply);
  const adopted = await upgraded.refreshNotifyStatus('M1');
  assert.equal(adopted.pairedProfileId, 'M1', 'upgrade adopts the active account once');
  assert.equal(prefs.get(KEY), 'M1');

  prefs.set(KEY, 'M1');
  const cleared = make(async () => unpairedReply);
  const confirmedUnpaired = await cleared.refreshNotifyStatus('M1');
  assert.equal(confirmedUnpaired.paired, false);
  assert.equal(confirmedUnpaired.pairedProfileId, '');
  assert.equal(prefs.get(KEY), '', 'confirmed unpaired clears the stored binding');

  prefs.set(KEY, 'M1');
  const offline = make(async () => { throw new Error('offline'); });
  const offlineStatus = await offline.refreshNotifyStatus('M1');
  assert.equal(offlineStatus.paired, false);
  assert.equal(offlineStatus.pairedProfileId, 'M1', 'offline keeps the stored binding');
  assert.equal(prefs.get(KEY), 'M1');

  const revoking = make(async () => ({}));
  prefs.set(KEY, 'M1');
  await revoking.revokeNotifyDeviceKey();
  assert.equal(prefs.get(KEY), '', 'revoke clears the stored binding');
  const noCredential = make();
  noCredential.notifyInstallCredential = async () => '';
  prefs.set(KEY, 'M1');
  await noCredential.revokeNotifyDeviceKey();
  assert.equal(prefs.get(KEY), '', 'revoke without a credential still clears the binding');

  prefs.set(KEY, 'incognito-x');
  assert.equal(make().getNotifyPairedProfileId(), '', 'invalid stored ids are ignored');
}

async function tokenCases() {
  let saved = '', gets = 0, permissionRequests = 0, clipboard = '';
  const storage = new Map();
  let resolveGet;
  const get = new Promise(resolve => { resolveGet = resolve; });
  const api = load(tokenStore, {
    '@kit.BasicServicesKit': { pasteboard: { MIMETYPE_TEXT_PLAIN: 'text/plain', createData: (_, text) => text,
      getSystemPasteboard: () => ({ setData: async data => { clipboard = data; } }) } },
    '@kit.NotificationKit': { notificationManager: { isNotificationEnabled: async () => false,
      requestEnableNotification: async () => { permissionRequests++; } } },
    '@kit.PushKit': { pushService: { getToken: () => { gets++; return get; } } },
    '../CoreServices': { CoreServices: { init: async () => {},
      vault: { encryptString: async token => 'encrypted:' + token,
        decryptString: async value => value.slice('encrypted:'.length) },
      prefs: { putStringDurable: async (_, value) => { saved = value; }, getString: () => saved } } },
    './PushTokenPolicy': policy
  }, { AppStorage: { setOrCreate: (key, value) => storage.set(key, value) } });
  const context = {};
  const initialization = api.initializeDevicePushToken(context);
  assert.equal(api.initializeDevicePushToken(context), initialization, 'startup and refresh are single-flight');
  await new Promise(resolve => setImmediate(resolve));
  const fresh = 'fixture-new-token-abcdefghijklmnop';
  await api.saveDevicePushToken({}, fresh);
  resolveGet('fixture-old-token-abcdefghijklmnop');
  await initialization;
  assert.equal(gets, 1);
  assert.equal(saved, 'encrypted:' + fresh, 'tokenUpdate wins over an older pending getToken');
  assert.equal(permissionRequests, 1);
  assert.match(storage.get(api.PUSH_TOKEN_STATUS), /请允许系统通知/);
  await api.copyDevicePushToken();
  assert.equal(clipboard, fresh);
  await assert.rejects(api.saveDevicePushToken({}, 'bad\nvalue'));
  assert.equal(await api.readDevicePushToken(), fresh, 'invalid refresh cannot destroy saved token');
  api.releaseDevicePushTokenContext(context);
  await assert.rejects(api.refreshDevicePushToken(), /not initialized/);

  const rejected = load(tokenStore, {
    '../CoreServices': { CoreServices: { init: async () => {} } },
    '@kit.PushKit': { pushService: { getToken: async () => { throw new Error('provider detail'); } } },
    './PushTokenPolicy': policy
  }, { AppStorage: { setOrCreate: (key, value) => storage.set(key, value) } });
  await assert.rejects(rejected.initializeDevicePushToken({}), /Push Kit token unavailable/);
  assert.match(storage.get(rejected.PUSH_TOKEN_STATUS), /获取失败/);
  assert.doesNotMatch(storage.get(rejected.PUSH_TOKEN_STATUS), /provider detail/);
}
tokenCases().then(notifyBindingCases).then(() => console.log('PASS strict routes, post-frame single execution, encrypted token refresh races, permission denial and account-bound notify routing'))
  .catch(err => { console.error(err); process.exitCode = 1; });
