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
  const code = text.replace(/@(Component|State|Prop|Watch)(?:\([^)]*\))?\s*/g, '')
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
  const requests = [], animations = [];
  const view = section(read('ets/core/notifications/CloudPushService.ets'),
    'export function emptyCloudPushView', 'export class CloudPushService');
  const { CloudPushPanel, emptyCloudPushView } = compile(view +
    section(ui('theme/DesignTokens'), 'export const DROPDOWN_ANIM_MS', 'export function dropdownAnimation') +
    section(cloud, 'const profileCache', '@Builder') + '}', {
    animateAt120Hz(context, duration, curve, update) {
      animations.push(duration);
      update();
    }
  });
  function mount(profileId) {
    const panel = new CloudPushPanel();
    panel.getUIContext = () => ({});
    panel.profileId = profileId;
    panel.coordinator = { refreshCloudPushStatus(profile) {
      const request = { profile, ...deferred() };
      requests.push(request);
      return request.promise;
    } };
    panel.aboutToAppear();
    return panel;
  }
  const active = { ...emptyCloudPushView(), supported: true, configured: true, registered: true,
    state: 'active', replyEnabled: true, preview: true };
  return { mount, requests, animations, active, empty: emptyCloudPushView() };
}

test('cold open stays neutral through failure and retry, then animates details and collapse', async () => {
  const { mount, requests, animations, active } = panelFixture();
  const panel = mount('cold');
  assert.equal(panel.stateLabel(), '读取中…');
  panel.togglePanel();
  assert.equal(panel.expanded, true);
  assert.equal(requests.length, 1);
  requests[0].reject(Error('offline'));
  await tick();
  assert.equal(panel.statusLoaded, false);
  assert.equal(panel.stateLabel(), '状态暂不可用');
  const retry = panel.reload();
  assert.equal(panel.stateLabel(), '读取中…');
  requests[1].resolve(active);
  await retry;
  assert.equal(panel.stateLabel(), '已开通');
  panel.sdkTokenDraft = 'draft';
  panel.togglePanel();
  assert.equal(panel.sdkTokenDraft, '');
  assert.equal(panel.expanded, false);
  assert.deepEqual(animations, [180, 180, 180]);
  assert.match(cloud, /if \(this\.statusLoaded\)\s*\{\s*this\.pushDetails\(\)\s*}\s*else\s*\{[^]*?\.height\(64\)/);
  assert.match(cloud, /DropdownIndicator\(\{ open: this\.expanded/);
  assert.match(ui('proxy/ProxyUiWidgets'), /\.rotate\(\{ angle: dropdownChevronAngle\(this\.open\) \}\)/);
  assert.match(ui('theme/DesignTokens'), /return open \? 180 : 0;/);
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
  assert.equal(reopened.stateLabel(), '已开通');
  assert.equal(reopened.preview, true);
  reopened.preview = false;
  requests[4].resolve(active);
  requests[3].resolve(empty);
  await tick();
  assert.equal(reopened.preview, false, 'a pending refresh must not undo a toggle');
  reopened.reload(false);
  requests[5].reject(Error('offline'));
  await tick();
  assert.match(reopened.status, /无法读取/);
  assert.equal(reopened.stateLabel(), '已开通');
  reopened.reload(false);
  requests[6].resolve(active);
  await tick();
  assert.equal(reopened.preview, false);
  assert.equal(reopened.status, '');
  reopened.aboutToDisappear();
  assert.equal(mount('A').stateLabel(), '已开通');
});

test('A to B to A isolates drafts, cached views, stale successes and pending actions', async () => {
  const { mount, requests, active, empty } = panelFixture();
  const panel = mount('A');
  requests[0].resolve(active);
  await tick();
  panel.reload();
  panel.code = 'draft';
  panel.sdkTokenDraft = 'draft';
  panel.profileId = 'B';
  panel.onProfileChanged();
  assert.equal(panel.stateLabel(), '读取中…');
  assert.equal(panel.code + panel.sdkTokenDraft, '');
  requests[2].resolve(empty);
  await tick();
  assert.equal(panel.stateLabel(), '真机上开通');
  const action = deferred();
  const operation = panel.run(() => action.promise, 'done', 'failed');
  panel.profileId = 'A';
  panel.onProfileChanged();
  assert.equal(panel.stateLabel(), '已开通');
  assert.equal(panel.busy, false);
  requests[3].resolve({ ...active, state: 'testing' });
  await tick();
  requests[1].resolve(empty);
  action.resolve();
  await operation;
  await tick();
  assert.deepEqual(requests.map(r => r.profile), ['A', 'A', 'B', 'A']);
  assert.equal(panel.stateLabel(), '等待测试通知');
  assert.equal(panel.status, '');
  panel.aboutToDisappear();
  assert.equal(mount('A').stateLabel(), '等待测试通知');
  assert.equal(mount('B').stateLabel(), '真机上开通');
});

test('saving invalidates pending reads and a failed action still refreshes the current profile', async () => {
  const { mount, requests, active, empty } = panelFixture();
  const panel = mount('A');
  requests[0].resolve(active);
  await tick();
  panel.preview = false;
  panel.reload();
  const save = deferred();
  const operation = panel.run(() => save.promise, 'saved', 'failed', false);
  assert.equal(panel.busy, true);
  requests[1].resolve(empty);
  await tick();
  assert.equal(panel.stateLabel(), '已开通');
  save.resolve();
  await operation;
  assert.equal(panel.status, 'saved');
  assert.equal(panel.busy, false);
  requests[2].resolve(active);
  await tick();
  assert.equal(panel.preview, false);
  assert.equal(panel.status, 'saved');
  await panel.run(() => Promise.reject(Error('offline')), 'saved', 'failed');
  assert.equal(panel.status, 'failed');
  assert.equal(panel.busy, false);
  assert.equal(requests[3].profile, 'A');
  panel.aboutToDisappear();
  requests[3].resolve(empty);
  await tick();
  assert.equal(mount('A').stateLabel(), '已开通');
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
  const measure = hub.match(/\.onAreaChange\(([^]*?\n\s*})\)/)[1];
  const animation = hub.match(/\.animation\((this\.measuredReady[^\n]*)\)/)[1];
  const { HubTab, Thumb } = compile(section(hub, 'export enum HubTab', 'enum HubGlyph') +
    'export class Thumb {\n' + section(hub, '@State private visitedAccounts', '// Quick browser actions') +
    section(hub, '  aboutToAppear()', '  private palette()') +
    section(hub, '  private segmentThumbWidth()', '  private proxyStatusText()') +
    `tabMountTimer = -1; measure = ${measure}; animation() { return ${animation}; } }`, {
      setTimeout: callback => { timers.push(callback); return timers.length; }, clearTimeout: () => {}
    });
  for (const tab of [HubTab.PROXY, HubTab.ADVANCED]) {
    const thumb = new Thumb();
    thumb.currentTab = tab;
    thumb.aboutToAppear();
    assert.equal(thumb.animation().duration, 0);
    assert.equal(thumb.segmentThumbPosition().x, (tab * 100 / 3).toFixed(2) + '%');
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
  assert.match(relay, /SendAll\(peer, buffer,[^]*?route, i == 0,[^]*?true\)/);
  assert.match(cpp, /if \(!AllowOutbound\(route, forceCheck\)\)[^]*?AwaitRoute\(gate, lock, route, deadline\)[^]*?send\(fd,/);
  assert.match(cpp, /OH_NetConn_GetDefaultNet\(&current\) == 0[^]*?current\.netId == route\.directNetworkId/);
  assert.match(cpp, /gate\.route\.directNetworkId = 0;/);
  assert.match(cpp, /directNetworkCheckedAt[^]*?< 50/);
  const block = section(cpp, 'void BlockWebEgressGate(bool handoff)', 'bool OpenWebEgressGate(');
  assert.match(block, /BlockLocked\(gate\);\s*gate\.waitingForRoute = handoff;\s*if \(handoff\) \{\s*gate\.resumeBy = NowMs\(\) \+ HANDOFF_WAIT_MS;/);
  assert.match(cpp, /CLIENT_LIMIT[^]*?MULTI_DIAL_MS[^]*?SLOW_DNS_MS/);
  assert.match(cpp, /RELAY_THREAD_STACK_BYTES = 512 \* 1024/);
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
  assert.match(napi, /class ScopedEnvironment[^]*?Restore\("SAFE_PATHS"[^]*?Restore\("HOME"/);
  assert.match(napi, /wait_for\(lock, std::chrono::milliseconds\(1000\)/);
  const status = section(napi, 'StatusOutcome ReadStatus(', 'napi_value BuildStatusResult(');
  assert.match(status, /g_opMutex[^]*?out\.busy = true[^]*?lock\.unlock\(\)[^]*?fnIsRunning/);
  assert.match(status, /g_kernelMutex, std::try_to_lock/);
  assert.match(napi, /napi_value CoreStop\([^]*?QueueCoreWork\(env, Task::STOP/);
  assert.match(napi, /g_opChanged\.wait\(lock, \[\] \{ return g_operation == KernelOp::IDLE; \}\)/);
  assert.match(napi, /g_stopQueuedCount > 0[^]*?g_stopRequested = false/);
  const core = read('ets/proxy/core/MihomoCore.ets');
  for (const method of ['loadCore', 'loadCoreAsync', 'coreStart', 'coreStop', 'coreStopAsync',
    'coreStatus', 'coreStatusAsync', 'normalizeSubscription', 'normalizeSubscriptionAsync']) {
    assert.match(core, new RegExp(`typeof mihomoNative\\?\\.${method} === 'function'`), method);
  }
  assert.match(read('cpp/types/libmihomo/index.d.ts'), /busy\?: boolean/);
});
