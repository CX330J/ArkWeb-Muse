'use strict';

// Run the actual projection, tab builders and lifecycle callbacks without a device.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');
const ts = require(process.argv[2] || path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));
const read = file => fs.readFileSync(path.join(__dirname, '../entry/src/main/ets', file + '.ets'), 'utf8');
const app = read('app/AppCoordinator');
const panels = read('app/ShellPanels');
const hub = read('ui/hub/ControlHubSheet');
const card = read('ui/advanced/ChainedProxyCard');
const web = read('web/MuseWebHost');

function blocks(source, ...names) {
  return names.map(name => {
    const match = source.match(new RegExp(`^([ \\t]*)(?:export )?(?:private |function )?${name}\\([^]*?^\\1}`, 'm'));
    assert.ok(match, `missing ${name}`);
    return match[0].replace(/^export /, '');
  }).join('\n');
}

function compile(source, globals = {}) {
  const { outputText, diagnostics } = ts.transpileModule(source, {
    reportDiagnostics: true, compilerOptions: { target: ts.ScriptTarget.ES2021 }
  });
  assert.deepEqual(diagnostics.map(d => d.messageText), []);
  return new Function(...Object.keys(globals), outputText + '\nreturn Harness;')(...Object.values(globals));
}

const Coordinator = compile(`
  ${blocks(app, 'buildDefaultProxySnapshot', 'stabilizeTraffic', 'stabilizeAttribution',
    'copyProxySnapshot', 'shouldPollLiveTraffic')}
  class Harness {
    proxySnapshot = buildDefaultProxySnapshot();
    subs = null;
    listeners = [];
    disposed = false;
    ${blocks(app, 'withActiveSubscription', 'subscribe', 'refreshTrafficTick', 'buildSnapshot', 'publish')}
  }`, {
  ProxyRuntimeState: { IDLE: 0, RUNNING: 1 }, ProxyMode: { DIRECT: 0 },
  HopAttributionStatus: { UNKNOWN: 0 }, DEFAULT_MIXED_PORT: 7890, DEFAULT_CONTROLLER_PORT: 9090
});

test('P1-5: equal projections reuse identity, every changed field is detached from the manager', () => {
  const c = new Coordinator();
  const base = c.proxySnapshot;
  const minimal = structuredClone(base);
  for (const key of ['verifiedExitReady', 'gateReason', 'networkTransitionPending',
    'approvedDirectNetworkId', 'pipelinedSwitchTick']) delete minimal[key];
  assert.equal(c.withActiveSubscription(minimal), base);

  const contracts = read('contracts/ProxyContracts');
  for (const [type, group] of [['ProxySnapshot', ''], ['ProxyTraffic', 'traffic'],
    ['HopAttributionResult', 'attribution']]) {
    const body = contracts.split(`export interface ${type} {`)[1].split('\n}')[0];
    const keys = [...body.matchAll(/^\s*(\w+)\??:/gm)].map(m => m[1]);
    const record = group ? base[group] : base;
    assert.deepEqual(Object.keys(record).sort(), keys.sort(), type);
    for (const key of keys) {
      const old = record[key];
      if (typeof old === 'object') continue;
      const input = structuredClone(base);
      const target = group ? input[group] : input;
      target[key] = typeof old === 'boolean' ? !old : old + 1;
      const next = c.withActiveSubscription(input);
      assert.notEqual(next, base, key);
      assert.deepEqual(next, input);
      for (const child of ['traffic', 'attribution']) {
        assert.equal(next[child] === base[child], child !== group, `${type}.${key} / ${child}`);
      }
      c.proxySnapshot = next;
      assert.equal(c.withActiveSubscription(structuredClone(input)), next, key);
      target[key] = old;
      assert.notEqual((group ? next[group] : next)[key], old, `aliased ${key}`);
      assert.deepEqual(c.withActiveSubscription(input), base, `missed in-place change to ${key}`);
      c.proxySnapshot = base;
    }
  }
  c.subs = { getActiveId: () => 'selected' };
  c.proxySnapshot = c.withActiveSubscription(minimal);
  assert.equal(c.proxySnapshot.activeSubscriptionId, 'selected');
  assert.equal(minimal.activeSubscriptionId, '');
  minimal.activeSubscriptionId = 'stale';
  assert.equal(c.withActiveSubscription(minimal), c.proxySnapshot);
});

const HubTab = compile(hub.match(/enum HubTab \{[^}]+}/)[0] + '\nconst Harness = HubTab;');
const slots = ['accountsTabBuilder', 'proxyTabBuilder', 'advancedTabBuilder'];
const modal = panels.split('export struct ControlHubModalHost {')[1].split('\n}')[0];

test('P1-5: only the header and the selected slot follow traffic and ordinary publishes', async () => {
  const watch = modal.match(/@Link\s+@Watch\('(\w+)'\)\s+currentTab: HubTab/);
  assert.ok(watch, 'observe selection changes from both page and sheet');
  const inputs = [];
  let sheet;
  const Host = compile(`class Harness {
    ${modal.slice(modal.indexOf('@State private ui:')).replace(/@State |@Builder/g, '')}
  }`, {
    HubTab, buildDefaultAppUiSnapshot: () => ({}), ControlHubSheet: props => { sheet = props; },
    AccountTabHost: props => { inputs[0] = props.ui; },
    ProxyTabHost: props => { inputs[1] = props.ui; },
    AdvancedTabHost: props => { inputs[2] = props.ui; }
  });
  const c = new Coordinator();
  const traffic = { ...c.proxySnapshot.traffic };
  Object.assign(c, {
    hubVisible: true, isAppForeground: () => true, trafficRefreshTimerId: -1, trafficRefreshGeneration: 0,
    proxyManager: { refreshTraffic: async () => traffic, manualProbeResumeText: () => '' }, syncTrafficRefresh() {},
    chainConfig: { enabled: false }, activeProfile: { id: 'a' }, updateState: {}
  });
  c.proxySnapshot = c.withActiveSubscription({ ...c.proxySnapshot, state: 1 });
  c.publish();
  const view = new Host();
  view.coordinator = c;
  view.currentTab = HubTab.PROXY;
  view.aboutToAppear();
  function checkInputs() {
    const before = inputs.slice();
    view.build();
    assert.equal(sheet.proxySnapshot, c.proxySnapshot);
    assert.equal(sheet.activeProfile, c.activeProfile);
    assert.equal(sheet.updateState, c.updateState);
    assert.equal(sheet.chainConfigured, c.chainConfig.enabled);
    assert.equal(sheet.currentTab, view.currentTab);
    slots.forEach((slot, index) => {
      sheet[slot]();
      if (index === view.currentTab) assert.equal(inputs[index], c.snapshot, slot);
      else if (before.length) assert.equal(inputs[index], before[index], `hidden ${slot}`);
    });
  }
  checkInputs();
  for (const tab of [HubTab.ADVANCED, HubTab.ACCOUNTS, HubTab.PROXY, HubTab.ADVANCED, HubTab.ACCOUNTS]) {
    view.currentTab = tab;
    view[watch[1]]();
    checkInputs(); // No intervening publish.
    for (const key of Object.keys(traffic)) {
      const last = c.proxySnapshot;
      traffic[key]++;
      c.refreshTrafficTick();
      await new Promise(setImmediate);
      checkInputs();
      assert.deepEqual(inputs[tab].proxySnapshot.traffic, traffic);
      assert.notEqual(last.traffic[key], traffic[key]);
      assert.equal(c.proxySnapshot.attribution, last.attribution);
    }
    const last = c.snapshot;
    c.refreshTrafficTick();
    await new Promise(setImmediate);
    assert.equal(c.snapshot, last, 'unchanged counters must not publish');
    c.activeProfile = { id: String(tab) };
    c.chainConfig = { enabled: !c.chainConfig.enabled };
    c.updateState = { checking: true };
    c.publish();
    assert.equal(c.snapshot.proxySnapshot, last.proxySnapshot);
    checkInputs();
  }
  view.aboutToDisappear();
  assert.equal(c.listeners.length, 0);
  assert.match(panels, /ProxyTabView\(\{\s*snapshot: this\.ui\.proxySnapshot/);
});

test('P1-5: mount only on first visit, keep hidden bodies mounted and out of hit testing', () => {
  const timers = [];
  const idleCallbacks = [];
  const Sheet = compile(`class Harness {
    ${hub.match(/@State private visited\w+: boolean = \w+;/g).join('\n').replaceAll('@State ', '')}
    lifecycleEpoch = 0;
    disposed = false;
    initialTabMountPending = false;
    tabMountTimer = -1;
    lastMountedTab = HubTab.ACCOUNTS;
    segmentTrackInnerWidthVp = 0;
    getUIContext() { return { postFrameCallback: callbacks => idleCallbacks.push(callbacks.onIdle) }; }
    ${blocks(hub, 'aboutToAppear', 'aboutToDisappear', 'onCurrentTabChanged', 'isTabVisited', 'isTabBodyVisible', 'markTabVisited')}
  }`, { HubTab, idleCallbacks,
    setTimeout: (callback, delay) => { assert.equal(delay, 0); timers.push(callback); return timers.length; },
    clearTimeout: () => {}
  });
  const body = blocks(hub, 'activeTabBody');
  for (const [index, name] of ['Accounts', 'Proxy', 'Advanced'].entries()) {
    assert.match(modal, new RegExp(`@State private ${name.toLowerCase()}Ui: AppUiSnapshot`));
    const tab = `this.currentTab === HubTab.${name.toUpperCase()}`;
    const slot = body.split(`if (this.visited${name}) {`)[1].split('\n      }')[0].replace(/\s+/g, ' ');
    assert.ok(slot.includes(`this.${slots[index]}()`));
    assert.ok(slot.includes(`.visibility(this.isTabBodyVisible(HubTab.${name.toUpperCase()})`));
    assert.ok(slot.includes(`.hitTestBehavior(${tab} ? HitTestMode.Default : HitTestMode.None)`));
    const sheet = new Sheet();
    sheet.currentTab = index;
    sheet.aboutToAppear();
    const visited = new Set([index]);
    assert.equal(sheet.isTabVisited(index), false, 'initial tab waits until the first frame is idle');
    idleCallbacks.shift()();
    assert.equal(sheet.isTabVisited(index), true, 'initial tab mounts after yielding the first frame');
    for (const next of [index, 2, 0, 1, index]) {
      const changed = next !== sheet.currentTab;
      const previousMounted = sheet.lastMountedTab;
      sheet.currentTab = next;
      if (changed) {
        sheet.onCurrentTabChanged();
        if (!visited.has(next)) {
          assert.equal(timers.length, 1, 'first visit is queued outside the thumb update');
          assert.equal(sheet.isTabBodyVisible(previousMounted), true,
            'previous mounted body remains visible until the new body is ready');
          assert.equal(sheet.isTabVisited(next), false);
          timers.shift()();
        } else {
          assert.equal(timers.length, 0, 'visited tabs switch without a mount delay');
        }
      }
      visited.add(next);
      assert.deepEqual([sheet.visitedAccounts, sheet.visitedProxy, sheet.visitedAdvanced],
        [0, 1, 2].map(i => visited.has(i)));
    }
  }
  const disposedSheet = new Sheet();
  disposedSheet.currentTab = HubTab.PROXY;
  disposedSheet.aboutToAppear();
  const pendingInitialMount = idleCallbacks.shift();
  disposedSheet.aboutToDisappear();
  pendingInitialMount();
  assert.equal(disposedSheet.isTabVisited(HubTab.PROXY), false,
    'closing before the first idle frame cancels the initial tab mount');
});

test('P2-6: both drawer callbacks reject disposed and remounted frames and still toggle live', () => {
  const end = card.indexOf('.accessibilityText(this.advancedExpanded');
  const click = card.slice(card.lastIndexOf('.onClick(', end) + '.onClick('.length, end).trim().slice(0, -1);
  const frames = [];
  const Card = compile(`class Harness {
    lifecycleEpoch = 0; chainEnabled = false; advancedExpanded = false; probingTimer = -1;
    syncFromConfig() {} getUIContext() { return {}; }
    ${blocks(card, 'aboutToAppear', 'aboutToDisappear', 'clearProbingTimer', 'animateGuarded', 'toggleLandingEditor')}
    toggleAdvanced = ${click};
  }`, {
    DROPDOWN_ANIM_MS: 180, dropdownCurve: () => 'bezier',
    animateAt120Hz(context, duration, curve, action) { frames.push(action); }
  });
  assert.match(card, /\.onClick\(\(\) => this\.toggleLandingEditor\(\)\)/);
  const view = new Card();
  view.aboutToAppear();
  function queueBoth() {
    view.toggleLandingEditor();
    view.toggleAdvanced();
  }
  function flush(expected) {
    assert.equal(frames.length, 2);
    frames.splice(0).forEach(frame => frame());
    assert.equal(view.landingExpanded, expected);
    assert.equal(view.advancedExpanded, expected);
  }
  queueBoth();
  view.aboutToDisappear();
  queueBoth();
  flush(false);
  view.aboutToAppear();
  queueBoth();
  view.aboutToDisappear();
  view.aboutToAppear();
  flush(false);
  queueBoth();
  flush(true);
  queueBoth();
  flush(false);
});

test('P2-7: disposal prevents snapshot construction and any access to a late web request', () => {
  const c = new Coordinator();
  c.proxyManager = { manualProbeResumeText: () => '' };
  c.publish();
  const last = c.snapshot;
  let calls = 0;
  c.subscribe(() => calls++);
  c.disposed = true;
  c.buildSnapshot = () => assert.fail('built after disposal');
  c.publish();
  assert.equal(c.snapshot, last);
  assert.equal(calls, 1);

  const Host = compile(`class Harness { ${blocks(web, 'handleMainFrameError')} }`, {
    WebEgressGate: { generation: () => 1, isOpen: () => true }, appLogger: { info() {} }, TAG: 'test',
    $rawfile: file => file, ERROR_PAGE_RAWFILE: 'error.html', StartupOverlayEvent: { ERROR_PAGE: 1 }
  });
  const view = new Host();
  const events = [];
  Object.assign(view, {
    proxyGateReady: true, canTouchController: () => true,
    navigation: { acceptsError: () => true, revision: () => 1, failDocument() {} },
    resetInitialRetryState() {},
    dismissContinuityRecovery() { events.push('recovery-dismissed'); },
    controller: { loadUrl: url => events.push(url) }, retireStartupOverlay() {},
    publishState: (error, description) => events.push([error, description])
  });
  let reads = 0;
  const request = { isMainFrame() { reads++; return true; }, getRequestUrl: () => 'https://example.test' };
  view.disposed = true;
  assert.equal(view.handleMainFrameError(request, 'late', 500), false);
  assert.equal(reads, 0);
  assert.deepEqual(events, []);
  view.disposed = false;
  assert.equal(view.handleMainFrameError({ isMainFrame: () => false }, 'subframe', 500), false);
  assert.equal(view.handleMainFrameError(request, 'live', 500), true);
  assert.equal(reads, 1);
  assert.deepEqual(events, ['recovery-dismissed', 'error.html', [true, 'live']]);
});
