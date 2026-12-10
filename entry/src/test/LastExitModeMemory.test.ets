/**
 * LastExitModeMemory.test.ets — Iter 51 sticky last-exit memory contract.
 *
 * Pins the user requirement `上一次退出使用哪个模式就要保留记忆，无痕也要
 * 保留，不要乱切换`:
 *  - all four remembered proxy modes (direct / standard / chained / legacy
 *    missing key) resolve to the exact cold-start requirement;
 *  - only an explicit matching Wi-Fi SSID automation rule on a DIFFERENT
 *    network may override the memory;
 *  - incognito `'1'` / `'0'` parsing is strict, and a missing key (legacy)
 *    restores a normal account;
 *  - every corrupt / display-text value degrades to UNKNOWN instead of
 *    inventing a mode.
 *
 * Pure logic only — no device, no network, no real preferences.
 */

import { describe, it, expect } from '@ohos/hypium';
import { ProxyMode } from '../main/ets/contracts/ProxyContracts';
import {
  hasLastExitMode,
  LastExitRequirement,
  LastProxyMode,
  LAST_PROXY_MODE_CHAINED,
  LAST_PROXY_MODE_DIRECT,
  LAST_PROXY_MODE_STANDARD,
  lastProxyModeForChainEnabled,
  parseLastProxyMode,
  parseLastSessionIncognito,
  resolveLastExitRequirement,
  serializeLastProxyMode,
  serializeLastSessionIncognito,
  shouldAutomationOverrideLastExit
} from '../main/ets/app/LastExitMemory';

export default function lastExitModeMemoryTest() {
  describe('lastExitProxyMode', () => {

    it('parsesEveryCanonicalToken', 0, () => {
      expect(parseLastProxyMode(LAST_PROXY_MODE_DIRECT)).assertEqual(LastProxyMode.DIRECT);
      expect(parseLastProxyMode(LAST_PROXY_MODE_STANDARD)).assertEqual(LastProxyMode.STANDARD);
      expect(parseLastProxyMode(LAST_PROXY_MODE_CHAINED)).assertEqual(LastProxyMode.CHAINED);
      // Trimming + case folding keeps a hand-edited prefs value usable.
      expect(parseLastProxyMode('  Chained ')).assertEqual(LastProxyMode.CHAINED);
      expect(parseLastProxyMode('DIRECT')).assertEqual(LastProxyMode.DIRECT);
    });

    it('legacyMissingOrCorruptKeyFallsBackToUnknown', 0, () => {
      // A fresh install / upgrade has no key: the old settings+automation
      // policy must keep deciding exactly as before.
      expect(parseLastProxyMode('')).assertEqual(LastProxyMode.UNKNOWN);
      expect(parseLastProxyMode('unknown')).assertEqual(LastProxyMode.UNKNOWN);
      expect(parseLastProxyMode('链式代理')).assertEqual(LastProxyMode.UNKNOWN);
      expect(parseLastProxyMode('true')).assertEqual(LastProxyMode.UNKNOWN);
      expect(hasLastExitMode(parseLastProxyMode(''))).assertFalse();
    });

    it('serializesOnlyCanonicalAsciiTokens', 0, () => {
      expect(serializeLastProxyMode(ProxyMode.DIRECT)).assertEqual('direct');
      expect(serializeLastProxyMode(ProxyMode.STANDARD)).assertEqual('standard');
      expect(serializeLastProxyMode(ProxyMode.CHAINED)).assertEqual('chained');
      expect(lastProxyModeForChainEnabled(true)).assertEqual('chained');
      expect(lastProxyModeForChainEnabled(false)).assertEqual('standard');
    });

    it('directMemoryRestoresIntentionalDirect', 0, () => {
      const requirement: LastExitRequirement =
        resolveLastExitRequirement(LastProxyMode.DIRECT);
      expect(requirement.recognized).assertTrue();
      expect(requirement.required).assertFalse();
      expect(requirement.targetMode).assertEqual(ProxyMode.DIRECT);
    });

    it('standardMemoryRestoresStandardNotChained', 0, () => {
      // The exact user complaint: a saved landing server must NOT flip the
      // remembered STANDARD mode to CHAINED on the next launch.
      const requirement: LastExitRequirement =
        resolveLastExitRequirement(LastProxyMode.STANDARD);
      expect(requirement.recognized).assertTrue();
      expect(requirement.required).assertTrue();
      expect(requirement.targetMode).assertEqual(ProxyMode.STANDARD);
    });

    it('chainedMemoryRestoresChained', 0, () => {
      const requirement: LastExitRequirement =
        resolveLastExitRequirement(LastProxyMode.CHAINED);
      expect(requirement.recognized).assertTrue();
      expect(requirement.required).assertTrue();
      expect(requirement.targetMode).assertEqual(ProxyMode.CHAINED);
    });

    it('legacyUnknownMemoryKeepsExistingPolicy', 0, () => {
      const requirement: LastExitRequirement =
        resolveLastExitRequirement(LastProxyMode.UNKNOWN);
      expect(requirement.recognized).assertFalse();
      expect(requirement.required).assertFalse();
    });
  });

  describe('lastExitAutomationOverride', () => {

    it('sameNetworkAlwaysHonorsMemory', 0, () => {
      // Even an explicit SSID rule cannot flip the mode while the device is
      // still on the network the user chose it on.
      expect(shouldAutomationOverrideLastExit(LastProxyMode.STANDARD, true, true,
        'wifi:home', 'wifi:home')).assertFalse();
      expect(shouldAutomationOverrideLastExit(LastProxyMode.CHAINED, true, true,
        'cellular', 'cellular')).assertFalse();
    });

    it('automationOffAlwaysHonorsMemory', 0, () => {
      expect(shouldAutomationOverrideLastExit(LastProxyMode.DIRECT, false, true,
        'wifi:home', 'wifi:office')).assertFalse();
      expect(shouldAutomationOverrideLastExit(LastProxyMode.CHAINED, false, true,
        '', 'cellular')).assertFalse();
    });

    it('genericDefaultActionNeverOverrides', 0, () => {
      // No explicit SSID rule matched (defaultWifiAction / cellularAction):
      // the last-exit mode wins even on a different network.
      expect(shouldAutomationOverrideLastExit(LastProxyMode.STANDARD, true, false,
        'wifi:home', 'wifi:office')).assertFalse();
      expect(shouldAutomationOverrideLastExit(LastProxyMode.CHAINED, true, false,
        'wifi:home', 'cellular')).assertFalse();
    });

    it('explicitRuleOnDifferentNetworkOverrides', 0, () => {
      expect(shouldAutomationOverrideLastExit(LastProxyMode.STANDARD, true, true,
        'wifi:home', 'wifi:office')).assertTrue();
      expect(shouldAutomationOverrideLastExit(LastProxyMode.DIRECT, true, true,
        'wifi:home', 'cellular')).assertTrue();
      // A missing persisted network key counts as different: a first launch
      // after the upgrade can still honor an explicit rule.
      expect(shouldAutomationOverrideLastExit(LastProxyMode.CHAINED, true, true,
        '', 'wifi:office')).assertTrue();
    });

    it('unknownMemoryIsNeverOverriddenByAccident', 0, () => {
      // Legacy install: the caller keeps its old automation path, but this
      // helper must not claim an override it does not need.
      expect(shouldAutomationOverrideLastExit(LastProxyMode.UNKNOWN, true, true,
        'wifi:home', 'wifi:office')).assertFalse();
    });
  });

  describe('lastExitIncognito', () => {

    it('strictlyParsesOnFlag', 0, () => {
      expect(parseLastSessionIncognito('1')).assertTrue();
      expect(parseLastSessionIncognito(' 1 ')).assertTrue();
      expect(parseLastSessionIncognito('0')).assertFalse();
      expect(parseLastSessionIncognito('')).assertFalse();
      expect(parseLastSessionIncognito('true')).assertFalse();
      expect(parseLastSessionIncognito('incognito')).assertFalse();
    });

    it('serializesOnOff', 0, () => {
      expect(serializeLastSessionIncognito(true)).assertEqual('1');
      expect(serializeLastSessionIncognito(false)).assertEqual('0');
      expect(parseLastSessionIncognito(serializeLastSessionIncognito(true))).assertTrue();
      expect(parseLastSessionIncognito(serializeLastSessionIncognito(false))).assertFalse();
    });

    it('fourColdStartCombinationsAreUnambiguous', 0, () => {
      // (proxy mode memory, incognito memory) -> resolved boot contract.
      // direct + normal.
      expect(resolveLastExitRequirement(parseLastProxyMode('direct')).targetMode)
        .assertEqual(ProxyMode.DIRECT);
      expect(parseLastSessionIncognito('0')).assertFalse();
      // standard + normal.
      expect(resolveLastExitRequirement(parseLastProxyMode('standard')).targetMode)
        .assertEqual(ProxyMode.STANDARD);
      expect(parseLastSessionIncognito('0')).assertFalse();
      // chained + incognito (incognito is account identity, independent of the
      // proxy mode; the chain memory must still survive).
      expect(resolveLastExitRequirement(parseLastProxyMode('chained')).targetMode)
        .assertEqual(ProxyMode.CHAINED);
      expect(parseLastSessionIncognito('1')).assertTrue();
      // legacy missing proxy key + missing incognito key -> old behavior +
      // normal account.
      expect(resolveLastExitRequirement(parseLastProxyMode('')).recognized).assertFalse();
      expect(parseLastSessionIncognito('')).assertFalse();
    });
  });
}
