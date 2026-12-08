/**
 * Iteration3PerfUx.test.ets — 120 Hz performance, recovery and design-system
 * acceptance pins.
 *
 * Covers:
 *  - traffic-only refresh keeps the `nodes` / `subscriptions` /
 *    `chainedEligibleNames` array identities (no 5 s re-sort storm);
 *  - hub-closed publish gate ignores traffic-only changes but never misses a
 *    visible proxy/gate change;
 *  - loading-screen init-recovery predicate (`!initialized && error`);
 *  - unified caption / pill contrast >= 4.5:1 in light and dark mode;
 *  - ProxyUiColors neutral tokens delegate to DesignTokens;
 *  - dual-mode hero labels (普通 · Clash / 链式出口 / 直连), with a
 *    user-configured landing name appended dynamically;
 *  - injected web scripts attach no scroll listeners and keep the title
 *    MutationObserver targeted + debounced.
 *
 * Pure logic only: no Kit API, no device, no network.
 *
 * Mirrored pair: entry/src/test/Iteration3PerfUx.test.ets and
 * entry/src/ohosTest/ets/test/Iteration3PerfUx.test.ets — keep both in sync;
 * only the import paths differ.
 */

import { describe, it, expect } from '@ohos/hypium';
import {
  ProxyMode,
  ProxyNode,
  ProxyRuntimeState,
  RegionTier,
  SubscriptionRecord
} from '../../../main/ets/contracts/ProxyContracts';
import {
  ProxyUiPublishSignals,
  reuseOrRebuildNodeList,
  shouldPublishWhileHubHidden,
  shouldRebuildNodeList,
  shouldShowInitRecovery,
  stabilizeNames,
  stabilizeSubscriptions,
  StableSubscriptionList
} from '../../../main/ets/app/CoordinatorHelpers';
import {
  CARD_BORDER,
  CARD_RADIUS,
  getPalette,
  Palette
} from '../../../main/ets/ui/theme/DesignTokens';
import {
  ProxyUiColors,
  contrastRatio,
  delayStatusFill,
  readableForegroundOn,
  relativeLuminance
} from '../../../main/ets/ui/proxy/ProxyUiModels';
import {
  heroModeColor,
  heroModeLabel,
  heroModePillBackground
} from '../../../main/ets/ui/proxy/ProxyTabView';
import { PROFILE_ACCENT_PALETTE } from '../../../main/ets/fingerprint/UsPersonaPresets';
import {
  HOVER_FIX_JS,
  SCROLL_PERF_JS,
  WEB_NOTIFICATION_BRIDGE_JS
} from '../../../main/ets/web/WebEnhancementScripts';

/** Minimal typed node fixture. */
function makeNode(name: string, delayMs: number): ProxyNode {
  const node: ProxyNode = {
    name: name,
    type: 'vless',
    server: name + '.example.com',
    port: 443,
    lines: [],
    airport: 'unit-test',
    regionCode: 'US',
    regionLabel: 'US Region',
    regionTier: RegionTier.SUPPORTED,
    isNativeTag: false,
    delayMs: delayMs,
    alive: delayMs > 0
  };
  return node;
}

/** Minimal typed subscription fixture. */
function makeSub(id: string, name: string, nodeCount: number): SubscriptionRecord {
  const record: SubscriptionRecord = {
    id: id,
    name: name,
    url: 'https://airport.example.com/sub?token=secret',
    updatedAt: 1000,
    nodeCount: nodeCount,
    updateIntervalHours: 24,
    active: true
  };
  return record;
}

/** Neutral publish-signal fixture; mutate one field per assertion. */
function makeSignals(): ProxyUiPublishSignals {
  const signals: ProxyUiPublishSignals = {
    state: ProxyRuntimeState.RUNNING,
    mode: ProxyMode.STANDARD,
    activeNode: 'a',
    verifiedExitReady: true,
    lastError: '',
    gateReady: true,
    gateStatusText: '',
    gateError: '',
    proxyRequired: true,
    autoSelecting: false,
    batchTesting: false,
    pingingNodeName: ''
  };
  return signals;
}

/** Field copy that SHARES the array references (stable-reference scenario). */
function cloneSignals(base: ProxyUiPublishSignals): ProxyUiPublishSignals {
  const copy: ProxyUiPublishSignals = {
    state: base.state,
    mode: base.mode,
    activeNode: base.activeNode,
    verifiedExitReady: base.verifiedExitReady,
    lastError: base.lastError,
    gateReady: base.gateReady,
    gateStatusText: base.gateStatusText,
    gateError: base.gateError,
    proxyRequired: base.proxyRequired,
    autoSelecting: base.autoSelecting,
    batchTesting: base.batchTesting,
    pingingNodeName: base.pingingNodeName
  };
  return copy;
}

export default function iteration3PerfUxTest() {
  describe('iteration3PerfUx', () => {
    // ------------------------------------------------------------------
    // Stable references — traffic-only ticks must not invalidate arrays
    // ------------------------------------------------------------------
    describe('stableReferenceProjection', () => {
      it('trafficOnlyTickKeepsNodesArrayIdentity', 0, () => {
        const loaded: Array<ProxyNode> = [makeNode('a', -1), makeNode('b', -1)];
        const first: Array<ProxyNode> =
          reuseOrRebuildNodeList([], null, null, loaded, new Map<string, number>());
        expect(first.length).assertEqual(2);

        // A traffic-only tick re-reads the SAME loaded reference and an
        // equivalent (but freshly built) empty delay map.
        const again: Array<ProxyNode> = reuseOrRebuildNodeList(first, loaded,
          new Map<string, number>(), loaded, new Map<string, number>());
        expect(again === first).assertTrue();
      });

      it('changedDelayRebuildsNodes', 0, () => {
        const loaded: Array<ProxyNode> = [makeNode('a', -1)];
        const first: Array<ProxyNode> =
          reuseOrRebuildNodeList([], null, null, loaded, new Map<string, number>());
        const delays: Map<string, number> = new Map<string, number>();
        delays.set('a', 88);
        const rebuilt: Array<ProxyNode> =
          reuseOrRebuildNodeList(first, loaded, new Map<string, number>(), loaded, delays);
        expect(rebuilt === first).assertFalse();
        expect(rebuilt[0].delayMs).assertEqual(88);
        expect(rebuilt[0].alive).assertTrue();
      });

      it('newLoadedPoolRebuildsNodes', 0, () => {
        const loaded: Array<ProxyNode> = [makeNode('a', -1)];
        const first: Array<ProxyNode> =
          reuseOrRebuildNodeList([], null, null, loaded, new Map<string, number>());
        const nextLoaded: Array<ProxyNode> = [makeNode('a', -1), makeNode('b', -1)];
        const rebuilt: Array<ProxyNode> = reuseOrRebuildNodeList(first, loaded,
          new Map<string, number>(), nextLoaded, new Map<string, number>());
        expect(rebuilt === first).assertFalse();
        expect(rebuilt.length).assertEqual(2);
      });

      it('shouldRebuildNodeListDecision', 0, () => {
        const loaded: Array<ProxyNode> = [makeNode('a', -1)];
        expect(shouldRebuildNodeList(null, null, loaded, new Map<string, number>()))
          .assertTrue();
        expect(shouldRebuildNodeList(loaded, new Map<string, number>(), loaded,
          new Map<string, number>())).assertFalse();
        const delays: Map<string, number> = new Map<string, number>();
        delays.set('a', 42);
        expect(shouldRebuildNodeList(loaded, new Map<string, number>(), loaded, delays))
          .assertTrue();
      });

      it('stableNamesKeepIdentityUntilContentChanges', 0, () => {
        const names: Array<string> = ['a', 'b'];
        const same: Array<string> = stabilizeNames(names, ['a', 'b']);
        expect(same === names).assertTrue();
        const changed: Array<string> = stabilizeNames(names, ['a', 'c']);
        expect(changed === names).assertFalse();
        expect(changed[1]).assertEqual('c');
        expect(stabilizeNames(names, []).length).assertEqual(0);
      });

      it('stableSubscriptionsKeepIdentityUntilSignatureChanges', 0, () => {
        const first: StableSubscriptionList =
          stabilizeSubscriptions([], '', [makeSub('s1', 'Airport A', 10)], 's1');
        expect(first.records.length).assertEqual(1);
        const second: StableSubscriptionList = stabilizeSubscriptions(first.records,
          first.signature, [makeSub('s1', 'Airport A', 10)], 's1');
        expect(second.records === first.records).assertTrue();
        const third: StableSubscriptionList = stabilizeSubscriptions(first.records,
          first.signature, [makeSub('s1', 'Airport A', 11)], 's1');
        expect(third.records === first.records).assertFalse();
        expect(third.records[0].nodeCount).assertEqual(11);
      });
    });

    // ------------------------------------------------------------------
    // Hub-closed publish gate
    // ------------------------------------------------------------------
    describe('hubClosedPublishGate', () => {
      it('trafficOnlyChangeDoesNotPublish', 0, () => {
        const previous: ProxyUiPublishSignals = makeSignals();
        // Traffic bytes are deliberately not part of the signal set: the
        // edge pill never paints them. Array references are shared, exactly
        // like a traffic-only coordinator tick.
        const next: ProxyUiPublishSignals = cloneSignals(previous);
        expect(shouldPublishWhileHubHidden(previous, next)).assertFalse();
      });

      it('visibleProxyChangesAlwaysPublish', 0, () => {
        const previous: ProxyUiPublishSignals = makeSignals();
        // Latency is NOT a signal: the edge capsule renders no ms text, so a
        // heartbeat sample must never repaint it while the hub is closed.
        const nodeChanged: ProxyUiPublishSignals = cloneSignals(previous);
        nodeChanged.activeNode = 'b';
        expect(shouldPublishWhileHubHidden(previous, nodeChanged)).assertTrue();

        const errorChanged: ProxyUiPublishSignals = cloneSignals(previous);
        errorChanged.lastError = '出口不可用';
        expect(shouldPublishWhileHubHidden(previous, errorChanged)).assertTrue();

        const gateChanged: ProxyUiPublishSignals = cloneSignals(previous);
        gateChanged.gateReady = false;
        expect(shouldPublishWhileHubHidden(previous, gateChanged)).assertTrue();

        const statusChanged: ProxyUiPublishSignals = cloneSignals(previous);
        statusChanged.gateStatusText = '正在建立链式代理并验证出口…';
        expect(shouldPublishWhileHubHidden(previous, statusChanged)).assertTrue();

        const requiredChanged: ProxyUiPublishSignals = cloneSignals(previous);
        requiredChanged.proxyRequired = false;
        expect(shouldPublishWhileHubHidden(previous, requiredChanged)).assertTrue();

        const stateChanged: ProxyUiPublishSignals = cloneSignals(previous);
        stateChanged.state = ProxyRuntimeState.ERROR;
        expect(shouldPublishWhileHubHidden(previous, stateChanged)).assertTrue();
      });
    });

    // ------------------------------------------------------------------
    // Loading-screen init recovery
    // ------------------------------------------------------------------
    describe('initRecoveryPredicate', () => {
      it('showsRetryOnlyForAFailedBootstrap', 0, () => {
        expect(shouldShowInitRecovery(false, '初始化失败：HUKS 不可用')).assertTrue();
        expect(shouldShowInitRecovery(false, '')).assertFalse();
        expect(shouldShowInitRecovery(false, '   ')).assertFalse();
        expect(shouldShowInitRecovery(true, '初始化失败：HUKS 不可用')).assertFalse();
      });
    });

    // ------------------------------------------------------------------
    // Unified design tokens + WCAG AA contrast
    // ------------------------------------------------------------------
    describe('unifiedDesignTokens', () => {
      it('sharedCardRadiusAndBorder', 0, () => {
        expect(CARD_RADIUS).assertEqual(14);
        expect(CARD_BORDER).assertEqual(0.5);
      });

      it('captionTextMeetsAaInBothModes', 0, () => {
        const light: Palette = getPalette(false);
        const dark: Palette = getPalette(true);
        expect(contrastRatio(light.textTertiary, light.bgPage) >= 4.5).assertTrue();
        expect(contrastRatio(light.textTertiary, light.bgCard) >= 4.5).assertTrue();
        expect(contrastRatio(dark.textTertiary, dark.bgPage) >= 4.5).assertTrue();
        expect(contrastRatio(dark.textTertiary, dark.bgCard) >= 4.5).assertTrue();
      });

      it('semanticStatusAndMutedTokensMeetAa', 0, () => {
        const light: Palette = getPalette(false);
        const dark: Palette = getPalette(true);
        const surfacesLight: Array<string> = [light.bgPage, light.bgCard, light.bgElevated];
        const surfacesDark: Array<string> = [dark.bgPage, dark.bgCard, dark.bgElevated];
        for (let i = 0; i < surfacesLight.length; i++) {
          expect(contrastRatio(light.success, surfacesLight[i]) >= 4.5).assertTrue();
          expect(contrastRatio(light.warning, surfacesLight[i]) >= 4.5).assertTrue();
          expect(contrastRatio(light.danger, surfacesLight[i]) >= 4.5).assertTrue();
          expect(contrastRatio(light.textMuted, surfacesLight[i]) >= 4.5).assertTrue();
        }
        for (let i = 0; i < surfacesDark.length; i++) {
          expect(contrastRatio(dark.success, surfacesDark[i]) >= 4.5).assertTrue();
          expect(contrastRatio(dark.warning, surfacesDark[i]) >= 4.5).assertTrue();
          expect(contrastRatio(dark.danger, surfacesDark[i]) >= 4.5).assertTrue();
          expect(contrastRatio(dark.textMuted, surfacesDark[i]) >= 4.5).assertTrue();
        }
      });

      it('accentSolidCarriesWhiteInk', 0, () => {
        const light: Palette = getPalette(false);
        const dark: Palette = getPalette(true);
        expect(contrastRatio(light.accentSolid, '#FFFFFF') >= 4.5).assertTrue();
        expect(contrastRatio(dark.accentSolid, '#FFFFFF') >= 4.5).assertTrue();
      });

      it('allPersonaAccentsCarryWhiteInk', 0, () => {
        for (let i = 0; i < PROFILE_ACCENT_PALETTE.length; i++) {
          expect(contrastRatio(PROFILE_ACCENT_PALETTE[i], '#FFFFFF') >= 4.5).assertTrue();
        }
      });

      it('neutralProxyTokensDelegateToDesignTokens', 0, () => {
        const light: Palette = getPalette(false);
        const dark: Palette = getPalette(true);
        expect(ProxyUiColors.bg(false)).assertEqual(light.bgPage);
        expect(ProxyUiColors.card(true)).assertEqual(dark.bgCard);
        expect(ProxyUiColors.text(false)).assertEqual(light.textPrimary);
        expect(ProxyUiColors.textSecondary(true)).assertEqual(dark.textSecondary);
        expect(ProxyUiColors.textTertiary(false)).assertEqual(light.textTertiary);
        expect(ProxyUiColors.textTertiary(true)).assertEqual(dark.textTertiary);
        expect(ProxyUiColors.divider(false)).assertEqual(light.border);
        expect(ProxyUiColors.neutralSurface(true)).assertEqual(dark.bgElevated);
        expect(ProxyUiColors.field(false)).assertEqual(light.bgElevated);
        expect(ProxyUiColors.chipRest(true)).assertEqual(dark.bgElevated);
        // New caption ink is also recognized as a calm neutral status color.
        expect(ProxyUiColors.textTertiary(false)).assertEqual('#5B6472');
        expect(ProxyUiColors.textTertiary(true)).assertEqual('#9CA3AF');
      });

      it('heroDelayPillsMeetAaOnEveryBand', 0, () => {
        const bands: Array<number> = [100, 250, 600, 0];
        for (let i = 0; i < bands.length; i++) {
          // Light mode: deepened fill + crisp white ink.
          const lightFill: string = delayStatusFill(bands[i], false);
          const lightInk: string = readableForegroundOn(lightFill);
          expect(contrastRatio(lightInk, lightFill) >= 4.5).assertTrue();
          // Dark mode: bright pastel fill + near-black ink (AA, and >= 7:1
          // on the green / amber bands).
          const darkFill: string = delayStatusFill(bands[i], true);
          const darkInk: string = readableForegroundOn(darkFill);
          expect(contrastRatio(darkInk, darkFill) >= 4.5).assertTrue();
        }
        // The bright dark-mode green/amber pastels clear 7:1 with dark ink.
        expect(contrastRatio('#0B1F12', delayStatusFill(100, true)) >= 7).assertTrue();
        expect(contrastRatio('#0B1F12', delayStatusFill(250, true)) >= 7).assertTrue();
        // The live E2E light-mode pills render WHITE on green/amber, never
        // the muddy dark ink that shipped in emu_v3_03.
        expect(readableForegroundOn(delayStatusFill(100, false))).assertEqual('#FFFFFF');
        expect(readableForegroundOn(delayStatusFill(250, false))).assertEqual('#FFFFFF');
      });

      it('neutralDelayPillMeetsAaInBothModes', 0, () => {
        expect(contrastRatio(ProxyUiColors.neutralText(false),
          ProxyUiColors.neutralSurfaceAlt(false)) >= 4.5).assertTrue();
        expect(contrastRatio(ProxyUiColors.neutralText(true),
          ProxyUiColors.neutralSurfaceAlt(true)) >= 4.5).assertTrue();
      });

      it('dualModeHeroLabels', 0, () => {
        // RUNNING: the two first-class dual modes are explicit.
        expect(heroModeLabel(ProxyMode.STANDARD, ProxyRuntimeState.RUNNING, false))
          .assertEqual('普通 · Clash');
        // No personal brand is hardcoded: without a landing name the pill is
        // the clean `链式代理`; a resolved name (custom OR server IP) follows.
        expect(heroModeLabel(ProxyMode.CHAINED, ProxyRuntimeState.RUNNING, true))
          .assertEqual('链式代理');
        expect(heroModeLabel(ProxyMode.CHAINED, ProxyRuntimeState.RUNNING, true,
          'Webshare')).assertEqual('链式 · Webshare');
        expect(heroModeLabel(ProxyMode.CHAINED, ProxyRuntimeState.RUNNING, true,
          '美国家宽')).assertEqual('链式 · 美国家宽');
        // Unnamed landings resolve to the server IP — never `落地出口`.
        expect(heroModeLabel(ProxyMode.CHAINED, ProxyRuntimeState.RUNNING, true,
          '203.0.113.7')).assertEqual('链式 · 203.0.113.7');
        // The legacy default never produces a noisy suffix.
        expect(heroModeLabel(ProxyMode.CHAINED, ProxyRuntimeState.RUNNING, true,
          '落地出口')).assertEqual('链式代理');
        expect(heroModeLabel(ProxyMode.DIRECT, ProxyRuntimeState.RUNNING, false))
          .assertEqual('直连');
        // Idle with a configured chain must NEVER degrade to 直连.
        expect(heroModeLabel(ProxyMode.DIRECT, ProxyRuntimeState.IDLE, true))
          .assertEqual('链式待启');
        expect(heroModeLabel(ProxyMode.CHAINED, ProxyRuntimeState.IDLE, false))
          .assertEqual('链式待启');
        expect(heroModeLabel(ProxyMode.STANDARD, ProxyRuntimeState.IDLE, false))
          .assertEqual('普通代理');
        expect(heroModeLabel(ProxyMode.DIRECT, ProxyRuntimeState.IDLE, false))
          .assertEqual('直连');
      });

      it('dualModeHeroPillColors', 0, () => {
        // Chained = amber-soft, standard = blue-soft, direct = neutral.
        expect(heroModePillBackground(ProxyMode.CHAINED, ProxyRuntimeState.RUNNING, true, false))
          .assertEqual(ProxyUiColors.warnSoft(false));
        expect(heroModePillBackground(ProxyMode.CHAINED, ProxyRuntimeState.IDLE, true, true))
          .assertEqual(ProxyUiColors.warnSoft(true));
        expect(heroModePillBackground(ProxyMode.STANDARD, ProxyRuntimeState.RUNNING, false, false))
          .assertEqual(ProxyUiColors.primarySoft(false));
        expect(heroModePillBackground(ProxyMode.DIRECT, ProxyRuntimeState.RUNNING, false, false))
          .assertEqual(ProxyUiColors.chipRest(false));
        // Ink matches the fill family in both themes.
        expect(heroModeColor(ProxyMode.CHAINED, ProxyRuntimeState.IDLE, true, false))
          .assertEqual(ProxyUiColors.warn(false));
        expect(heroModeColor(ProxyMode.STANDARD, ProxyRuntimeState.RUNNING, false, true))
          .assertEqual(ProxyUiColors.primary(true));
        expect(heroModeColor(ProxyMode.DIRECT, ProxyRuntimeState.RUNNING, false, true))
          .assertEqual(ProxyUiColors.textTertiary(true));
      });

      it('segmentedBarNeutralTokens', 0, () => {
        // Recessed track + elevated active surface (never solid brand blue).
        expect(ProxyUiColors.segmentedTrack(false)).assertEqual('#ECEEF3');
        expect(ProxyUiColors.segmentedTrack(true)).assertEqual('#11141A');
        expect(ProxyUiColors.segmentedActiveSurface(false)).assertEqual('#FFFFFF');
        expect(ProxyUiColors.segmentedActiveSurface(true)).assertEqual('#2B3240');
        expect(ProxyUiColors.segmentedActiveBorder(true)).assertEqual('#3E4758');
        // The recessed dark track must be visibly DARKER than the card surface
        // (`#1B1E24`) so the segmented bar never vanishes into the card.
        expect(relativeLuminance(ProxyUiColors.segmentedTrack(true)) <
          relativeLuminance(getPalette(true).bgCard)).assertTrue();
        // The elevated active pill must be LIGHTER than the track.
        expect(relativeLuminance(ProxyUiColors.segmentedActiveSurface(true)) >
          relativeLuminance(ProxyUiColors.segmentedTrack(true))).assertTrue();
        // Active-segment ink stays WCAG AA on the elevated surface.
        expect(contrastRatio(ProxyUiColors.text(false),
          ProxyUiColors.segmentedActiveSurface(false)) >= 4.5).assertTrue();
        expect(contrastRatio(ProxyUiColors.text(true),
          ProxyUiColors.segmentedActiveSurface(true)) >= 4.5).assertTrue();
      });
    });

    // ------------------------------------------------------------------
    // Injected web scripts stay scroll-cheap
    // ------------------------------------------------------------------
    describe('webScriptScrollAudit', () => {
      it('noScrollListenersAndPassiveTouch', 0, () => {
        expect(SCROLL_PERF_JS.indexOf('passive:true') >= 0).assertTrue();
        // Iteration 12D: HOVER_FIX_JS is pure injected CSS — zero listeners
        // and zero DOM work on the tap path (the old touchend walk and
        // pointer-events:none mutation are gone).
        expect(HOVER_FIX_JS.indexOf('touchend') < 0).assertTrue();
        expect(HOVER_FIX_JS.indexOf('touchstart') < 0).assertTrue();
        expect(HOVER_FIX_JS.indexOf('pointer-events') < 0).assertTrue();
        expect(SCROLL_PERF_JS.indexOf('"scroll"') < 0).assertTrue();
        expect(HOVER_FIX_JS.indexOf('"scroll"') < 0).assertTrue();
        expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf('"scroll"') < 0).assertTrue();
      });

      it('titleObserverTargetedAndDebounced', 0, () => {
        // Bound directly to <title>, never to document.body / the whole tree.
        expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf('querySelector("title")') >= 0).assertTrue();
        expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf(
          'observe(title,{subtree:true,childList:true,characterData:true})') >= 0).assertTrue();
        expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf('observe(document.body') < 0).assertTrue();
        // 800 ms debounce keeps title churn off the scroll frame.
        expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf(
          'setTimeout(function(){titleTimer=0;checkTitle();},800)') >= 0).assertTrue();
      });
    });
  });
}
