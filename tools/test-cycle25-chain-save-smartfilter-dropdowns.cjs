'use strict';

// Run the production queue, coordinator methods and UI event handlers without a device.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');
const ts = require(process.argv[2] || path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));
const root = path.join(__dirname, '../entry/src/main/ets');
const read = name => fs.readFileSync(path.join(root, name + '.ets'), 'utf8').replace(/\r\n/g, '\n');
const ui = name => read('ui/' + name);
const app = read('app/AppCoordinator');
const smart = ui('advanced/SmartFilterPanel');

function section(source, start, end) {
  const from = source.indexOf(start);
  const to = source.indexOf(end, from + start.length);
  assert.ok(from >= 0 && to > from, `missing ${start} through ${end}`);
  return source.slice(from, to);
}

function methods(source, ...names) {
  return names.map(name => {
    const match = source.match(new RegExp(`^( *)(?:private |export )?(?:async |function )?${name}\\([^]*?^\\1}`, 'm'));
    assert.ok(match, `missing ${name}`);
    return match[0];
  }).join('\n');
}

function compile(source, globals = {}) {
  const { outputText, diagnostics } = ts.transpileModule(source, {
    reportDiagnostics: true, compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  });
  assert.deepEqual(diagnostics.map(d => d.messageText), []);
  const exports = {};
  new Function('exports', ...Object.keys(globals), outputText)(exports, ...Object.values(globals));
  return exports;
}

const contracts = compile(read('contracts/ProxyContracts'));
const { ProxyMode: Mode, ProxyRuntimeState: State, LandingProtocol } = contracts;
const pure = name => compile(read(name), {
  require(module) {
    if (module.endsWith('/ValidatedPoolCache')) {
      return pure('proxy/core/ValidatedPoolCache');
    }
    assert.ok(module.endsWith('/ProxyContracts'), module);
    return contracts;
  }
});
const queue = pure('app/ProxyLifecycleQueue');
const helpers = pure('app/CoordinatorHelpers');
const redaction = compile(section(read('core/logging/SafeLogger'), 'const REDACTED:', 'function describeError') +
  section(read('proxy/subscription/Subscriptions'), 'function findUrlStart', 'function isHttpUrl'));
const clock = { now: () => 0 };
const { Coordinator } = compile(`
  ${section(app, 'const PROXY_ENABLE_RECOVERY_RETRY_MS', '/**')}
  ${methods(app, 'buildEnableOutcome', 'buildKernelReloadOutcome')}
  export class Coordinator {
    checkBackgroundTailCompletion(): void {}
    ${methods(app, 'saveChainConfig', 'cloneChainConfig', 'fixedTransitIssue', 'runChainConfigTransition', 'chainSaveObsolete',
      'applySavedChain', 'chainApplyFailure', 'applyKernelConfigChange', 'enableKernelWithRecovery', 'errText')}
  }`, {
  ...contracts, ...queue, ...helpers, ...pure('app/LastExitMemory'), ...pure('proxy/core/ProxyRecoveryPolicy'),
  ...redaction, Date: clock, HUKS_PAYLOAD_PREFIX: 'sealed:', CoreServices: {
    vault: { async encryptString() { return 'sealed:fixture'; } }
  }
});

function fixture({ state = State.IDLE, mode = Mode.DIRECT, required = true, manual = false,
  nodes = 1, records = [], busyUntil = 0 } = {}) {
  const c = new Coordinator();
  const live = { state, mode, lastError: '' };
  const calls = [], messages = [], saved = [];
  let elapsed = 0;
  clock.now = () => elapsed;
  const config = { enabled: true, landing: { enabled: true, server: 'example.invalid', port: 443,
    username: ' user ', protocol: LandingProtocol.HTTP, passwordEncrypted: '', uuidOrSecretEncrypted: '' } };
  const manager = {
    invalidateStandbyChain() {}, isBusy: () => elapsed < busyUntil, getSnapshot: () => live, getLoadedNodes: () => Array(nodes),
    async setMode(target) {
      assert.equal(this.isBusy(), false);
      calls.push('mode');
      if (live.state === State.RUNNING) live.mode = target;
    },
    async restartIfRunning() { calls.push('restart'); return true; },
    async enableForStartup() {
      calls.push('enable');
      Object.assign(live, { state: State.RUNNING, mode: Mode.CHAINED });
      return true;
    }
  };
  Object.assign(c, {
    proxyManager: manager, lifecycleQueue: new queue.ProxyLifecycleQueue(() => manager.isBusy()),
    proxyRequired: required, manualDirectIntent: manual, chainSaveRequestSeq: 0, disposed: false,
    subs: { list: () => records }, settings: { getCached: () => ({ chainAdvanced: {} }), async saveChainAdvanced(value) { saved.push(value); } },
    cancelDirectPrewarm() {}, persistLastProxyMode() {}, refreshProxyData() {}, refreshGateView() {}, publish() {},
    toast(message) { messages.push(message); }, async pauseProxyTransition(ms) { elapsed += ms; }
  });
  return { c, manager, live, calls, config, messages, saved, elapsed: () => elapsed,
    save: (secret = '') => c.saveChainConfig(config, secret) };
}

test('manual off and automatic DIRECT save without a live switch, including a cold node cache', async () => {
  for (const opt of [{ manual: true }, { required: false }, { required: false, mode: Mode.STANDARD },
    { required: false, nodes: 0, records: [{ nodeCount: 2 }] }]) {
    const f = fixture(opt);
    await f.save('fixture');
    assert.equal(f.saved[0].landing.passwordEncrypted, 'sealed:fixture');
    assert.equal(f.saved[0].landing.username, 'user');
    assert.deepEqual(f.calls, []);
    assert.deepEqual(f.messages, ['链式配置已保存']);
    assert.equal(f.c.chainError, '');
    assert.equal(f.c.chainSaving, false);
  }
});

test('a saved landing without imported nodes gives guidance, with the required gate still armed', async () => {
  for (const opt of [{}, { required: false }, { state: State.ERROR, records: [{ nodeCount: 0 }] }]) {
    const f = fixture({ nodes: 0, ...opt });
    await f.save();
    assert.equal(f.saved.length, 1);
    assert.deepEqual(f.calls, []);
    assert.equal(f.c.proxyRequired, opt.required ?? true);
    assert.equal(f.c.chainError, '');
    assert.deepEqual(f.messages, ['链式配置已保存，请先添加订阅节点']);
  }
});

test('busy during persistence waits once, applies exactly once and has a hard upper bound', async () => {
  for (const busyUntil of [560, 2300, Infinity]) {
    const f = fixture({ state: State.RUNNING, mode: Mode.CHAINED });
    f.manager.isBusy = () => f.saved.length > 0 && f.elapsed() < busyUntil;
    await f.save();
    assert.equal(f.saved.length, 1);
    assert.equal(f.c.chainSaving, false);
    assert.ok(f.elapsed() <= 3000);
    if (busyUntil === Infinity) {
      assert.ok(f.elapsed() >= 2000);
      assert.deepEqual(f.calls, []);
      assert.match(f.messages[0], /已保存.*忙/);
    } else {
      assert.ok(f.elapsed() >= busyUntil);
      assert.deepEqual(f.calls, ['mode', 'restart']);
      assert.deepEqual(f.messages, ['链式配置已保存']);
    }
  }
});

test('a lost admission race after setMode retries the apply without re-encrypting or saving twice', async () => {
  const f = fixture({ state: State.RUNNING, mode: Mode.CHAINED });
  let switches = 0;
  f.manager.setMode = async () => {
    switches++;
    f.manager.isBusy = () => f.elapsed() < 320;
  };
  await f.save('fixture');
  assert.equal(switches, 2);
  assert.equal(f.saved.length, 1);
  assert.equal(f.saved[0].landing.passwordEncrypted, 'sealed:fixture');
  assert.deepEqual(f.calls, ['restart']);
  assert.deepEqual(f.messages, ['链式配置已保存']);

  // Non-save lanes retain the queue's cooperative retry.
  let attempts = 0;
  const other = new queue.ProxyLifecycleQueue(() => false,
    { idlePollMs: 1, idleBudgetMs: 1, busyRetryDelayMs: 0, maxBusyRetries: 1 });
  await other.enqueue(queue.PROXY_LANE_TOGGLE, 'toggle',
    async () => ++attempts === 1 ? queue.proxyTransitionBusy() : queue.proxyTransitionDone());
  assert.equal(attempts, 2);
});

test('a failed switch can recover only when the requested mode is really live', async () => {
  for (const mode of [Mode.STANDARD, Mode.CHAINED]) {
    const f = fixture({ state: State.RUNNING, mode: Mode.STANDARD });
    f.manager.setMode = async () => {
      Object.assign(f.live, { state: State.ERROR, lastError: '切换回滚' });
    };
    f.manager.enableForStartup = async () => {
      Object.assign(f.live, { state: State.RUNNING, mode, lastError: '' });
      return true;
    };
    await f.save();
    if (mode === Mode.STANDARD) assert.match(f.messages[0], /已保存.*切换回滚/);
    else assert.deepEqual(f.messages, ['链式配置已保存']);
  }
});

test('a superseding save or disposal cancels an in-flight wait without stale reloads or toasts', async () => {
  for (const dispose of [true, false]) {
    const f = fixture({ busyUntil: Infinity });
    let newer;
    f.c.pauseProxyTransition = async () => {
      if (dispose) { f.c.disposed = true; f.c.lifecycleQueue.dispose(); }
      else { f.manager.isBusy = () => false; newer = f.save(); }
    };
    await f.save();
    await newer;
    assert.deepEqual(f.calls, dispose ? [] : ['mode', 'enable']);
    assert.deepEqual(f.messages, dispose ? [] : ['链式配置已保存']);
  }
});

test('a required proxy recovers from IDLE and ERROR, unchanged configs and mode changes avoid double restart', async () => {
  for (const state of [State.IDLE, State.ERROR]) {
    const f = fixture({ state });
    await f.save();
    assert.deepEqual(f.calls, ['mode', 'enable']);
    assert.deepEqual(f.messages, ['链式配置已保存']);
    assert.equal(f.c.proxyRequired, true);
  }
  for (const mode of [Mode.CHAINED, Mode.STANDARD]) {
    const f = fixture({ mode, state: State.RUNNING });
    if (mode === Mode.CHAINED) {
      const copy = f.c.cloneChainConfig(f.config);
      copy.landing.username = 'user';
      f.c.appliedChainConfigSignature = JSON.stringify(copy);
    }
    await f.save();
    assert.deepEqual(f.calls, ['mode']);
    assert.deepEqual(f.messages, ['链式配置已保存']);
  }
});

test('real boot, restart and reverted switch failures show a short redacted reason after persistence', async () => {
  for (const change of ['boot', 'restart', 'switch']) {
    const f = fixture({ state: change === 'boot' ? State.ERROR : State.RUNNING,
      mode: change === 'switch' ? Mode.STANDARD : Mode.CHAINED });
    const fail = async () => {
      f.live.state = State.ERROR;
      f.live.lastError = '端口被占用 https://example.invalid/?token=private-value\ninternal details';
      return false;
    };
    if (change === 'switch') f.manager.setMode = fail;
    f.manager.restartIfRunning = fail;
    f.manager.enableForStartup = fail;
    await f.save();
    assert.match(f.messages[0], /^链式配置已保存.*端口被占用/);
    assert.doesNotMatch(f.messages[0], /private-value|internal details/);
    assert.equal(f.messages[0], f.c.chainError);
    assert.equal(f.c.proxyRequired, true);
  }
  assert.ok(helpers.formatChainApplyFailure('x'.repeat(500)).length < 100);
  const mismatch = fixture({ state: State.RUNNING, mode: Mode.STANDARD });
  mismatch.manager.setMode = async () => { mismatch.live.lastError = '切换被拒绝'; };
  await mismatch.save();
  assert.match(mismatch.messages[0], /切换被拒绝/);
  const disk = fixture();
  disk.c.settings.saveChainAdvanced = async () => { throw Error('写入失败'); };
  await disk.save();
  assert.match(disk.messages[0], /^保存失败.*写入失败/);
  assert.deepEqual(disk.calls, []);
});

test('preset chip keys stay tied to preset identity while selection remains reactive', () => {
  const prefs = section(smart, '  preferenceCard() {', '\n  build() {');
  assert.match(prefs, /ForEach\(PREF_PRESETS,[\s\S]*?this\.prefChip\(preset\.label, preset\.order\)[\s\S]*?\}, \(preset: PrefPreset\) => preset\.label\)/);
  assert.doesNotMatch(prefs, /draftRev|isPrefSelected\(preset\.order\).*\+|_1|_0/);
  const chip = section(smart, '  prefChip(', '  preferenceCard() {');
  assert.match(chip, /this\.isPrefSelected\(order\)/);
});

test('the compact runner starts from a detached normalized draft and stops without re-emitting it', () => {
  const runner = section(smart, '  runnerCard() {', '  prefChip(');
  const header = section(runner, '      Row(', '\n      }\n');
  assert.match(header, /Text\('智能筛选'\)\s*\.fontSize\(TITLE_SECTION\)\s*\.fontWeight\(WEIGHT_SEMI\)[^]*?\.layoutWeight\(1\)/);
  const button = header.slice(header.indexOf('Button('));
  assert.match(button, /^Button\(this\.screeningActive \? '停止筛选' : '开始筛选', \{ type: ButtonType.Normal \}\)/);
  for (const attr of ['fontSize(BUTTON_PRIMARY)', 'fontWeight(WEIGHT_MEDIUM)', 'height(BUTTON_PRIMARY_HEIGHT)',
    'borderRadius(BUTTON_PRIMARY_RADIUS)', 'padding(PRIMARY_INSETS)', 'ProxyUiColors.danger(this.darkMode)',
    'ProxyUiColors.chipSelected(this.darkMode)', 'readableForegroundOn(', 'onClick(() => this.toggleScreening())']) {
    assert.ok(button.includes(attr), attr);
  }
  assert.doesNotMatch(button, /\.width\('100%'\)|\.layoutWeight/);
  assert.doesNotMatch(runner, /一键智能筛选|PrimaryButton\(/);
  assert.match(runner, /Progress\([\s\S]*?Top 3[^]*?this\.onApplyScreenedNode\(node\.name\)[^]*?应用筛选结果[^]*?this\.onApplyResult\(\)/);
  const poolCard = ui('advanced/PoolTargetCard');
  assert.doesNotMatch(runner, /后台自动补池/);
  assert.match(poolCard, /后台自动补池[\s\S]*?pending: this\.saving[\s\S]*?this\.onToggleAutoSilentScreen\(on\)/);
  assert.match(smart, /if \(this\.preferencesExpanded\)[\s\S]*?过滤无效节点[\s\S]*?仅原生[\s\S]*?多次验证[\s\S]*?保存偏好/);
  assert.match(smart, /this\.disposed \|\| epoch !== this\.lifecycleEpoch[\s\S]*?this\.preferencesExpanded = !this\.preferencesExpanded/);
  const { Panel } = compile(`${section(smart, 'function cloneStringArray', '@Component')}
    export class Panel {
      ${methods(smart, 'toggleScreening', 'emitDraft', 'normalizedDraft', 'commitDraft')}
    }`, pure('proxy/core/AutoSelectScorePolicy'));
  const events = [];
  const panel = Object.assign(new Panel(), {
    draftConfig: { allowedProtocols: [], blockedRegions: [], preferredRegions: ['US'],
      weights: {}, ispFilter: 'any', dedupeMode: 'host_port' },
    autoSilentScreenOn: true, draftRev: 0,
    onConfigChange(draft) { events.push('draft'); draft.preferredRegions.length = 0; },
    onStartScreening(draft) { events.push('start'); assert.deepEqual(draft.preferredRegions, ['US']);
      assert.equal(draft.ispFilter, ''); assert.equal(draft.dedupeMode, 'server_port'); assert.ok(draft.autoSilentScreen); },
    onCancelScreening() { events.push('stop'); }
  });
  panel.toggleScreening();
  panel.screeningActive = true;
  panel.toggleScreening();
  panel.disposed = true;
  panel.toggleScreening();
  assert.deepEqual(events, ['draft', 'start', 'stop']);
});

const theme = compile(ui('theme/DesignTokens'), {
  require: name => name.endsWith('FrameRateTokens') ? pure('core/performance/FrameRateTokens') : contracts,
  Curve: { EaseOut: 'ease-out' },
  TransitionEffect: {
    opacity: opacity => ({ opacity }),
    translate: ({ y }) => ({ y, combine(other) { return Object.assign(this, other); },
      animation(options) { return { y, opacity: this.opacity, ...options }; } })
  }
});

test('a fresh 120 Hz slide, layout and 180 degree indicator share one timing policy', () => {
  const effect = theme.dropdownExpandTransition();
  assert.notEqual(effect, theme.dropdownExpandTransition());
  assert.equal(effect.y, -theme.DROPDOWN_SLIDE_Y_VP);
  assert.ok(effect.y < 0);
  assert.equal(effect.opacity, 0);
  assert.equal(effect.duration, theme.DROPDOWN_ANIM_MS);
  assert.deepEqual(effect.expectedFrameRateRange, { min: 60, max: 120, expected: 120 });
  assert.equal(effect.curve, theme.dropdownCurve());
  assert.deepEqual([false, true, false].map(theme.dropdownChevronAngle), [0, 180, 0]);
  assert.match(ui('proxy/ProxyUiWidgets'), /sys\.symbol\.chevron_down[^]*?\.rotate\(\{ angle: dropdownChevronAngle\(this\.open\) \}\)\s*\.animation\(dropdownAnimation\(\)\)/);
});

// fa88a35 renders the score-weight disclosure on the tap frame: the toggle is
// a direct state write with no queued animation callback or lifecycle epoch.
const SYNCHRONOUS_DISCLOSURES = new Set(['advanced/AutoSelectScoreCard']);

test('every disclosure is wired to its own state and every inline reveal is clipped', () => {
  const surfaces = {
    'proxy/ProxyTabView': [['scheduleExpanded'], 1],
    'proxy/NetworkAutomationCard': [['expanded'], 2],
    'proxy/NodeExplorerView': [['expanded', 'showTimedOut'], 2],
    'advanced/ChainedProxyCard': [['landingExpanded', 'advancedExpanded'], 5],
    'advanced/SmartFilterPanel': [['preferencesExpanded'], 4],
    'advanced/AutoSelectScoreCard': [['expanded'], 1],
    'advanced/PoolTargetCard': [['expanded'], 1],
    'accounts/AccountTabView': [[], 2],
    'hub/CapsuleBackupPanel': [['diagExpanded'], 2],
    'proxy/SubscriptionSheet': [[], 0],
    'accounts/FingerprintDetailSheet': [['advancedExpanded'], 2],
    'hub/ControlHubSheet': [['updateDrawerOpen'], 1]
  };
  for (const [name, [keys, reveals]] of Object.entries(surfaces)) {
    const src = ui(name);
    assert.doesNotMatch(src, /[▴▾]|\.bypassVsyncCondition\s*\(/, name);
    if (SYNCHRONOUS_DISCLOSURES.has(name)) {
      // No deferred animation frame exists, so nothing can write after disposal.
      assert.doesNotMatch(src, /animateAt120Hz|animateDropdown|animateGuarded|animateState/, name);
    } else {
      assert.match(src, /aboutToDisappear\(\): void \{[^]*?this\.disposed = true;[^]*?this\.lifecycleEpoch/, name);
    }
    for (const key of keys) {
      assert.match(src, new RegExp(`DropdownIndicator\\(\\{\\s*open: this\\.${key}\\b`), name);
      assert.ok(src.includes(`if (this.${key}`), `${name} ${key}`);
    }
    // A reveal is either clipped with the shared dropdown transition, or (since
    // b69870b) painted opaque and clipped with no crossfade transition at all.
    const clipped = src.match(/\.clip\(true\)\s*\.transition\(dropdownExpandTransition\(\)\)/g) || [];
    const opaque = src.match(/\.backgroundColor\(ProxyUiColors\.card\(this\.darkMode\)\)\s*\.clip\(true\)(?!\s*\.transition)\s*\}/g) || [];
    assert.ok(clipped.length + opaque.length >= reveals, name);
  }
  const proxy = ui('proxy/ProxyTabView');
  assert.match(proxy, /import \{ SELECTION_BUSY_ERROR \} from '\.\.\/\.\.\/proxy\/core\/ProxyManager'/);
  assert.match(proxy, /busy && snapshot\.lastError === SELECTION_BUSY_ERROR/);
  assert.doesNotMatch(proxy, /正在测速或切换中，请稍候再试|本地诊断日志/);
  assert.match(ui('hub/CapsuleBackupPanel'), /Text\('通用设置'\)[^]*?this\.additionalSettings\(\)[^]*?this\.diagnosticsCard\(\)/);
  assert.match(ui('accounts/AccountTabView'), /additionalSettings: .*this\.cloudPushPanel\(\)/);
});

test('hub actions remain connected across tabs, standalone sheets, settings and updates', () => {
  const actions = {
    'proxy/ProxyTabView': 'onToggleProxy onSmartSelect onBatchTest onManageSubscriptions onRefreshSubscription onAutoScheduleChange',
    'proxy/NetworkAutomationCard': 'onMasterToggle onManualOverrideToggle onBaseActionChange onRunOnceNow onToggleSsidRule onSaveSsidRule onDeleteSsidRule',
    'proxy/NodeExplorerView': 'onPingNode onSelectNode onRequestAutoScreen expandVisibleRows expandTimedOutRows',
    'proxy/SubscriptionSheet': 'onAddSubscription onActivateSubscription onDeleteSubscription onRefreshSubscription onToggleSubscriptionEnabled',
    'advanced/AdvancedProxyTabView': 'onChainConfigChange onChainSave onChainToggle onStartScreening onCancelScreening onApplyResult onApplyScreenedNode onFilterSave onToggleAutoSilentScreen onAutoSelectWeightsSave onPoolTargetSave onRunAttributionProbe',
    'advanced/ChainedProxyCard': 'onChainToggle runQuickImport onConfigChange onSave onRunAttributionProbe',
    'advanced/AutoSelectScoreCard': 'onSave latencyPreferredAutoSelectScoreWeights defaultAutoSelectScoreWeights',
    'advanced/PoolTargetCard': 'onSave normalizePoolTargetCount onToggleAutoSilentScreen',
    'accounts/AccountTabView': 'onSwitchProfile onCreateProfile onRenameProfile onDeleteProfile onClearSession onOpenIncognito onEditFingerprint onRegenerateFingerprint onOpenSelfTest',
    'accounts/FingerprintDetailSheet': 'onRandomize onOpenSelfTest onSave',
    'accounts/CloudPushPanel': 'warmCloudNotifyDevice refreshCloudPushStatus createCloudNotifyPairing copyPrompt connectMuse',
    'hub/CapsuleBackupPanel': 'exportCapsule openCapsule decryptCapsuleSnapshot scheduleCapsuleRestore refreshDiagnostics copyDiagnostics clearDiagnostics onBack',
    'hub/ControlHubSheet': 'onCheckAppUpdate onDismissAppUpdate onOpenUpdateUrl onNavCommand onToggleProxy onClose',
    'shell/EdgeControlPill': 'onOpenHub onPositionCommitted'
  };
  for (const [name, list] of Object.entries(actions)) {
    const src = ui(name).replace(/\/\*[^]*?\*\/|^\s*\/\/.*$/gm, '');
    for (const action of list.split(' ')) {
      const target = action.startsWith('on') ? 'this.' + action : action;
      assert.ok(src.includes(target + '('), `${name} lost ${action}`);
    }
  }
});

test('queued UI callbacks cannot write after disposal or remount', () => {
  for (const name of SYNCHRONOUS_DISCLOSURES) {
    assert.match(ui(name), /\.onClick\(\(\) => \{ this\.(\w+) = !this\.\1; \}\)/, name + ' toggles synchronously');
  }
  for (const name of ['proxy/ProxyTabView', 'proxy/NodeExplorerView', 'advanced/PoolTargetCard',
    'hub/ControlHubSheet', 'proxy/NetworkAutomationCard',
    'accounts/FingerprintDetailSheet', 'accounts/AccountTabView', 'advanced/ChainedProxyCard']) {
    const source = ui(name);
    const method = source.includes('private animateDropdown(') ? 'animateDropdown' :
      source.includes('private animateGuarded(') ? 'animateGuarded' : 'animateState';
    const frames = [];
    const { Card } = compile(`export class Card {
      lifecycleEpoch = 1; animationEpoch = 0; disposed = false; getUIContext() { return {}; }
      ${methods(source, method)}
    }`, { ...theme, animateAt120Hz(context, duration, curve, action) {
      assert.equal(duration, theme.DROPDOWN_ANIM_MS);
      assert.equal(curve, theme.dropdownCurve());
      frames.push(action);
    } });
    const card = new Card();
    let count = 0;
    const update = () => count++;
    const toggle = () => method === 'animateDropdown' ? card[method](update) : card[method](theme.DROPDOWN_ANIM_MS, update);
    toggle();
    card.disposed = true;
    toggle();
    assert.equal(frames.length, 1, name);
    card.lifecycleEpoch++;
    card.disposed = false;
    frames.shift()();
    assert.equal(count, 0, name);
    toggle();
    frames.shift()();
    assert.equal(count, 1, name);
  }
});
