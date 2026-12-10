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
 *    MutationObserver targeted + debounced;
 *  - the 120 Hz frame-rate helper exports a locked {120, 60, 120} range and
 *    clamps hostile durations;
 *  - the memory-pressure policy maps every AbilityConstant.MemoryLevel to a
 *    structured trim plan, never touches live session cookies / the live
 *    muse.ai WebView, and suppresses repeat trims inside its cooldown while
 *    letting a severity escalation through;
 *  - the lean BFCache feature set disables native embed but keeps media
 *    takeover, and the engine timeouts stay inside safe bounds.
 *
 * Pure logic only: no Kit API, no device, no network.
 *
 * Mirrored pair: entry/src/test/Iteration3PerfUx.test.ets and
 * entry/src/ohosTest/ets/test/Iteration3PerfUx.test.ets — keep both in sync;
 * only the import paths differ.
 */

import { describe, it, expect } from '@ohos/hypium';
import { AbilityConstant } from '@kit.AbilityKit';
import { webview } from '@kit.ArkWeb';
import {
  BfCacheFeatureConfig,
  resolveBfCacheFeatureConfig
} from '../../../main/ets/application/MyAbilityStage';
import {
  WEB_CONNECTION_TIMEOUT_S,
  WEB_SOCKET_IDLE_TIMEOUT_S
} from '../../../main/ets/core/constants/AppConfig';
import {
  DisplaySync120HzBooster,
  DisplaySyncFrameListener,
  DisplaySyncPump,
  FRAME_BOOST_FLING_MS,
  FRAME_BOOST_REARM_COALESCE_MS,
  FRAME_RATE_120HZ,
  FrameBoostTimerHost,
  MAX_ANIMATION_DURATION_MS,
  MAX_BOOST_DURATION_MS,
  MIN_BOOST_DURATION_MS,
  boostRemainingMs,
  isValidFrameRateRange,
  resolveBoostDeadlineMs,
  sanitizeAnimationDurationMs,
  sanitizeBoostDurationMs
} from '../../../main/ets/core/performance/FrameRateHelper';
import {
  MEMORY_TRIM_COOLDOWN_MS,
  MemoryPressurePolicy,
  MemoryTrimPlan,
  MemoryTrimSeverity,
  RAM_CACHE_FLUSH_COOLDOWN_MS,
  isBackgroundClassTrim,
  planForMemoryLevel,
  shouldApplyMemoryTrim,
  shouldFlushRamCache,
  withoutRamCacheFlush
} from '../../../main/ets/core/performance/MemoryPressurePolicy';
import {
  BF_CACHE_DEFAULT_SIZE,
  BF_CACHE_DEFAULT_TTL_SEC,
  BF_CACHE_PRESSURE_SIZE,
  BF_CACHE_PRESSURE_TTL_SEC,
  BfCacheSettings,
  resolveBfCacheSettings,
  resolveWebPressureLevel
} from '../../../main/ets/web/WebLifecycle';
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

/**
 * Iter 46C: deterministic clock + timer queue for the 120 Hz booster tests.
 * Real timers would make the idle-window assertions racy and could outlive
 * the test process; this fake records every arm/clear so leak-freedom is
 * asserted exactly.
 */
type FakeTimerCallback = () => void;

class FakeFrameBoostTimerHost implements FrameBoostTimerHost {
  nowValue: number = 1000;
  nextTimerId: number = 1;
  pendingCallbacks: Map<number, FakeTimerCallback> = new Map<number, FakeTimerCallback>();
  armedDelaysMs: Array<number> = [];
  clearedTimers: number = 0;

  nowMs(): number {
    return this.nowValue;
  }

  armTimeout(callback: FakeTimerCallback, delayMs: number): number {
    const timerId: number = this.nextTimerId;
    this.nextTimerId++;
    this.pendingCallbacks.set(timerId, callback);
    this.armedDelaysMs.push(delayMs);
    return timerId;
  }

  clearTimeout(timerId: number): void {
    if (this.pendingCallbacks.has(timerId)) {
      this.pendingCallbacks.delete(timerId);
      this.clearedTimers++;
    }
  }

  advanceTo(nowMs: number): void {
    this.nowValue = nowMs;
  }

  pendingCount(): number {
    return this.pendingCallbacks.size;
  }

  firePending(): void {
    const callbacks: Array<FakeTimerCallback> = [];
    this.pendingCallbacks.forEach((callback: FakeTimerCallback): void => {
      callbacks.push(callback);
    });
    this.pendingCallbacks.clear();
    for (let i = 0; i < callbacks.length; i++) {
      callbacks[i]();
    }
  }
}

/** Iter 46C: fake displaySync pump — records lifecycle calls, injects frames. */
class FakeDisplaySyncPump implements DisplaySyncPump {
  startCount: number = 0;
  stopCount: number = 0;
  onCount: number = 0;
  offCount: number = 0;
  frameHandler: DisplaySyncFrameListener | null = null;
  lastRange: ExpectedFrameRateRange | null = null;

  setFrameRateRange(range: ExpectedFrameRateRange): void {
    this.lastRange = range;
  }

  onFrame(handler: DisplaySyncFrameListener): void {
    this.onCount++;
    this.frameHandler = handler;
  }

  offFrame(handler: DisplaySyncFrameListener): void {
    this.offCount++;
    if (this.frameHandler === handler) {
      this.frameHandler = null;
    }
  }

  start(): void {
    this.startCount++;
  }

  stop(): void {
    this.stopCount++;
  }

  emitFrame(timestampNanos: number): void {
    const handler: DisplaySyncFrameListener | null = this.frameHandler;
    if (handler !== null) {
      handler(timestampNanos);
    }
  }
}

/** Iter 46C: pump factory double; `failOnCreate` drives the no-pump path. */
class FakeDisplaySyncPumpFactory {
  lastPump: FakeDisplaySyncPump | null = null;
  createdCount: number = 0;
  failOnCreate: boolean = false;

  create(): DisplaySyncPump {
    this.createdCount++;
    if (this.failOnCreate) {
      throw new Error('displaySync unavailable');
    }
    const pump: FakeDisplaySyncPump = new FakeDisplaySyncPump();
    this.lastPump = pump;
    return pump;
  }
}

/** Builds a booster wired to the fakes; frames land in `frames`. */
function makeTestBooster(timerHost: FakeFrameBoostTimerHost,
  factory: FakeDisplaySyncPumpFactory,
  frames: Array<number>): DisplaySync120HzBooster {
  const listener: DisplaySyncFrameListener = (timestampNanos: number): void => {
    frames.push(timestampNanos);
  };
  return new DisplaySync120HzBooster(listener, timerHost,
    (): DisplaySyncPump => factory.create());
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

    // ------------------------------------------------------------------
    // 120 Hz frame-rate helper + memory-pressure policy
    // ------------------------------------------------------------------
    describe('frameRateAndMemoryPolicy', () => {
      it('frameRate120IsALockedRange', 0, () => {
        expect(FRAME_RATE_120HZ.expected).assertEqual(120);
        expect(FRAME_RATE_120HZ.min).assertEqual(60);
        expect(FRAME_RATE_120HZ.max).assertEqual(120);
        expect(isValidFrameRateRange(FRAME_RATE_120HZ)).assertTrue();
        const inverted: ExpectedFrameRateRange = { expected: 120, min: 120, max: 60 };
        expect(isValidFrameRateRange(inverted)).assertFalse();
        const outsideRange: ExpectedFrameRateRange = { expected: 120, min: 60, max: 90 };
        expect(isValidFrameRateRange(outsideRange)).assertFalse();
      });

      it('animationDurationIsSanitized', 0, () => {
        expect(sanitizeAnimationDurationMs(-1)).assertEqual(0);
        expect(sanitizeAnimationDurationMs(Number.NaN)).assertEqual(0);
        expect(sanitizeAnimationDurationMs(0)).assertEqual(0);
        expect(sanitizeAnimationDurationMs(180)).assertEqual(180);
        expect(sanitizeAnimationDurationMs(MAX_ANIMATION_DURATION_MS + 1000))
          .assertEqual(MAX_ANIMATION_DURATION_MS);
      });

      it('boostDurationIsClampedToAtLeastOneFrame', 0, () => {
        expect(sanitizeBoostDurationMs(-5)).assertEqual(MIN_BOOST_DURATION_MS);
        expect(sanitizeBoostDurationMs(0)).assertEqual(MIN_BOOST_DURATION_MS);
        expect(sanitizeBoostDurationMs(500)).assertEqual(500);
        expect(sanitizeBoostDurationMs(MAX_BOOST_DURATION_MS * 2))
          .assertEqual(MAX_BOOST_DURATION_MS);
      });

      it('memoryLevelsMapToStructuredTrimPlans', 0, () => {
        const moderate: MemoryTrimPlan =
          planForMemoryLevel(AbilityConstant.MemoryLevel.MEMORY_LEVEL_MODERATE);
        expect(moderate.trimUiCaches).assertTrue();
        expect(moderate.trimFingerprintCache).assertFalse();
        expect(moderate.trimWebBackForwardCache).assertFalse();
        expect(moderate.purgeInactiveWebCaches).assertFalse();

        const low: MemoryTrimPlan =
          planForMemoryLevel(AbilityConstant.MemoryLevel.MEMORY_LEVEL_LOW);
        expect(low.trimUiCaches).assertTrue();
        expect(low.trimFingerprintCache).assertTrue();
        expect(low.trimWebBackForwardCache).assertTrue();
        expect(low.purgeInactiveWebCaches).assertFalse();

        const critical: MemoryTrimPlan =
          planForMemoryLevel(AbilityConstant.MemoryLevel.MEMORY_LEVEL_CRITICAL);
        expect(critical.trimUiCaches).assertTrue();
        expect(critical.trimFingerprintCache).assertTrue();
        expect(critical.trimWebBackForwardCache).assertTrue();
        expect(critical.purgeInactiveWebCaches).assertTrue();
      });

      it('liveSessionAndWebViewSurviveEveryLevel', 0, () => {
        const levels: Array<AbilityConstant.MemoryLevel> = [
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_MODERATE,
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_LOW,
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_CRITICAL,
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_UI_HIDDEN,
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_MODERATE,
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_LOW,
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_CRITICAL
        ];
        for (let i = 0; i < levels.length; i++) {
          const plan: MemoryTrimPlan = planForMemoryLevel(levels[i]);
          // The two non-negotiable invariants hold at EVERY pressure level.
          expect(plan.keepActiveSessionCookies).assertTrue();
          expect(plan.keepLiveMuseWebView).assertTrue();
          expect(plan.hasWork).assertTrue();
        }
      });

      it('cooldownSuppressesRepeatedSameLevelTrims', 0, () => {
        const policy: MemoryPressurePolicy = new MemoryPressurePolicy(MEMORY_TRIM_COOLDOWN_MS);
        const first: MemoryTrimPlan | null = policy.evaluate(
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_LOW, 1000);
        expect(first !== null).assertTrue();
        const repeat: MemoryTrimPlan | null = policy.evaluate(
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_LOW, 2000);
        expect(repeat === null).assertTrue();
        const afterWindow: MemoryTrimPlan | null = policy.evaluate(
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_LOW, 1000 + MEMORY_TRIM_COOLDOWN_MS);
        expect(afterWindow !== null).assertTrue();
      });

      it('severityEscalationBypassesCooldown', 0, () => {
        const policy: MemoryPressurePolicy = new MemoryPressurePolicy(5000);
        expect(policy.evaluate(AbilityConstant.MemoryLevel.MEMORY_LEVEL_MODERATE, 100) !== null)
          .assertTrue();
        const escalated: MemoryTrimPlan | null = policy.evaluate(
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_CRITICAL, 200);
        expect(escalated !== null).assertTrue();
        if (escalated !== null) {
          expect(escalated.purgeInactiveWebCaches).assertTrue();
        }
      });

      it('deescalationStaysCooledDownUntilWindowElapses', 0, () => {
        const policy: MemoryPressurePolicy = new MemoryPressurePolicy(3000);
        expect(policy.evaluate(AbilityConstant.MemoryLevel.MEMORY_LEVEL_CRITICAL, 0) !== null)
          .assertTrue();
        expect(policy.evaluate(AbilityConstant.MemoryLevel.MEMORY_LEVEL_LOW, 1000) === null)
          .assertTrue();
        expect(policy.evaluate(AbilityConstant.MemoryLevel.MEMORY_LEVEL_LOW, 3000) !== null)
          .assertTrue();
      });

      it('resetClearsCooldownHistory', 0, () => {
        const policy: MemoryPressurePolicy = new MemoryPressurePolicy(10000);
        expect(policy.evaluate(AbilityConstant.MemoryLevel.MEMORY_LEVEL_LOW, 100) !== null)
          .assertTrue();
        expect(policy.evaluate(AbilityConstant.MemoryLevel.MEMORY_LEVEL_LOW, 200) === null)
          .assertTrue();
        policy.reset();
        expect(policy.getLastAppliedAtMs()).assertEqual(-1);
        expect(policy.getLastLevelName()).assertEqual('');
        expect(policy.evaluate(AbilityConstant.MemoryLevel.MEMORY_LEVEL_LOW, 300) !== null)
          .assertTrue();
        expect(policy.getLastLevelName()).assertEqual('low');
      });

      it('pureCooldownGateTreatsBackwardsClockAsCoolingDown', 0, () => {
        const plan: MemoryTrimPlan =
          planForMemoryLevel(AbilityConstant.MemoryLevel.MEMORY_LEVEL_LOW);
        expect(shouldApplyMemoryTrim(-1, MemoryTrimSeverity.NONE, plan, 0, 3000)).assertTrue();
        // Clock moved backwards inside the window → suppress, never thrash.
        expect(shouldApplyMemoryTrim(5000, MemoryTrimSeverity.STANDARD, plan, 4000, 3000))
          .assertFalse();
      });
    });

    // ------------------------------------------------------------------
    // Iter 16E — lean BFCache feature flags + engine timeout sanity
    // ------------------------------------------------------------------
    describe('bfCacheFeatureConfig', () => {
      it('nativeEmbedOffAndMediaTakeOverOn', 0, () => {
        // muse.ai renders no same-layer native embeds, so BFCache must not
        // retain native-embed surfaces (extra renderer memory); media
        // takeover stays on for instant media-page restore.
        const config: BfCacheFeatureConfig = resolveBfCacheFeatureConfig();
        expect(config.nativeEmbed).assertFalse();
        expect(config.mediaTakeOver).assertTrue();
      });

      it('webEngineTimeoutsStayInSafeRange', 0, () => {
        // A non-positive connection timeout would remove the socket bound;
        // the engine clamps socket idle timeouts to [30, 300] seconds.
        expect(WEB_CONNECTION_TIMEOUT_S > 0).assertTrue();
        expect(WEB_CONNECTION_TIMEOUT_S <= 60).assertTrue();
        expect(WEB_SOCKET_IDLE_TIMEOUT_S >= 30).assertTrue();
        expect(WEB_SOCKET_IDLE_TIMEOUT_S <= 300).assertTrue();
      });
    });

    // ------------------------------------------------------------------
    // Memory pressure → ArkWeb trim bridge (static
    // trimMemoryByPressureLevel; MODERATE=1 / CRITICAL=2)
    // ------------------------------------------------------------------
    describe('memoryPressureWebTrim', () => {
      it('webPressureLevelMapsEveryMemoryLevel', 0, () => {
        // No web work: UI-only plans must not touch the engine at all.
        expect(resolveWebPressureLevel(
          planForMemoryLevel(AbilityConstant.MemoryLevel.MEMORY_LEVEL_MODERATE)) === null)
          .assertTrue();
        expect(resolveWebPressureLevel(
          planForMemoryLevel(AbilityConstant.MemoryLevel.MEMORY_LEVEL_UI_HIDDEN)) === null)
          .assertTrue();

        const low: webview.PressureLevel | null = resolveWebPressureLevel(
          planForMemoryLevel(AbilityConstant.MemoryLevel.MEMORY_LEVEL_LOW));
        expect(low !== null).assertTrue();
        if (low !== null) {
          expect(low).assertEqual(webview.PressureLevel.MEMORY_PRESSURE_LEVEL_MODERATE);
        }

        const bgModerate: webview.PressureLevel | null = resolveWebPressureLevel(
          planForMemoryLevel(AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_MODERATE));
        expect(bgModerate !== null).assertTrue();
        if (bgModerate !== null) {
          expect(bgModerate).assertEqual(webview.PressureLevel.MEMORY_PRESSURE_LEVEL_MODERATE);
        }

        const critical: webview.PressureLevel | null = resolveWebPressureLevel(
          planForMemoryLevel(AbilityConstant.MemoryLevel.MEMORY_LEVEL_CRITICAL));
        expect(critical !== null).assertTrue();
        if (critical !== null) {
          expect(critical).assertEqual(webview.PressureLevel.MEMORY_PRESSURE_LEVEL_CRITICAL);
        }

        const bgLow: webview.PressureLevel | null = resolveWebPressureLevel(
          planForMemoryLevel(AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_LOW));
        expect(bgLow !== null).assertTrue();
        if (bgLow !== null) {
          expect(bgLow).assertEqual(webview.PressureLevel.MEMORY_PRESSURE_LEVEL_CRITICAL);
        }

        const bgCritical: webview.PressureLevel | null = resolveWebPressureLevel(
          planForMemoryLevel(AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_CRITICAL));
        expect(bgCritical !== null).assertTrue();
        if (bgCritical !== null) {
          expect(bgCritical).assertEqual(webview.PressureLevel.MEMORY_PRESSURE_LEVEL_CRITICAL);
        }
      });

      it('enginePressureEnumValuesArePinned', 0, () => {
        // Pins the SDK contract the mapping depends on (webview.d.ts:318).
        expect(webview.PressureLevel.MEMORY_PRESSURE_LEVEL_MODERATE).assertEqual(1);
        expect(webview.PressureLevel.MEMORY_PRESSURE_LEVEL_CRITICAL).assertEqual(2);
      });

      it('cooldownSuppressesRepeatedEngineTrims', 0, () => {
        const policy: MemoryPressurePolicy = new MemoryPressurePolicy(MEMORY_TRIM_COOLDOWN_MS);
        const first: MemoryTrimPlan | null = policy.evaluate(
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_LOW, 1000);
        expect(first !== null).assertTrue();
        if (first !== null) {
          const pressure: webview.PressureLevel | null = resolveWebPressureLevel(first);
          expect(pressure !== null).assertTrue();
          if (pressure !== null) {
            expect(pressure).assertEqual(webview.PressureLevel.MEMORY_PRESSURE_LEVEL_MODERATE);
          }
        }
        // Same level inside the window → suppressed: no second engine trim.
        expect(policy.evaluate(AbilityConstant.MemoryLevel.MEMORY_LEVEL_LOW, 1500) === null)
          .assertTrue();
        // Escalation bypasses the cooldown and maps to CRITICAL.
        const escalated: MemoryTrimPlan | null = policy.evaluate(
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_CRITICAL, 1600);
        expect(escalated !== null).assertTrue();
        if (escalated !== null) {
          const escalatedPressure: webview.PressureLevel | null =
            resolveWebPressureLevel(escalated);
          expect(escalatedPressure !== null).assertTrue();
          if (escalatedPressure !== null) {
            expect(escalatedPressure)
              .assertEqual(webview.PressureLevel.MEMORY_PRESSURE_LEVEL_CRITICAL);
          }
        }
      });

      it('pressureBfCacheSizingIsTighterThanDefaults', 0, () => {
        expect(BF_CACHE_PRESSURE_SIZE).assertEqual(1);
        expect(BF_CACHE_PRESSURE_TTL_SEC).assertEqual(30);
        expect(BF_CACHE_PRESSURE_SIZE < BF_CACHE_DEFAULT_SIZE).assertTrue();
        expect(BF_CACHE_PRESSURE_TTL_SEC < BF_CACHE_DEFAULT_TTL_SEC).assertTrue();
        const tightened: BfCacheSettings =
          resolveBfCacheSettings(BF_CACHE_PRESSURE_SIZE, BF_CACHE_PRESSURE_TTL_SEC);
        expect(tightened.size).assertEqual(1);
        expect(tightened.timeToLive).assertEqual(30);
      });
    });

    // ------------------------------------------------------------------
    // Iter 46C — high-memory anti-thrash: the RAM-only cache flush gets a
    // second, slower foreground cooldown while the cheap trims keep running
    // ------------------------------------------------------------------
    describe('iter46cMemoryPressureRamFlushGuard', () => {
      it('ramFlushCooldownIsThirtySeconds', 0, () => {
        expect(RAM_CACHE_FLUSH_COOLDOWN_MS).assertEqual(30000);
        const policy: MemoryPressurePolicy = new MemoryPressurePolicy();
        expect(policy.getRamCacheFlushCooldownMs()).assertEqual(RAM_CACHE_FLUSH_COOLDOWN_MS);
        expect(policy.getCooldownMs()).assertEqual(MEMORY_TRIM_COOLDOWN_MS);
        expect(policy.getLastRamFlushAtMs()).assertEqual(-1);
      });

      it('moderateAndLowNeverGrantRamCacheFlush', 0, () => {
        // The destructive RAM-only engine flush must never be granted below
        // CRITICAL class, regardless of cooldown state.
        const levels: Array<AbilityConstant.MemoryLevel> = [
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_MODERATE,
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_LOW,
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_UI_HIDDEN,
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_MODERATE
        ];
        for (let i = 0; i < levels.length; i++) {
          const plan: MemoryTrimPlan = planForMemoryLevel(levels[i]);
          expect(plan.clearRamCache).assertFalse();
          expect(shouldFlushRamCache(-1, plan, 0, RAM_CACHE_FLUSH_COOLDOWN_MS))
            .assertFalse();
        }
      });

      it('criticalClassPlansGrantTheRamFlush', 0, () => {
        const levels: Array<AbilityConstant.MemoryLevel> = [
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_CRITICAL,
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_LOW,
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_CRITICAL
        ];
        for (let i = 0; i < levels.length; i++) {
          const plan: MemoryTrimPlan = planForMemoryLevel(levels[i]);
          expect(plan.clearRamCache).assertTrue();
          expect(shouldFlushRamCache(-1, plan, 0, RAM_CACHE_FLUSH_COOLDOWN_MS))
            .assertTrue();
        }
      });

      it('foregroundCriticalBurstKeepsCheapTrimsButSuppressesRepeatFlush', 0, () => {
        const policy: MemoryPressurePolicy = new MemoryPressurePolicy(1000,
          RAM_CACHE_FLUSH_COOLDOWN_MS);
        const first: MemoryTrimPlan | null = policy.evaluate(
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_CRITICAL, 0);
        expect(first !== null).assertTrue();
        if (first !== null) {
          expect(first.clearRamCache).assertTrue();
        }
        expect(policy.getLastRamFlushAtMs()).assertEqual(0);

        // 5 s later the 3 s trim cooldown has elapsed, so the plan is admitted
        // again — but the destructive RAM flush is still cooling down. The
        // cheap work (inactive purge / BFCache / UI) MUST still run.
        const second: MemoryTrimPlan | null = policy.evaluate(
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_CRITICAL, 5000);
        expect(second !== null).assertTrue();
        if (second !== null) {
          expect(second.clearRamCache).assertFalse();
          expect(second.purgeInactiveWebCaches).assertTrue();
          expect(second.trimWebBackForwardCache).assertTrue();
          expect(second.trimFingerprintCache).assertTrue();
          expect(second.trimUiCaches).assertTrue();
          expect(second.hasWork).assertTrue();
          expect(second.keepActiveSessionCookies).assertTrue();
          expect(second.keepLiveMuseWebView).assertTrue();
        }
        // The suppressed flush must not refresh the flush stamp.
        expect(policy.getLastRamFlushAtMs()).assertEqual(0);

        // At the 30 s boundary the RAM cache may be flushed again.
        const third: MemoryTrimPlan | null = policy.evaluate(
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_CRITICAL, 30000);
        expect(third !== null).assertTrue();
        if (third !== null) {
          expect(third.clearRamCache).assertTrue();
        }
        expect(policy.getLastRamFlushAtMs()).assertEqual(30000);
      });

      it('backgroundAndHiddenClassesFlushImmediately', 0, () => {
        const policy: MemoryPressurePolicy = new MemoryPressurePolicy(1000,
          RAM_CACHE_FLUSH_COOLDOWN_MS);
        expect(policy.evaluate(AbilityConstant.MemoryLevel.MEMORY_LEVEL_CRITICAL, 0) !== null)
          .assertTrue();
        // Escalation to a background level inside the RAM window still
        // flushes: nothing is visible, so there is no scroll to jank.
        const background: MemoryTrimPlan | null = policy.evaluate(
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_CRITICAL, 5000);
        expect(background !== null).assertTrue();
        if (background !== null) {
          expect(background.clearRamCache).assertTrue();
          expect(isBackgroundClassTrim(background)).assertTrue();
        }
        expect(policy.getLastRamFlushAtMs()).assertEqual(5000);

        // Back in the foreground within 30 s of that flush: the RAM flush is
        // suppressed again (it just happened), the cheap work continues.
        const foregroundAgain: MemoryTrimPlan | null = policy.evaluate(
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_CRITICAL, 6000);
        expect(foregroundAgain !== null).assertTrue();
        if (foregroundAgain !== null) {
          expect(foregroundAgain.clearRamCache).assertFalse();
          expect(foregroundAgain.purgeInactiveWebCaches).assertTrue();
        }
        // UI_HIDDEN is a hidden transition, but its plan never requests a
        // flush in the first place.
        const hidden: MemoryTrimPlan = planForMemoryLevel(
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_UI_HIDDEN);
        expect(isBackgroundClassTrim(hidden)).assertTrue();
        expect(shouldFlushRamCache(-1, hidden, 0, RAM_CACHE_FLUSH_COOLDOWN_MS))
          .assertFalse();
      });

      it('pureGuardSuppressesOnlyInsideTheForegroundWindow', 0, () => {
        const plan: MemoryTrimPlan = planForMemoryLevel(
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_CRITICAL);
        expect(shouldFlushRamCache(-1, plan, 123, 30000)).assertTrue();
        expect(shouldFlushRamCache(1000, plan, 1000, 30000)).assertFalse();
        expect(shouldFlushRamCache(1000, plan, 30999, 30000)).assertFalse();
        expect(shouldFlushRamCache(1000, plan, 31000, 30000)).assertTrue();
        // A zero cooldown disables suppression entirely.
        expect(shouldFlushRamCache(1000, plan, 1000, 0)).assertTrue();
        // Background plans bypass the window.
        const background: MemoryTrimPlan = planForMemoryLevel(
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_LOW);
        expect(shouldFlushRamCache(1000, background, 1001, 30000)).assertTrue();
      });

      it('backwardsClockNeverLocksOutTheRamFlush', 0, () => {
        const plan: MemoryTrimPlan = planForMemoryLevel(
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_CRITICAL);
        // The stored stamp is 49 s in the future relative to the new clock:
        // admit one flush so a wall-clock jump can never freeze the guard
        // forever. The stateful layer then re-stamps from the new clock.
        expect(shouldFlushRamCache(50000, plan, 1000, 30000)).assertTrue();
        expect(shouldFlushRamCache(1000, plan, 1000, 30000)).assertFalse();
        expect(shouldFlushRamCache(1000, plan, 30999, 30000)).assertFalse();
        expect(shouldFlushRamCache(1000, plan, 31000, 30000)).assertTrue();
      });

      it('downgradeCopyPreservesEveryOtherPermission', 0, () => {
        const plan: MemoryTrimPlan = planForMemoryLevel(
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_CRITICAL);
        const downgraded: MemoryTrimPlan = withoutRamCacheFlush(plan);
        expect(downgraded.clearRamCache).assertFalse();
        expect(downgraded.purgeInactiveWebCaches).assertTrue();
        expect(downgraded.trimWebBackForwardCache).assertTrue();
        expect(downgraded.trimFingerprintCache).assertTrue();
        expect(downgraded.trimUiCaches).assertTrue();
        expect(downgraded.severity).assertEqual(plan.severity);
        expect(downgraded.level).assertEqual(plan.level);
        expect(downgraded.levelName).assertEqual(plan.levelName);
        expect(downgraded.keepActiveSessionCookies).assertTrue();
        expect(downgraded.keepLiveMuseWebView).assertTrue();
        expect(downgraded.hasWork).assertTrue();
      });

      it('resetClearsTheRamFlushHistory', 0, () => {
        const policy: MemoryPressurePolicy = new MemoryPressurePolicy(1000, 30000);
        expect(policy.evaluate(AbilityConstant.MemoryLevel.MEMORY_LEVEL_CRITICAL, 0) !== null)
          .assertTrue();
        expect(policy.getLastRamFlushAtMs()).assertEqual(0);
        const downgraded: MemoryTrimPlan | null = policy.evaluate(
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_CRITICAL, 1000);
        expect(downgraded !== null).assertTrue();
        if (downgraded !== null) {
          expect(downgraded.clearRamCache).assertFalse();
        }
        expect(policy.getLastRamFlushAtMs()).assertEqual(0);
        policy.reset();
        expect(policy.getLastRamFlushAtMs()).assertEqual(-1);
        const afterReset: MemoryTrimPlan | null = policy.evaluate(
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_CRITICAL, 2000);
        expect(afterReset !== null).assertTrue();
        if (afterReset !== null) {
          expect(afterReset.clearRamCache).assertTrue();
        }
        expect(policy.getLastRamFlushAtMs()).assertEqual(2000);
      });
    });

    // ------------------------------------------------------------------
    // Iter 46C — monotonic 120 Hz boost deadline + leak-free teardown
    // ------------------------------------------------------------------
    describe('iter46cMonotonic120HzBoost', () => {
      it('flingDeadlineIsNeverShortenedByATouchSample', 0, () => {
        expect(FRAME_BOOST_FLING_MS).assertEqual(1600);
        expect(FRAME_BOOST_REARM_COALESCE_MS).assertEqual(250);
        const flingDeadline: number =
          resolveBoostDeadlineMs(0, 1000, FRAME_BOOST_FLING_MS);
        expect(flingDeadline).assertEqual(2600);
        // A 600 ms touch sample 100 ms later must NOT pull the deadline to
        // 1700 — the fling keeps its full 120 Hz budget.
        expect(resolveBoostDeadlineMs(flingDeadline, 1100, 600)).assertEqual(2600);
        // A longer request still extends the window.
        expect(resolveBoostDeadlineMs(flingDeadline, 1100, FRAME_BOOST_FLING_MS))
          .assertEqual(2700);
        // Only after idle expiry does a fresh window start.
        expect(resolveBoostDeadlineMs(flingDeadline, 2601, 600)).assertEqual(3201);
        // A backwards clock keeps the stored deadline instead of collapsing
        // it to the past.
        expect(resolveBoostDeadlineMs(flingDeadline, 500, 600)).assertEqual(2600);
      });

      it('remainingBudgetIsClampedToOneLegalWindow', 0, () => {
        expect(boostRemainingMs(2600, 1000)).assertEqual(1600);
        expect(boostRemainingMs(2600, 2599)).assertEqual(MIN_BOOST_DURATION_MS);
        expect(boostRemainingMs(2600, 2600)).assertEqual(MIN_BOOST_DURATION_MS);
        // A backwards-clock jump is bounded by one maximum burst.
        expect(boostRemainingMs(2600, -59000)).assertEqual(MAX_BOOST_DURATION_MS);
      });

      it('boosterKeepsOneTimerAndTheLongestDeadline', 0, () => {
        const host: FakeFrameBoostTimerHost = new FakeFrameBoostTimerHost();
        const factory: FakeDisplaySyncPumpFactory = new FakeDisplaySyncPumpFactory();
        const booster: DisplaySync120HzBooster = makeTestBooster(host, factory, []);
        booster.boostFor(FRAME_BOOST_FLING_MS);
        expect(booster.isRunning()).assertTrue();
        expect(host.pendingCount()).assertEqual(1);
        expect(host.armedDelaysMs[0]).assertEqual(1600);
        const pump: FakeDisplaySyncPump | null = factory.lastPump;
        expect(pump !== null).assertTrue();
        if (pump !== null) {
          expect(pump.startCount).assertEqual(1);
          const range: ExpectedFrameRateRange | null = pump.lastRange;
          expect(range !== null).assertTrue();
          if (range !== null) {
            expect(range.expected).assertEqual(120);
            expect(range.min).assertEqual(60);
            expect(range.max).assertEqual(120);
          }
        }
        // A shorter touch leaves the existing fling timer alone.
        host.advanceTo(1100);
        booster.boostFor(600);
        expect(host.pendingCount()).assertEqual(1);
        expect(host.armedDelaysMs.length).assertEqual(1);
        // A sample that would outlive the deadline extends it.
        host.advanceTo(2599);
        booster.boostFor(600);
        expect(host.armedDelaysMs.length).assertEqual(1);
        host.advanceTo(2600);
        host.firePending();
        expect(booster.isRunning()).assertTrue();
        expect(host.armedDelaysMs[1]).assertEqual(599);
        host.advanceTo(3199);
        // Idle expiry tears the pump down and clears the deadline.
        host.firePending();
        expect(booster.isRunning()).assertFalse();
        expect(host.pendingCount()).assertEqual(0);
        if (pump !== null) {
          expect(pump.stopCount).assertEqual(1);
          expect(pump.offCount).assertEqual(1);
        }
        // The next gesture starts a brand-new window and a new pump.
        host.advanceTo(5000);
        booster.boostFor(600);
        expect(host.armedDelaysMs[2]).assertEqual(600);
        expect(factory.createdCount).assertEqual(2);
        booster.dispose();
        expect(host.pendingCount()).assertEqual(0);
      });

      it('rapidTouchBurstKeepsASingleLiveTimer', 0, () => {
        const host: FakeFrameBoostTimerHost = new FakeFrameBoostTimerHost();
        const factory: FakeDisplaySyncPumpFactory = new FakeDisplaySyncPumpFactory();
        const booster: DisplaySync120HzBooster = makeTestBooster(host, factory, []);
        for (let i = 0; i < 40; i++) {
          host.advanceTo(1000 + i * 8);
          booster.boostFor(i % 5 === 0 ? FRAME_BOOST_FLING_MS : 600);
          // One live idle timer at any instant — never an accumulating pile.
          expect(host.pendingCount()).assertEqual(1);
        }
        expect(host.armedDelaysMs.length).assertEqual(1);
        expect(host.clearedTimers).assertEqual(0);
        expect(factory.createdCount).assertEqual(1);
        booster.dispose();
        expect(host.pendingCount()).assertEqual(0);
      });

      it('repeatedStartStopDisposeCyclesLeakNoTimers', 0, () => {
        const host: FakeFrameBoostTimerHost = new FakeFrameBoostTimerHost();
        const factory: FakeDisplaySyncPumpFactory = new FakeDisplaySyncPumpFactory();
        const booster: DisplaySync120HzBooster = makeTestBooster(host, factory, []);
        for (let cycle = 0; cycle < 5; cycle++) {
          booster.boostFor(600);
          expect(booster.isRunning()).assertTrue();
          expect(host.pendingCount()).assertEqual(1);
          booster.stop();
          expect(booster.isRunning()).assertFalse();
          expect(host.pendingCount()).assertEqual(0);
        }
        booster.boostFor(600);
        expect(host.pendingCount()).assertEqual(1);
        booster.dispose();
        expect(host.pendingCount()).assertEqual(0);
        expect(booster.isDisposed()).assertTrue();
        expect(factory.createdCount).assertEqual(6);
        // A disposed booster can never restart the pump or arm a timer.
        booster.boostFor(600);
        expect(host.pendingCount()).assertEqual(0);
        expect(factory.createdCount).assertEqual(6);
        expect(booster.coalescedBoostFor(600, 0)).assertFalse();
      });

      it('pumpCreationFailureIsSafeAndLeakFree', 0, () => {
        const host: FakeFrameBoostTimerHost = new FakeFrameBoostTimerHost();
        const factory: FakeDisplaySyncPumpFactory = new FakeDisplaySyncPumpFactory();
        factory.failOnCreate = true;
        const booster: DisplaySync120HzBooster = makeTestBooster(host, factory, []);
        // Must swallow the engine refusal — never throw into onTouch.
        booster.boostFor(FRAME_BOOST_FLING_MS);
        expect(booster.isRunning()).assertFalse();
        expect(host.pendingCount()).assertEqual(0);
        expect(factory.createdCount).assertEqual(1);
        booster.dispose();
        expect(booster.isDisposed()).assertTrue();
        expect(host.pendingCount()).assertEqual(0);
      });

      it('frameListenerReceivesFramesOnlyWhileAlive', 0, () => {
        const host: FakeFrameBoostTimerHost = new FakeFrameBoostTimerHost();
        const factory: FakeDisplaySyncPumpFactory = new FakeDisplaySyncPumpFactory();
        const frames: Array<number> = [];
        const booster: DisplaySync120HzBooster = makeTestBooster(host, factory, frames);
        booster.boostFor(600);
        const pump: FakeDisplaySyncPump | null = factory.lastPump;
        expect(pump !== null).assertTrue();
        if (pump !== null) {
          pump.emitFrame(11);
          pump.emitFrame(22);
        }
        expect(frames.length).assertEqual(2);
        expect(frames[0]).assertEqual(11);
        expect(frames[1]).assertEqual(22);
        booster.dispose();
        if (pump !== null) {
          pump.emitFrame(33);
        }
        expect(frames.length).assertEqual(2);
      });

      it('coalescedBoostForHonoursTheInjectedClock', 0, () => {
        const host: FakeFrameBoostTimerHost = new FakeFrameBoostTimerHost();
        const factory: FakeDisplaySyncPumpFactory = new FakeDisplaySyncPumpFactory();
        const booster: DisplaySync120HzBooster = makeTestBooster(host, factory, []);
        expect(booster.coalescedBoostFor(600)).assertTrue();
        host.advanceTo(host.nowMs() + FRAME_BOOST_REARM_COALESCE_MS - 1);
        expect(booster.coalescedBoostFor(600)).assertFalse();
        host.advanceTo(host.nowMs() + 1);
        expect(booster.coalescedBoostFor(600)).assertTrue();
        // An explicit zero gap disables coalescing (release-kind semantics).
        expect(booster.coalescedBoostFor(600, 0)).assertTrue();
        expect(booster.coalescedBoostFor(600, 0)).assertTrue();
        booster.dispose();
        expect(booster.coalescedBoostFor(600, 0)).assertFalse();
      });
    });
  });
}
