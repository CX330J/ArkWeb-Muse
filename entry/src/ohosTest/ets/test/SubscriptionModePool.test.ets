/**
 * SubscriptionModePool.test.ets — Iter 9F backend subscription semantics.
 *
 * Pins the exact mode-aware pool contract:
 *  - a legacy registry JSON entry (no `enabled` field) defaults to ENABLED;
 *  - setSubscriptionEnabled(false) persists across reload and removes that
 *    subscription's nodes from getEnabledPooledData();
 *  - STANDARD mode renders ONLY the active subscription (no cross-provider
 *    leakage), and switching active follows cleanly;
 *  - CHAINED mode merges ONLY enabled subscriptions;
 *  - CHAINED mode with zero enabled subscriptions fails closed with the exact
 *    Chinese error 请至少启用 1 个订阅作为链式前置机场.
 *
 * Every fixture uses reserved `.test` hostnames and fictional names; no real
 * subscription URL, airport or credential appears here.
 */

import { describe, it, expect } from '@ohos/hypium';
import { IPreferencesStore, ISecureVault } from '../../../main/ets/contracts/CoreContracts';
import {
  ProxyGroup,
  ProxyMode,
  ProxyNode,
  ProxyRuntimeState,
  RegionTier,
  SubscriptionRecord
} from '../../../main/ets/contracts/ProxyContracts';
import {
  PARSED_CACHE_SCHEMA_VERSION,
  ParsedSubscriptionCacheEnvelope,
  Subscriptions,
  SubscriptionOpResult,
  computeSubscriptionYamlFingerprint,
  redactUrlSecrets,
  serializeParsedSubscriptionCache,
  tryDeserializeParsedSubscriptionCache
} from '../../../main/ets/proxy/subscription/Subscriptions';
import { ParsedSubscriptionData } from '../../../main/ets/proxy/subscription/SubscriptionLoader';
import {
  CHAINED_NO_ENABLED_SUBSCRIPTIONS_ERROR,
  chainedPoolStartError,
  ProxyManagerImpl,
  resolvePoolViewMode
} from '../../../main/ets/proxy/core/ProxyManager';

const REGISTRY_KEY: string = 'subs.registry';
const ACTIVE_KEY: string = 'subs.active_id';

/** Shape persisted by a pre-9F build (no `enabled` field at all). */
interface LegacyRegistryEntry {
  id: string;
  name: string;
  url: string;
  updatedAt: number;
  nodeCount: number;
  updateIntervalHours: number;
  active: boolean;
}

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

/** Pass-through ISecureVault (no real HUKS in unit tests). */
class PassthroughVault implements ISecureVault {
  init(): Promise<void> {
    return Promise.resolve();
  }

  /**
   * Mirrors HuksVault's payload SHAPE (`huks1:` prefix) with a reversible
   * transform, so the ciphertext never contains the plaintext as a substring
   * — exactly like real AES-GCM. Tests can therefore assert that no secret
   * leaks into persisted JSON.
   */
  encryptString(plainText: string): Promise<string> {
    return Promise.resolve('huks1:' + plainText.split('').reverse().join(''));
  }

  decryptString(cipherPayload: string): Promise<string> {
    if (cipherPayload.startsWith('huks1:')) {
      return Promise.resolve(cipherPayload.substring('huks1:'.length).split('').reverse().join(''));
    }
    return Promise.resolve(cipherPayload);
  }

  encryptBytes(plain: Uint8Array): Promise<Uint8Array> {
    return Promise.resolve(plain);
  }

  decryptBytes(cipher: Uint8Array): Promise<Uint8Array> {
    return Promise.resolve(cipher);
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

function findRecord(records: Array<SubscriptionRecord>, id: string): SubscriptionRecord | null {
  for (let i = 0; i < records.length; i++) {
    if (records[i].id === id) {
      return records[i];
    }
  }
  return null;
}

function addedId(result: SubscriptionOpResult): string {
  return result.record !== undefined ? result.record.id : '';
}

/** Raw normalized YAML that the sample parsed data claims to come from. */
const SAMPLE_YAML: string = 'proxies:\n' +
  '  - name: "🇺🇸 US 01"\n' +
  '    type: vless\n' +
  '    server: us1.alpha.test\n' +
  '    port: 443\n' +
  'proxy-groups:\n' +
  '  - name: "机场A"\n' +
  '    type: select\n' +
  '    proxies:\n' +
  '      - "🇺🇸 US 01"\n' +
  'rules:\n' +
  '  - MATCH,机场A\n';

/** Deterministic parsed fixture exercising every optional ProxyNode field. */
function sampleParsedData(): ParsedSubscriptionData {
  const usNode: ProxyNode = {
    name: '🇺🇸 US 01',
    type: 'vless',
    server: 'us1.alpha.test',
    port: 443,
    lines: [
      '- name: "🇺🇸 US 01"',
      '  type: vless',
      '  server: us1.alpha.test',
      '  port: 443'
    ],
    airport: '机场A',
    regionCode: 'US',
    regionLabel: '美国',
    regionTier: RegionTier.UNITED_STATES,
    multiplier: 1.5,
    ispTag: 'ISP-A',
    isNativeTag: true,
    delayMs: -1,
    alive: false
  };
  const jpNode: ProxyNode = {
    name: '🇯🇵 JP 01',
    type: 'trojan',
    server: 'jp1.beta.test',
    port: 8443,
    lines: ['- name: "🇯🇵 JP 01"', '  type: trojan'],
    airport: '机场B',
    regionCode: 'JP',
    regionLabel: '日本',
    regionTier: RegionTier.JAPAN,
    isNativeTag: false,
    delayMs: 42,
    alive: true
  };
  const group: ProxyGroup = {
    name: '机场A',
    type: 'select',
    members: ['🇺🇸 US 01'],
    now: '🇺🇸 US 01'
  };
  const data: ParsedSubscriptionData = {
    proxies: [usNode, jpNode],
    groups: [group],
    ruleProviders: ['  - name: ads'],
    rules: ['DOMAIN-SUFFIX,example.test,机场A', 'MATCH,机场A']
  };
  return data;
}

/** Wire a manager + subscriptions over one shared MemoryPrefs. */
class PoolFixture {
  prefs: MemoryPrefs = new MemoryPrefs();
  manager: ProxyManagerImpl = new ProxyManagerImpl(null);
  subs: Subscriptions | null = null;

  async setup(): Promise<void> {
    this.manager.wireDependencies(this.prefs, new PassthroughVault(), null);
    this.subs = this.manager.getSubscriptions();
    if (this.subs !== null) {
      await this.subs.init();
    }
  }

  async add(name: string, server: string, airport: string): Promise<string> {
    if (this.subs === null) {
      return '';
    }
    const result: SubscriptionOpResult =
      await this.subs.addSubscriptionFromText(yamlNode(name, server), airport);
    return addedId(result);
  }
}

export default function subscriptionModePoolTest() {
  describe('subscriptionModePool', () => {

    it('legacyRegistryWithoutEnabledDefaultsToEnabledTrue', 0, async () => {
      const prefs: MemoryPrefs = new MemoryPrefs();
      const legacy: Array<LegacyRegistryEntry> = [
        {
          id: 'legacy-a',
          name: '机场A',
          url: 'https://a.example.test/sub',
          updatedAt: 1,
          nodeCount: 2,
          updateIntervalHours: 24,
          active: true
        },
        {
          id: 'legacy-b',
          name: '机场B',
          url: 'https://b.example.test/sub',
          updatedAt: 2,
          nodeCount: 3,
          updateIntervalHours: 24,
          active: true
        }
      ];
      prefs.strings.set(REGISTRY_KEY, JSON.stringify(legacy));
      prefs.strings.set(ACTIVE_KEY, 'legacy-a');

      const subs: Subscriptions = new Subscriptions(prefs, '', null);
      await subs.init();
      const records: Array<SubscriptionRecord> = subs.list();
      expect(records.length).assertEqual(2);
      // The missing optional flag is materialized as enabled === true.
      expect(records[0].enabled === true).assertTrue();
      expect(records[1].enabled === true).assertTrue();
      const enabledIds: Array<string> = subs.getEnabledSubscriptionIds();
      expect(enabledIds.length).assertEqual(2);
      expect(enabledIds.indexOf('legacy-a')).assertLarger(-1);
      expect(enabledIds.indexOf('legacy-b')).assertLarger(-1);
      // 100% backward compatible: the active subscription is untouched.
      expect(subs.getActiveId()).assertEqual('legacy-a');
    });

    it('setSubscriptionEnabledPersistsAndFiltersEnabledPool', 0, async () => {
      const fixture: PoolFixture = new PoolFixture();
      await fixture.setup();
      const subs: Subscriptions = fixture.subs!;
      const idA: string = await fixture.add('🇺🇸 US 01', 'us1.alpha.test', '机场A');
      const idB: string = await fixture.add('🇯🇵 JP 01', 'jp1.beta.test', '机场B');
      expect(idA.length > 0).assertTrue();
      expect(idB.length > 0).assertTrue();

      const before: ParsedSubscriptionData | null = await subs.getEnabledPooledData();
      expect(before !== null).assertTrue();
      const beforeNames: Array<string> = nodeNames(before!.proxies);
      expect(beforeNames.indexOf('🇺🇸 US 01')).assertLarger(-1);
      expect(beforeNames.indexOf('🇯🇵 JP 01')).assertLarger(-1);
      // Enrichment survives the enabled merge: region is classified and an
      // unprobed node keeps the -1 (未测速) sentinel, never 0 (timeout).
      expect(before!.proxies[0].regionCode.length).assertLarger(0);
      expect(before!.proxies[0].regionLabel.length).assertLarger(0);
      expect(before!.proxies[0].delayMs).assertEqual(-1);

      expect(await subs.setSubscriptionEnabled(idA, false)).assertTrue();
      const after: ParsedSubscriptionData | null = await subs.getEnabledPooledData();
      expect(after !== null).assertTrue();
      const afterNames: Array<string> = nodeNames(after!.proxies);
      expect(afterNames.indexOf('🇺🇸 US 01')).assertEqual(-1);
      expect(afterNames.indexOf('🇯🇵 JP 01')).assertLarger(-1);
      expect(subs.getEnabledSubscriptionIds().indexOf(idA)).assertEqual(-1);
      expect(subs.getEnabledSubscriptionIds().indexOf(idB)).assertLarger(-1);
      // The legacy all-provider pool still sees BOTH airports.
      const all: ParsedSubscriptionData | null = await subs.getPooledData();
      expect(all !== null).assertTrue();
      expect(nodeNames(all!.proxies).indexOf('🇺🇸 US 01')).assertLarger(-1);

      // Persisted registry carries the flag explicitly…
      const raw: string | undefined = fixture.prefs.strings.get(REGISTRY_KEY);
      expect(raw !== undefined).assertTrue();
      expect(raw!.indexOf('"enabled":false') >= 0).assertTrue();

      // …and survives a fresh Subscriptions instance (process restart).
      const reloaded: Subscriptions = new Subscriptions(fixture.prefs, '', null);
      await reloaded.init();
      const recA: SubscriptionRecord | null = findRecord(reloaded.list(), idA);
      expect(recA !== null).assertTrue();
      expect(recA!.enabled === false).assertTrue();
      const reloadedIds: Array<string> = reloaded.getEnabledSubscriptionIds();
      expect(reloadedIds.indexOf(idA)).assertEqual(-1);
      expect(reloadedIds.indexOf(idB)).assertLarger(-1);
      // Unknown id: clean false, registry untouched.
      expect(await reloaded.setSubscriptionEnabled('missing-id', false)).assertFalse();
      expect(reloaded.getEnabledSubscriptionIds().indexOf(idB)).assertLarger(-1);
    });

    it('legacyPlaintextUrlIsEncryptedAndRedactedOnInit', 0, async () => {
      // P0-1: a pre-HUKS install persisted the FULL subscription URL. init()
      // must encrypt it, rewrite the registry with a redacted display URL and
      // still be able to resolve the real URL for refreshes.
      const prefs: MemoryPrefs = new MemoryPrefs();
      const secretUrl: string =
        'https://airport.example.test/sub?token=abcdef0123456789abcdef0123456789';
      const legacy: Array<LegacyRegistryEntry> = [
        {
          id: 'legacy-plain',
          name: '机场A',
          url: secretUrl,
          updatedAt: 1,
          nodeCount: 2,
          updateIntervalHours: 24,
          active: true
        }
      ];
      prefs.strings.set(REGISTRY_KEY, JSON.stringify(legacy));
      prefs.strings.set(ACTIVE_KEY, 'legacy-plain');

      const subs: Subscriptions = new Subscriptions(prefs, '', null, new PassthroughVault());
      await subs.init();

      // In-memory record now carries the REDACTED display URL only.
      const record: SubscriptionRecord | null = findRecord(subs.list(), 'legacy-plain');
      expect(record !== null).assertTrue();
      expect(record!.url.indexOf('abcdef0123456789') >= 0).assertFalse();
      expect(record!.url.indexOf('<redacted>') >= 0).assertTrue();
      expect(record!.url).assertEqual(redactUrlSecrets(secretUrl));

      // Persisted registry: cipher present, NO plaintext token anywhere.
      const raw: string | undefined = prefs.strings.get(REGISTRY_KEY);
      expect(raw !== undefined).assertTrue();
      expect(raw!.indexOf('abcdef0123456789') >= 0).assertFalse();
      // PassthroughVault mirrors HuksVault's payload prefix.
      expect(raw!.indexOf('huks1:') >= 0).assertTrue();

      // A fresh instance decrypts the cipher and can still resolve the URL.
      const reloaded: Subscriptions = new Subscriptions(prefs, '', null, new PassthroughVault());
      await reloaded.init();
      const reloadedRaw: string | undefined = prefs.strings.get(REGISTRY_KEY);
      expect(reloadedRaw !== undefined).assertTrue();
      expect(reloadedRaw!.indexOf('abcdef0123456789') >= 0).assertFalse();
      expect(reloaded.list().length).assertEqual(1);
      // Re-adding the SAME url must be detected as a duplicate. That check
      // goes through resolveRecordUrl() (HUKS decrypt), so it proves the
      // decrypted URL is still the authoritative source — and it is purely
      // local (no network fetch for a duplicate).
      const dup: SubscriptionOpResult = await reloaded.addSubscriptionFromUrl(secretUrl, 'dup');
      expect(dup.ok).assertTrue();
      expect(dup.record !== undefined).assertTrue();
      expect(dup.record!.id).assertEqual('legacy-plain');
      expect(reloaded.list().length).assertEqual(1);
    });

    it('legacyPlaintextUrlIsRedactedWhenNoVaultIsWired', 0, async () => {
      // Fail-closed persistence: without a vault the URL stays usable in
      // memory but the registry write must never contain the plaintext.
      const prefs: MemoryPrefs = new MemoryPrefs();
      const secretUrl: string =
        'https://airport.example.test/sub?token=abcdef0123456789abcdef0123456789';
      const legacy: Array<LegacyRegistryEntry> = [
        {
          id: 'legacy-novault',
          name: '机场A',
          url: secretUrl,
          updatedAt: 1,
          nodeCount: 2,
          updateIntervalHours: 24,
          active: true
        }
      ];
      prefs.strings.set(REGISTRY_KEY, JSON.stringify(legacy));
      prefs.strings.set(ACTIVE_KEY, 'legacy-novault');

      const subs: Subscriptions = new Subscriptions(prefs, '', null);
      await subs.init();
      const record: SubscriptionRecord | null = findRecord(subs.list(), 'legacy-novault');
      expect(record !== null).assertTrue();
      // In-memory URL is untouched (still resolvable for this session).
      expect(record!.url).assertEqual(secretUrl);
      // Any registry write (triggered here by the enabled flag) is redacted.
      expect(await subs.setSubscriptionEnabled('legacy-novault', true)).assertTrue();
      const raw: string | undefined = prefs.strings.get(REGISTRY_KEY);
      expect(raw !== undefined).assertTrue();
      expect(raw!.indexOf('abcdef0123456789') >= 0).assertFalse();
      expect(raw!.indexOf('<redacted>') >= 0).assertTrue();
    });

    it('standardModeUsesOnlyTheActiveSubscription', 0, async () => {
      const fixture: PoolFixture = new PoolFixture();
      await fixture.setup();
      const subs: Subscriptions = fixture.subs!;
      const idA: string = await fixture.add('🇺🇸 US 01', 'us1.alpha.test', '机场A');
      const idB: string = await fixture.add('🇯🇵 JP 01', 'jp1.beta.test', '机场B');
      expect(idA.length > 0).assertTrue();
      expect(idB.length > 0).assertTrue();
      // Cold-start app flow loads the active subscription's cached data.
      await subs.getActiveData();

      // Idle (DIRECT) with no chain configured renders STANDARD.
      expect(fixture.manager.getSnapshot().mode).assertEqual(ProxyMode.DIRECT);
      expect(resolvePoolViewMode(ProxyMode.DIRECT, false)).assertEqual(ProxyMode.STANDARD);
      let names: Array<string> = nodeNames(fixture.manager.getLoadedNodes());
      expect(names.indexOf('🇺🇸 US 01')).assertLarger(-1);
      expect(names.indexOf('🇯🇵 JP 01')).assertEqual(-1);

      // Switching the active subscription switches the single-node list.
      await subs.setActive(idB);
      await subs.getActiveData();
      names = nodeNames(fixture.manager.getLoadedNodes());
      expect(names.indexOf('🇯🇵 JP 01')).assertLarger(-1);
      expect(names.indexOf('🇺🇸 US 01')).assertEqual(-1);
      // The standard view is a single subscription even after the merged
      // all-provider pool has been rebuilt (setActive does that internally).
      expect(fixture.manager.getLoadedGroups().length).assertEqual(0);
    });

    it('chainedModeMergesOnlyEnabledSubscriptions', 0, async () => {
      const fixture: PoolFixture = new PoolFixture();
      await fixture.setup();
      const subs: Subscriptions = fixture.subs!;
      const idA: string = await fixture.add('🇺🇸 US 01', 'us1.alpha.test', '机场A');
      const idB: string = await fixture.add('🇯🇵 JP 01', 'jp1.beta.test', '机场B');
      expect(idA.length > 0).assertTrue();
      expect(idB.length > 0).assertTrue();

      await fixture.manager.setMode(ProxyMode.CHAINED);
      expect(resolvePoolViewMode(ProxyMode.CHAINED, false)).assertEqual(ProxyMode.CHAINED);
      let names: Array<string> = nodeNames(fixture.manager.getLoadedNodes());
      expect(names.indexOf('🇺🇸 US 01')).assertLarger(-1);
      expect(names.indexOf('🇯🇵 JP 01')).assertLarger(-1);

      // Disabling one airport drops it from the chained pool immediately.
      await fixture.manager.setSubscriptionEnabled(idA, false);
      names = nodeNames(fixture.manager.getLoadedNodes());
      expect(names.indexOf('🇺🇸 US 01')).assertEqual(-1);
      expect(names.indexOf('🇯🇵 JP 01')).assertLarger(-1);
      const enabled: ParsedSubscriptionData | null = await subs.getEnabledPooledData();
      expect(enabled !== null).assertTrue();
      expect(nodeNames(enabled!.proxies).indexOf('🇺🇸 US 01')).assertEqual(-1);
      expect(nodeNames(enabled!.proxies).indexOf('🇯🇵 JP 01')).assertLarger(-1);
      // The disabled provider is still present in the legacy full pool.
      const all: ParsedSubscriptionData | null = await subs.getPooledData();
      expect(all !== null).assertTrue();
      expect(nodeNames(all!.proxies).indexOf('🇺🇸 US 01')).assertLarger(-1);
    });

    it('chainedModeWithZeroEnabledSubscriptionsFailsClosed', 0, async () => {
      const fixture: PoolFixture = new PoolFixture();
      await fixture.setup();
      const id: string = await fixture.add('🇺🇸 US 01', 'us1.alpha.test', '机场A');
      expect(id.length > 0).assertTrue();
      await fixture.manager.setMode(ProxyMode.CHAINED);
      expect(fixture.manager.getLoadedNodes().length).assertEqual(1);

      // Turn the only airport off: chained mode has nothing left to route
      // through, so the pool must fail closed with the exact Chinese error.
      await fixture.manager.setSubscriptionEnabled(id, false);
      expect(fixture.subs!.getEnabledSubscriptionIds().length).assertEqual(0);
      expect(fixture.manager.getSnapshot().lastError)
        .assertEqual(CHAINED_NO_ENABLED_SUBSCRIPTIONS_ERROR);
      expect(CHAINED_NO_ENABLED_SUBSCRIPTIONS_ERROR)
        .assertEqual('请至少启用 1 个订阅作为链式前置机场');
      expect(chainedPoolStartError(0)).assertEqual(CHAINED_NO_ENABLED_SUBSCRIPTIONS_ERROR);
      expect(chainedPoolStartError(1)).assertEqual('');
      // No disabled provider leaks into the visible chained pool.
      expect(fixture.manager.getLoadedNodes().length).assertEqual(0);
      // STARTING chained with zero enabled is refused BEFORE any kernel work
      // and surfaces the exact Chinese error in the fail-closed snapshot.
      expect(await fixture.manager.enable()).assertFalse();
      expect(fixture.manager.getSnapshot().state).assertEqual(ProxyRuntimeState.ERROR);
      expect(fixture.manager.getSnapshot().lastError)
        .assertEqual(CHAINED_NO_ENABLED_SUBSCRIPTIONS_ERROR);

      // Re-enabling restores the pool without any network access.
      await fixture.manager.setSubscriptionEnabled(id, true);
      expect(fixture.manager.getLoadedNodes().length).assertEqual(1);
    });
  });

  // ------------------------------------------------------------------------
  // Iter 35B — parsed subscription JSON disk cache (pure helpers, no I/O).
  // ------------------------------------------------------------------------
  describe('subscriptionParsedCache', () => {

    it('serializeDeserializeRoundTripsExactParsedData', 0, () => {
      const data: ParsedSubscriptionData = sampleParsedData();
      const json: string = serializeParsedSubscriptionCache(SAMPLE_YAML, data);
      // Envelope is schema-versioned and carries the YAML fingerprint.
      expect(json.indexOf('"version":' + PARSED_CACHE_SCHEMA_VERSION.toString()) >= 0)
        .assertTrue();
      expect(json.indexOf(computeSubscriptionYamlFingerprint(SAMPLE_YAML)) >= 0).assertTrue();

      const restored: ParsedSubscriptionData | null =
        tryDeserializeParsedSubscriptionCache(json, SAMPLE_YAML);
      expect(restored !== null).assertTrue();
      // Proxies: every scalar, the preserved raw block lines and the
      // optional enrichment fields all survive the JSON round-trip.
      expect(restored!.proxies.length).assertEqual(2);
      expect(restored!.proxies[0].name).assertEqual('🇺🇸 US 01');
      expect(restored!.proxies[0].type).assertEqual('vless');
      expect(restored!.proxies[0].server).assertEqual('us1.alpha.test');
      expect(restored!.proxies[0].port).assertEqual(443);
      expect(restored!.proxies[0].lines.length).assertEqual(4);
      expect(restored!.proxies[0].lines[1]).assertEqual('  type: vless');
      expect(restored!.proxies[0].airport).assertEqual('机场A');
      expect(restored!.proxies[0].regionCode).assertEqual('US');
      expect(restored!.proxies[0].regionLabel).assertEqual('美国');
      expect(restored!.proxies[0].regionTier).assertEqual(RegionTier.UNITED_STATES);
      expect(restored!.proxies[0].isNativeTag).assertTrue();
      expect(restored!.proxies[0].delayMs).assertEqual(-1);
      expect(restored!.proxies[0].alive).assertFalse();
      const multiplier: number | undefined = restored!.proxies[0].multiplier;
      expect(multiplier !== undefined).assertTrue();
      expect(multiplier as number).assertEqual(1.5);
      const ispTag: string | undefined = restored!.proxies[0].ispTag;
      expect(ispTag !== undefined).assertTrue();
      expect(ispTag as string).assertEqual('ISP-A');
      // Absent optionals stay absent (never resurrected as defaults).
      expect(restored!.proxies[1].multiplier === undefined).assertTrue();
      expect(restored!.proxies[1].ispTag === undefined).assertTrue();
      expect(restored!.proxies[1].port).assertEqual(8443);
      expect(restored!.proxies[1].regionTier).assertEqual(RegionTier.JAPAN);
      expect(restored!.proxies[1].delayMs).assertEqual(42);
      expect(restored!.proxies[1].alive).assertTrue();
      // Groups and rule sections round-trip too.
      expect(restored!.groups.length).assertEqual(1);
      expect(restored!.groups[0].name).assertEqual('机场A');
      expect(restored!.groups[0].type).assertEqual('select');
      expect(restored!.groups[0].members.length).assertEqual(1);
      expect(restored!.groups[0].members[0]).assertEqual('🇺🇸 US 01');
      expect(restored!.groups[0].now).assertEqual('🇺🇸 US 01');
      expect(restored!.ruleProviders.length).assertEqual(1);
      expect(restored!.ruleProviders[0]).assertEqual('  - name: ads');
      expect(restored!.rules.length).assertEqual(2);
      expect(restored!.rules[1]).assertEqual('MATCH,机场A');
    });

    it('changedYamlByteInvalidatesCache', 0, () => {
      const json: string = serializeParsedSubscriptionCache(SAMPLE_YAML, sampleParsedData());
      expect(tryDeserializeParsedSubscriptionCache(json, SAMPLE_YAML) !== null).assertTrue();

      // A same-length one-byte rewrite must miss (hash, not just length).
      const mutated: string = SAMPLE_YAML.substring(0, SAMPLE_YAML.length - 1) + 'X';
      expect(mutated.length).assertEqual(SAMPLE_YAML.length);
      expect(tryDeserializeParsedSubscriptionCache(json, mutated)).assertNull();
      // Appending text changes both the length stamp and the hash.
      expect(tryDeserializeParsedSubscriptionCache(json, SAMPLE_YAML + '\n# changed'))
        .assertNull();

      // Deterministic for identical input, distinct for a changed one.
      expect(computeSubscriptionYamlFingerprint(SAMPLE_YAML))
        .assertEqual(computeSubscriptionYamlFingerprint(SAMPLE_YAML));
      expect(computeSubscriptionYamlFingerprint(mutated) ===
        computeSubscriptionYamlFingerprint(SAMPLE_YAML)).assertFalse();
    });

    it('wrongVersionTruncatedAndCorruptShapesAreRejected', 0, () => {
      const data: ParsedSubscriptionData = sampleParsedData();
      const fingerprint: string = computeSubscriptionYamlFingerprint(SAMPLE_YAML);
      const json: string = serializeParsedSubscriptionCache(SAMPLE_YAML, data);

      // Wrong schema version: never trust a foreign envelope shape.
      const wrongVersion: ParsedSubscriptionCacheEnvelope = {
        version: 99,
        fingerprint: fingerprint,
        data: data
      };
      expect(tryDeserializeParsedSubscriptionCache(JSON.stringify(wrongVersion), SAMPLE_YAML))
        .assertNull();

      // Truncated JSON (interrupted/corrupt write).
      expect(tryDeserializeParsedSubscriptionCache(
        json.substring(0, Math.floor(json.length / 2)), SAMPLE_YAML)).assertNull();

      // Empty proxies array is not a usable parse result.
      const emptyData: ParsedSubscriptionData = {
        proxies: [],
        groups: [],
        ruleProviders: [],
        rules: []
      };
      const emptyProxies: ParsedSubscriptionCacheEnvelope = {
        version: PARSED_CACHE_SCHEMA_VERSION,
        fingerprint: fingerprint,
        data: emptyData
      };
      expect(tryDeserializeParsedSubscriptionCache(JSON.stringify(emptyProxies), SAMPLE_YAML))
        .assertNull();

      // Missing `proxies` key entirely (raw JSON: typed literals cannot omit).
      const missingProxies: string = '{"version":' + PARSED_CACHE_SCHEMA_VERSION.toString() +
        ',"fingerprint":"' + fingerprint +
        '","data":{"groups":[],"ruleProviders":[],"rules":[]}}';
      expect(tryDeserializeParsedSubscriptionCache(missingProxies, SAMPLE_YAML)).assertNull();

      // First proxy without a string name / lines array.
      const noName: string = '{"version":' + PARSED_CACHE_SCHEMA_VERSION.toString() +
        ',"fingerprint":"' + fingerprint +
        '","data":{"proxies":[{"type":"ss"}],"groups":[],"ruleProviders":[],"rules":[]}}';
      expect(tryDeserializeParsedSubscriptionCache(noName, SAMPLE_YAML)).assertNull();

      // Non-object payloads and the empty string are misses, never throws.
      expect(tryDeserializeParsedSubscriptionCache('', SAMPLE_YAML)).assertNull();
      expect(tryDeserializeParsedSubscriptionCache('null', SAMPLE_YAML)).assertNull();
      expect(tryDeserializeParsedSubscriptionCache('[]', SAMPLE_YAML)).assertNull();
    });
  });
}
