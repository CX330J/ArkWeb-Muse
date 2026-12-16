/**
 * AuditPass1SubKernel.test.ets — Worker A full-chain forensic audit.
 *
 * Pins every defect found and fixed in the
 * Subscription -> Config/Chain YAML -> MihomoCore kernel pipeline:
 *
 *  1. scalar readers no longer mistake `servername:` for `name:`, keep
 *     quotes out of quoted-with-comment names, and decode `''` apostrophes;
 *  2. a nested `rules:` field can never shadow the real top-level section;
 *  3. nodes missing `type:` are dropped (mihomo rejects the whole config);
 *  4. mixed URI lists (hysteria2/hy2/tuic/socks5/http[s]) normalize in the
 *     pure-TS fallback, while a plain subscription URL is still rejected;
 *  5. provider SSRF guard rejects integer/hex/short/octal IPv4 and
 *     `::`-prefixed IPv6 forms;
 *  6. ConfigBuilder drops duplicate/native-builtin proxy names, clamps
 *     unknown group types, strips dangling `dialer-proxy:` refs, never emits
 *     an EMPTY group, skips groups named like chain proxies, drops malformed
 *     rules and non-local rule providers, and quotes control characters;
 *  7. Subscriptions never derive a display name from a URL userinfo token,
 *     clears the published pool view on every mutation, and rejects corrupt
 *     parsed-cache entries whose payload would crash a consumer;
 *  8. the block-scalar name rename in the merge path consumes continuation
 *     lines instead of orphaning them;
 *  9. paste-only / unrecoverable subscriptions are never auto-refreshed;
 * 10. MihomoCore's OWN cleanup stop (port-conflict retry / zombie teardown)
 *     no longer cancels a newer start queued after the last real stop().
 *
 * Every fixture uses reserved `.test` hostnames and fictional names; no real
 * subscription URL, airport or credential appears here.
 */

import { describe, it, expect } from '@ohos/hypium';
import { CoreOpResult } from 'libmihomo.so';
import { IPreferencesStore } from '../main/ets/contracts/CoreContracts';
import {
  ProxyGroup,
  ProxyMode,
  ProxyNode,
  RegionTier,
  SubscriptionRecord
} from '../main/ets/contracts/ProxyContracts';
import {
  isAllowedProviderUrl,
  parseSubscriptionTextFallback,
  SubscriptionLoader,
  SubscriptionParseResult
} from '../main/ets/proxy/subscription/SubscriptionLoader';
import {
  mergeSubscriptionPools,
  nameFromUrl,
  PARSED_CACHE_SCHEMA_VERSION,
  PooledSubscriptionInput,
  Subscriptions,
  SubscriptionOpResult,
  computeSubscriptionYamlFingerprint,
  tryDeserializeParsedSubscriptionCache
} from '../main/ets/proxy/subscription/Subscriptions';
import { SubscriptionUpdater } from '../main/ets/proxy/subscription/SubscriptionUpdater';
import {
  AUTO_GROUP,
  BuildConfigInput,
  ChainConfigInjection,
  ConfigBuilder,
  q
} from '../main/ets/proxy/config/ConfigBuilder';
import { MihomoCore, MihomoCoreTestHooks } from '../main/ets/proxy/core/MihomoCore';
import {
  didSubscriptionRefreshComplete,
  isAcceptableSubscriptionUrl
} from '../main/ets/ui/proxy/SubscriptionSheetLogic';

// ---------------------------------------------------------------------------
// fixtures
// ---------------------------------------------------------------------------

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
    const stored: boolean | undefined = this.booleans.get(key);
    return stored !== undefined ? stored : fallback;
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

function makeNode(name: string, type: string, server: string, port: number,
  lines: Array<string>, airport: string = '机场A'): ProxyNode {
  const node: ProxyNode = {
    name: name,
    type: type,
    server: server,
    port: port,
    lines: lines,
    airport: airport,
    regionCode: 'US',
    regionLabel: '美国',
    regionTier: RegionTier.UNITED_STATES,
    isNativeTag: false,
    delayMs: -1,
    alive: false
  };
  return node;
}

/** A syntactically complete VLESS block for `name`. */
function vlessLines(name: string, server: string): Array<string> {
  return [
    '- name: ' + name,
    '  type: vless',
    '  server: ' + server,
    '  port: 443',
    '  uuid: 00000000-0000-4000-8000-000000000000',
    '  tls: true'
  ];
}

function makeGroup(name: string, type: string, members: Array<string>): ProxyGroup {
  const group: ProxyGroup = {
    name: name,
    type: type,
    members: members,
    now: ''
  };
  return group;
}

function buildInput(proxies: Array<ProxyNode>, groups: Array<ProxyGroup>,
  mode: ProxyMode, chain?: ChainConfigInjection): BuildConfigInput {
  const input: BuildConfigInput = {
    mixedPort: 17890,
    controllerPort: 19090,
    controllerSecret: 'audit-secret',
    filesDir: '/data/storage/el2/base/files',
    parsed: {
      proxies: proxies,
      groups: groups,
      ruleProviders: [],
      rules: []
    },
    groupSelections: new Map<string, string>(),
    mode: mode
  };
  if (chain !== undefined) {
    input.chainInjection = chain;
  }
  return input;
}

function chainInjectionOf(proxies: Array<string>, groups: Array<string>,
  exitGroup: string = 'Muse · 链式出口'): ChainConfigInjection {
  const injection: ChainConfigInjection = {
    enabled: true,
    extraProxiesYaml: proxies,
    extraGroupsYaml: groups,
    primaryExitGroupName: exitGroup,
    airportBypassDomains: [],
    rejectOverseasQuic: true
  };
  return injection;
}

function countOccurrences(text: string, needle: string): number {
  let count: number = 0;
  let from: number = 0;
  while (from <= text.length - needle.length) {
    const idx: number = text.indexOf(needle, from);
    if (idx < 0) {
      break;
    }
    count++;
    from = idx + 1;
  }
  return count;
}

function exactLineCount(yaml: string, line: string): number {
  const lines: Array<string> = yaml.split('\n');
  let count: number = 0;
  for (let i = 0; i < lines.length; i++) {
    if (lines[i] === line) {
      count++;
    }
  }
  return count;
}

function sleepMs(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void): void => {
    setTimeout((): void => {
      resolve();
    }, ms);
  });
}

/** Mutable counter box (closure-friendly, no nested function declarations). */
class CountBox {
  value: number = 0;
}

/** A promise whose CoreOpResult is resolved by the test on demand. */
class DeferredResult {
  promise: Promise<CoreOpResult>;
  resolve: (value: CoreOpResult) => void = (value: CoreOpResult): void => {
  };

  constructor() {
    this.promise = new Promise<CoreOpResult>(
      (resolve: (value: CoreOpResult) => void): void => {
        this.resolve = resolve;
      });
  }
}

async function waitForCounter(box: CountBox, target: number): Promise<boolean> {
  for (let i = 0; i < 200; i++) {
    if (box.value >= target) {
      return true;
    }
    await sleepMs(5);
  }
  return box.value >= target;
}

function okResult(): CoreOpResult {
  const result: CoreOpResult = { ok: true };
  return result;
}

function failResult(error: string): CoreOpResult {
  const result: CoreOpResult = { ok: false, error: error };
  return result;
}

function registryEntry(id: string, name: string, url: string,
  updatedAt: number): string {
  return '{"id":"' + id + '","name":"' + name + '","url":"' + url +
    '","updatedAt":' + updatedAt.toString() +
    ',"nodeCount":1,"updateIntervalHours":24,"active":true}';
}

function recordAt(nodeCount: number, updatedAt: number): SubscriptionRecord {
  const record: SubscriptionRecord = {
    id: 'rec',
    name: 'Rec',
    url: 'https://r.example.test/sub',
    updatedAt: updatedAt,
    nodeCount: nodeCount,
    updateIntervalHours: 24,
    active: true,
    enabled: true
  };
  return record;
}

// ---------------------------------------------------------------------------
// suites
// ---------------------------------------------------------------------------

export default function auditPass1SubKernelTest() {
  describe('auditScalarAndSectionParsing', () => {

    it('quotedNameWithTrailingCommentMatchesItsGroupMembers', 0, () => {
      const yaml: string =
        'proxies:\n' +
        '  - name: "HK 01" # 香港\n' +
        '    type: vless\n' +
        '    server: hk1.example.test\n' +
        '    port: 443\n' +
        '    uuid: 00000000-0000-4000-8000-000000000000\n' +
        'proxy-groups:\n' +
        '  - name: Auto # 自动\n' +
        '    type: select\n' +
        '    proxies:\n' +
        '      - "HK 01" # trailing\n' +
        'rules:\n' +
        '  - MATCH,Auto\n';
      const parsed = SubscriptionLoader.parseYaml(yaml);
      expect(parsed.proxies.length).assertEqual(1);
      // Quotes/comments must never leak into the parsed scalar.
      expect(parsed.proxies[0].name).assertEqual('HK 01');
      expect(parsed.groups.length).assertEqual(1);
      expect(parsed.groups[0].name).assertEqual('Auto');
      expect(parsed.groups[0].members.length).assertEqual(1);
      expect(parsed.groups[0].members[0]).assertEqual('HK 01');
      expect(parsed.rules.length).assertEqual(1);
      expect(parsed.rules[0]).assertEqual('MATCH,Auto');

      // The emitted config keeps the proxy name and the group member aligned.
      const yamlOut: string = ConfigBuilder.buildMihomoConfig(
        buildInput(parsed.proxies, parsed.groups, ProxyMode.STANDARD));
      expect(yamlOut.indexOf('- name: "HK 01" # 香港')).assertLarger(0);
      expect(yamlOut.indexOf('      - "HK 01"')).assertLarger(0);
      expect(yamlOut.indexOf('"\\"HK 01\\""')).assertEqual(-1);
    });

    it('nameFieldNeverBorrowsAServernameSubstring', 0, () => {
      // The old substring match read `servername:` as `name:`; a name-less
      // node then resurrected with its SNI as a fake name and was emitted
      // WITHOUT a name scalar (fatal for the whole kernel config).
      const yaml: string =
        'proxies:\n' +
        '  - type: vless\n' +
        '    server: hk1.example.test\n' +
        '    port: 443\n' +
        '    servername: fake-name.example.test\n' +
        '    uuid: 00000000-0000-4000-8000-000000000000\n' +
        '  - name: Real Node\n' +
        '    type: vless\n' +
        '    server: hk2.example.test\n' +
        '    port: 443\n' +
        '    uuid: 00000000-0000-4000-8000-000000000001\n';
      const parsed = SubscriptionLoader.parseYaml(yaml);
      expect(parsed.proxies.length).assertEqual(1);
      expect(parsed.proxies[0].name).assertEqual('Real Node');
    });

    it('singleQuotedApostropheIsDecodedLikeTheKernelDoes', 0, () => {
      // YAML escapes an apostrophe inside a single-quoted scalar by doubling
      // it. Keeping `It''s` made the group member miss the proxy the kernel
      // actually creates (`It's`) — a dangling reference at boot.
      const yaml: string =
        'proxies:\n' +
        '  - name: \'It\'\'s #1\'\n' +
        '    type: vless\n' +
        '    server: hk1.example.test\n' +
        '    port: 443\n' +
        '    uuid: 00000000-0000-4000-8000-000000000000\n';
      const parsed = SubscriptionLoader.parseYaml(yaml);
      expect(parsed.proxies.length).assertEqual(1);
      expect(parsed.proxies[0].name).assertEqual('It\'s #1');
    });

    it('noTypeNodeIsDroppedInsteadOfPoisoningTheConfig', 0, () => {
      const yaml: string =
        'proxies:\n' +
        '  - name: No Type\n' +
        '    server: nt.example.test\n' +
        '    port: 443\n' +
        '  - name: Has Type\n' +
        '    type: vless\n' +
        '    server: ht.example.test\n' +
        '    port: 443\n' +
        '    uuid: 00000000-0000-4000-8000-000000000000\n';
      const parsed = SubscriptionLoader.parseYaml(yaml);
      expect(parsed.proxies.length).assertEqual(1);
      expect(parsed.proxies[0].name).assertEqual('Has Type');
    });

    it('nestedRulesFieldDoesNotShadowTheTopLevelSection', 0, () => {
      const yaml: string =
        'proxies:\n' +
        '  - name: NodeA\n' +
        '    type: vless\n' +
        '    server: a.example.test\n' +
        '    port: 443\n' +
        '    uuid: 00000000-0000-4000-8000-000000000000\n' +
        '    rules: nested-value\n' +
        'rules:\n' +
        '  - DOMAIN-SUFFIX,keep.example.test,DIRECT\n' +
        '  - MATCH,NodeA\n';
      const parsed = SubscriptionLoader.parseYaml(yaml);
      expect(parsed.rules.length).assertEqual(2);
      expect(parsed.rules[0]).assertEqual('DOMAIN-SUFFIX,keep.example.test,DIRECT');
      expect(parsed.rules[1]).assertEqual('MATCH,NodeA');
    });
  });

  describe('auditMixedProtocolFallback', () => {

    it('normalizesHysteria2TuicSocksAndHttpUris', 0, () => {
      const list: string =
        'hysteria2://hy-pass@hy.example.test:443?sni=hy.example.test' +
        '&insecure=1&obfs=salamander&obfs-password=obfs-pass#HY Node\n' +
        'tuic://11111111-1111-4111-8111-111111111111:tu-pass' +
        '@tu.example.test:443?sni=tu.example.test#TU Node\n' +
        'socks5://so-user:so-pass@so.example.test:1080#SO Node\n' +
        'https://ht-user:ht-pass@ht.example.test:8443#HT Node\n';
      const result: SubscriptionParseResult = parseSubscriptionTextFallback(list);
      expect(result.ok).assertTrue();
      expect(result.data.proxies.length).assertEqual(4);
      const types: Array<string> = [];
      const names: Array<string> = [];
      for (let i = 0; i < result.data.proxies.length; i++) {
        types.push(result.data.proxies[i].type);
        names.push(result.data.proxies[i].name);
      }
      expect(types.indexOf('hysteria2')).assertLarger(-1);
      expect(types.indexOf('tuic')).assertLarger(-1);
      expect(types.indexOf('socks5')).assertLarger(-1);
      expect(types.indexOf('http')).assertLarger(-1);
      expect(names.indexOf('HY Node')).assertLarger(-1);
      expect(names.indexOf('TU Node')).assertLarger(-1);
      expect(names.indexOf('SO Node')).assertLarger(-1);
      expect(names.indexOf('HT Node')).assertLarger(-1);
      // Protocol-critical keys survive into the canonical YAML.
      expect(result.rawYaml.indexOf('type: hysteria2')).assertLarger(-1);
      expect(result.rawYaml.indexOf('obfs-password: "obfs-pass"')).assertLarger(-1);
      expect(result.rawYaml.indexOf('type: tuic')).assertLarger(-1);
      expect(result.rawYaml.indexOf('uuid: "11111111-1111-4111-8111-111111111111"'))
        .assertLarger(-1);
      expect(result.rawYaml.indexOf('type: socks5')).assertLarger(-1);
      expect(result.rawYaml.indexOf('username: "so-user"')).assertLarger(-1);
      expect(result.rawYaml.indexOf('type: http')).assertLarger(-1);
      expect(result.rawYaml.indexOf('tls: true')).assertLarger(-1);
    });

    it('plainSubscriptionUrlIsNeverImportedAsAnHttpProxy', 0, () => {
      const result: SubscriptionParseResult = parseSubscriptionTextFallback(
        'https://airport.example.test/api/v1/client/subscribe?token=abcdef');
      expect(result.ok).assertFalse();
    });

    it('providerUrlSsrfGuardRejectsNonCanonicalNumericHosts', 0, () => {
      expect(isAllowedProviderUrl('https://airport.example.test/sub')).assertTrue();
      expect(isAllowedProviderUrl('http://8.8.8.8/sub')).assertTrue();
      expect(isAllowedProviderUrl('https://localhost/sub')).assertFalse();
      expect(isAllowedProviderUrl('https://127.0.0.1/sub')).assertFalse();
      expect(isAllowedProviderUrl('https://10.0.0.5/sub')).assertFalse();
      expect(isAllowedProviderUrl('https://172.16.3.4/sub')).assertFalse();
      expect(isAllowedProviderUrl('https://192.168.1.1/sub')).assertFalse();
      expect(isAllowedProviderUrl('https://169.254.1.1/sub')).assertFalse();
      // Integer / hex / short / octal IPv4 forms and `::`-prefixed IPv6.
      expect(isAllowedProviderUrl('https://2130706433/sub')).assertFalse();
      expect(isAllowedProviderUrl('https://0x7f000001/sub')).assertFalse();
      expect(isAllowedProviderUrl('https://127.1/sub')).assertFalse();
      expect(isAllowedProviderUrl('https://0177.0.0.1/sub')).assertFalse();
      expect(isAllowedProviderUrl('https://[::ffff:127.0.0.1]/sub')).assertFalse();
      expect(isAllowedProviderUrl('https://[::1]/sub')).assertFalse();
      expect(isAllowedProviderUrl('ftp://airport.example.test/sub')).assertFalse();
      expect(isAllowedProviderUrl('')).assertFalse();
    });
  });

  describe('auditConfigBuilderKernelContract', () => {

    it('dropsDuplicateProxyNamesIncludingEscapeEquivalentSpellings', 0, () => {
      const duplicateA: ProxyNode = makeNode('US 01', 'vless',
        'us1.example.test', 443, vlessLines('US 01', 'us1.example.test'));
      const duplicateB: ProxyNode = makeNode('US 01', 'vless',
        'us2.example.test', 443, vlessLines('US 01', 'us2.example.test'));
      // `\U0001F1EF\U0001F1F5 JP 01` renders the SAME kernel name as the raw
      // emoji sibling; keeping both is a fatal `duplicate name`.
      const escaped: ProxyNode = makeNode('🇯🇵 JP 01', 'vless',
        'jp1.example.test', 443, [
          '- name: "\\U0001F1EF\\U0001F1F5 JP 01"',
          '  type: vless',
          '  server: jp1.example.test',
          '  port: 443',
          '  uuid: 00000000-0000-4000-8000-000000000000'
        ]);
      const raw: ProxyNode = makeNode('🇯🇵 JP 01', 'vless',
        'jp2.example.test', 443, vlessLines('"🇯🇵 JP 01"',
          'jp2.example.test'));
      const yaml: string = ConfigBuilder.buildMihomoConfig(
        buildInput([duplicateA, duplicateB, escaped, raw], [], ProxyMode.STANDARD));

      expect(exactLineCount(yaml, '  - name: US 01')).assertEqual(1);
      // Exactly one JP emission: the escaped block wins (first occurrence).
      expect(countOccurrences(yaml, 'JP 01')).assertEqual(2);
      expect(countOccurrences(yaml, '\\U0001F1EF\\U0001F1F5 JP 01')).assertEqual(1);
      expect(exactLineCount(yaml, '  - name: "🇯🇵 JP 01"'))
        .assertEqual(0);
    });

    it('neverEmitsBuiltinNamedProxyNodes', 0, () => {
      const bait: ProxyNode = makeNode('DIRECT', 'vless', 'bait.example.test',
        443, ['- name: DIRECT', '  type: vless', '  server: bait.example.test',
          '  port: 443', '  uuid: 00000000-0000-4000-8000-000000000000']);
      const real: ProxyNode = makeNode('US 01', 'vless', 'us1.example.test',
        443, vlessLines('US 01', 'us1.example.test'));
      const yaml: string = ConfigBuilder.buildMihomoConfig(
        buildInput([bait, real], [], ProxyMode.STANDARD));
      expect(exactLineCount(yaml, '  - name: DIRECT')).assertEqual(0);
      expect(exactLineCount(yaml, '  - name: US 01')).assertEqual(1);
      expect(yaml.indexOf('MATCH,Muse · 出口"')).assertLarger(0);
    });

    it('stripsDanglingDialerProxyButKeepsResolvableOnes', 0, () => {
      const target: ProxyNode = makeNode('Hop Target', 'vless', 't.example.test',
        443, vlessLines('Hop Target', 't.example.test'));
      const withValid: ProxyNode = makeNode('Node Valid', 'vless', 'v.example.test',
        443, ['- name: Node Valid', '  type: vless', '  server: v.example.test',
          '  port: 443', '  uuid: 00000000-0000-4000-8000-000000000000',
          '  dialer-proxy: Hop Target']);
      const withDangling: ProxyNode = makeNode('Node Dangling', 'vless',
        'd.example.test', 443, ['- name: Node Dangling', '  type: vless',
          '  server: d.example.test', '  port: 443',
          '  uuid: 00000000-0000-4000-8000-000000000000',
          '  dialer-proxy: Missing Node']);
      const yaml: string = ConfigBuilder.buildMihomoConfig(
        buildInput([target, withValid, withDangling], [], ProxyMode.STANDARD));
      expect(yaml.indexOf('dialer-proxy: Hop Target')).assertLarger(0);
      expect(yaml.indexOf('dialer-proxy: Missing Node')).assertEqual(-1);
    });

    it('clampsUnknownGroupTypesAndDropsSelfReferences', 0, () => {
      const node: ProxyNode = makeNode('US 01', 'vless', 'us1.example.test',
        443, vlessLines('US 01', 'us1.example.test'));
      const weird: ProxyGroup = makeGroup('Weird', 'smart', ['US 01']);
      const loop: ProxyGroup = makeGroup('Loop', 'select', ['Loop', 'US 01']);
      const yaml: string = ConfigBuilder.buildMihomoConfig(
        buildInput([node], [weird, loop], ProxyMode.STANDARD));
      expect(yaml.indexOf('- name: "Weird"\n    type: select')).assertLarger(0);
      const loopStart: number = yaml.indexOf('- name: "Loop"');
      expect(loopStart).assertLarger(0);
      const loopSection: string = yaml.substring(loopStart,
        yaml.indexOf('- name:', loopStart + 10) > 0
          ? yaml.indexOf('- name:', loopStart + 10) : yaml.length);
      expect(loopSection.indexOf('- "Loop"')).assertEqual(-1);
      expect(loopSection.indexOf('- "US 01"')).assertLarger(0);
    });

    it('neverEmitsAnEmptyAutoSelectGroupInChainedMode', 0, () => {
      const injection: ChainConfigInjection = chainInjectionOf(
        ['- name: "chain-a"\n  type: vless\n  server: landing.example.test\n  port: 443'],
        ['- name: "自动容灾优选"\n  type: select\n  proxies: ["chain-a"]',
          '- name: "Muse · 链式出口"\n  type: select\n  proxies: ["自动容灾优选"]']);
      const yaml: string = ConfigBuilder.buildMihomoConfig(
        buildInput([], [], ProxyMode.CHAINED, injection));
      // The alias must be nonempty even with no plain subscription nodes.
      expect(yaml.indexOf('- name: "' + AUTO_GROUP + '"\n    type: select\n    proxies:\n      - "Muse · 链式出口"'))
        .assertLarger(0);
      expect(yaml.indexOf('    type: url-test')).assertEqual(-1);
      // The composer's groups still define the chained exit.
      expect(yaml.indexOf('- name: "Muse · 链式出口"')).assertLarger(0);
      expect(yaml.indexOf('- name: "自动容灾优选"')).assertLarger(0);
      // No GROUP block is left with an empty proxies list: a group key at
      // indent 4 followed directly by the next group at indent 2 (or a blank
      // line) would be the fatal `proxy list is empty` shape.
      expect(yaml.indexOf('    proxies:\n  - name:')).assertEqual(-1);
      expect(yaml.indexOf('    proxies:\n\n')).assertEqual(-1);
      expect(countOccurrences(yaml, 'proxies: []')).assertEqual(0);
    });

    it('skipsSubscriptionGroupsNamedLikeChainProxies', 0, () => {
      const node: ProxyNode = makeNode('US 01', 'vless', 'us1.example.test',
        443, vlessLines('US 01', 'us1.example.test'));
      const injection: ChainConfigInjection = chainInjectionOf(
        ['- name: "chain-a"\n  type: vless\n  server: landing.example.test\n  port: 443'],
        ['- name: "自动容灾优选"\n  type: select\n  proxies: ["chain-a"]',
          '- name: "Muse · 链式出口"\n  type: select\n  proxies: ["自动容灾优选"]']);
      const shadow: ProxyGroup = makeGroup('chain-a', 'select', ['US 01']);
      const yaml: string = ConfigBuilder.buildMihomoConfig(
        buildInput([node], [shadow], ProxyMode.CHAINED, injection));
      // The name is emitted ONCE — as the chain proxy, never as a group.
      expect(countOccurrences(yaml, '- name: "chain-a"')).assertEqual(1);
      expect(yaml.indexOf('type: select\n  - name: "chain-a"')).assertEqual(-1);
    });

    it('quotesControlCharactersThatWouldInvalidateYaml', 0, () => {
      // q() is the single quoting choke point for synthesized scalars.
      expect(q(String.fromCharCode(1))).assertEqual('"\\x01"');
      expect(q('a\nb')).assertEqual('"a\\nb"');
      expect(q('a"b\\c')).assertEqual('"a\\"b\\\\c"');
      expect(q('🇯🇵')).assertEqual('"🇯🇵"');

      // A parsed group name carrying a raw control character must be escaped
      // in the emitted YAML (a raw NUL/C0 byte is not legal YAML).
      const node: ProxyNode = makeNode('US 01', 'vless', 'us1.example.test',
        443, vlessLines('US 01', 'us1.example.test'));
      const controlGroup: ProxyGroup = makeGroup('G' + String.fromCharCode(1),
        'select', ['US 01']);
      const yaml: string = ConfigBuilder.buildMihomoConfig(
        buildInput([node], [controlGroup], ProxyMode.STANDARD));
      expect(yaml.indexOf('"G\\x01"')).assertLarger(0);
      expect(yaml.indexOf('G' + String.fromCharCode(1))).assertEqual(-1);
    });

    it('dropsTruncatedRulesAndKeepsWellFormedOnes', 0, () => {
      const node: ProxyNode = makeNode('US 01', 'vless', 'us1.example.test',
        443, vlessLines('US 01', 'us1.example.test'));
      const input: BuildConfigInput = buildInput([node], [], ProxyMode.STANDARD);
      input.parsed.rules = [
        'DOMAIN-SUFFIX,truncated.example.test',
        'DOMAIN-SUFFIX,keep.example.test,DIRECT',
        'DOMAIN-SUFFIX,kept.example.test,SomeGroup'
      ];
      const yaml: string = ConfigBuilder.buildMihomoConfig(input);
      expect(yaml.indexOf('truncated.example.test')).assertEqual(-1);
      // A subscription DIRECT rule is still dropped whole.
      expect(yaml.indexOf('keep.example.test')).assertEqual(-1);
      // A real target is re-pointed at the exit group.
      expect(yaml.indexOf('DOMAIN-SUFFIX,kept.example.test,Muse · 出口"')).assertLarger(0);
    });

    it('keepsOnlyLocalRuleProvidersAndTheirRuleSetRules', 0, () => {
      const node: ProxyNode = makeNode('US 01', 'vless', 'us1.example.test',
        443, vlessLines('US 01', 'us1.example.test'));
      const input: BuildConfigInput = buildInput([node], [], ProxyMode.STANDARD);
      input.parsed.ruleProviders = [
        'no-type-prov:',
        '  behavior: domain',
        'http-prov:',
        '  type: http',
        '  behavior: domain',
        '  url: http://rules.example.test/set.yaml',
        'file-prov:',
        '  type: file',
        '  behavior: domain',
        '  path: ./rules/local.yaml'
      ];
      input.parsed.rules = [
        'RULE-SET,no-type-prov,Muse · 出口',
        'RULE-SET,http-prov,Muse · 出口',
        'RULE-SET,file-prov,Muse · 出口'
      ];
      const yaml: string = ConfigBuilder.buildMihomoConfig(input);
      expect(yaml.indexOf('no-type-prov')).assertEqual(-1);
      expect(yaml.indexOf('http-prov')).assertEqual(-1);
      expect(yaml.indexOf('file-prov')).assertLarger(0);
      expect(yaml.indexOf('RULE-SET,no-type-prov')).assertEqual(-1);
      expect(yaml.indexOf('RULE-SET,http-prov')).assertEqual(-1);
      expect(yaml.indexOf('RULE-SET,file-prov')).assertLarger(0);
    });
  });

  describe('auditSubscriptionRegistry', () => {

    it('displayNameNeverLeaksUrlUserinfoOrQuery', 0, () => {
      expect(nameFromUrl('https://user:secret@airport.example.test/sub'))
        .assertEqual('airport');
      expect(nameFromUrl('https://tokentoken@airport.example.test/sub'))
        .assertEqual('airport');
      expect(nameFromUrl('https://airport.example.test:8443/sub?token=abc'))
        .assertEqual('airport');
      expect(nameFromUrl('https://airport.example.test?token=abc'))
        .assertEqual('airport');
      expect(nameFromUrl('https://[2001:db8::1]/sub')).assertEqual('2001:db8::1');
      expect(nameFromUrl('not-a-url')).assertEqual('subscription');
    });

    it('mergeRenameConsumesBlockScalarNameContinuations', 0, () => {
      const blockScalarLines: Array<string> = [
        '- name: |',
        '    Multi',
        '    Line Name',
        '  type: vless',
        '  server: a.example.test',
        '  port: 443',
        '  uuid: 00000000-0000-4000-8000-000000000000'
      ];
      const subA: ProxyNode = makeNode('|', 'vless', 'a.example.test', 443,
        blockScalarLines, 'A');
      const subB: ProxyNode = makeNode('|', 'vless', 'b.example.test', 443,
        blockScalarLines, 'B');
      const inputA: PooledSubscriptionInput = {
        subscriptionName: 'A',
        data: { proxies: [subA], groups: [], ruleProviders: [], rules: [] }
      };
      const inputB: PooledSubscriptionInput = {
        subscriptionName: 'B',
        data: { proxies: [subB], groups: [], ruleProviders: [], rules: [] }
      };
      const merged = mergeSubscriptionPools([inputA, inputB]);
      expect(merged.proxies.length).assertEqual(2);
      expect(merged.proxies[0].name).assertEqual('|');
      expect(merged.proxies[1].name).assertEqual('[B] |');
      // The renamed block consumed the block-scalar continuation lines.
      const renamed: string = merged.proxies[1].lines.join('\n');
      expect(renamed.indexOf('- name: "[B] |"')).assertLarger(-1);
      expect(renamed.indexOf('Multi')).assertEqual(-1);
      expect(renamed.indexOf('Line Name')).assertEqual(-1);
      expect(renamed.indexOf('  type: vless')).assertLarger(-1);
      // The first node was not renamed, so its block scalar survives intact.
      expect(merged.proxies[0].lines.join('\n').indexOf('Multi')).assertLarger(-1);
    });

    it('corruptParsedCacheWithBadSecondProxyIsRejected', 0, () => {
      const rawYaml: string = 'proxies:\n  - name: A\n';
      const fingerprint: string = computeSubscriptionYamlFingerprint(rawYaml);
      const envelope: string = '{"version":' + PARSED_CACHE_SCHEMA_VERSION.toString() +
        ',"fingerprint":"' + fingerprint + '","data":{"proxies":[' +
        '{"name":"A","type":"vless","server":"a.test","port":443,"lines":["- name: A"]},' +
        '{"name":"B"}' +
        '],"groups":[],"ruleProviders":[],"rules":[]}}';
      expect(tryDeserializeParsedSubscriptionCache(envelope, rawYaml)).assertNull();

      const badGroup: string = '{"version":' + PARSED_CACHE_SCHEMA_VERSION.toString() +
        ',"fingerprint":"' + fingerprint + '","data":{"proxies":[' +
        '{"name":"A","type":"vless","server":"a.test","port":443,"lines":["- name: A"]}' +
        '],"groups":[{"name":"G"}],"ruleProviders":[],"rules":[]}}';
      expect(tryDeserializeParsedSubscriptionCache(badGroup, rawYaml)).assertNull();
    });

    it('mutationInvalidatesThePublishedPoolViewSynchronously', 0, async () => {
      const prefs: MemoryPrefs = new MemoryPrefs();
      const subs: Subscriptions = new Subscriptions(prefs, '', null);
      await subs.init();
      const yamlA: string = 'proxies:\n  - name: "A Node"\n    type: vless\n' +
        '    server: a.example.test\n    port: 443\n' +
        '    uuid: 00000000-0000-4000-8000-000000000000\n';
      const yamlB: string = 'proxies:\n  - name: "B Node"\n    type: vless\n' +
        '    server: b.example.test\n    port: 443\n' +
        '    uuid: 00000000-0000-4000-8000-000000000001\n';
      const resultA: SubscriptionOpResult = await subs.addSubscriptionFromText(yamlA, 'A');
      const resultB: SubscriptionOpResult = await subs.addSubscriptionFromText(yamlB, 'B');
      expect(resultA.ok).assertTrue();
      expect(resultB.ok).assertTrue();
      expect(subs.getEnabledLoadedNodes().length).assertEqual(2);

      // Disable the ACTIVE subscription (A was added first). Once the
      // mutation invalidates the cache, a synchronous read must already stop
      // serving the stale two-provider view — even while persist()/rebuild
      // are still pending.
      const pending: Promise<boolean> = subs.setSubscriptionEnabled(resultA.record!.id, false);
      await Promise.resolve();
      await Promise.resolve();
      expect(subs.getEnabledLoadedNodes().length).assertEqual(0);
      await pending;
      const after = subs.getEnabledLoadedNodes();
      expect(after.length).assertEqual(1);
      expect(after[0].name).assertEqual('B Node');
    });
  });

  describe('auditRefreshSourcePolicy', () => {

    it('pastedAndRedactedRecordsAreNotRefreshable', 0, async () => {
      const prefs: MemoryPrefs = new MemoryPrefs();
      const entries: Array<string> = [
        registryEntry('pasted', 'Pasted', '', 1),
        registryEntry('plain-url', 'PlainUrl', 'https://a.example.test/sub', 100),
        registryEntry('redacted', 'Redacted',
          'https://b.example.test/<redacted>', 100)
      ];
      prefs.strings.set('subs.registry', '[' + entries.join(',') + ']');
      const subs: Subscriptions = new Subscriptions(prefs, '', null);
      await subs.init();
      expect(subs.hasRefreshableSource('pasted')).assertFalse();
      expect(subs.hasRefreshableSource('plain-url')).assertTrue();
      expect(subs.hasRefreshableSource('redacted')).assertFalse();
      expect(subs.hasRefreshableSource('missing')).assertFalse();
    });

    it('updaterSkipsRoundsThatOnlyContainPasteRecords', 0, async () => {
      const prefs: MemoryPrefs = new MemoryPrefs();
      const record: string = registryEntry('pasted', 'Pasted', '', 1);
      prefs.strings.set('subs.registry', '[' + record + ']');
      prefs.strings.set('subs.active_id', 'pasted');
      const subs: Subscriptions = new Subscriptions(prefs, '', null);
      await subs.init();

      const busy: CountBox = new CountBox();
      const reload: CountBox = new CountBox();
      const outcome = await SubscriptionUpdater.maybeUpdate(subs,
        (): boolean => {
          busy.value++;
          return false;
        },
        (): Promise<boolean> => {
          reload.value++;
          return Promise.resolve(true);
        });
      // Nothing is due because a paste-only record has no source URL: the
      // round returns without touching the kernel-busy probe or the reload.
      expect(outcome === null).assertTrue();
      expect(busy.value).assertEqual(0);
      expect(reload.value).assertEqual(0);
    });

    it('batchRefreshTotalExcludesNonFetchableRecords', 0, async () => {
      const prefs: MemoryPrefs = new MemoryPrefs();
      const entries: Array<string> = [
        registryEntry('pasted', 'Pasted', '', 1),
        registryEntry('redacted', 'Redacted',
          'https://b.example.test/<redacted>', 1)
      ];
      prefs.strings.set('subs.registry', '[' + entries.join(',') + ']');
      const subs: Subscriptions = new Subscriptions(prefs, '', null);
      await subs.init();
      const summary = await subs.refreshAllSubscriptions(2);
      expect(summary.total).assertEqual(0);
      expect(summary.succeeded).assertEqual(0);
      expect(summary.failedNames.length).assertEqual(0);
    });
  });

  describe('auditSubscriptionSheetLogic', () => {

    it('acceptsHttpSchemesCaseInsensitively', 0, () => {
      expect(isAcceptableSubscriptionUrl('https://airport.example.test/sub')).assertTrue();
      expect(isAcceptableSubscriptionUrl('HTTPS://Airport.Example.Test/sub')).assertTrue();
      expect(isAcceptableSubscriptionUrl('  http://airport.example.test/sub  ')).assertTrue();
      expect(isAcceptableSubscriptionUrl('ftp://airport.example.test/sub')).assertFalse();
      expect(isAcceptableSubscriptionUrl('airport.example.test/sub')).assertFalse();
      expect(isAcceptableSubscriptionUrl('')).assertFalse();
    });

    it('detectsRefreshCompletionByNodeCountOrTimestamp', 0, () => {
      const unchanged: SubscriptionRecord = recordAt(5, 100);
      expect(didSubscriptionRefreshComplete(5, 100, unchanged)).assertFalse();
      // Same node count, rotated credentials: updatedAt moved.
      expect(didSubscriptionRefreshComplete(5, 99, recordAt(5, 100))).assertTrue();
      // Provider returned a different node count.
      expect(didSubscriptionRefreshComplete(4, 100, recordAt(5, 100))).assertTrue();
    });
  });

  describe('auditMihomoCoreStopEpoch', () => {

    it('externalStopCancelsInFlightAndQueuedStarts', 0, async () => {
      const first: DeferredResult = new DeferredResult();
      const startCalls: CountBox = new CountBox();
      const hooks: MihomoCoreTestHooks = {
        start: (configPath: string): Promise<CoreOpResult> => {
          startCalls.value++;
          if (configPath === 'slow') {
            return first.promise;
          }
          return Promise.resolve(okResult());
        },
        stop: (): void => {
        }
      };
      MihomoCore.testHooks = hooks;
      try {
        const p1: Promise<CoreOpResult> = MihomoCore.start('slow');
        expect(await waitForCounter(startCalls, 1)).assertTrue();
        // p2 is queued BEFORE the stop: the stop must cancel it too.
        const p2: Promise<CoreOpResult> = MihomoCore.start('queued');
        MihomoCore.stop();
        first.resolve(okResult());
        const r1: CoreOpResult = await p1;
        const r2: CoreOpResult = await p2;
        expect(r1.ok).assertFalse();
        expect(r1.error).assertEqual('start canceled by stop');
        expect(r2.ok).assertFalse();
        expect(r2.error).assertEqual('start canceled by stop');
      } finally {
        MihomoCore.testHooks = null;
      }
    });

    it('cleanupStopDoesNotCancelANewerPostStopStart', 0, async () => {
      // The regression: start A is in flight, the caller stops, then issues
      // start B. A's native start returns ok late and its ZOMBIE TEARDOWN
      // used to bump the global stop epoch — silently canceling B, so the
      // first retry after a timed-out boot could never boot.
      const first: DeferredResult = new DeferredResult();
      const startCalls: CountBox = new CountBox();
      const stopCalls: CountBox = new CountBox();
      const hooks: MihomoCoreTestHooks = {
        start: (configPath: string): Promise<CoreOpResult> => {
          startCalls.value++;
          if (configPath === 'first') {
            return first.promise;
          }
          return Promise.resolve(okResult());
        },
        stop: (): void => {
          stopCalls.value++;
        }
      };
      MihomoCore.testHooks = hooks;
      try {
        const p1: Promise<CoreOpResult> = MihomoCore.start('first');
        expect(await waitForCounter(startCalls, 1)).assertTrue();
        MihomoCore.stop();
        // Newer start queued AFTER the real stop: it captured the new epoch.
        const p2: Promise<CoreOpResult> = MihomoCore.start('second');
        first.resolve(okResult());
        const r1: CoreOpResult = await p1;
        const r2: CoreOpResult = await p2;
        expect(r1.ok).assertFalse();
        expect(r1.error).assertEqual('start canceled by stop');
        // The late zombie teardown still ran…
        expect(stopCalls.value >= 2).assertTrue();
        // …but it must NOT have canceled the newer start.
        expect(r2.ok).assertTrue();
        expect(r2.error === undefined).assertTrue();
      } finally {
        MihomoCore.testHooks = null;
      }
    });

    it('portConflictRetryDoesNotCancelAQueuedStart', 0, async () => {
      const startCalls: CountBox = new CountBox();
      const hooks: MihomoCoreTestHooks = {
        start: (configPath: string): Promise<CoreOpResult> => {
          startCalls.value++;
          if (startCalls.value === 1) {
            return Promise.resolve(failResult('listen tcp: bind: address already in use'));
          }
          return Promise.resolve(okResult());
        },
        stop: (): void => {
        }
      };
      MihomoCore.testHooks = hooks;
      try {
        const p1: Promise<CoreOpResult> = MihomoCore.start('retry');
        // Queue a newer start BEFORE the retry cleanup stop happens.
        const p2: Promise<CoreOpResult> = MihomoCore.start('later');
        const r1: CoreOpResult = await p1;
        const r2: CoreOpResult = await p2;
        expect(r1.ok).assertTrue();
        expect(r2.ok).assertTrue();
        expect(startCalls.value).assertEqual(3);
      } finally {
        MihomoCore.testHooks = null;
      }
    });
  });
}
