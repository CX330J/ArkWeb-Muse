/**
 * SubscriptionsPoolCache.test.ets — Iter 38B generation-validated enabled-pool
 * cache contract.
 *
 * Pins:
 *  - repeated getEnabledPooledData() calls are served from memory (the exact
 *    same merged object is returned and NO new merge is computed);
 *  - ANY mutation invalidates immediately: enable/disable toggle, add,
 *    remove and active-subscription reordering each force exactly one fresh
 *    merge and the next read is a hit again;
 *  - the concurrent per-subscription cache loads preserve the deterministic
 *    active-first subscription ordering in the merged result;
 *  - an EMPTY enabled pool is cached too, so a cold start with everything
 *    disabled does not re-scan subscriptions on every call.
 *
 * Every fixture uses reserved `.test` hostnames and fictional names; no real
 * subscription URL, airport or credential appears here.
 */

import { describe, it, expect } from '@ohos/hypium';
import { IPreferencesStore } from '../../../main/ets/contracts/CoreContracts';
import { ProxyNode } from '../../../main/ets/contracts/ProxyContracts';
import {
  PoolCacheStats,
  Subscriptions,
  SubscriptionOpResult
} from '../../../main/ets/proxy/subscription/Subscriptions';
import { ParsedSubscriptionData } from '../../../main/ets/proxy/subscription/SubscriptionLoader';

/** Minimal in-memory IPreferencesStore (registry round-trip only). */
class MemoryPrefs implements IPreferencesStore {
  strings: Map<string, string> = new Map<string, string>();
  numbers: Map<string, number> = new Map<string, number>();
  booleans: Map<string, boolean> = new Map<string, boolean>();

  init(context: Object): Promise<void> {
    return Promise.resolve();
  }

  getString(key: string, fallback: string): string {
    return this.strings.has(key) ? this.strings.get(key)! : fallback;
  }

  putString(key: string, value: string): Promise<void> {
    this.strings.set(key, value);
    return Promise.resolve();
  }

  putStringDurable(key: string, value: string): Promise<void> {
    return this.putString(key, value);
  }

  getNumber(key: string, fallback: number): number {
    return this.numbers.has(key) ? this.numbers.get(key)! : fallback;
  }

  putNumber(key: string, value: number): Promise<void> {
    this.numbers.set(key, value);
    return Promise.resolve();
  }

  getBoolean(key: string, fallback: boolean): boolean {
    return this.booleans.has(key) ? this.booleans.get(key)! : fallback;
  }

  putBoolean(key: string, value: boolean): Promise<void> {
    this.booleans.set(key, value);
    return Promise.resolve();
  }

  remove(key: string): Promise<void> {
    this.strings.delete(key);
    this.numbers.delete(key);
    this.booleans.delete(key);
    return Promise.resolve();
  }
}

/** One-node subscription YAML (pure-TS fallback parses this everywhere). */
function yamlNode(name: string, server: string): string {
  return 'proxies:\n' +
    '  - name: "' + name + '"\n' +
    '    type: vless\n' +
    '    server: ' + server + '\n' +
    '    port: 443\n' +
    '    uuid: 00000000-0000-4000-8000-000000000000\n' +
    '    tls: true\n';
}

function nodeNames(nodes: Array<ProxyNode>): Array<string> {
  const names: Array<string> = [];
  for (let i = 0; i < nodes.length; i++) {
    names.push(nodes[i].name);
  }
  return names;
}

function addedId(result: SubscriptionOpResult): string {
  return result.record !== undefined ? result.record.id : '';
}

/** Wire one Subscriptions over a fresh in-memory prefs store. */
class CacheFixture {
  prefs: MemoryPrefs = new MemoryPrefs();
  subs: Subscriptions = new Subscriptions(this.prefs, '', null);

  async init(): Promise<void> {
    await this.subs.init();
  }

  async add(name: string, server: string, subscriptionName: string): Promise<string> {
    const result: SubscriptionOpResult =
      await this.subs.addSubscriptionFromText(yamlNode(name, server), subscriptionName);
    return addedId(result);
  }
}

export default function subscriptionsPoolCacheTest() {
  describe('subscriptionsPoolCache', () => {

    it('enabledPoolCacheHitsUntilMutation', 0, async () => {
      const fixture: CacheFixture = new CacheFixture();
      await fixture.init();
      const idA: string = await fixture.add('US 01', 'us1.alpha.test', '机场A');
      const idB: string = await fixture.add('JP 01', 'jp2.beta.test', '机场B');
      expect(idA.length > 0).assertTrue();
      expect(idB.length > 0).assertTrue();

      const baseline: PoolCacheStats = fixture.subs.getPoolCacheStats();
      // Each add seeded the enabled pool from its all-provider merge once.
      expect(baseline.builds).assertEqual(2);
      expect(baseline.hits).assertEqual(0);

      // Two consecutive reads are cache hits: zero new merges, same object.
      const firstRead: ParsedSubscriptionData | null = await fixture.subs.getEnabledPooledData();
      const secondRead: ParsedSubscriptionData | null = await fixture.subs.getEnabledPooledData();
      expect(firstRead !== null).assertTrue();
      expect(secondRead !== null).assertTrue();
      expect(firstRead === secondRead).assertTrue();
      const afterHits: PoolCacheStats = fixture.subs.getPoolCacheStats();
      expect(afterHits.builds).assertEqual(baseline.builds);
      expect(afterHits.hits).assertEqual(baseline.hits + 2);
      expect(afterHits.generation).assertEqual(baseline.generation);

      // Disabling a provider invalidates immediately: exactly ONE rebuild
      // happens (inside the toggle), and the disabled node disappears.
      await fixture.subs.setSubscriptionEnabled(idA, false);
      const afterToggle: PoolCacheStats = fixture.subs.getPoolCacheStats();
      expect(afterToggle.generation > afterHits.generation).assertTrue();
      expect(afterToggle.builds).assertEqual(afterHits.builds + 1);
      const filtered: ParsedSubscriptionData | null = await fixture.subs.getEnabledPooledData();
      expect(filtered !== null).assertTrue();
      const filteredNames: Array<string> = nodeNames(filtered!.proxies);
      expect(filteredNames.indexOf('US 01')).assertEqual(-1);
      expect(filteredNames.indexOf('JP 01')).assertLarger(-1);
      // The read after the rebuild is a hit again.
      const hitsAfterFiltered: number = fixture.subs.getPoolCacheStats().hits;
      await fixture.subs.getEnabledPooledData();
      expect(fixture.subs.getPoolCacheStats().hits).assertEqual(hitsAfterFiltered + 1);

      // Re-enabling invalidates again and restores the node.
      await fixture.subs.setSubscriptionEnabled(idA, true);
      const restored: ParsedSubscriptionData | null = await fixture.subs.getEnabledPooledData();
      expect(restored !== null).assertTrue();
      expect(nodeNames(restored!.proxies).indexOf('US 01')).assertLarger(-1);
      expect(fixture.subs.getPoolCacheStats().builds).assertEqual(afterToggle.builds + 1);
    });

    it('allEnabledPoolBuildSeedsEnabledCache', 0, async () => {
      const fixture: CacheFixture = new CacheFixture();
      await fixture.init();
      const id: string = await fixture.add('US 01', 'us1.alpha.test', '机场A');
      expect(id.length > 0).assertTrue();

      const before: PoolCacheStats = fixture.subs.getPoolCacheStats();
      const pooled: ParsedSubscriptionData | null = await fixture.subs.getPooledData();
      expect(pooled !== null).assertTrue();
      const afterPool: PoolCacheStats = fixture.subs.getPoolCacheStats();
      expect(afterPool.builds).assertEqual(before.builds + 1);

      // The all-provider result is the enabled result too; the subsequent
      // call is a hit and does not compute another merged pool.
      const enabled: ParsedSubscriptionData | null = await fixture.subs.getEnabledPooledData();
      expect(enabled === pooled).assertTrue();
      const afterEnabled: PoolCacheStats = fixture.subs.getPoolCacheStats();
      expect(afterEnabled.builds).assertEqual(afterPool.builds);
      expect(afterEnabled.hits).assertEqual(afterPool.hits + 1);
    });

    it('mixedEnabledPoolStillBuildsFilteredView', 0, async () => {
      const fixture: CacheFixture = new CacheFixture();
      await fixture.init();
      const idA: string = await fixture.add('US 01', 'us1.alpha.test', '机场A');
      const idB: string = await fixture.add('JP 01', 'jp2.beta.test', '机场B');
      expect(idA.length > 0).assertTrue();
      expect(idB.length > 0).assertTrue();
      const before: PoolCacheStats = fixture.subs.getPoolCacheStats();
      expect(await fixture.subs.setSubscriptionEnabled(idA, false)).assertTrue();
      const afterToggle: PoolCacheStats = fixture.subs.getPoolCacheStats();
      expect(afterToggle.builds).assertEqual(before.builds + 1);

      const pooled: ParsedSubscriptionData | null = await fixture.subs.getPooledData();
      expect(pooled !== null).assertTrue();
      expect(nodeNames(pooled!.proxies).length).assertEqual(2);
      const afterPool: PoolCacheStats = fixture.subs.getPoolCacheStats();
      expect(afterPool.builds).assertEqual(afterToggle.builds);
      expect(afterPool.hits).assertEqual(afterToggle.hits + 1);
      const enabled: ParsedSubscriptionData | null = await fixture.subs.getEnabledPooledData();
      expect(enabled !== null).assertTrue();
      expect(nodeNames(enabled!.proxies).indexOf('US 01')).assertEqual(-1);
      expect(nodeNames(enabled!.proxies).indexOf('JP 01')).assertLarger(-1);
      const afterEnabled: PoolCacheStats = fixture.subs.getPoolCacheStats();
      expect(afterEnabled.builds).assertEqual(afterToggle.builds);
      expect(afterEnabled.hits).assertEqual(afterPool.hits + 1);
    });

    it('removeInvalidatesAndExcludesProvider', 0, async () => {
      const fixture: CacheFixture = new CacheFixture();
      await fixture.init();
      const idA: string = await fixture.add('US 01', 'us1.alpha.test', '机场A');
      const idB: string = await fixture.add('JP 01', 'jp2.beta.test', '机场B');
      expect(idA.length > 0).assertTrue();
      expect(idB.length > 0).assertTrue();
      const beforeRemove: ParsedSubscriptionData | null =
        await fixture.subs.getEnabledPooledData();
      expect(beforeRemove !== null).assertTrue();
      expect(nodeNames(beforeRemove!.proxies).length).assertEqual(2);

      const generationBefore: number = fixture.subs.getPoolCacheStats().generation;
      const buildsBefore: number = fixture.subs.getPoolCacheStats().builds;
      await fixture.subs.remove(idB);
      const afterRemove: PoolCacheStats = fixture.subs.getPoolCacheStats();
      expect(afterRemove.generation > generationBefore).assertTrue();
      expect(afterRemove.builds).assertEqual(buildsBefore + 1);
      const pooled: ParsedSubscriptionData | null = await fixture.subs.getEnabledPooledData();
      expect(pooled !== null).assertTrue();
      const names: Array<string> = nodeNames(pooled!.proxies);
      expect(names.indexOf('JP 01')).assertEqual(-1);
      expect(names.indexOf('US 01')).assertLarger(-1);
    });

    it('activeFirstOrderingSurvivesCacheRebuild', 0, async () => {
      const fixture: CacheFixture = new CacheFixture();
      await fixture.init();
      const idA: string = await fixture.add('US 01', 'us1.alpha.test', '机场A');
      const idB: string = await fixture.add('JP 01', 'jp2.beta.test', '机场B');
      expect(idA.length > 0).assertTrue();
      expect(idB.length > 0).assertTrue();

      // Active subscription (A) merges first in deterministic order.
      const firstOrder: ParsedSubscriptionData | null =
        await fixture.subs.getEnabledPooledData();
      expect(firstOrder !== null).assertTrue();
      const firstNameList: Array<string> = nodeNames(firstOrder!.proxies);
      expect(firstNameList[0]).assertEqual('US 01');
      expect(firstNameList[1]).assertEqual('JP 01');

      // Switching the active subscription reorders the merged pool; the
      // generation bump guarantees the cache cannot serve the stale order.
      await fixture.subs.setActive(idB);
      const reordered: ParsedSubscriptionData | null = await fixture.subs.getEnabledPooledData();
      expect(reordered !== null).assertTrue();
      const reorderedNames: Array<string> = nodeNames(reordered!.proxies);
      expect(reorderedNames[0]).assertEqual('JP 01');
      expect(reorderedNames[1]).assertEqual('US 01');
      // ...and the reordered result is cached (a repeat call is a hit).
      const hitsBefore: number = fixture.subs.getPoolCacheStats().hits;
      await fixture.subs.getEnabledPooledData();
      expect(fixture.subs.getPoolCacheStats().hits).assertEqual(hitsBefore + 1);
    });

    it('emptyEnabledPoolIsCachedToo', 0, async () => {
      const fixture: CacheFixture = new CacheFixture();
      await fixture.init();
      const empty: ParsedSubscriptionData | null = await fixture.subs.getEnabledPooledData();
      expect(empty === null).assertTrue();
      const firstStats: PoolCacheStats = fixture.subs.getPoolCacheStats();
      expect(firstStats.builds).assertEqual(1);
      const again: ParsedSubscriptionData | null = await fixture.subs.getEnabledPooledData();
      expect(again === null).assertTrue();
      const secondStats: PoolCacheStats = fixture.subs.getPoolCacheStats();
      expect(secondStats.builds).assertEqual(firstStats.builds);
      expect(secondStats.hits).assertEqual(firstStats.hits + 1);
    });
  });
}
