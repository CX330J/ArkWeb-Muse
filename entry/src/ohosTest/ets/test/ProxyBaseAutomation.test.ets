/**
 * ProxyBaseAutomation.test.ets — Phase 1C unit tests.
 *
 * Covers:
 *  - matchSsidPattern: EXACT / PREFIX / CONTAINS / WILDCARD (incl. `Home_*`,
 *    `OpenWrt-?G`), case-insensitivity, empty/special-char safety
 *  - evaluateNetworkPolicy: home OpenWrt Wi-Fi -> DISABLE_PROXY, campus
 *    Wi-Fi -> ENABLE_CHAINED, unknown Wi-Fi -> defaultWifiAction, cellular ->
 *    ENABLE_STANDARD, offline -> KEEP, manual override suppression on the
 *    same network, network change (wifi:Home -> cellular) clearing the
 *    override and firing the cellular rule
 *  - Round 1B hardening: quoted-SSID normalization (`"out world"` ==
 *    `out world`), buildNetworkKey on quoted SSIDs, unknown/empty Wi-Fi SSID
 *    hold-safe behavior when enabled SSID rules exist vs defaultWifiAction
 *    when no SSID rules exist, and the asymmetric debounce classifier
 *    (online -> offline = 1200ms; offline -> online and wifi -> cellular =
 *    350ms)
 *  - ConfigBuilder.buildMihomoConfig: valid YAML in STANDARD and CHAINED
 *    modes, airport bypass domains before QUIC reject, parameterized ports,
 *    guaranteed MATCH, no DIRECT in the exit groups, muse.ai pinned before
 *    subscription rules, subscription DIRECT rules dropped, and the always-on
 *    UDP/STUN/QUIC kill rules
 *  - ProxySettingsStore: legacy pool defaults (5 / 2 slots) migrate to the
 *    deep 60 / 4 defaults while deliberate custom values survive
 *  - Round 4B recovery policy (zero-Kit ProxyRecoveryPolicy): port-conflict
 *    detection, foreground kernel auto-recovery decision matrix, and the
 *    batch-refresh toast summary
 *
 * Pure logic only: no Kit API, no device, no network.
 */

import { describe, it, expect } from '@ohos/hypium';
import {
  AutomationDecision,
  NetworkAutoAction,
  NetworkAutomationConfig,
  NetworkEnvironmentSnapshot,
  NetworkTransportType,
  SsidMatchMode,
  WifiSsidRule
} from '../../../main/ets/contracts/NetworkAutomationContracts';
import {
  buildNetworkKey,
  classifyTransitionDebounceMs,
  createDefaultAutomationConfig,
  evaluateNetworkPolicy,
  hasEnabledSsidRules,
  isUnknownWifiSsid,
  matchSsidPattern,
  normalizeSsid,
  shouldHoldUnknownWifi,
  UNKNOWN_SSID_PLACEHOLDER,
  UNKNOWN_WIFI_HOLD_LABEL
} from '../../../main/ets/proxy/core/NetworkAutoRuleEngine';
import {
  ChainConfigInjection,
  BuildConfigInput,
  ConfigBuilder
} from '../../../main/ets/proxy/config/ConfigBuilder';
import { ProxyMode, ProxyNode, ProxyGroup, ProxyRuntimeState } from '../../../main/ets/contracts/ProxyContracts';
import { IPreferencesStore, ISecureVault } from '../../../main/ets/contracts/CoreContracts';
import { ParsedSubscriptionData } from '../../../main/ets/proxy/subscription/SubscriptionLoader';
import { ProxySettingsStore } from '../../../main/ets/proxy/core/ProxySettings';
import {
  formatBatchRefreshSummary,
  isPortConflictError,
  shouldAutoRecoverKernel
} from '../../../main/ets/proxy/core/ProxyRecoveryPolicy';

// ---------------------------------------------------------------------------
// helpers
// ---------------------------------------------------------------------------

function makeRule(pattern: string, mode: SsidMatchMode,
  action: NetworkAutoAction): WifiSsidRule {
  const rule: WifiSsidRule = {
    id: 'rule-' + pattern,
    pattern: pattern,
    matchMode: mode,
    action: action,
    enabled: true,
    note: 'test'
  };
  return rule;
}

function makeConfig(rules: Array<WifiSsidRule>): NetworkAutomationConfig {
  const cfg: NetworkAutomationConfig = createDefaultAutomationConfig();
  cfg.enabled = true;
  cfg.cellularAction = NetworkAutoAction.ENABLE_STANDARD;
  cfg.defaultWifiAction = NetworkAutoAction.KEEP;
  cfg.ssidRules = rules;
  return cfg;
}

function makeEnv(transport: NetworkTransportType, ssid: string): NetworkEnvironmentSnapshot {
  const env: NetworkEnvironmentSnapshot = {
    transport: transport,
    ssid: ssid,
    networkKey: buildNetworkKey(transport, ssid),
    online: transport !== NetworkTransportType.OFFLINE,
    detectedAt: 1700000000000
  };
  return env;
}

function makeNode(name: string, server: string): ProxyNode {
  const node: ProxyNode = {
    name: name,
    type: 'vless',
    server: server,
    port: 443,
    lines: ['- name: ' + name, '  type: vless', '  server: ' + server,
      '  port: 443', '  uuid: test-uuid'],
    airport: 'test',
    regionCode: 'US',
    regionLabel: 'United States',
    regionTier: 0,
    isNativeTag: false,
    delayMs: 0,
    alive: true
  };
  return node;
}

/** Node whose stored block carries a pre-quoted name (production shape). */
function makeQuotedNode(name: string, server: string): ProxyNode {
  const quotedName: string = '"' + name.replace(/\\/g, '\\\\').replace(/"/g, '\\"') + '"';
  const node: ProxyNode = {
    name: name,
    type: 'vless',
    server: server,
    port: 443,
    lines: ['- name: ' + quotedName, '  type: vless', '  server: ' + server,
      '  port: 443', '  uuid: test-uuid'],
    airport: 'test',
    regionCode: 'US',
    regionLabel: 'United States',
    regionTier: 0,
    isNativeTag: false,
    delayMs: 0,
    alive: true
  };
  return node;
}

function makeParsedData(): ParsedSubscriptionData {
  const proxies: Array<ProxyNode> = [
    makeNode('US-East-01', 'ust.example.com'),
    makeNode('JP-01', 'jp.example.com')
  ];
  const members: Array<string> = ['US-East-01', 'JP-01'];
  const group: ProxyGroup = {
    name: 'Nodes',
    type: 'select',
    members: members,
    now: ''
  };
  const groups: Array<ProxyGroup> = [group];
  const rules: Array<string> = [
    'DOMAIN-SUFFIX,example.com,DIRECT',
    'DOMAIN-SUFFIX,openai.com,Nodes',
    'GEOIP,CN,DIRECT'
  ];
  const data: ParsedSubscriptionData = {
    proxies: proxies,
    groups: groups,
    ruleProviders: [],
    rules: rules
  };
  return data;
}

function makeBuildInput(data: ParsedSubscriptionData, mode: ProxyMode,
  chain: ChainConfigInjection | undefined): BuildConfigInput {
  const selections: Map<string, string> = new Map();
  const input: BuildConfigInput = {
    mixedPort: 17890,
    controllerPort: 19090,
    controllerSecret: 'test-secret-abc',
    filesDir: '/data/storage/el2/base/files',
    parsed: data,
    groupSelections: selections,
    mode: mode,
    chainInjection: chain,
    preferUsOrder: true
  };
  return input;
}

function makeChainInjection(): ChainConfigInjection {
  const injection: ChainConfigInjection = {
    enabled: true,
    extraProxiesYaml: [
      '- name: transit-node\n  type: vless\n  server: transit.example.com\n  port: 443'
    ],
    extraGroupsYaml: [
      '- name: Chain-Pool\n  type: url-test\n  proxies:\n    - transit-node'
    ],
    primaryExitGroupName: 'Muse · 链式出口',
    airportBypassDomains: ['transit.example.com', 'landing.example.com'],
    rejectOverseasQuic: true
  };
  return injection;
}

/** Extract rule lines from the generated YAML for order assertions. */
function ruleLinesOf(yaml: string): Array<string> {
  const lines: Array<string> = yaml.split('\n');
  const out: Array<string> = [];
  let insideRules: boolean = false;
  for (let i = 0; i < lines.length; i++) {
    const line: string = lines[i];
    const trimmed: string = line.trim();
    if (trimmed === 'rules:') {
      insideRules = true;
      continue;
    }
    if (insideRules && trimmed.startsWith('- ')) {
      out.push(trimmed);
    }
  }
  return out;
}

function indexOfRule(rules: Array<string>, needle: string): number {
  for (let i = 0; i < rules.length; i++) {
    if (rules[i].indexOf(needle) >= 0) {
      return i;
    }
  }
  return -1;
}

/** Minimal in-memory IPreferencesStore for settings-facade tests. */
class MemoryPrefs implements IPreferencesStore {
  private strings: Map<string, string> = new Map<string, string>();
  private numbers: Map<string, number> = new Map<string, number>();
  private booleans: Map<string, boolean> = new Map<string, boolean>();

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

/** Pass-through ISecureVault (settings tests never touch real secrets). */
class PassthroughVault implements ISecureVault {
  init(): Promise<void> {
    return Promise.resolve();
  }

  encryptString(plainText: string): Promise<string> {
    return Promise.resolve(plainText);
  }

  decryptString(cipherPayload: string): Promise<string> {
    return Promise.resolve(cipherPayload);
  }

  encryptBytes(plain: Uint8Array): Promise<Uint8Array> {
    return Promise.resolve(plain);
  }

  decryptBytes(cipher: Uint8Array): Promise<Uint8Array> {
    return Promise.resolve(cipher);
  }
}

/** Persisted chain JSON shape used by the migration tests. */
interface LegacyChainJson {
  fallbackPoolSize: number;
  maxSlotsPerSharedHost: number;
}

// ---------------------------------------------------------------------------
// suites
// ---------------------------------------------------------------------------

export default function proxyBaseAutomationTest() {
  describe('ssidPatternMatch', () => {
    it('exactMatchCaseInsensitive', 0, () => {
      expect(matchSsidPattern('OpenWrt-Home', 'openwrt-home', SsidMatchMode.EXACT)).assertTrue();
      expect(matchSsidPattern(' OpenWrt-Home ', 'OPENWRT-HOME', SsidMatchMode.EXACT)).assertTrue();
      expect(matchSsidPattern('OpenWrt-Home', 'openwrt-5g', SsidMatchMode.EXACT)).assertFalse();
    });

    it('prefixMatch', 0, () => {
      expect(matchSsidPattern('Home_5G_Lounge', 'Home_', SsidMatchMode.PREFIX)).assertTrue();
      expect(matchSsidPattern('home_lab', 'HOME_', SsidMatchMode.PREFIX)).assertTrue();
      expect(matchSsidPattern('OfficeNet', 'Home_', SsidMatchMode.PREFIX)).assertFalse();
    });

    it('containsMatch', 0, () => {
      expect(matchSsidPattern('Campus-WiFi-Staff', 'wifi', SsidMatchMode.CONTAINS)).assertTrue();
      expect(matchSsidPattern('CoffeeShop', 'Campus', SsidMatchMode.CONTAINS)).assertFalse();
    });

    it('wildcardStarAndQuestion', 0, () => {
      expect(matchSsidPattern('Home_Lab_5G', 'Home_*', SsidMatchMode.WILDCARD)).assertTrue();
      expect(matchSsidPattern('home-office', 'HOME-*', SsidMatchMode.WILDCARD)).assertTrue();
      expect(matchSsidPattern('OpenWrt-5G', 'OpenWrt-?G', SsidMatchMode.WILDCARD)).assertTrue();
      expect(matchSsidPattern('OpenWrt-2G', 'OpenWrt-?G', SsidMatchMode.WILDCARD)).assertTrue();
      expect(matchSsidPattern('OpenWrt-12G', 'OpenWrt-?G', SsidMatchMode.WILDCARD)).assertFalse();
      expect(matchSsidPattern('Guest', '*e*t', SsidMatchMode.WILDCARD)).assertTrue();
      expect(matchSsidPattern('Guest', '*x*t', SsidMatchMode.WILDCARD)).assertFalse();
    });

    it('wildcardNoRegexDOS', 0, () => {
      // Pathological patterns must terminate instantly (DP, no regex).
      const longText: string = 'a'.repeat(64) + 'b';
      expect(matchSsidPattern(longText, '*a*a*a*a*c', SsidMatchMode.WILDCARD)).assertFalse();
      expect(matchSsidPattern(longText, '*a*b', SsidMatchMode.WILDCARD)).assertTrue();
    });

    it('emptyAndSpecialCharsSafe', 0, () => {
      expect(matchSsidPattern('', '', SsidMatchMode.EXACT)).assertTrue();
      expect(matchSsidPattern('real-net', '', SsidMatchMode.PREFIX)).assertFalse();
      expect(matchSsidPattern('real-net', '', SsidMatchMode.CONTAINS)).assertFalse();
      expect(matchSsidPattern('', '*', SsidMatchMode.WILDCARD)).assertTrue();
      // Regex metacharacters in the pattern stay literal.
      expect(matchSsidPattern('a.c', 'a.c', SsidMatchMode.EXACT)).assertTrue();
      expect(matchSsidPattern('abc', 'a.c', SsidMatchMode.EXACT)).assertFalse();
      expect(matchSsidPattern('a.c', 'a\\.c', SsidMatchMode.EXACT)).assertFalse();
      expect(matchSsidPattern('(test)+', '(test)+', SsidMatchMode.EXACT)).assertTrue();
    });

    it('networkKeyDeterministic', 0, () => {
      expect(buildNetworkKey(NetworkTransportType.WIFI, 'Home')).assertEqual('wifi:Home');
      expect(buildNetworkKey(NetworkTransportType.WIFI, '')).assertEqual('wifi:<unknown>');
      expect(buildNetworkKey(NetworkTransportType.CELLULAR, '')).assertEqual('cellular');
      expect(buildNetworkKey(NetworkTransportType.ETHERNET, '')).assertEqual('ethernet');
      expect(buildNetworkKey(NetworkTransportType.OFFLINE, '')).assertEqual('offline');
    });
  });

  describe('ssidNormalization', () => {
    it('stripsSurroundingQuotes', 0, () => {
      expect(normalizeSsid('"out world"')).assertEqual('out world');
      expect(normalizeSsid('  "out world"  ')).assertEqual('out world');
      // Case is preserved by normalizeSsid (matching lowercases separately).
      expect(normalizeSsid('"Out World"')).assertEqual('Out World');
    });

    it('trimsPlainAndLeavesInnerQuotes', 0, () => {
      expect(normalizeSsid('out world')).assertEqual('out world');
      expect(normalizeSsid('  out world  ')).assertEqual('out world');
      expect(normalizeSsid('')).assertEqual('');
      expect(normalizeSsid('"')).assertEqual('"');
      expect(normalizeSsid('a"b')).assertEqual('a"b');
      // Only ONE outer pair is stripped.
      expect(normalizeSsid('""out world""')).assertEqual('"out world"');
    });

    it('quotedSsidMatchesRuleLikeUnquoted', 0, () => {
      // The dorm Wi-Fi arrives quoted from the OS; the rule is unquoted.
      expect(matchSsidPattern('"out world"', 'out world', SsidMatchMode.EXACT)).assertTrue();
      expect(matchSsidPattern('"out world"', 'OUT WORLD', SsidMatchMode.EXACT)).assertTrue();
      expect(matchSsidPattern('"out world"', 'out *', SsidMatchMode.WILDCARD)).assertTrue();
      expect(matchSsidPattern('"out world"', 'out', SsidMatchMode.PREFIX)).assertTrue();
      expect(matchSsidPattern('"out world"', 'world', SsidMatchMode.CONTAINS)).assertTrue();
      // Quoted pattern against unquoted live SSID must match too.
      expect(matchSsidPattern('out world', '"out world"', SsidMatchMode.EXACT)).assertTrue();
      // And a different network still does not match.
      expect(matchSsidPattern('"out world"', 'campus', SsidMatchMode.EXACT)).assertFalse();
    });

    it('quotedSsidBuildsCleanNetworkKey', 0, () => {
      expect(buildNetworkKey(NetworkTransportType.WIFI, '"out world"'))
        .assertEqual('wifi:out world');
      expect(buildNetworkKey(NetworkTransportType.WIFI, '  "out world"  '))
        .assertEqual('wifi:out world');
      // Quoted-empty and whitespace-only still collapse to the placeholder.
      expect(buildNetworkKey(NetworkTransportType.WIFI, '""')).assertEqual('wifi:<unknown>');
      expect(buildNetworkKey(NetworkTransportType.WIFI, '   ')).assertEqual('wifi:<unknown>');
    });

    it('unknownSsidDetection', 0, () => {
      expect(isUnknownWifiSsid('')).assertTrue();
      expect(isUnknownWifiSsid('   ')).assertTrue();
      expect(isUnknownWifiSsid('""')).assertTrue();
      expect(isUnknownWifiSsid(UNKNOWN_SSID_PLACEHOLDER)).assertTrue();
      expect(isUnknownWifiSsid('<UNKNOWN>')).assertTrue();
      expect(isUnknownWifiSsid('out world')).assertFalse();
      expect(isUnknownWifiSsid('"out world"')).assertFalse();
    });
  });

  describe('unknownWifiHoldSafe', () => {
    it('holdsWhenEnabledRulesExistAndSsidUnknown', 0, () => {
      const rules: Array<WifiSsidRule> = [
        makeRule('out world', SsidMatchMode.EXACT, NetworkAutoAction.DISABLE_PROXY)
      ];
      const cfg: NetworkAutomationConfig = makeConfig(rules);
      // A destructive default would otherwise fire on the transient SSID.
      cfg.defaultWifiAction = NetworkAutoAction.ENABLE_CHAINED;
      const empty: AutomationDecision = evaluateNetworkPolicy(cfg,
        makeEnv(NetworkTransportType.WIFI, ''), '');
      expect(empty.action).assertEqual(NetworkAutoAction.KEEP);
      expect(empty.matched).assertFalse();
      expect(empty.ruleLabel).assertEqual(UNKNOWN_WIFI_HOLD_LABEL);
      // The literal placeholder string is treated the same way.
      const placeholder: AutomationDecision = evaluateNetworkPolicy(cfg,
        makeEnv(NetworkTransportType.WIFI, UNKNOWN_SSID_PLACEHOLDER), '');
      expect(placeholder.action).assertEqual(NetworkAutoAction.KEEP);
      expect(placeholder.ruleLabel).assertEqual(UNKNOWN_WIFI_HOLD_LABEL);
    });

    it('holdHelpersReportTrueOnlyForProtectableWifi', 0, () => {
      const rules: Array<WifiSsidRule> = [
        makeRule('out world', SsidMatchMode.EXACT, NetworkAutoAction.DISABLE_PROXY)
      ];
      const cfg: NetworkAutomationConfig = makeConfig(rules);
      expect(hasEnabledSsidRules(cfg)).assertTrue();
      expect(shouldHoldUnknownWifi(cfg, makeEnv(NetworkTransportType.WIFI, ''))).assertTrue();
      // Known SSID: no hold, the rule gets evaluated.
      expect(shouldHoldUnknownWifi(cfg, makeEnv(NetworkTransportType.WIFI, 'out world')))
        .assertFalse();
      // Non-Wi-Fi transports are never held by this rule.
      expect(shouldHoldUnknownWifi(cfg, makeEnv(NetworkTransportType.CELLULAR, ''))).assertFalse();
      expect(shouldHoldUnknownWifi(cfg, makeEnv(NetworkTransportType.OFFLINE, ''))).assertFalse();
    });

    it('disabledRulesDoNotTriggerHold', 0, () => {
      const rule: WifiSsidRule =
        makeRule('out world', SsidMatchMode.EXACT, NetworkAutoAction.DISABLE_PROXY);
      rule.enabled = false;
      const cfg: NetworkAutomationConfig = makeConfig([rule]);
      cfg.defaultWifiAction = NetworkAutoAction.ENABLE_STANDARD;
      expect(hasEnabledSsidRules(cfg)).assertFalse();
      expect(shouldHoldUnknownWifi(cfg, makeEnv(NetworkTransportType.WIFI, ''))).assertFalse();
      const decision: AutomationDecision = evaluateNetworkPolicy(cfg,
        makeEnv(NetworkTransportType.WIFI, ''), '');
      expect(decision.action).assertEqual(NetworkAutoAction.ENABLE_STANDARD);
      expect(decision.ruleLabel).assertEqual('');
    });

    it('noRulesKeepsDefaultWifiAction', 0, () => {
      // Backward compatibility: with zero SSID rules, an unknown SSID still
      // falls through to defaultWifiAction exactly as before.
      const cfg: NetworkAutomationConfig = makeConfig([]);
      expect(shouldHoldUnknownWifi(cfg, makeEnv(NetworkTransportType.WIFI, ''))).assertFalse();
      cfg.defaultWifiAction = NetworkAutoAction.ENABLE_STANDARD;
      const decision: AutomationDecision = evaluateNetworkPolicy(cfg,
        makeEnv(NetworkTransportType.WIFI, ''), '');
      expect(decision.action).assertEqual(NetworkAutoAction.ENABLE_STANDARD);
      expect(decision.ruleLabel).assertEqual('');
    });

    it('knownQuotedSsidStillMatchesItsRule', 0, () => {
      // End-to-end dorm scenario: the OS reports `"out world"`; the rule is
      // `out world -> disable_proxy`; the decision must be the rule's action.
      const rules: Array<WifiSsidRule> = [
        makeRule('out world', SsidMatchMode.EXACT, NetworkAutoAction.DISABLE_PROXY)
      ];
      const cfg: NetworkAutomationConfig = makeConfig(rules);
      cfg.defaultWifiAction = NetworkAutoAction.ENABLE_CHAINED;
      const decision: AutomationDecision = evaluateNetworkPolicy(cfg,
        makeEnv(NetworkTransportType.WIFI, '"out world"'), '');
      expect(decision.matched).assertTrue();
      expect(decision.action).assertEqual(NetworkAutoAction.DISABLE_PROXY);
      expect(decision.networkKey).assertEqual('wifi:out world');
    });
  });

  describe('asymmetricDebounce', () => {
    const ONLINE_MS: number = 350;
    const OFFLINE_MS: number = 1200;

    it('onlineToOfflineUsesGraceWindow', 0, () => {
      expect(classifyTransitionDebounceMs(true, false, ONLINE_MS, OFFLINE_MS))
        .assertEqual(1200);
    });

    it('offlineToOnlineUsesFastWindow', 0, () => {
      expect(classifyTransitionDebounceMs(false, true, ONLINE_MS, OFFLINE_MS))
        .assertEqual(350);
    });

    it('bearerSwitchOnlineToOnlineUsesFastWindow', 0, () => {
      // wifi -> cellular (and cellular -> wifi) both end online.
      expect(classifyTransitionDebounceMs(true, true, ONLINE_MS, OFFLINE_MS))
        .assertEqual(350);
    });

    it('offlineToOfflineKeepsGraceWindow', 0, () => {
      expect(classifyTransitionDebounceMs(false, false, ONLINE_MS, OFFLINE_MS))
        .assertEqual(1200);
    });

    it('honorsArbitraryWindowParameters', 0, () => {
      // The helper is pure: it must not hardcode 350/1200.
      expect(classifyTransitionDebounceMs(true, false, 10, 99)).assertEqual(99);
      expect(classifyTransitionDebounceMs(false, true, 10, 99)).assertEqual(10);
    });
  });

  describe('networkPolicy', () => {
    it('disabledConfigKeepsEverything', 0, () => {
      const cfg: NetworkAutomationConfig = createDefaultAutomationConfig();
      const decision: AutomationDecision =
        evaluateNetworkPolicy(cfg, makeEnv(NetworkTransportType.CELLULAR, ''), '');
      expect(decision.action).assertEqual(NetworkAutoAction.KEEP);
      expect(decision.matched).assertFalse();
      expect(decision.suppressedByManualOverride).assertFalse();
    });

    it('homeOpenWrtWifiDisablesProxy', 0, () => {
      const rules: Array<WifiSsidRule> = [
        makeRule('OpenWrt-Home', SsidMatchMode.EXACT, NetworkAutoAction.DISABLE_PROXY)
      ];
      const cfg: NetworkAutomationConfig = makeConfig(rules);
      const decision: AutomationDecision = evaluateNetworkPolicy(cfg,
        makeEnv(NetworkTransportType.WIFI, 'OpenWrt-Home'), '');
      expect(decision.action).assertEqual(NetworkAutoAction.DISABLE_PROXY);
      expect(decision.matched).assertTrue();
      expect(decision.ruleLabel).assertEqual('Wi-Fi: OpenWrt-Home');
    });

    it('campusWifiEnablesChained', 0, () => {
      const rules: Array<WifiSsidRule> = [
        makeRule('OpenWrt-Home', SsidMatchMode.EXACT, NetworkAutoAction.DISABLE_PROXY),
        makeRule('Campus', SsidMatchMode.PREFIX, NetworkAutoAction.ENABLE_CHAINED)
      ];
      const cfg: NetworkAutomationConfig = makeConfig(rules);
      const decision: AutomationDecision = evaluateNetworkPolicy(cfg,
        makeEnv(NetworkTransportType.WIFI, 'Campus-Staff'), '');
      expect(decision.action).assertEqual(NetworkAutoAction.ENABLE_CHAINED);
      expect(decision.matched).assertTrue();
    });

    it('firstMatchingRuleWins', 0, () => {
      const rules: Array<WifiSsidRule> = [
        makeRule('Campus', SsidMatchMode.PREFIX, NetworkAutoAction.ENABLE_CHAINED),
        makeRule('Campus-Staff', SsidMatchMode.EXACT, NetworkAutoAction.DISABLE_PROXY)
      ];
      const cfg: NetworkAutomationConfig = makeConfig(rules);
      const decision: AutomationDecision = evaluateNetworkPolicy(cfg,
        makeEnv(NetworkTransportType.WIFI, 'Campus-Staff'), '');
      expect(decision.action).assertEqual(NetworkAutoAction.ENABLE_CHAINED);
      expect(decision.ruleLabel).assertEqual('Wi-Fi: Campus');
    });

    it('unknownWifiFallsToDefaultAction', 0, () => {
      const rules: Array<WifiSsidRule> = [
        makeRule('OpenWrt-Home', SsidMatchMode.EXACT, NetworkAutoAction.DISABLE_PROXY)
      ];
      const cfg: NetworkAutomationConfig = makeConfig(rules);
      const decision: AutomationDecision = evaluateNetworkPolicy(cfg,
        makeEnv(NetworkTransportType.WIFI, 'SomeCoffeeShop'), '');
      expect(decision.matched).assertFalse();
      expect(decision.action).assertEqual(NetworkAutoAction.KEEP);
      cfg.defaultWifiAction = NetworkAutoAction.ENABLE_STANDARD;
      const fallback: AutomationDecision = evaluateNetworkPolicy(cfg,
        makeEnv(NetworkTransportType.WIFI, 'SomeCoffeeShop'), '');
      expect(fallback.action).assertEqual(NetworkAutoAction.ENABLE_STANDARD);
    });

    it('cellularEnablesStandard', 0, () => {
      const cfg: NetworkAutomationConfig = makeConfig([]);
      const decision: AutomationDecision =
        evaluateNetworkPolicy(cfg, makeEnv(NetworkTransportType.CELLULAR, ''), '');
      expect(decision.action).assertEqual(NetworkAutoAction.ENABLE_STANDARD);
    });

    it('offlineAndEthernetKeep', 0, () => {
      const cfg: NetworkAutomationConfig = makeConfig([]);
      const offline: AutomationDecision =
        evaluateNetworkPolicy(cfg, makeEnv(NetworkTransportType.OFFLINE, ''), '');
      expect(offline.action).assertEqual(NetworkAutoAction.KEEP);
      const ethernet: AutomationDecision =
        evaluateNetworkPolicy(cfg, makeEnv(NetworkTransportType.ETHERNET, ''), '');
      expect(ethernet.action).assertEqual(NetworkAutoAction.KEEP);
    });

    it('disabledRuleIgnored', 0, () => {
      const rule: WifiSsidRule =
        makeRule('OpenWrt-Home', SsidMatchMode.EXACT, NetworkAutoAction.DISABLE_PROXY);
      rule.enabled = false;
      const rules: Array<WifiSsidRule> = [rule];
      const cfg: NetworkAutomationConfig = makeConfig(rules);
      const decision: AutomationDecision = evaluateNetworkPolicy(cfg,
        makeEnv(NetworkTransportType.WIFI, 'OpenWrt-Home'), '');
      expect(decision.matched).assertFalse();
      expect(decision.action).assertEqual(NetworkAutoAction.KEEP);
    });

    it('manualOverrideSuppressesSameNetwork', 0, () => {
      const cfg: NetworkAutomationConfig = makeConfig([]);
      const env: NetworkEnvironmentSnapshot =
        makeEnv(NetworkTransportType.CELLULAR, '');
      const decision: AutomationDecision =
        evaluateNetworkPolicy(cfg, env, 'cellular');
      expect(decision.suppressedByManualOverride).assertTrue();
      expect(decision.action).assertEqual(NetworkAutoAction.KEEP);
    });

    it('overrideDoesNotAffectOtherNetworks', 0, () => {
      const rules: Array<WifiSsidRule> = [
        makeRule('OpenWrt-Home', SsidMatchMode.EXACT, NetworkAutoAction.DISABLE_PROXY)
      ];
      const cfg: NetworkAutomationConfig = makeConfig(rules);
      // Override recorded on cellular; arriving at home Wi-Fi must still fire.
      const decision: AutomationDecision = evaluateNetworkPolicy(cfg,
        makeEnv(NetworkTransportType.WIFI, 'OpenWrt-Home'), 'cellular');
      expect(decision.suppressedByManualOverride).assertFalse();
      expect(decision.action).assertEqual(NetworkAutoAction.DISABLE_PROXY);
    });

    it('networkChangeClearsOverrideAndFiresCellular', 0, () => {
      // Simulates the ProxyManager flow: user disabled proxy manually on
      // wifi:Home (override recorded), then the device switches to cellular.
      const cfg: NetworkAutomationConfig = makeConfig([]);
      const homeKey: string = buildNetworkKey(NetworkTransportType.WIFI, 'Home');
      // On the home network: suppressed.
      const homeEnv: NetworkEnvironmentSnapshot =
        makeEnv(NetworkTransportType.WIFI, 'Home');
      const atHome: AutomationDecision = evaluateNetworkPolicy(cfg, homeEnv, homeKey);
      expect(atHome.suppressedByManualOverride).assertTrue();
      // Manager clears the override when the key changes (wifi:Home -> cellular).
      const cellEnv: NetworkEnvironmentSnapshot =
        makeEnv(NetworkTransportType.CELLULAR, '');
      const onCellular: AutomationDecision = evaluateNetworkPolicy(cfg, cellEnv, '');
      expect(onCellular.suppressedByManualOverride).assertFalse();
      expect(onCellular.action).assertEqual(NetworkAutoAction.ENABLE_STANDARD);
    });

    it('disabledQuicChainDefaultsFlow', 0, () => {
      // Default config flags: automation on, respect-override on.
      const cfg: NetworkAutomationConfig = makeConfig([]);
      expect(cfg.respectManualOverrideUntilNetworkChanges).assertTrue();
      expect(cfg.enabled).assertTrue();
    });
  });

  describe('configBuilder', () => {
    it('standardModeValidYaml', 0, () => {
      const input: BuildConfigInput =
        makeBuildInput(makeParsedData(), ProxyMode.STANDARD, undefined);
      const yaml: string = ConfigBuilder.buildMihomoConfig(input);
      // Parameterized ports and header keys.
      expect(yaml.indexOf('mixed-port: 17890')).assertLarger(0);
      expect(yaml.indexOf('external-controller: 127.0.0.1:19090')).assertLarger(0);
      expect(yaml.indexOf('secret: "test-secret-abc"')).assertLarger(0);
      expect(yaml.indexOf('bind-address: 127.0.0.1')).assertLarger(0);
      expect(yaml.indexOf('allow-lan: false')).assertLarger(0);
      expect(yaml.indexOf('unified-delay: true')).assertLarger(0);
      expect(yaml.indexOf('tcp-concurrent: true')).assertLarger(0);
      // Node blocks re-indented under proxies with relative indent kept.
      expect(yaml.indexOf('\n  - name: US-East-01')).assertLarger(0);
      expect(yaml.indexOf('\n    uuid: test-uuid')).assertLarger(0);
      // Primary exit group in standard mode.
      expect(yaml.indexOf('"Muse · 出口"')).assertLarger(0);
      // GEOIP dropped (no local geo DB).
      expect(yaml.indexOf('GEOIP')).assertEqual(-1);
      // Guaranteed MATCH with the standard exit group.
      expect(yaml.indexOf('MATCH,Muse · 出口"')).assertLarger(0);
    });

    it('chainedModeInjectsBypassAndQuicReject', 0, () => {
      const chain: ChainConfigInjection = makeChainInjection();
      const input: BuildConfigInput =
        makeBuildInput(makeParsedData(), ProxyMode.CHAINED, chain);
      const yaml: string = ConfigBuilder.buildMihomoConfig(input);
      // Chained exit group name used everywhere.
      expect(yaml.indexOf('"Muse · 链式出口"')).assertLarger(0);
      // Transit proxy block injected.
      expect(yaml.indexOf('transit.example.com')).assertLarger(0);
      // Airport bypass domains come DIRECT before the QUIC reject.
      const rules: Array<string> = ruleLinesOf(yaml);
      const bypassIdx: number = indexOfRule(rules, 'transit.example.com,DIRECT');
      const quicIdx: number = indexOfRule(rules, 'NETWORK,UDP');
      expect(bypassIdx).assertLarger(-1);
      expect(quicIdx).assertLarger(-1);
      expect(bypassIdx).assertLess(quicIdx);
      // LAN bypass before QUIC reject as well.
      const lanIdx: number = indexOfRule(rules, '192.168.0.0/16');
      expect(lanIdx).assertLess(quicIdx);
      // MATCH guaranteed with the chained group.
      expect(yaml.indexOf('MATCH,Muse · 链式出口"')).assertLarger(0);
    });

    it('quicRejectOmittedWhenDisabledButGenericUdpKillRemains', 0, () => {
      const chain: ChainConfigInjection = makeChainInjection();
      chain.rejectOverseasQuic = false;
      const input: BuildConfigInput =
        makeBuildInput(makeParsedData(), ProxyMode.CHAINED, chain);
      const yaml: string = ConfigBuilder.buildMihomoConfig(input);
      // The optional UDP/443 rule is gone…
      expect(yaml.indexOf('DST-PORT,443')).assertEqual(-1);
      // …but the unconditional STUN/TURN/QUIC kill switch still shields UDP.
      expect(yaml.indexOf('DST-PORT,3478')).assertLarger(0);
      expect(yaml.indexOf('DST-PORT,5349')).assertLarger(0);
      expect(yaml.indexOf('DST-PORT,19302')).assertLarger(0);
      expect(yaml.indexOf('NETWORK,UDP,REJECT')).assertLarger(0);
    });

    it('matchAlwaysEmittedEvenWithoutRules', 0, () => {
      const data: ParsedSubscriptionData = makeParsedData();
      data.rules = [];
      const input: BuildConfigInput = makeBuildInput(data, ProxyMode.STANDARD, undefined);
      const yaml: string = ConfigBuilder.buildMihomoConfig(input);
      expect(yaml.indexOf('MATCH,Muse · 出口"')).assertLarger(0);
    });

    it('subscriptionDirectRulesAreDroppedAndOtherTargetsRepoint', 0, () => {
      const input: BuildConfigInput =
        makeBuildInput(makeParsedData(), ProxyMode.STANDARD, undefined);
      const yaml: string = ConfigBuilder.buildMihomoConfig(input);
      // A third-party DIRECT rule must never punch a hole in the shield.
      expect(yaml.indexOf('DOMAIN-SUFFIX,example.com,DIRECT')).assertEqual(-1);
      // Proxied targets still re-point to the exit group.
      expect(yaml.indexOf('DOMAIN-SUFFIX,openai.com,Muse · 出口"')).assertLarger(0);
    });

    it('exitGroupNeverListsDirectAndFailsClosed', 0, () => {
      // Standard mode with real targets: no DIRECT member.
      const withTargets: string = ConfigBuilder.buildMihomoConfig(
        makeBuildInput(makeParsedData(), ProxyMode.STANDARD, undefined));
      const exitStart: number = withTargets.indexOf('- name: "Muse · 出口"');
      expect(exitStart).assertLarger(-1);
      const exitBlock: string = withTargets.substring(exitStart,
        withTargets.indexOf('- name:', exitStart + 10));
      expect(exitBlock.indexOf('DIRECT')).assertEqual(-1);
      expect(exitBlock.indexOf('US-East-01')).assertLarger(0);

      // Empty subscription: fail closed through REJECT, never DIRECT.
      const emptyData: ParsedSubscriptionData = {
        proxies: [],
        groups: [],
        ruleProviders: [],
        rules: []
      };
      const emptyYaml: string = ConfigBuilder.buildMihomoConfig(
        makeBuildInput(emptyData, ProxyMode.STANDARD, undefined));
      expect(emptyYaml.indexOf('- name: "Muse · 出口"\n    type: select\n' +
        '    proxies:\n      - "REJECT"')).assertLarger(-1);
      expect(emptyYaml.indexOf('MATCH,Muse · 出口"')).assertLarger(0);
    });

    it('subscriptionGroupsNeverEmitDirectAndFailClosed', 0, () => {
      const nodes: Array<ProxyNode> = [
        makeNode('NodeA', 'a.example.com'),
        // Adversarial: a node literally named DIRECT must never resolve into
        // any generated group.
        makeNode('DIRECT', 'd.example.com')
      ];
      const leaky: ProxyGroup = {
        name: 'Leaky',
        type: 'select',
        members: ['DIRECT', 'NodeA'],
        now: ''
      };
      const onlyDirect: ProxyGroup = {
        name: 'OnlyDirect',
        type: 'select',
        members: ['DIRECT'],
        now: ''
      };
      // Adversarial: a subscription group named DIRECT would shadow the
      // builtin outbound, so it is never emitted as a group definition.
      const shadowGroup: ProxyGroup = {
        name: 'DIRECT',
        type: 'select',
        members: ['NodeA'],
        now: ''
      };
      const data: ParsedSubscriptionData = {
        proxies: nodes,
        groups: [leaky, onlyDirect, shadowGroup],
        ruleProviders: [],
        rules: []
      };
      const yaml: string = ConfigBuilder.buildMihomoConfig(
        makeBuildInput(data, ProxyMode.STANDARD, undefined));

      // The subscription group keeps its real member but NEVER DIRECT.
      const leakyStart: number = yaml.indexOf('- name: "Leaky"');
      expect(leakyStart).assertLarger(-1);
      const leakySection: string = yaml.substring(leakyStart);
      const nextGroup: number = leakySection.indexOf('- name:', 10);
      const leakyBlock: string = nextGroup > 0
        ? leakySection.substring(0, nextGroup) : leakySection;
      expect(leakyBlock.indexOf('"NodeA"')).assertLarger(-1);
      expect(leakyBlock.indexOf('DIRECT')).assertEqual(-1);

      // A group that only listed DIRECT fails closed through REJECT.
      expect(yaml.indexOf('- name: "OnlyDirect"\n    type: select\n' +
        '    proxies:\n      - "REJECT"')).assertLarger(-1);
      // The shadow group is not emitted at all.
      expect(yaml.indexOf('- name: "DIRECT"')).assertEqual(-1);
      // The DIRECT-named node never reaches the exit group.
      const exitStart: number = yaml.indexOf('- name: "Muse · 出口"');
      const exitSection: string = yaml.substring(exitStart,
        yaml.indexOf('- name:', exitStart + 10));
      expect(exitSection.indexOf('- "DIRECT"')).assertEqual(-1);
    });

    it('exitGroupListsRealNodesBeforeSubscriptionGroups', 0, () => {
      const yaml: string = ConfigBuilder.buildMihomoConfig(
        makeBuildInput(makeParsedData(), ProxyMode.STANDARD, undefined));
      const exitStart: number = yaml.indexOf('- name: "Muse · 出口"');
      expect(exitStart).assertLarger(-1);
      const exitSection: string = yaml.substring(exitStart);
      const nodeIdx: number = exitSection.indexOf('- "US-East-01"');
      const groupIdx: number = exitSection.indexOf('- "Nodes"');
      expect(nodeIdx).assertLarger(-1);
      expect(groupIdx).assertLarger(-1);
      // Concrete nodes are the default pick, never an airport-controlled group.
      expect(nodeIdx).assertLess(groupIdx);
    });

    it('quotesSpecialCharacterGroupNamesAndMembers', 0, () => {
      const trickyName: string = 'US, West #1: [LA] "edge"';
      const trickyGroup: string = 'Pool, A #1: [x] "q"';
      const group: ProxyGroup = {
        name: trickyGroup,
        type: 'select',
        members: [trickyName],
        now: ''
      };
      const data: ParsedSubscriptionData = {
        proxies: [makeQuotedNode(trickyName, 'tricky.example.com')],
        groups: [group],
        ruleProviders: [],
        rules: []
      };
      const yaml: string = ConfigBuilder.buildMihomoConfig(
        makeBuildInput(data, ProxyMode.STANDARD, undefined));
      // Group name + member survive as properly escaped double-quoted scalars.
      expect(yaml.indexOf('- name: "Pool, A #1: [x] \\"q\\""')).assertLarger(-1);
      expect(yaml.indexOf('- "US, West #1: [LA] \\"edge\\""')).assertLarger(-1);
    });

    it('rewriteChainGroupKeepsCommasInsideQuotedMembers', 0, () => {
      // A quoted member carrying `,`, `#`, `:`, `[`, `]` and `"` must survive
      // the ConfigBuilder rewrite of the composer's exit-group block intact.
      const trickyChain: string = 'Webshare | a | US, West #1: [LA] "edge"';
      const quotedChain: string = '"' + trickyChain
        .replace(/\\/g, '\\\\').replace(/"/g, '\\"') + '"';
      const chain: ChainConfigInjection = makeChainInjection();
      chain.extraGroupsYaml = [
        '- name: "Muse · 链式出口"',
        '  type: select',
        '  proxies: ["自动容灾优选", ' + quotedChain + ']'
      ];
      const yaml: string = ConfigBuilder.buildMihomoConfig(
        makeBuildInput(makeParsedData(), ProxyMode.CHAINED, chain));
      const exitStart: number = yaml.indexOf('- name: "Muse · 链式出口"');
      expect(exitStart).assertLarger(-1);
      const exitSection: string = yaml.substring(exitStart);
      const proxiesStart: number = exitSection.indexOf('proxies:');
      const proxiesEnd: number = exitSection.indexOf('\n', proxiesStart);
      const proxiesLine: string = exitSection.substring(proxiesStart, proxiesEnd);
      // P1-PROXY-8: no plain 1-hop auto-select group inside the chained exit.
      expect(proxiesLine).assertEqual('proxies: ["自动容灾优选", ' +
        '"Webshare | a | US, West #1: [LA] \\"edge\\""]');
    });

    it('museIsPinnedBeforeSubscriptionRules', 0, () => {
      const input: BuildConfigInput =
        makeBuildInput(makeParsedData(), ProxyMode.STANDARD, undefined);
      const yaml: string = ConfigBuilder.buildMihomoConfig(input);
      const rules: Array<string> = ruleLinesOf(yaml);
      const suffixIdx: number = indexOfRule(rules, 'DOMAIN-SUFFIX,muse.ai,Muse · 出口');
      const exactIdx: number = indexOfRule(rules, 'DOMAIN,muse.ai,Muse · 出口');
      const subIdx: number = indexOfRule(rules, 'DOMAIN-SUFFIX,openai.com');
      expect(suffixIdx).assertLarger(-1);
      expect(exactIdx).assertLarger(-1);
      expect(suffixIdx).assertLess(subIdx);
      expect(exactIdx).assertLess(subIdx);
    });

    it('udpStunQuicKillRulesFollowLanBypassesInStandardMode', 0, () => {
      const input: BuildConfigInput =
        makeBuildInput(makeParsedData(), ProxyMode.STANDARD, undefined);
      const yaml: string = ConfigBuilder.buildMihomoConfig(input);
      const rules: Array<string> = ruleLinesOf(yaml);
      const lanIdx: number = indexOfRule(rules, '192.168.0.0/16');
      const quicIdx: number = indexOfRule(rules, 'DST-PORT,443');
      const stunIdx: number = indexOfRule(rules, 'DST-PORT,3478');
      const turnIdx: number = indexOfRule(rules, 'DST-PORT,5349');
      const googleStunIdx: number = indexOfRule(rules, 'DST-PORT,19302');
      const udpIdx: number = indexOfRule(rules, 'NETWORK,UDP,REJECT');
      // QUIC/443 is on by default even without a chain injection.
      expect(quicIdx).assertLarger(lanIdx);
      expect(stunIdx).assertLarger(lanIdx);
      expect(turnIdx).assertLarger(lanIdx);
      expect(googleStunIdx).assertLarger(lanIdx);
      expect(udpIdx).assertLarger(lanIdx);
      // Catch-all UDP reject comes last among the kill rules.
      expect(udpIdx > quicIdx).assertTrue();
      expect(udpIdx > stunIdx).assertTrue();
    });

    it('groupSelectionPlacedFirst', 0, () => {
      const data: ParsedSubscriptionData = makeParsedData();
      const input: BuildConfigInput = makeBuildInput(data, ProxyMode.STANDARD, undefined);
      input.groupSelections.set('Nodes', 'JP-01');
      const yaml: string = ConfigBuilder.buildMihomoConfig(input);
      // The group block with JP-01 hoisted to the head of its proxies list.
      const groupIdx: number = yaml.indexOf('- name: "Nodes"');
      expect(groupIdx).assertLarger(0);
      const section: string = yaml.substring(groupIdx);
      const proxiesIdx: number = section.indexOf('proxies:');
      const firstItem: number = section.indexOf('- "JP-01"', proxiesIdx);
      expect(firstItem).assertLarger(proxiesIdx);
    });

    it('yamlV3ZeroIndentGroupMembersStayUniform', 0, () => {
      // Regression: Go yaml.v3 (MihomoNormalizeSubscription) emits group
      // members at the SAME indent as the `proxies:` key:
      //   - name: AI
      //     type: select
      //     proxies:
      //     - NodeA
      //     - NodeB
      // The old builder emitted subscription groups at 4 spaces after the
      // 2-space exit group, so mihomo's yaml.v3 failed at startup with
      // "did not find expected key".
      const nodes: Array<ProxyNode> = [
        makeNode('NodeA', 'a.example.com'),
        makeNode('NodeB', 'b.example.com')
      ];
      const aiGroup: ProxyGroup = {
        name: 'AI',
        type: 'select',
        members: ['NodeA', 'NodeB'],
        now: ''
      };
      const data: ParsedSubscriptionData = {
        proxies: nodes,
        groups: [aiGroup],
        ruleProviders: [],
        rules: ['MATCH,AI']
      };
      const input: BuildConfigInput =
        makeBuildInput(data, ProxyMode.STANDARD, undefined);
      const yaml: string = ConfigBuilder.buildMihomoConfig(input);

      // Every sequence item under `proxy-groups:` must share the exact same
      // 2-space indent (exit group + subscription group).
      const lines: Array<string> = yaml.split('\n');
      const groupItemIndents: Array<number> = [];
      let inGroups: boolean = false;
      let orphanMembers: number = 0;
      for (let i = 0; i < lines.length; i++) {
        const line: string = lines[i];
        const trimmed: string = line.trim();
        if (trimmed === 'proxy-groups:') {
          inGroups = true;
          continue;
        }
        if (inGroups && line.length > 0 && line.charAt(0) !== ' ') {
          inGroups = false;
        }
        if (!inGroups) {
          continue;
        }
        if (trimmed.startsWith('- name:')) {
          groupItemIndents.push(line.length - line.replace(/^\s+/, '').length);
        }
        // Raw yaml.v3 member lines must never leak into the generated YAML.
        if (trimmed === '- NodeA' || trimmed === '- NodeB') {
          orphanMembers++;
        }
      }
      expect(groupItemIndents.length).assertEqual(2);
      for (let i = 0; i < groupItemIndents.length; i++) {
        expect(groupItemIndents[i]).assertEqual(2);
      }
      expect(orphanMembers).assertEqual(0);

      // The subscription group is rebuilt with quoted members, not the raw
      // zero-indent lines, and its members align under `proxies:`.
      expect(yaml.indexOf('  - name: "AI"\n    type: select\n' +
        '    proxies:\n      - "NodeA"\n      - "NodeB"')).assertLarger(-1);
      // Node blocks under `proxies:` use the same 2-space base indent.
      expect(yaml.indexOf('\n  - name: NodeA')).assertLarger(0);
      expect(yaml.indexOf('\n    type: vless')).assertLarger(0);
    });
  });

  describe('proxyRecoveryPolicy', () => {
    it('isPortConflictErrorDetectsBindFailures', 0, () => {
      expect(isPortConflictError('listen tcp 127.0.0.1:17890: bind: address already in use'))
        .assertTrue();
      expect(isPortConflictError('listen tcp 127.0.0.1:19090: bind: address already in use'))
        .assertTrue();
      expect(isPortConflictError('bind: permission denied')).assertTrue();
      expect(isPortConflictError('EADDRINUSE')).assertTrue();
      expect(isPortConflictError('eaddrinuse: listen failed')).assertTrue();
      expect(isPortConflictError('Port In Use')).assertTrue();
      expect(isPortConflictError('ADDRESS ALREADY IN USE')).assertTrue();
    });

    it('isPortConflictErrorIgnoresUnrelatedFailures', 0, () => {
      expect(isPortConflictError('')).assertFalse();
      expect(isPortConflictError('kernel load failed: dlopen failed')).assertFalse();
      expect(isPortConflictError('controller not ready; retry')).assertFalse();
      expect(isPortConflictError('config write failed')).assertFalse();
      // 'bind' without the kernel's 'bind:' prefix is not a port conflict.
      expect(isPortConflictError('binding configuration invalid')).assertFalse();
    });

    it('shouldAutoRecoverOnlyWhenRunningIdleAndUnhealthy', 0, () => {
      // Healthy RUNNING kernel: the fast-path probe already succeeded.
      expect(shouldAutoRecoverKernel(ProxyRuntimeState.RUNNING, false, true, true)).assertFalse();
      // Probe failed, core not running, or both: every dead/frozen variant.
      expect(shouldAutoRecoverKernel(ProxyRuntimeState.RUNNING, false, false, true)).assertTrue();
      expect(shouldAutoRecoverKernel(ProxyRuntimeState.RUNNING, false, true, false)).assertTrue();
      expect(shouldAutoRecoverKernel(ProxyRuntimeState.RUNNING, false, false, false)).assertTrue();
    });

    it('shouldAutoRecoverNeverFightsBusyOrNonRunningStates', 0, () => {
      // A busy manager owns the lifecycle even when everything looks dead.
      expect(shouldAutoRecoverKernel(ProxyRuntimeState.RUNNING, true, false, false)).assertFalse();
      expect(shouldAutoRecoverKernel(ProxyRuntimeState.RUNNING, true, true, true)).assertFalse();
      // Non-RUNNING states never auto-recover.
      expect(shouldAutoRecoverKernel(ProxyRuntimeState.IDLE, false, false, false)).assertFalse();
      expect(shouldAutoRecoverKernel(ProxyRuntimeState.STARTING, false, false, false)).assertFalse();
      expect(shouldAutoRecoverKernel(ProxyRuntimeState.STOPPING, false, false, false)).assertFalse();
      expect(shouldAutoRecoverKernel(ProxyRuntimeState.ERROR, false, false, false)).assertFalse();
      expect(shouldAutoRecoverKernel(ProxyRuntimeState.ERROR, false, true, true)).assertFalse();
    });

    it('formatBatchRefreshSummaryAllPartialNone', 0, () => {
      expect(formatBatchRefreshSummary(3, 3)).assertEqual('已刷新全部 3 个订阅');
      expect(formatBatchRefreshSummary(1, 1)).assertEqual('已刷新全部 1 个订阅');
      expect(formatBatchRefreshSummary(2, 5)).assertEqual('已刷新 2/5 个订阅');
      expect(formatBatchRefreshSummary(1, 3)).assertEqual('已刷新 1/3 个订阅');
      expect(formatBatchRefreshSummary(0, 3)).assertEqual('订阅刷新失败');
      // A zero/negative total refreshed nothing: failure, not "all done".
      expect(formatBatchRefreshSummary(0, 0)).assertEqual('订阅刷新失败');
      expect(formatBatchRefreshSummary(-1, 3)).assertEqual('订阅刷新失败');
    });
  });

  describe('proxySettingsMigration', () => {
    it('migratesLegacyTinyPoolDefaultsToDeepPool', 0, async () => {
      const prefs: MemoryPrefs = new MemoryPrefs();
      const legacy: LegacyChainJson = { fallbackPoolSize: 5, maxSlotsPerSharedHost: 2 };
      await prefs.putString('proxy.chain_advanced', JSON.stringify(legacy));
      const store: ProxySettingsStore =
        new ProxySettingsStore(prefs, new PassthroughVault(), null);
      const snap = await store.loadAll();
      // Existing installs heal to the 60-slot / 4-per-host defaults.
      expect(snap.chainAdvanced.fallbackPoolSize).assertEqual(60);
      expect(snap.chainAdvanced.maxSlotsPerSharedHost).assertEqual(4);
      // The responsive default cooldown is part of the same defaults.
      expect(snap.chainAdvanced.switchCooldownSeconds).assertEqual(180);
    });

    it('keepsDeliberateCustomPoolValues', 0, async () => {
      const prefs: MemoryPrefs = new MemoryPrefs();
      const custom: LegacyChainJson = { fallbackPoolSize: 30, maxSlotsPerSharedHost: 3 };
      await prefs.putString('proxy.chain_advanced', JSON.stringify(custom));
      const store: ProxySettingsStore =
        new ProxySettingsStore(prefs, new PassthroughVault(), null);
      const snap = await store.loadAll();
      expect(snap.chainAdvanced.fallbackPoolSize).assertEqual(30);
      expect(snap.chainAdvanced.maxSlotsPerSharedHost).assertEqual(3);
    });
  });
}
