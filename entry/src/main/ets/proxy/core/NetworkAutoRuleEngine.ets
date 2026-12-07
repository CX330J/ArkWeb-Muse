/**
 * NetworkAutoRuleEngine.ets — pure, deterministic Wi-Fi SSID & cellular
 * automation policy. 100% unit-testable: no imports of Kit APIs, no I/O,
 * no clocks — every function takes its inputs as parameters.
 *
 * Evaluation order (first hit wins):
 *  1. Automation globally disabled -> KEEP (nothing matched).
 *  2. Manual override protection: when the user manually enabled/disabled or
 *     switched mode on THIS network (manualOverrideNetworkKey equals the
 *     environment's networkKey), automation must not fight the user ->
 *     KEEP with suppressedByManualOverride.
 *  3. Wi-Fi: iterate enabled ssidRules in order; the first pattern match
 *     wins. No rule matched -> defaultWifiAction.
 *  4. Cellular / Ethernet / Offline: their dedicated config actions.
 *
 * SSID matching is case-insensitive after trimming both sides. WILDCARD
 * matching is implemented with a bounded DP scan (`*` = any run incl. empty,
 * `?` = exactly one char) — no RegExp is built from user input, so a pattern
 * like `*a*a*a*a*a*a*a*b` cannot trigger regex backtracking blowups.
 */

import {
  AutomationDecision,
  NetworkAutoAction,
  NetworkAutomationConfig,
  NetworkEnvironmentSnapshot,
  NetworkTransportType,
  SsidMatchMode,
  WifiSsidRule
} from '../../contracts/NetworkAutomationContracts';

/** Sentinel SSID used in networkKey when the SSID cannot be read. */
export const UNKNOWN_SSID_PLACEHOLDER: string = '<unknown>';

/** Normalize an SSID/pattern for comparison: trim + lowercase. */
function normSsid(value: string): string {
  return value.trim().toLowerCase();
}

/**
 * Shell-style wildcard match with `*` (any run, incl. empty) and `?`
 * (any single char). Iterative two-pointer DP: O(len(pattern)*len(text))
 * time, O(1) extra space, no regex — safe for arbitrary user patterns.
 */
export function wildcardMatch(text: string, pattern: string): boolean {
  const t: string = text;
  const p: string = pattern;
  let ti: number = 0;
  let pi: number = 0;
  let starPi: number = -1;
  let starTi: number = 0;
  while (ti < t.length) {
    if (pi < p.length && (p.charAt(pi) === '?' || p.charAt(pi) === t.charAt(ti))) {
      ti++;
      pi++;
    } else if (pi < p.length && p.charAt(pi) === '*') {
      starPi = pi;
      starTi = ti;
      pi++;
    } else if (starPi >= 0) {
      // Backtrack into the last '*': let it swallow one more character.
      pi = starPi + 1;
      starTi++;
      ti = starTi;
    } else {
      return false;
    }
  }
  while (pi < p.length && p.charAt(pi) === '*') {
    pi++;
  }
  return pi === p.length;
}

/**
 * Match an SSID against a pattern in the given mode.
 * Both sides are trimmed and lowercased first, so `Home_*` matches
 * `home_lab_5g`. An empty pattern matches only an empty SSID (EXACT mode),
 * i.e. never matches real SSIDs — safe default.
 */
export function matchSsidPattern(ssid: string, pattern: string, mode: SsidMatchMode): boolean {
  const s: string = normSsid(ssid);
  const pat: string = normSsid(pattern);
  if (mode === SsidMatchMode.EXACT) {
    return s === pat;
  }
  if (mode === SsidMatchMode.PREFIX) {
    return pat.length > 0 && s.startsWith(pat);
  }
  if (mode === SsidMatchMode.CONTAINS) {
    return pat.length > 0 && s.indexOf(pat) >= 0;
  }
  if (mode === SsidMatchMode.WILDCARD) {
    return wildcardMatch(s, pat);
  }
  return false;
}

/** Build the deterministic network identity key for a snapshot's transport. */
export function buildNetworkKey(transport: NetworkTransportType, ssid: string): string {
  if (transport === NetworkTransportType.WIFI) {
    const trimmed: string = ssid.trim();
    return 'wifi:' + (trimmed.length > 0 ? trimmed : UNKNOWN_SSID_PLACEHOLDER);
  }
  if (transport === NetworkTransportType.CELLULAR) {
    return 'cellular';
  }
  if (transport === NetworkTransportType.ETHERNET) {
    return 'ethernet';
  }
  if (transport === NetworkTransportType.OFFLINE) {
    return 'offline';
  }
  return 'unknown';
}

/** Default config: automation OFF until the user enables it or adds rules. */
export function createDefaultAutomationConfig(): NetworkAutomationConfig {
  return {
    enabled: false,
    respectManualOverrideUntilNetworkChanges: true,
    cellularAction: NetworkAutoAction.ENABLE_STANDARD,
    defaultWifiAction: NetworkAutoAction.KEEP,
    ethernetAction: NetworkAutoAction.KEEP,
    offlineAction: NetworkAutoAction.KEEP,
    ssidRules: []
  };
}

/**
 * Evaluate the automation policy for one network snapshot.
 * Pure function: same (config, env, overrideKey) triple always yields the
 * same decision, and no input is mutated.
 */
export function evaluateNetworkPolicy(config: NetworkAutomationConfig,
  env: NetworkEnvironmentSnapshot, manualOverrideNetworkKey: string): AutomationDecision {
  const base: AutomationDecision = {
    matched: false,
    ruleLabel: '',
    action: NetworkAutoAction.KEEP,
    suppressedByManualOverride: false,
    networkKey: env.networkKey
  };
  if (!config.enabled) {
    return base;
  }
  // Manual override protection: the user acted on THIS network; their choice
  // stands until the device leaves it. Returning KEEP (with the flag set)
  // tells the caller to do nothing this round.
  if (config.respectManualOverrideUntilNetworkChanges &&
    manualOverrideNetworkKey.length > 0 &&
    manualOverrideNetworkKey === env.networkKey) {
    const suppressed: AutomationDecision = base;
    suppressed.suppressedByManualOverride = true;
    return suppressed;
  }
  if (env.transport === NetworkTransportType.WIFI) {
    for (let i = 0; i < config.ssidRules.length; i++) {
      const rule: WifiSsidRule = config.ssidRules[i];
      if (!rule.enabled) {
        continue;
      }
      if (matchSsidPattern(env.ssid, rule.pattern, rule.matchMode)) {
        const hit: AutomationDecision = base;
        hit.matched = true;
        hit.ruleLabel = 'Wi-Fi: ' + rule.pattern;
        hit.action = rule.action;
        return hit;
      }
    }
    const fallback: AutomationDecision = base;
    fallback.action = config.defaultWifiAction;
    return fallback;
  }
  if (env.transport === NetworkTransportType.CELLULAR) {
    const cellular: AutomationDecision = base;
    cellular.action = config.cellularAction;
    return cellular;
  }
  if (env.transport === NetworkTransportType.ETHERNET) {
    const ethernet: AutomationDecision = base;
    ethernet.action = config.ethernetAction;
    return ethernet;
  }
  if (env.transport === NetworkTransportType.OFFLINE) {
    const offline: AutomationDecision = base;
    offline.action = config.offlineAction;
    return offline;
  }
  // UNKNOWN transport: conservative KEEP.
  return base;
}
