// Focused regression for Wave 4: bounded sticky bookkeeping, pruning across
// subscription refreshes, failover cooldown / fixed-mode edges, fast-failover
// policy invariants and SubscriptionUpdater single-flight cleanup.
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

require.extensions['.ets'] = (m, f) => {
  m._compile(ts.transpileModule(fs.readFileSync(f, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, f);
};

const root = path.resolve(__dirname, '../entry/src/main/ets');
const {
  StickyHealthController,
  PoolTier,
  DEFAULT_MOBILE_STICKY_POLICY,
  STICKY_MAX_NODE_RECORDS,
  STICKY_MAX_HOST_RECORDS
} = require(path.join(root, 'proxy/chain/StickyHealthController.ets'));
const fastFailover = require(path.join(root, 'proxy/chain/FastFailoverPolicy.ets'));

let count = 0;
async function test(name, body) {
  await body();
  count++;
  console.log('PASS ' + name);
}

function meta(name, host, tier = PoolTier.NEAR) {
  return { name, frontName: name, frontHost: host, provider: name.split('-')[0], tier };
}
function makeCtrl(policy, start = 1000) {
  const clock = { now: start };
  const ctrl = new StickyHealthController(() => clock.now, policy);
  return { ctrl, clock };
}
function policyWith(overrides) {
  return Object.assign({}, DEFAULT_MOBILE_STICKY_POLICY, overrides);
}

(async () => {
  await test('topology refresh prunes stale node and host records and ignores late probes', () => {
    const { ctrl } = makeCtrl();
    ctrl.setTopology([meta('A', 'hostA'), meta('B', 'hostB')], []);
    ctrl.observeActive('A', PoolTier.NEAR);
    ctrl.recordProbe('A', -1);
    ctrl.recordProbe('B', 100);
    ctrl.applySwitch('B', PoolTier.NEAR, true);
    assert.equal(ctrl.history.has('A'), true);
    assert.equal(ctrl.nodeState.has('A'), true);
    assert.equal(ctrl.backoffUntil.has('A'), true);
    assert.equal(ctrl.abandoned.has('A'), true);
    assert.equal(ctrl.quarantine.has('A'), true);
    assert.equal(ctrl.hostState.has('hostA'), true);

    ctrl.setTopology([meta('C', 'hostC')], []);
    for (const map of ['history', 'nodeState', 'abandoned', 'quarantine', 'backoffUntil']) {
      assert.equal(ctrl[map].has('A'), false, map + ' kept stale node A');
      assert.equal(ctrl[map].has('B'), false, map + ' kept stale node B');
    }
    assert.equal(ctrl.hostState.has('hostA'), false, 'hostState kept stale hostA');
    assert.equal(ctrl.hostState.has('hostB'), false, 'hostState kept stale hostB');
    assert.equal(ctrl.getActiveNode(), '');

    const revision = ctrl.getDelayRevision();
    ctrl.recordProbe('A', 50);
    ctrl.recordProbe('B', -1);
    assert.equal(ctrl.getDelayRevision(), revision, 'late probe must not bump delay revision');
    assert.equal(ctrl.history.has('A'), false, 'late probe resurrected removed node A');
    assert.equal(ctrl.nodeState.has('B'), false, 'late probe resurrected removed node B');
    assert.equal(ctrl.computeStats('A'), null);
  });

  await test('repeated subscription refreshes keep history/host maps bounded to live topology', () => {
    const { ctrl } = makeCtrl();
    for (let i = 0; i < 80; i++) {
      ctrl.setTopology([meta('Node-' + i, 'Host-' + i)], []);
      ctrl.recordProbe('Node-' + i, 100);
      assert.equal(ctrl.history.size, 1);
      assert.equal(ctrl.nodeState.size, 1);
      assert.equal(ctrl.hostState.size, 1);
    }
    assert.equal(ctrl.hostState.has('Host-79'), true);
    assert.equal(ctrl.hostState.has('Host-0'), false);
  });

  await test('hard caps bound flooded node and host records deterministically', () => {
    const { ctrl } = makeCtrl();
    const total = STICKY_MAX_NODE_RECORDS + 64;
    const near = [];
    for (let i = 0; i < total; i++) {
      near.push(meta('flood-' + i, 'flood-host-' + i));
    }
    ctrl.setTopology(near, []);
    for (let i = 0; i < total; i++) {
      ctrl.recordProbe('flood-' + i, -1);
    }
    assert.equal(ctrl.history.size, STICKY_MAX_NODE_RECORDS);
    assert.equal(ctrl.nodeState.size, STICKY_MAX_NODE_RECORDS);
    assert.equal(ctrl.backoffUntil.size, STICKY_MAX_NODE_RECORDS);
    assert.equal(ctrl.hostState.size, STICKY_MAX_HOST_RECORDS);
    // A further write must not grow any map past its cap.
    ctrl.recordProbe('flood-extra', -1);
    assert.ok(ctrl.history.size <= STICKY_MAX_NODE_RECORDS);
    assert.ok(ctrl.nodeState.size <= STICKY_MAX_NODE_RECORDS);
    assert.ok(ctrl.backoffUntil.size <= STICKY_MAX_NODE_RECORDS);
    assert.ok(ctrl.hostState.size <= STICKY_MAX_HOST_RECORDS);
  });

  await test('imported state is capped and expired timers are pruned on write/export', () => {
    const { ctrl, clock } = makeCtrl(undefined, 100000);
    const nodeTotal = STICKY_MAX_NODE_RECORDS + 50;
    const hostTotal = STICKY_MAX_HOST_RECORDS + 50;
    const blob = {
      version: 1,
      savedAt: clock.now,
      lastSwitchAt: clock.now,
      nodeState: [],
      hostState: [],
      abandoned: [],
      quarantine: []
    };
    for (let i = 0; i < nodeTotal; i++) {
      blob.nodeState.push({ name: 'imp-' + i, ewmaFail: 0.5, failStreak: 2, lastFailureAt: clock.now });
      blob.abandoned.push({ name: 'ab-' + i, at: clock.now });
      blob.quarantine.push({ name: 'qu-' + i, at: clock.now });
    }
    for (let i = 0; i < hostTotal; i++) {
      blob.hostState.push({
        host: 'imph-' + i, ewmaFail: 0.5, failStreak: 2,
        lastFailureAt: clock.now, lastProbeAt: clock.now, lastOkAt: 0
      });
    }
    ctrl.importStateJson(JSON.stringify(blob));
    assert.equal(ctrl.nodeState.size, STICKY_MAX_NODE_RECORDS);
    assert.equal(ctrl.hostState.size, STICKY_MAX_HOST_RECORDS);
    assert.equal(ctrl.abandoned.size, STICKY_MAX_NODE_RECORDS);
    assert.equal(ctrl.quarantine.size, STICKY_MAX_NODE_RECORDS);

    const fresh = makeCtrl(undefined, 5000);
    fresh.ctrl.setTopology([meta('X', 'hostX'), meta('Y', 'hostY')], []);
    fresh.ctrl.observeActive('X', PoolTier.NEAR);
    fresh.ctrl.recordProbe('X', -1);
    fresh.ctrl.applySwitch('Y', PoolTier.NEAR, true);
    assert.equal(fresh.ctrl.backoffUntil.has('X'), true);
    assert.equal(fresh.ctrl.abandoned.has('X'), true);
    assert.equal(fresh.ctrl.quarantine.has('X'), true);
    fresh.clock.now = 5000 + 3601;
    fresh.ctrl.recordProbe('Y', 100);
    assert.equal(fresh.ctrl.backoffUntil.has('X'), false);
    assert.equal(fresh.ctrl.abandoned.has('X'), false);
    assert.equal(fresh.ctrl.quarantine.has('X'), false);
    const exported = JSON.parse(fresh.ctrl.exportStateJson());
    assert.equal(exported.abandoned.length, 0);
    assert.equal(exported.quarantine.length, 0);
  });

  await test('emergency failover honors cooldown and fixed mode suppresses it', async () => {
    const { ctrl, clock } = makeCtrl(undefined, 1000);
    ctrl.setTopology([meta('A', 'hostA'), meta('B', 'hostB')], []);
    ctrl.observeActive('A', PoolTier.NEAR);
    const probeFn = async (name) => (name === 'A' ? -1 : 50);
    let switchCalls = 0;
    let switchedTo = '';
    const switchFn = async (name) => { switchCalls++; switchedTo = name; return true; };

    const d1 = await ctrl.tickActiveHealth(probeFn, switchFn);
    const d2 = await ctrl.tickActiveHealth(probeFn, switchFn);
    assert.equal(d1.action, 'active-failing');
    assert.equal(d2.action, 'active-failing');
    assert.equal(d2.failRounds, 2);
    assert.equal(switchCalls, 0);

    clock.now = 1029;
    const deferred = await ctrl.tickActiveHealth(probeFn, switchFn);
    assert.equal(deferred.action, 'failover-deferred');
    assert.equal(deferred.failRounds, 3);
    assert.equal(switchCalls, 0);
    assert.ok(deferred.detail.includes('emergency gap remaining=1s'));

    clock.now = 1030;
    const switched = await ctrl.tickActiveHealth(probeFn, switchFn);
    assert.equal(switched.action, 'failover-switched');
    assert.equal(switched.switched, true);
    assert.equal(switched.switchedTo, 'B');
    assert.equal(switched.isEmergencyFailover, true);
    assert.equal(switchCalls, 1);
    assert.equal(switchedTo, 'B');

    const fixed = makeCtrl(undefined, 2000);
    fixed.ctrl.setTopology([meta('A', 'hostA'), meta('B', 'hostB')], []);
    fixed.ctrl.observeActive('A', PoolTier.NEAR);
    fixed.ctrl.applyAutoSchedule(60, 180, false);
    let fixedSwitchCalls = 0;
    const fixedSwitch = async () => { fixedSwitchCalls++; return true; };
    for (let round = 0; round < 5; round++) {
      fixed.clock.now = 2100 + round * 60;
      const decision = await fixed.ctrl.tickActiveHealth(probeFn, fixedSwitch);
      assert.equal(decision.switched, false);
      assert.equal(decision.action, 'active-failing');
    }
    assert.equal(fixedSwitchCalls, 0);
    assert.equal(fixed.ctrl.getActiveNode(), 'A');
  });

  await test('dramatic upgrade respects configured cooldown and recent evidence', async () => {
    const policy = policyWith({ emergencyMinGapSec: 90, proactiveCooldownSec: 180 });
    const { ctrl, clock } = makeCtrl(policy, 30000);
    ctrl.setTopology([
      meta('Active-Node', 'h-active'),
      meta('Fast-Node', 'h-fast')
    ], []);
    ctrl.observeActive('Active-Node', PoolTier.NEAR);
    for (let i = 0; i < 6; i++) {
      clock.now += i === 0 ? 1 : 10;
      ctrl.recordProbe('Active-Node', 700);
      ctrl.recordProbe('Fast-Node', 240);
    }
    clock.now = 30089;
    for(let i=0;i<2;i++) {
      ctrl.recordProbe('Active-Node', 700);
      ctrl.recordProbe('Fast-Node', 240);
    }
    let switchCalls = 0;
    const early = await ctrl.evaluateProactiveOrPromote(async () => 240,
      async () => { switchCalls++; return true; });
    assert.equal(early.switched, false);
    assert.equal(early.action, 'proactive-deferred');
    assert.ok(early.detail.includes('fast-track=1'));
    assert.equal(switchCalls, 0);
    clock.now = 30180;
    for(let i=0;i<2;i++) {
      ctrl.recordProbe('Active-Node', 700);
      ctrl.recordProbe('Fast-Node', 240);
    }
    const switched = await ctrl.evaluateProactiveOrPromote(async () => 240,
      async () => { switchCalls++; return true; });
    assert.equal(switched.switched, true);
    assert.equal(switched.switchedTo, 'Fast-Node');
    assert.equal(switchCalls, 1);
  });

  await test('fast failover policy clamps and burst helpers remain intact', () => {
    assert.equal(fastFailover.shouldUseFastBurst(1, false), false);
    assert.equal(fastFailover.shouldUseFastBurst(0, true), false);
    assert.equal(fastFailover.shouldUseFastBurst(1, true), true);
    assert.equal(fastFailover.computeNextHeartbeatDelayMs(60, 0), 60000);
    assert.equal(fastFailover.computeNextHeartbeatDelayMs(60, 2), 10000);
    assert.equal(fastFailover.computeNextHeartbeatDelayMs(1, 0), 5000);
    assert.equal(fastFailover.isFastBurstConfirmed(2), false);
    assert.equal(fastFailover.isFastBurstConfirmed(3), true);
    assert.equal(fastFailover.computeFastConfirmWindowMs(), 20000);
    const clamped = fastFailover.resolveFastFailoverConfig({
      fastRetryIntervalSec: 999, fastConfirmRounds: 1
    });
    assert.equal(clamped.fastRetryIntervalSec, 30);
    assert.equal(clamped.fastConfirmRounds, 2);
    assert.equal(fastFailover.clampNormalIntervalSec(Number.NaN), 60);
    const summary = fastFailover.formatCompactAutoPolicySummary(60, 120, true, true, '', '');
    assert.ok(summary.includes('急检 10s×3'));
  });

  await test('SubscriptionUpdater single-flight, signature skip, busy skip and error cleanup', async () => {
    const updaterPath = path.join(root, 'proxy/subscription/SubscriptionUpdater.ets');
    const originalLoad = Module._load;
    Module._load = function (name, parent, main) {
      if (name === './Subscriptions' && parent && parent.filename === updaterPath) {
        return { redactUrlSecrets: (text) => text, Subscriptions: class {} };
      }
      if (name === '../../core/logging/SafeLogger' && parent && parent.filename === updaterPath) {
        return { appLogger: { warn() {}, error() {}, info() {} } };
      }
      return originalLoad.call(this, name, parent, main);
    };
    let updater;
    try {
      updater = require(updaterPath);
    } finally {
      Module._load = originalLoad;
    }
    const { SubscriptionUpdater, subscriptionDue } = updater;
    assert.equal(subscriptionDue(0, 24, 100000000), false);
    assert.equal(subscriptionDue(1, 24, 100000000), true);

    function fakeSubs(refresh) {
      const record = { id: 's1', name: 'S1', updatedAt: 1, updateIntervalHours: 1 };
      return {
        inits: 0,
        refreshed: [],
        async init() { this.inits++; },
        list() { return [record]; },
        hasRefreshableSource() { return true; },
        getActiveId() { return 's1'; },
        async refreshSubscription(id) {
          this.refreshed.push(id);
          if (refresh !== undefined) {
            return refresh(id);
          }
          return { ok: true };
        }
      };
    }
    const reset = () => {
      SubscriptionUpdater.inFlight = null;
      SubscriptionUpdater.lastCheckAt = 0;
    };

    // Concurrent triggers share the exact same in-flight promise.
    reset();
    let finishRefresh;
    const gate = new Promise((resolve) => { finishRefresh = resolve; });
    const subs = fakeSubs(async () => { await gate; return { ok: true }; });
    const p1 = SubscriptionUpdater.maybeUpdate(subs, () => false, async () => true);
    const p2 = SubscriptionUpdater.maybeUpdate(subs, () => false, async () => true);
    assert.equal(p1, p2, 'concurrent calls must share one round');
    finishRefresh();
    const outcome = await p1;
    assert.equal(outcome.updated, true);
    assert.equal(SubscriptionUpdater.inFlight, null);
    assert.equal(subs.refreshed.length, 1);

    // Busy skip must not consume the persisted 8-hour idle window.
    reset();
    const busySubs = fakeSubs();
    assert.equal(await SubscriptionUpdater.maybeUpdate(busySubs, () => true, async () => true), null);
    assert.equal(SubscriptionUpdater.lastCheckAt, 0);
    const afterBusy = await SubscriptionUpdater.maybeUpdate(busySubs, () => false, async () => true);
    assert.equal(afterBusy.updated, true);
    assert.equal(busySubs.refreshed.length, 1);

    // Unchanged signature skips the pool reload entirely.
    reset();
    const unchangedSubs = fakeSubs();
    let reloads = 0;
    const unchanged = await SubscriptionUpdater.maybeUpdate(
      unchangedSubs, () => false, async () => true,
      { computeSignature: () => 'sig', onPoolReload: async () => { reloads++; return true; } });
    assert.equal(unchanged.updated, true);
    assert.equal(reloads, 0);

    // Changed signature invokes the reload hook; absent hooks fall back.
    reset();
    const changedSubs = fakeSubs();
    let sigCalls = 0;
    let changedReloads = 0;
    await SubscriptionUpdater.maybeUpdate(
      changedSubs, () => false, async () => true,
      { computeSignature: () => 'sig-' + (++sigCalls),
        onPoolReload: async () => { changedReloads++; return true; } });
    assert.equal(changedReloads, 1);
    reset();
    const fallbackSubs = fakeSubs();
    let fallbackReloads = 0;
    await SubscriptionUpdater.maybeUpdate(fallbackSubs, () => false,
      async () => { fallbackReloads++; return true; });
    assert.equal(fallbackReloads, 1);

    // A throwing logger/error path must clear the single-flight guard.
    reset();
    const originalWarn = console.warn;
    console.warn = () => { throw new Error('logger failed'); };
    try {
      const broken = fakeSubs();
      broken.init = async () => { throw new Error('init failed'); };
      const failed = await SubscriptionUpdater.maybeUpdate(broken, () => false, async () => true);
      assert.equal(failed, null);
      assert.equal(SubscriptionUpdater.inFlight, null);
    } finally {
      console.warn = originalWarn;
    }
    const recovered = await SubscriptionUpdater.maybeUpdate(fakeSubs(), () => false, async () => true);
    assert.equal(recovered.updated, true);

    // A new process restores lastCheckedAt and skips another due-check round
    // until the configured idle TTL expires.
    reset();
    const memory = new Map();
    const prefs = {
      getNumber(key, fallback) { return memory.has(key) ? memory.get(key) : fallback; },
      async putNumber(key, value) { memory.set(key, value); }
    };
    const wallClock = Date.now;
    let now = 10 * 60 * 60 * 1000;
    Date.now = () => now;
    try {
      const persistent = fakeSubs();
      const first = await SubscriptionUpdater.maybeUpdate(persistent, () => false, async () => true,
        undefined, prefs);
      assert.equal(first.updated, true);
      assert.equal(memory.get('subscriptions.autoLastCheckedAt'), now);
      SubscriptionUpdater.lastCheckAt = 0;
      now += 60 * 60 * 1000;
      assert.equal(await SubscriptionUpdater.maybeUpdate(persistent, () => false, async () => true,
        undefined, prefs), null);
      assert.equal(persistent.refreshed.length, 1, 'cold restart stays inside the persisted idle window');
      now += 8 * 60 * 60 * 1000;
      const afterIdle = await SubscriptionUpdater.maybeUpdate(persistent, () => false, async () => true,
        undefined, prefs);
      assert.equal(afterIdle.updated, true);
      assert.equal(persistent.refreshed.length, 2, 'due checks resume after the persisted idle TTL');
    } finally {
      Date.now = wallClock;
    }
  });

  console.log('Proxy memory bounds: ' + count + ' behavior tests passed.');
})().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
