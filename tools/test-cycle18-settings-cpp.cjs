'use strict';
// Run production state changes and ArkUI callbacks in memory, without a device.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const test = require('node:test');
const ts = require(process.argv[2] || path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));
const read = file => fs.readFileSync(path.join(__dirname, '../entry/src/main', file), 'utf8');
const ui = file => read(`ets/ui/${file}.ets`);
const cloud = ui('accounts/CloudPushPanel');
const account = ui('accounts/AccountTabView');
const capsule = ui('hub/CapsuleBackupPanel');
const hub = ui('hub/ControlHubSheet');
const tick = () => new Promise(resolve => setImmediate(resolve));

function section(text, from, to) {
  const start = text.indexOf(from);
  const end = text.indexOf(to, start + from.length);
  assert.ok(start >= 0 && end > start, `missing section ${from} to ${to}`);
  return text.slice(start, end);
}

function compile(text, globals = {}) {
  const code = text.replace(/@(Component|State|Prop|Watch|StorageLink)(?:\([^)]*\))?\s*/g, '')
    .replace('export struct', 'export class');
  const result = ts.transpileModule(code, { reportDiagnostics: true, compilerOptions: {
    target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
  } });
  assert.deepEqual(result.diagnostics.map(d => d.messageText), []);
  const api = {};
  vm.runInNewContext(result.outputText, { exports: api, FRAME_RATE_120HZ: { expected: 120 },
    curves: { cubicBezierCurve: () => 'bezier', responsiveSpringMotion: () => 'spring' },
    Curve: { Linear: 'linear' }, TransitionEffect: { opacity: () => ({ animation: options => options }) },
    ...globals });
  return api;
}

function deferred() {
  let resolve, reject;
  const promise = new Promise((yes, no) => { resolve = yes; reject = no; });
  return { promise, resolve, reject };
}

function panelFixture() {
  const requests = [];
  const pairings = [];
  const copies = [];
  const view = section(read('ets/core/notifications/CloudPushService.ets'),
    'export function emptyCloudPushView', 'export class CloudPushService');
  const panelLogic = cloud.slice(cloud.indexOf('const profileCache'), cloud.indexOf('  build() {')) + '}';
  const { CloudPushPanel, emptyCloudPushView } = compile(view + panelLogic, {
    copyPushPayload: async (readPrompt, isCurrent) => {
      assert.equal(isCurrent(), true);
      copies.push(await readPrompt());
      assert.equal(isCurrent(), true);
    }
  });
  function mount(profileId) {
    const panel = new CloudPushPanel();
    panel.getUIContext = () => ({});
    panel.profileId = profileId;
    panel.coordinator = {
      createCloudNotifyPairing(profile) {
        const request = { profile, ...deferred() };
        pairings.push(request);
        return request.promise;
      },
      revokeCloudNotifyDeviceKey(profile) {
        const request = { profile, ...deferred() };
        pairings.push(request);
        return request.promise;
      },
      refreshCloudPushStatus(profile) {
        const request = { profile, ...deferred() };
        requests.push(request);
        return request.promise;
      }
    };
    panel.aboutToAppear();
    return panel;
  }
  const active = { ...emptyCloudPushView(), supported: true, configured: true,
    notifyRegistered: true, notifyPaired: true, notifyPairedProfileId: 'bound-account' };
  return { mount, requests, pairings, copies, active, empty: emptyCloudPushView() };
}

test('cold open stays neutral through failure and retry without expanding the card', async () => {
  const { mount, requests, active } = panelFixture();
  const panel = mount('cold');
  assert.equal(panel.stateLabel(), '读取中…');
  assert.equal(requests.length, 1);
  requests[0].reject(Error('offline'));
  await tick();
  assert.equal(panel.statusLoaded, false);
  assert.equal(panel.status, '暂时无法读取后台推送状态');
  const retry = panel.reload();
  assert.equal(panel.stateLabel(), '读取中…');
  requests[1].resolve(active);
  await retry;
  assert.equal(panel.stateLabel(), '已绑定');
  assert.match(cloud, /Text\('后台推送'\)/);
  assert.match(cloud, /this\.busy \? '生成中…' : \(this\.viewState\.notifyPaired \? '重新绑定' : '复制给 Muse'\)/);
  assert.match(cloud, /\.padding\(CARD_PADDING\)[\s\S]*?\.backgroundColor\(this\.palette\(\)\.bgCard\)[\s\S]*?\.border\(\{ width: CARD_BORDER, color: this\.palette\(\)\.border \}\)[\s\S]*?\.borderRadius\(CARD_RADIUS\)/);
  assert.doesNotMatch(cloud, /DropdownIndicator|expanded|Toggle\(|notificationHistory|通知历史|@Builder/);
});

test('newest request owns loading, label, error and cached result across remounts', async () => {
  const { mount, requests, active, empty } = panelFixture();
  const panel = mount('A');
  panel.reload();
  panel.reload();
  requests[1].resolve(empty);
  await tick();
  assert.equal(panel.loading, true);
  assert.equal(panel.statusLoaded, false);
  requests[2].resolve(active);
  await tick();
  requests[0].reject(Error('late'));
  await tick();
  assert.equal(panel.status, '');
  assert.equal(panel.loading, false);
  panel.reload();
  panel.aboutToDisappear();
  const reopened = mount('A');
  assert.equal(reopened.stateLabel(), '已绑定');
  requests[4].resolve(active);
  requests[3].resolve(empty);
  await tick();
  reopened.reload();
  requests[5].reject(Error('offline'));
  await tick();
  assert.match(reopened.status, /无法读取/);
  assert.equal(reopened.stateLabel(), '已绑定');
  reopened.reload();
  requests[6].resolve(active);
  await tick();
  assert.equal(reopened.status, '');
  reopened.aboutToDisappear();
  assert.equal(mount('A').stateLabel(), '已绑定');
});

test('paired state prefetches one prompt and copy reuses the in-flight request', async () => {
  const { mount, requests, pairings, copies, active } = panelFixture();
  const panel = mount('prefetch');
  requests[0].resolve(active);
  await tick();
  assert.equal(pairings.length, 1);
  assert.equal(panel.busy, false);

  panel.connectMuse();
  assert.equal(panel.busy, true);
  assert.equal(panel.status, '正在准备连接码…');
  assert.equal(pairings.length, 1);

  pairings[0].resolve({ prompt: 'prefetched prompt', expiresAt: Date.now() / 1000 + 600 });
  await tick();
  await tick();
  assert.deepEqual(copies, ['prefetched prompt']);
  assert.equal(panel.status, '已复制，粘贴给 Muse 即可');
  assert.equal(panel.busy, false);
});

test('unbind revokes the device key, clears the pairing prompt and refreshes account state', async () => {
  const { mount, requests, pairings, active, empty } = panelFixture();
  const panel = mount('unbind');
  requests[0].resolve(active);
  await tick();
  panel.notifyPrompt = 'cached pairing prompt';
  panel.notifyExpiresAt = Date.now() / 1000 + 600;

  assert.match(cloud, /if \(this\.viewState\.notifyPaired\) \{[\s\S]*?Button\('解除绑定'[\s\S]*?this\.unbindNotifyDevice\(\)/);
  assert.match(cloud, /coordinator\.revokeCloudNotifyDeviceKey\(profile\)/);
  assert.match(cloud, /已解除绑定/);
  assert.match(cloud, /解绑未确认，请联网后重试/);
  assert.match(cloud, /this\.clearPairingPrompt\(profile\)/);
  const card = read('ets/ui/accounts/AccountCard.ets');
  const badgeStart = card.indexOf("Text('推送')");
  const actionStart = card.indexOf("Text('⋯')");
  assert.ok(badgeStart >= 0 && actionStart > badgeStart,
    'background-push badge renders immediately before the three-dots action');
  assert.match(card, /@StorageLink\(CLOUD_PUSH_NOTIFY_PROFILE_ID\) private pairedProfileId: string = ''/);
  assert.match(card, /!this\.isIncognitoProfile\(\) && this\.pairedProfileId\.length > 0 &&\s+this\.pairedProfileId === this\.profile\.id/);
  assert.doesNotMatch(card, /notifyPairedForDevice|cloudPushNotifyPaired/);
  assert.match(card.slice(badgeStart, actionStart), /\.fontSize\(BADGE\)[\s\S]*?\.maxLines\(1\)/);
  assert.equal(panel.notifyPairedProfileIdForAccounts, 'bound-account');

  panel.unbindNotifyDevice();
  await tick();
  assert.equal(pairings[1].profile, 'unbind');
  pairings[1].resolve();
  await tick();
  await tick();
  await tick();
  assert.equal(panel.notifyPrompt, '');
  assert.equal(panel.notifyPairedProfileIdForAccounts, '');
  assert.equal(requests[1].profile, 'unbind');
  requests[1].resolve(empty);
  await tick();
  assert.equal(panel.stateLabel(), '未绑定');

  const failedPanel = mount('failed-unbind');
  requests[2].resolve(active);
  await tick();
  failedPanel.unbindNotifyDevice();
  await tick();
  pairings[3].reject(Error('offline'));
  await tick();
  await tick();
  assert.equal(requests[3].profile, 'failed-unbind');
  requests[3].resolve(active);
  await tick();
  assert.equal(failedPanel.status, '解绑未确认，请联网后重试');
  assert.equal(failedPanel.notifyPairedProfileIdForAccounts, 'bound-account');
});

test('an unbound account panel shows 未绑定 while keeping the bound account id', async () => {
  const { mount, requests, active } = panelFixture();
  const panel = mount('M2');
  requests[0].resolve({ ...active, notifyPaired: false, notifyPairedProfileId: 'M1' });
  await tick();
  assert.equal(panel.stateLabel(), '未绑定');
  assert.equal(panel.notifyPairedProfileIdForAccounts, 'M1');
  panel.aboutToDisappear();
});

test('only the bound profile id renders the account-card push badge', () => {
  const card = read('ets/ui/accounts/AccountCard.ets');
  const badgeStart = card.indexOf("Text('推送')");
  assert.ok(badgeStart >= 0, 'background-push badge is rendered');
  const ifStart = card.lastIndexOf('if (', badgeStart);
  const badgeMatch = card.slice(ifStart, badgeStart).match(/^if \(([\s\S]*)\) \{\s*$/);
  assert.ok(badgeMatch, 'background-push badge condition is present');
  const { Badge } = compile(`export class Badge {
    pairedProfileId = '';
    profile = { id: '', isIncognito: false };
    isIncognitoProfile() { return this.profile.isIncognito === true; }
    shows() { return ${badgeMatch[1]}; }
  }`);
  const badge = new Badge();
  badge.pairedProfileId = 'M1';
  badge.profile = { id: 'M1', isIncognito: false };
  assert.equal(badge.shows(), true, 'bound account M1 shows the badge');
  badge.profile = { id: 'M2', isIncognito: false };
  assert.equal(badge.shows(), false, 'unbound account M2 hides the badge');
  badge.profile = { id: 'M1', isIncognito: true };
  assert.equal(badge.shows(), false, 'incognito hides the badge');
  badge.pairedProfileId = '';
  badge.profile = { id: 'M1', isIncognito: false };
  assert.equal(badge.shows(), false, 'an unbound device shows no badge');
});

test('A to B to A isolates drafts, cached views, stale successes and pending actions', async () => {
  const { mount, requests, active, empty } = panelFixture();
  const panel = mount('A');
  requests[0].resolve(active);
  await tick();
  panel.reload();
  panel.profileId = 'B';
  panel.onProfileChanged();
  assert.equal(panel.stateLabel(), '读取中…');
  requests[2].resolve(empty);
  await tick();
  assert.equal(panel.stateLabel(), '未绑定');
  const action = deferred();
  const operation = panel.run(() => action.promise, 'done', 'failed');
  panel.profileId = 'A';
  panel.onProfileChanged();
  assert.equal(panel.stateLabel(), '已绑定');
  assert.equal(panel.busy, false);
  requests[3].resolve({ ...active, notifyPaired: false });
  await tick();
  requests[1].resolve(empty);
  action.resolve();
  await operation;
  await tick();
  assert.deepEqual(requests.map(r => r.profile), ['A', 'A', 'B', 'A']);
  assert.equal(panel.stateLabel(), '未绑定');
  assert.equal(panel.status, '');
  panel.aboutToDisappear();
  assert.equal(mount('A').stateLabel(), '未绑定');
  assert.equal(mount('B').stateLabel(), '未绑定');
});

test('saving invalidates pending reads and a failed action still refreshes the current profile', async () => {
  const { mount, requests, active, empty } = panelFixture();
  const panel = mount('A');
  requests[0].resolve(active);
  await tick();
  panel.reload();
  const save = deferred();
  const operation = panel.run(() => save.promise, 'saved', 'failed');
  assert.equal(panel.busy, true);
  requests[1].resolve(empty);
  await tick();
  assert.equal(panel.stateLabel(), '已绑定');
  save.resolve();
  await operation;
  assert.equal(panel.status, 'saved');
  assert.equal(panel.busy, false);
  requests[2].resolve(active);
  await tick();
  assert.equal(panel.status, '');
  await panel.run(() => Promise.reject(Error('offline')), 'saved', 'failed');
  assert.equal(panel.status, 'failed');
  assert.equal(panel.busy, false);
  assert.equal(requests[3].profile, 'A');
  panel.aboutToDisappear();
  requests[3].resolve(empty);
  await tick();
  assert.equal(mount('A').stateLabel(), '已绑定');
});

test('both back paths keep the list inaccessible until the cached exit transition finishes', () => {
  assert.match(capsule, /export const CAPSULE_SETTINGS_TRANSITION: TransitionEffect = TransitionEffect\.asymmetric/);
  assert.match(capsule, /duration: 200[^]*?duration: 160[^]*?expectedFrameRateRange: FRAME_RATE_120HZ/);
  const body = section(account, '  build() {', 'function defaultAuditState');
  const access = body.match(/\.accessibilityLevel\((.*)\)/)[1];
  const hit = body.match(/\.hitTestBehavior\((.*)\)/)[1];
  const back = body.match(/onBack: ([^]*?\n\s*})\s*\}\)/)[1];
  const appear = body.match(/\.onAppear\((.*)\)/)[1];
  const finish = body.match(/\.transition\(CAPSULE_SETTINGS_TRANSITION, ([^]*?\n\s*})\)/)[1];
  const { Layer } = compile(`export class Layer {
    back = ${back}; appear = ${appear}; finish = ${finish};
    gates() { return [${hit}, ${access}].join('/'); }
  }`, { HitTestMode: { None: 'none', BLOCK_DESCENDANTS: 'block-descendants', Default: 'default' } });
  for (const systemBack of [false, true]) {
    const layer = new Layer();
    layer.generalSettingsOpen = true;
    layer.appear();
    if (systemBack) layer.generalSettingsOpen = false;
    else layer.back();
    assert.equal(layer.generalSettingsOpen, false);
    layer.finish(true);
    assert.equal(layer.gates(), 'block-descendants/no-hide-descendants');
    layer.generalSettingsOpen = true;
    layer.finish(false);
    assert.equal(layer.settingsLayerActive, true);
    layer.generalSettingsOpen = false;
    layer.finish(false);
    assert.equal(layer.gates(), 'default/auto');
  }
});

test('proxy and advanced start in place, snap on measure or resize, then spring on a tab change', () => {
  const timers = [];
  const frameCallbacks = [];
  const measure = hub.match(/\.onAreaChange\(([^]*?\n\s*})\)/)[1];
  const animation = hub.match(/\.animation\((this\.measuredReady[^\n]*)\)/)[1];
  const { HubTab, Thumb } = compile(section(hub, 'export enum HubTab', 'enum HubGlyph') +
    'export class Thumb {\n' + section(hub, '@State private visitedAccounts', '// Quick browser actions') +
    section(hub, '  private disposed', '  private palette()') +
    section(hub, '  private segmentThumbWidth()', '  private proxyStatusText()') +
    `measure = ${measure}; animation() { return ${animation}; } }`, {
      setTimeout: callback => { timers.push(callback); return timers.length; }, clearTimeout: () => {}
    });
  for (const tab of [HubTab.PROXY, HubTab.ADVANCED]) {
    const thumb = new Thumb();
    thumb.currentTab = tab;
    thumb.getUIContext = () => ({ postFrameCallback: callback => frameCallbacks.push(callback) });
    thumb.aboutToAppear();
    assert.equal(frameCallbacks.length, 1);
    assert.equal(thumb.visitedProxy, false);
    assert.equal(thumb.visitedAdvanced, false);
    assert.equal(thumb.animation().duration, 0);
    assert.equal(thumb.segmentThumbPosition().x, (tab * 100 / 3).toFixed(2) + '%');
    frameCallbacks.shift().onIdle();
    assert.equal(thumb.visitedProxy, tab === HubTab.PROXY);
    assert.equal(thumb.visitedAdvanced, tab === HubTab.ADVANCED);
    for (const width of [0, NaN, '100%']) thumb.measure({}, { width });
    assert.equal(thumb.segmentTrackInnerWidthVp, 0);
    thumb.measure({}, { width: 321 });
    assert.equal(thumb.animation().duration, 0);
    assert.equal(thumb.segmentThumbPosition().x, 0);
    assert.equal(thumb.segmentThumbTranslateX(), tab * 107);
    thumb.currentTab = tab === HubTab.PROXY ? HubTab.ADVANCED : HubTab.PROXY;
    thumb.onCurrentTabChanged();
    timers.shift()();
    assert.equal(thumb.animation().expectedFrameRateRange.expected, 120);
    assert.equal(thumb.animation().duration, 180);
    assert.ok(thumb.visitedProxy && thumb.visitedAdvanced);
    thumb.measure({}, { width: 360 });
    assert.equal(thumb.animation().duration, 0);
    assert.equal(thumb.segmentThumbTranslateX(), thumb.currentTab * 120);
  }
});

test('settings placement, rendering and native route ownership stay guarded', () => {
  for (const code of [cloud, account, capsule, hub]) assert.doesNotMatch(code, /\.bypassVsyncCondition\s*\(/);
  assert.match(capsule, /Text\('本地诊断日志'\)[^]*?Text\('通用设置'\)[^]*?this\.diagnosticsCard\(\)/);
  assert.doesNotMatch(ui('proxy/ProxyTabView'), /本地诊断日志/);
  const cpp = read('cpp/web_egress_gate.cpp');
  const relay = section(cpp, 'void Relay(', 'void Serve(');
  assert.match(relay, /AwaitRoute\(gate, lock, route\) \|\| !ShutdownWrite\(peer\)/);
  assert.match(relay, /SendAll\(peer, buffer,[^]*?route, i == 0\)/);
  assert.match(cpp, /if \(!AllowOutbound\(route, forceCheck\)\)[^]*?AwaitRoute\(gate, lock, route, deadline\)[^]*?send\(fd,/);
  assert.match(cpp, /OH_NetConn_GetDefaultNet\(&current\) == 0[^]*?current\.netId == route\.directNetworkId/);
  assert.match(cpp, /gate\.route\.directNetworkId = 0;/);
  assert.match(cpp, /directNetworkCheckedAt[^]*?< 50/);
  const block = section(cpp, 'void BlockWebEgressGate(bool handoff)', 'bool OpenWebEgressGate(');
  assert.match(block, /BlockLocked\(gate\);\s*gate\.waitingForRoute = handoff;\s*if \(handoff\) \{\s*gate\.resumeBy = NowMs\(\) \+ HANDOFF_WAIT_MS;/);
  assert.match(cpp, /CLIENT_LIMIT[^]*?MULTI_DIAL_MS[^]*?SLOW_DNS_MS/);
  assert.match(cpp, /RELAY_THREAD_STACK_BYTES = 256 \* 1024/);
  assert.match(cpp, /ValidHeaderName[^]*?ValidHeaderValue[^]*?ValidHeaderBlock/);
  assert.match(cpp, /Lower\(target\)[^]*?ws:\/\/[^]*?http:\/\/|http:\/\/[^]*?ws:\/\//);
  const startup = section(cpp, 'int EnsureWebEgressGate()', 'void BlockWebEgressGate(');
  assert.match(startup, /StartDetached\(PauseWatchdog[^]*?StartDetached\(AcceptLoop[^]*?gate\.listener = fd/);
  assert.doesNotMatch(startup, /\.detach\(/);
  assert.match(cpp, /POLLERR \| POLLNVAL \| POLLHUP/);
  assert.match(cpp, /EMFILE.*ENFILE.*ENOBUFS[^]*?sleep_for/);
  const napi = read('cpp/napi_init.cpp');
  assert.match(napi, /MAX_NAPI_STRING_BYTES = 8 \* 1024 \* 1024/);
  assert.match(napi, /memchr\(out\.data\(\), '\\0', copied\)/);
  assert.match(napi, /PrepareCoreEnvironment\([^]*?setenv\("SAFE_PATHS"[^]*?setenv\("HOME"/);
  assert.doesNotMatch(napi, /ExecuteLoad[^]*?setenv\(/);
  assert.match(napi, /wait_for\(lock, std::chrono::milliseconds\(1000\)/);
  const status = section(napi, 'StatusOutcome ReadStatus(', 'napi_value BuildStatusResult(');
  assert.match(status, /g_opMutex[^]*?out\.busy = true[^]*?lock\.unlock\(\)[^]*?fnIsRunning/);
  assert.match(status, /g_kernelMutex, std::try_to_lock/);
  assert.match(napi, /napi_value CoreStop\([^]*?QueueCoreWork\(env, Task::STOP/);
  assert.match(napi, /STOP_OPERATION_WAIT_TIMEOUT_MS = 10000/);
  assert.match(napi, /g_opChanged\.wait_for\(lock,\s*std::chrono::milliseconds\(STOP_OPERATION_WAIT_TIMEOUT_MS\)/);
  assert.match(napi, /napi_create_threadsafe_function/);
  assert.match(napi, /napi_call_threadsafe_function/);
  assert.match(napi, /g_stopQueuedCount > 0[^]*?g_stopRequested = false/);
  const core = read('ets/proxy/core/MihomoCore.ets');
  for (const method of ['loadCore', 'loadCoreAsync', 'coreStart', 'coreStop', 'coreStopAsync',
    'coreStatus', 'coreStatusAsync', 'normalizeSubscription', 'normalizeSubscriptionAsync']) {
    assert.match(core, new RegExp(`typeof mihomoNative\\?\\.${method} === 'function'`), method);
  }
  assert.match(read('cpp/types/libmihomo/index.d.ts'), /busy\?: boolean/);
});
