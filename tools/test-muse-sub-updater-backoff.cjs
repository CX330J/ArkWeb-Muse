'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

require.extensions['.ets'] = (mod, filename) => {
  mod._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};

const root = path.resolve(__dirname, '../entry/src/main/ets');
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

const { SubscriptionUpdater, SUBSCRIPTION_CHECK_IDLE_TTL_MS } = updater;
const RETRY_BACKOFF_MS = 10 * 60 * 1000;
const LAST_CHECKED_AT_KEY = 'subscriptions.autoLastCheckedAt';
const records = (ids = ['s1']) => ids.map((id) => ({
  id,
  name: id,
  updatedAt: 1,
  updateIntervalHours: 1
}));

function makePrefs() {
  const values = new Map();
  return {
    values,
    getNumber(key, fallback) { return values.has(key) ? values.get(key) : fallback; },
    async putNumber(key, value) { values.set(key, value); }
  };
}

function makeSubs(refresh, subscriptionRecords = records()) {
  return {
    refreshed: [],
    async init() {},
    list() { return subscriptionRecords; },
    hasRefreshableSource() { return true; },
    getActiveId() { return subscriptionRecords.length > 0 ? subscriptionRecords[0].id : ''; },
    async refreshSubscription(id) {
      this.refreshed.push(id);
      return refresh(id);
    }
  };
}

function resetUpdater() {
  SubscriptionUpdater.inFlight = null;
  SubscriptionUpdater.lastCheckAt = 0;
}

async function test(name, body) {
  await body();
  console.log('PASS ' + name);
}

(async () => {
  const originalNow = Date.now;
  let now = 30 * 24 * 60 * 60 * 1000;
  Date.now = () => now;
  try {
    await test('fresh data gets the full idle TTL only after fetch completes', async () => {
      resetUpdater();
      const prefs = makePrefs();
      let markRefreshEntered;
      let finishRefresh;
      const refreshEntered = new Promise((resolve) => { markRefreshEntered = resolve; });
      const refreshGate = new Promise((resolve) => { finishRefresh = resolve; });
      const subs = makeSubs(async () => {
        markRefreshEntered();
        return refreshGate;
      });
      const pending = SubscriptionUpdater.maybeUpdate(subs, () => false, async () => true,
        undefined, prefs);
      await refreshEntered;
      assert.equal(prefs.values.has(LAST_CHECKED_AT_KEY), false, 'fetch path must not stamp before fetching');
      assert.equal(SubscriptionUpdater.lastCheckAt, 0);
      finishRefresh({ ok: true });
      const outcome = await pending;
      assert.equal(outcome.updated, true);
      assert.equal(prefs.values.get(LAST_CHECKED_AT_KEY), now);
      assert.equal(SubscriptionUpdater.lastCheckAt, now);
    });

    await test('all failed fetches get a 10-minute retry backoff', async () => {
      resetUpdater();
      const prefs = makePrefs();
      const subs = makeSubs(async () => ({ ok: false, error: 'offline' }));
      const outcome = await SubscriptionUpdater.maybeUpdate(subs, () => false, async () => true,
        undefined, prefs);
      const expected = now - SUBSCRIPTION_CHECK_IDLE_TTL_MS + RETRY_BACKOFF_MS;
      assert.equal(outcome.updated, false);
      assert.equal(prefs.values.get(LAST_CHECKED_AT_KEY), expected);
      assert.equal(SubscriptionUpdater.lastCheckAt, expected);
    });

    await test('stale-cache fallback gets a 10-minute retry backoff', async () => {
      resetUpdater();
      const prefs = makePrefs();
      const subs = makeSubs(async () => ({ ok: true, error: 'offline; retained cache' }));
      const outcome = await SubscriptionUpdater.maybeUpdate(subs, () => false, async () => true,
        { computeSignature: () => 'stable' }, prefs);
      const expected = now - SUBSCRIPTION_CHECK_IDLE_TTL_MS + RETRY_BACKOFF_MS;
      assert.equal(outcome.updated, true, 'stale-cache update behavior remains unchanged');
      assert.equal(prefs.values.get(LAST_CHECKED_AT_KEY), expected);
      assert.equal(SubscriptionUpdater.lastCheckAt, expected);
    });

    await test('one fresh result among stale results keeps the full idle TTL', async () => {
      resetUpdater();
      const prefs = makePrefs();
      const subs = makeSubs(async (id) => id === 'fresh'
        ? { ok: true }
        : { ok: true, error: 'offline; retained cache' }, records(['stale', 'fresh']));
      const outcome = await SubscriptionUpdater.maybeUpdate(subs, () => false, async () => true,
        { computeSignature: () => 'stable' }, prefs);
      assert.equal(outcome.updated, true);
      assert.equal(prefs.values.get(LAST_CHECKED_AT_KEY), now);
      assert.equal(SubscriptionUpdater.lastCheckAt, now);
    });

    await test('fetch exceptions still stamp the short retry backoff in finally', async () => {
      resetUpdater();
      const prefs = makePrefs();
      const subs = makeSubs(async () => { throw new Error('network failure'); });
      const outcome = await SubscriptionUpdater.maybeUpdate(subs, () => false, async () => true,
        undefined, prefs);
      const expected = now - SUBSCRIPTION_CHECK_IDLE_TTL_MS + RETRY_BACKOFF_MS;
      assert.equal(outcome, null);
      assert.equal(prefs.values.get(LAST_CHECKED_AT_KEY), expected);
      assert.equal(SubscriptionUpdater.lastCheckAt, expected);
    });

    await test('no-due path keeps the full stamp and busy path remains unstamped', async () => {
      resetUpdater();
      const prefs = makePrefs();
      const noDue = makeSubs(async () => ({ ok: true }));
      noDue.list = () => [{ id: 'never-fetched', name: 'never-fetched', updatedAt: 0, updateIntervalHours: 1 }];
      assert.equal(await SubscriptionUpdater.maybeUpdate(noDue, () => false, async () => true,
        undefined, prefs), null);
      assert.equal(prefs.values.get(LAST_CHECKED_AT_KEY), now);
      assert.equal(SubscriptionUpdater.lastCheckAt, now);

      resetUpdater();
      const busyPrefs = makePrefs();
      const busy = makeSubs(async () => ({ ok: true }));
      assert.equal(await SubscriptionUpdater.maybeUpdate(busy, () => true, async () => true,
        undefined, busyPrefs), null);
      assert.equal(busyPrefs.values.has(LAST_CHECKED_AT_KEY), false);
      assert.equal(SubscriptionUpdater.lastCheckAt, 0);
      assert.equal(busy.refreshed.length, 0);
    });
  } finally {
    Date.now = originalNow;
  }
})().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
