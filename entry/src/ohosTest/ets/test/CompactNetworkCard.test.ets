/**
 * CompactNetworkCard.test.ets — ultra-compact NetworkAutomationCard contract.
 *
 * The card's collapsed state is ONE ~40vp row: `网络切换` + a live pill
 * (`Wi-Fi → 链式` / `蜂窝 → 链式` / `已关闭`) + the guarded master toggle +
 * `规则 ▾`. Its two pure decision surfaces are pinned here so a later layout
 * tweak cannot silently break the wording or the AA contrast:
 *
 *  - compact pill text derived from the SAME `resolveNetworkAction` the card
 *    renders (OFF wins; transport and action use the short words);
 *  - every ink/surface pair used by the compact header and the rule rows
 *    clears WCAG AA (>= 4.5:1) in light AND dark mode;
 *  - the shared compact-widget touch band never drops below 36vp and stays
 *    centered on the dense visual (chip / segment / switch).
 *
 * Pure logic only: no Kit API, no device, no network.
 *
 * Mirrored pair: entry/src/test/CompactNetworkCard.test.ets and
 * entry/src/ohosTest/ets/test/CompactNetworkCard.test.ets — keep both in
 * sync; only the import paths differ.
 */

import { describe, it, expect } from '@ohos/hypium';
import {
  contrastRatio,
  ProxyUiColors,
  resolveNetworkAction,
  UiNetworkAutoAction,
  UiNetworkAutomationState,
  UiNetworkEnv,
  UiWifiSsidRule
} from '../../../main/ets/ui/proxy/ProxyUiModels';
import {
  MIN_TOUCH_BAND_VP,
  TOGGLE_VISUAL_HEIGHT,
  touchBandHeight,
  touchBandOffsetY
} from '../../../main/ets/ui/proxy/ProxyUiWidgets';

/** Typed automation-state fixture (defaults match defaultAutomationState). */
function stateOf(enabled: boolean, cellular: UiNetworkAutoAction,
  wifiDefault: UiNetworkAutoAction, rules: Array<UiWifiSsidRule>): UiNetworkAutomationState {
  const state: UiNetworkAutomationState = {
    enabled: enabled,
    respectManualOverrideUntilNetworkChanges: true,
    cellularAction: cellular,
    defaultWifiAction: wifiDefault,
    ethernetAction: 'keep',
    offlineAction: 'disable_proxy',
    ssidRules: rules,
    lastDecisionText: ''
  };
  return state;
}

/** Typed live-env fixture. */
function envOf(transport: string, ssid: string, online: boolean): UiNetworkEnv {
  const env: UiNetworkEnv = {
    transport: 'unknown',
    ssid: ssid,
    networkKey: '',
    online: online
  };
  if (transport === 'wifi') {
    env.transport = 'wifi';
  } else if (transport === 'cellular') {
    env.transport = 'cellular';
  } else if (transport === 'ethernet') {
    env.transport = 'ethernet';
  } else if (transport === 'offline') {
    env.transport = 'offline';
  }
  return env;
}

/** Short transport word — must mirror NetworkAutomationCard.compactTransportLabel. */
function compactTransportLabel(env: UiNetworkEnv): string {
  if (env.transport === 'wifi') {
    return 'Wi-Fi';
  }
  if (env.transport === 'cellular') {
    return '蜂窝';
  }
  if (env.transport === 'ethernet') {
    return '以太网';
  }
  if (env.transport === 'offline') {
    return '离线';
  }
  return '网络';
}

/** Short action word — must mirror NetworkAutomationCard.compactActionLabel. */
function compactActionLabel(action: UiNetworkAutoAction): string {
  if (action === 'disable_proxy') {
    return '直连';
  }
  if (action === 'enable_standard') {
    return '标准';
  }
  if (action === 'enable_chained') {
    return '链式';
  }
  return '保持';
}

/** Compact pill text — must mirror NetworkAutomationCard.compactPillText. */
function compactPillText(state: UiNetworkAutomationState, env: UiNetworkEnv): string {
  if (!state.enabled) {
    return '已关闭';
  }
  return compactTransportLabel(env) + ' → ' +
    compactActionLabel(resolveNetworkAction(state, env));
}

/** AA-safe success pill ink — must mirror NetworkAutomationCard.pillInkColor. */
function pillInkColor(dark: boolean): string {
  return dark ? '#4ADE80' : '#166534';
}

/** AA-safe rule chip ink — must mirror NetworkAutomationCard.actionColorFor. */
function actionColorFor(action: UiNetworkAutoAction, dark: boolean): string {
  if (action === 'disable_proxy') {
    return ProxyUiColors.chipRestText(dark);
  }
  if (action === 'enable_standard') {
    return dark ? '#93C5FD' : '#0A59F7';
  }
  if (action === 'enable_chained') {
    return dark ? '#FBBF24' : '#92400E';
  }
  return ProxyUiColors.textTertiary(dark);
}

function noRules(): Array<UiWifiSsidRule> {
  const rules: Array<UiWifiSsidRule> = [];
  return rules;
}

export default function compactNetworkCardTest() {
  describe('compactNetworkCard', () => {
    describe('collapsedPill', () => {
      it('disabledShowsClosed', 0, () => {
        const state: UiNetworkAutomationState = stateOf(false, 'enable_chained',
          'enable_chained', noRules());
        expect(compactPillText(state, envOf('wifi', 'Home', true))).assertEqual('已关闭');
        expect(compactPillText(state, envOf('cellular', '', true))).assertEqual('已关闭');
      });

      it('wifiResolvesChain', 0, () => {
        const state: UiNetworkAutomationState = stateOf(true, 'enable_chained',
          'enable_chained', noRules());
        expect(compactPillText(state, envOf('wifi', 'Home', true))).assertEqual('Wi-Fi → 链式');
      });

      it('cellularResolvesChain', 0, () => {
        const state: UiNetworkAutomationState = stateOf(true, 'enable_chained',
          'keep', noRules());
        expect(compactPillText(state, envOf('cellular', '', true))).assertEqual('蜂窝 → 链式');
      });

      it('ssidRuleBeatsDefault', 0, () => {
        const rule: UiWifiSsidRule = {
          id: 'r1',
          pattern: 'Home',
          matchMode: 'exact',
          action: 'disable_proxy',
          enabled: true,
          note: ''
        };
        const rules: Array<UiWifiSsidRule> = [rule];
        const state: UiNetworkAutomationState = stateOf(true, 'enable_chained',
          'enable_chained', rules);
        expect(compactPillText(state, envOf('wifi', 'Home', true))).assertEqual('Wi-Fi → 直连');
        // Another SSID falls through to the default action.
        expect(compactPillText(state, envOf('wifi', 'Cafe', true))).assertEqual('Wi-Fi → 链式');
      });

      it('offlineAndUnknownWords', 0, () => {
        const state: UiNetworkAutomationState = stateOf(true, 'keep', 'keep', noRules());
        expect(compactPillText(state, envOf('offline', '', false))).assertEqual('离线 → 直连');
        expect(compactPillText(state, envOf('unknown', '', false))).assertEqual('网络 → 保持');
      });
    });

    describe('compactHeaderContrast', () => {
      it('livePillMeetsAaInBothModes', 0, () => {
        expect(contrastRatio(pillInkColor(false), ProxyUiColors.successSoft(false)) >= 4.5)
          .assertTrue();
        expect(contrastRatio(pillInkColor(true), ProxyUiColors.successSoft(true)) >= 4.5)
          .assertTrue();
        expect(contrastRatio(ProxyUiColors.textTertiary(false),
          ProxyUiColors.chipRest(false)) >= 4.5).assertTrue();
        expect(contrastRatio(ProxyUiColors.textTertiary(true),
          ProxyUiColors.chipRest(true)) >= 4.5).assertTrue();
      });

      it('titleAndChevronMeetAaOnCard', 0, () => {
        expect(contrastRatio(ProxyUiColors.text(false), ProxyUiColors.card(false)) >= 4.5)
          .assertTrue();
        expect(contrastRatio(ProxyUiColors.text(true), ProxyUiColors.card(true)) >= 4.5)
          .assertTrue();
        expect(contrastRatio(ProxyUiColors.primary(false), ProxyUiColors.card(false)) >= 4.5)
          .assertTrue();
        expect(contrastRatio(ProxyUiColors.primary(true), ProxyUiColors.card(true)) >= 4.5)
          .assertTrue();
      });

      it('ruleChipInkMeetsAaOnChipRest', 0, () => {
        const actions: Array<UiNetworkAutoAction> = ['keep', 'disable_proxy',
          'enable_standard', 'enable_chained'];
        for (let i = 0; i < actions.length; i++) {
          expect(contrastRatio(actionColorFor(actions[i], false),
            ProxyUiColors.chipRest(false)) >= 4.5).assertTrue();
          expect(contrastRatio(actionColorFor(actions[i], true),
            ProxyUiColors.chipRest(true)) >= 4.5).assertTrue();
        }
      });

      it('ruleDeleteInkMeetsAaOnField', 0, () => {
        expect(contrastRatio('#B91C1C', ProxyUiColors.field(false)) >= 4.5).assertTrue();
        expect(contrastRatio('#F87171', ProxyUiColors.field(true)) >= 4.5).assertTrue();
      });
    });

    describe('touchBand', () => {
      it('minimumBandIs36Vp', 0, () => {
        expect(MIN_TOUCH_BAND_VP).assertEqual(36);
        expect(touchBandHeight(30)).assertEqual(36);
        expect(touchBandHeight(28)).assertEqual(36);
        expect(touchBandHeight(32)).assertEqual(36);
      });

      it('tallControlsKeepNaturalHeight', 0, () => {
        expect(touchBandHeight(36)).assertEqual(36);
        expect(touchBandHeight(44)).assertEqual(44);
        expect(touchBandOffsetY(36)).assertEqual(0);
        expect(touchBandOffsetY(44)).assertEqual(0);
      });

      it('offsetCentersBandOnCompactVisual', 0, () => {
        expect(touchBandOffsetY(30)).assertEqual(-3);
        expect(touchBandOffsetY(28)).assertEqual(-4);
        expect(touchBandOffsetY(32)).assertEqual(-2);
        // visual + 2 * |offset| === band height (the band stays centered).
        expect(30 + 2 * Math.abs(touchBandOffsetY(30))).assertEqual(touchBandHeight(30));
        expect(28 + 2 * Math.abs(touchBandOffsetY(28))).assertEqual(touchBandHeight(28));
      });

      it('switchAndChipBandsClearMinimum', 0, () => {
        expect(touchBandHeight(TOGGLE_VISUAL_HEIGHT)).assertEqual(36);
        expect(touchBandOffsetY(TOGGLE_VISUAL_HEIGHT)).assertEqual(-8);
        expect(touchBandHeight(30)).assertEqual(36);
      });
    });
  });
}
