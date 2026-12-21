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
tokenCases().then(() => console.log('PASS strict routes, post-frame single execution, encrypted token refresh races and permission denial'))
  .catch(err => { console.error(err); process.exitCode = 1; });
