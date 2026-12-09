/**
 * Iteration10Integration.test.ets — Stage-2 wiring pins for Iteration 10A.
 *
 * Covers the seams that only exist after merging the six Iteration 9 feature
 * worktrees:
 *  - SubscriptionSheetLogic pool resolution / header sentences;
 *  - EdgeControlPill drag helpers (vertical ratio, edge snap, incognito label,
 *    latency-free mode subtitle);
 *  - ProxyManager selection helpers: real Selector discovery for a stale
 *    activeGroup, the concrete busy reason, and the STRICT 2-hop chained
 *    rebuild for a node outside the live 60-slot pool;
 *  - the adaptive fast-failover heartbeat delay (10 s burst on failure,
 *    normal cadence on recovery, no burst while offline);
 *  - the configurable landing role (no personal brand hardcoded).
 *
 * Pure logic only: no Kit API, no device, no network.
 *
 * Mirrored pair: entry/src/test/Iteration10Integration.test.ets and
 * entry/src/ohosTest/ets/test/Iteration10Integration.test.ets — keep both in
 * sync; only the import paths differ.
 */

import { describe, it, expect } from '@ohos/hypium';
import {
  ChainAdvancedConfig,
  LandingExitConfig,
  LandingProtocol,
  ProxyMode,
  ProxyNode,
  ProxyRuntimeState,
  RegionTier,
  SubscriptionRecord,
  TransitSelectionMode
} from '../../../main/ets/contracts/ProxyContracts';
import {
  computePooledNodeCount,
  formatSubscriptionHeaderSummary,
  isSubscriptionEnabledInPool,
  resolveEnabledSubscriptionIds
} from '../../../main/ets/ui/proxy/SubscriptionSheetLogic';
import {
  clampEdgePillTopForIme,
  clampFabTop,
  clampPillYRatio,
  computeExpandedPillWidthVp,
  computePillDetailContentVp,
  effectiveEdgePillViewportHeightVp,
  estimatePillTextWidthVp,
  formatPillLabel,
  formatShortPillName,
  PILL_SIDE_LEFT,
  PILL_SIDE_RIGHT,
  pillModeSubtitle,
  snapPillSide
} from '../../../main/ets/ui/shell/EdgeControlPill';
import {
  computeStickyRescheduleDelayMs,
  DeadPreferredTapDecision,
  isStrictLandingChainName,
  OUT_OF_POOL_TIMEOUT_ERROR,
  pickSelectorGroupForNode,
  resolveChainedSelectionTarget,
  resolveDeadPreferredTap,
  SELECTION_BUSY_ERROR,
  SelectorGroupInfo,
  shouldRecoverSelectionFromError
} from '../../../main/ets/proxy/core/ProxyManager';
import { buildChainedPool } from '../../../main/ets/proxy/chain/ChainBuilder';
import { ChainBuildOutput, parseStructuredName } from '../../../main/ets/proxy/chain/ChainModel';
import { resolveImeHeightFromAvoidArea } from '../../../main/ets/entryability/EntryAbility';

// ---------------------------------------------------------------- fixtures

function makeSub(id: string, name: string, nodeCount: number,
  enabled: boolean): SubscriptionRecord {
  const record: SubscriptionRecord = {
    id: id,
    name: name,
    url: 'https://airport.example.com/sub?token=secret',
    updatedAt: 1000,
    nodeCount: nodeCount,
    updateIntervalHours: 24,
    active: false,
    enabled: enabled
  };
  return record;
}

function makeNode(name: string, server: string, airport: string): ProxyNode {
  const node: ProxyNode = {
    name: name,
    type: 'vless',
    server: server,
    port: 443,
    lines: [
      '- name: ' + name,
      '  type: vless',
      '  server: ' + server,
      '  port: 443',
      '  uuid: 00000000-0000-4000-8000-000000000000',
      '  tls: true'
    ],
    airport: airport,
    regionCode: '',
    regionLabel: '',
    regionTier: RegionTier.UNKNOWN,
    isNativeTag: false,
    delayMs: 0,
    alive: true
  };
  return node;
}

function landingExit(name: string): LandingExitConfig {
  const landing: LandingExitConfig = {
    enabled: true,
    name: name,
    protocol: LandingProtocol.HTTP,
    server: 'exit.example.test',
    port: 8080,
    username: 'muse',
    passwordEncrypted: 'vault://cipher-payload',
    uuidOrSecretEncrypted: '',
    sni: '',
    skipCertVerify: false
  };
  return landing;
}

function chainConfig(landingName: string, poolSize: number): ChainAdvancedConfig {
  const config: ChainAdvancedConfig = {
    enabled: true,
    transitMode: TransitSelectionMode.AUTO_FALLBACK_POOL,
    pinnedTransitNode: '',
    landing: landingExit(landingName),
    probeTransitSeparately: true,
    consecutiveFailThreshold: 3,
    switchCooldownSeconds: 1800,
    fallbackPoolSize: poolSize,
    maxSlotsPerSharedHost: 4,
    strictProtocolGate: true,
    rejectOverseasQuic: true,
    bypassAirportDomains: true
  };
  return config;
}

function selectorGroup(name: string, type: string,
  members: Array<string>): SelectorGroupInfo {
  const group: SelectorGroupInfo = {
    name: name,
    type: type,
    members: members
  };
  return group;
}

export default function iteration10IntegrationTest() {
  describe('iteration10Integration', () => {
    // ------------------------------------------------------------------
    // Subscription sheet pool logic
    // ------------------------------------------------------------------
    describe('subscriptionSheetLogic', () => {
      const subs: Array<SubscriptionRecord> = [
        makeSub('a', '机场 A', 4, true),
        makeSub('b', '机场 B', 3, false)
      ];

      it('emptySelectionMeansAllForBackwardCompatibility', 0, () => {
        const resolved: Array<string> = resolveEnabledSubscriptionIds(subs, []);
        expect(resolved.length).assertEqual(2);
        expect(resolved[0]).assertEqual('a');
        expect(resolved[1]).assertEqual('b');
      });

      it('explicitSelectionIsFilteredToExistingIds', 0, () => {
        const resolved: Array<string> = resolveEnabledSubscriptionIds(subs, ['b', 'ghost']);
        expect(resolved.length).assertEqual(1);
        expect(resolved[0]).assertEqual('b');
        expect(isSubscriptionEnabledInPool('b', subs, ['b'])).assertTrue();
        expect(isSubscriptionEnabledInPool('a', subs, ['b'])).assertFalse();
      });

      it('pooledNodeCountUsesEnabledOnly', 0, () => {
        expect(computePooledNodeCount(subs, [])).assertEqual(7);
        expect(computePooledNodeCount(subs, ['a'])).assertEqual(4);
        expect(computePooledNodeCount(subs, ['b'])).assertEqual(3);
        // An authoritative empty selection (all toggled off) is NOT default-all.
        expect(computePooledNodeCount(subs, [], false)).assertEqual(0);
        // The legacy helper rule stays available for the explicit opt-in, but
        // the sheet/tab now pass false once subscriptions are saved.
        expect(isSubscriptionEnabledInPool('a', subs, [], true)).assertTrue();
        expect(isSubscriptionEnabledInPool('a', subs, [], false)).assertFalse();
      });

      it('chainedHeaderReportsEnabledRatioAndPooledNodes', 0, () => {
        expect(formatSubscriptionHeaderSummary(true, subs, ['a'], 'a'))
          .assertEqual('链式前置池 · 已启用 1/2 个订阅 · 共 4 节点');
        expect(formatSubscriptionHeaderSummary(true, subs, [], 'a'))
          .assertEqual('链式前置池 · 已启用 2/2 个订阅 · 共 7 节点');
        expect(formatSubscriptionHeaderSummary(true, subs, [], 'a', false))
          .assertEqual('链式前置池 · 已启用 0/2 个订阅 · 共 0 节点');
      });

      it('standardHeaderShowsTheSingleActiveSubscription', 0, () => {
        expect(formatSubscriptionHeaderSummary(false, subs, ['a'], 'a'))
          .assertEqual('普通代理 · 单选 1 个订阅（当前 4 节点）');
        expect(formatSubscriptionHeaderSummary(false, subs, [], 'b'))
          .assertEqual('普通代理 · 单选 1 个订阅（当前 3 节点）');
      });
    });

    // ------------------------------------------------------------------
    // Edge capsule helpers
    // ------------------------------------------------------------------
    describe('edgeControlPillHelpers', () => {
      it('clampPillYRatioKeepsTheSafeBand', 0, () => {
        expect(clampPillYRatio(0.24)).assertEqual(0.24);
        expect(clampPillYRatio(-2)).assertEqual(0.10);
        expect(clampPillYRatio(9)).assertEqual(0.84);
        expect(clampPillYRatio(NaN)).assertEqual(0.24);
      });

      it('snapPillSideUsesThePillCenter', 0, () => {
        expect(snapPillSide(100, 400)).assertEqual(PILL_SIDE_LEFT);
        expect(snapPillSide(300, 400)).assertEqual(PILL_SIDE_RIGHT);
        // Exactly on the midpoint docks right (>= half).
        expect(snapPillSide(200, 400)).assertEqual(PILL_SIDE_RIGHT);
        expect(snapPillSide(NaN, 400)).assertEqual(PILL_SIDE_RIGHT);
      });

      it('incognitoPillLabelIsLocalized', 0, () => {
        // D5: the ephemeral profile is internally named `Incognito · US`, so
        // the explicit flag is what yields the localized 无痕 label.
        expect(formatPillLabel('IG', 'Incognito · US', true)).assertEqual('无痕');
        expect(formatPillLabel('M1', 'Muse · US-1', false)).assertEqual('Muse 1');
        expect(formatShortPillName('IG', 'Incognito · US')).assertEqual('Incognito');
      });

      it('modeSubtitleCarriesNoLatency', 0, () => {
        const chained: string = pillModeSubtitle(ProxyMode.CHAINED);
        const standard: string = pillModeSubtitle(ProxyMode.STANDARD);
        const direct: string = pillModeSubtitle(ProxyMode.DIRECT);
        expect(chained).assertEqual('链式');
        expect(standard).assertEqual('普通');
        expect(direct).assertEqual('直连');
        expect(chained.indexOf('ms') < 0).assertTrue();
        expect(standard.indexOf('ms') < 0).assertTrue();
        expect(direct.indexOf('ms') < 0).assertTrue();
      });

      // ----------------------------------------------------------------
      // Iteration 30A: content-fitted expanded width (no blank space)
      // ----------------------------------------------------------------
      it('expandedWidthHugsAShortDefaultLabel', 0, () => {
        // Old hardcoded 84vp slot → 136vp capsule left a hollow band. The
        // content-fitted capsule must be far tighter for "Muse 1" + 链式.
        const width: number = computeExpandedPillWidthVp('Muse 1', '链式');
        expect(width <= 106).assertTrue();
        expect(width >= 90).assertTrue();
        // ...and even tighter for the 2-glyph 无痕 label.
        const incognito: number = computeExpandedPillWidthVp('无痕', '链式');
        expect(incognito <= 96).assertTrue();
        expect(incognito < width).assertTrue();
      });

      it('expandedWidthIsBoundedForALongRename', 0, () => {
        // A 10-char rename grows cleanly but stays capped (never unbounded).
        const long: number = computeExpandedPillWidthVp('HongKong01', '链式');
        expect(long <= 132).assertTrue();
        expect(long >= computeExpandedPillWidthVp('Muse 1', '链式')).assertTrue();
        // The text column itself never exceeds its 72vp cap.
        expect(estimatePillTextWidthVp('HongKong01', '链式') <= 72).assertTrue();
      });

      it('expandedWidthIsSideIndependent', 0, () => {
        // Width is computed from content only: mirrored docks render the
        // same width, the layout merely flips the child order.
        const label: string = formatPillLabel('M1', 'Muse · US-1', false);
        const left: number = computeExpandedPillWidthVp(label, pillModeSubtitle(ProxyMode.CHAINED));
        const right: number = computeExpandedPillWidthVp(label, pillModeSubtitle(ProxyMode.CHAINED));
        expect(left).assertEqual(right);
        expect(PILL_SIDE_LEFT === PILL_SIDE_RIGHT).assertFalse();
      });

      it('detailContentIsChevronPlusTextColumn', 0, () => {
        // The slot is exactly chevron (8) + gap (4) + text column.
        const label: string = 'Muse 1';
        const subtitle: string = '链式';
        const text: number = estimatePillTextWidthVp(label, subtitle);
        expect(computePillDetailContentVp(label, subtitle)).assertEqual(12 + text);
        // The subtitle row (dot 5 + gap 4 + 链式) drives the 34vp floor.
        expect(text >= 34).assertTrue();
      });
    });

    // ------------------------------------------------------------------
    // Edge pill IME clamping (Iterations 22B / 24E / 26D)
    // ------------------------------------------------------------------
    describe('edgePillImeClamping', () => {
      const SCREEN: number = 800;
      const TOP_INSET: number = 24;
      const BOTTOM_INSET: number = 24;
      const PILL_HEIGHT: number = 42;
      /** Lifted web bottom tab bar height the pill must clear (vp). */
      const TAB_BAR: number = 56;
      /** `+ Message` composer pill above the tab bar the pill must clear (vp). */
      const COMPOSER: number = 64;
      /** Breathing room above the composer (vp). */
      const TAB_BAR_GAP: number = 12;
      /** Total IME clearance: tab bar + composer + breathing room (vp). */
      const IME_CLEARANCE: number = TAB_BAR + COMPOSER + TAB_BAR_GAP;

      it('effectiveViewportHeightSubtractsOnlyTheOpenIme', 0, () => {
        expect(effectiveEdgePillViewportHeightVp(SCREEN, 0)).assertEqual(800);
        expect(effectiveEdgePillViewportHeightVp(SCREEN, 300)).assertEqual(500);
        // A mid-transition IME taller than the screen floors at 0.
        expect(effectiveEdgePillViewportHeightVp(SCREEN, 2000)).assertEqual(0);
        // Closed / invalid samples mean "no keyboard".
        expect(effectiveEdgePillViewportHeightVp(SCREEN, -50)).assertEqual(800);
        expect(effectiveEdgePillViewportHeightVp(SCREEN, NaN)).assertEqual(800);
      });

      it('normalModeKeepsTheExactDockedClamp', 0, () => {
        // Closed IME: the helper must return EXACTLY the drag clamp, so the
        // docked position never changes while the keyboard is away.
        expect(clampEdgePillTopForIme(SCREEN, 0, TOP_INSET, BOTTOM_INSET, 0.25, PILL_HEIGHT))
          .assertEqual(200);
        expect(clampEdgePillTopForIme(SCREEN, 0, TOP_INSET, BOTTOM_INSET, 0.25, PILL_HEIGHT))
          .assertEqual(clampFabTop(0.25 * SCREEN, TOP_INSET, BOTTOM_INSET, SCREEN, PILL_HEIGHT));
        // A bottom-docked ratio clamps exactly like the drag clamp does.
        expect(clampEdgePillTopForIme(SCREEN, 0, TOP_INSET, BOTTOM_INSET, 0.84, PILL_HEIGHT))
          .assertEqual(clampFabTop(0.84 * SCREEN, TOP_INSET, BOTTOM_INSET, SCREEN, PILL_HEIGHT));
      });

      it('openImeLiftsThePillAboveKeyboardTabBarAndComposer', 0, () => {
        // Iteration 26D: the clearance is 132vp = 56vp tab bar + 64vp
        // `+ Message` composer + 12vp breathing room, so the capsule clears
        // the keyboard, the tab bar AND the composer.
        expect(IME_CLEARANCE).assertEqual(132);
        const ime: number = 300;
        const keyboardTop: number = SCREEN - ime;
        const lifted: number = clampEdgePillTopForIme(SCREEN, ime, TOP_INSET, BOTTOM_INSET,
          0.84, PILL_HEIGHT);
        // Fully above the keyboard AND the lifted 56vp web bottom tab bar +
        // 64vp composer: bottom <= keyboardTop - (56 + 64 + 12).
        expect(lifted + PILL_HEIGHT <= keyboardTop - 132).assertTrue();
        expect(lifted + PILL_HEIGHT <= keyboardTop - TAB_BAR - COMPOSER - TAB_BAR_GAP)
          .assertTrue();
        expect(lifted).assertEqual(keyboardTop - 132 - PILL_HEIGHT);
        // The yRatio is an INPUT only: closing the IME restores the exact
        // original docked y for the very same ratio.
        const restored: number = clampEdgePillTopForIme(SCREEN, 0, TOP_INSET, BOTTOM_INSET,
          0.84, PILL_HEIGHT);
        expect(restored).assertEqual(clampFabTop(0.84 * SCREEN, TOP_INSET, BOTTOM_INSET,
          SCREEN, PILL_HEIGHT));
        expect(restored > lifted).assertTrue();
      });

      it('liftsADockedPillOutOfTheTabBarAndComposerZone', 0, () => {
        // Ratio 0.55 = 440vp: above a 300vp keyboard (top 500) yet INSIDE the
        // lifted tab bar + composer band (368..500). The 12vp lift used to
        // leave the pill on the Chat tab icon and the 68vp lift parked it on
        // the `+ Message` composer lip; the 132vp lift must clear both.
        const lifted: number = clampEdgePillTopForIme(SCREEN, 300, TOP_INSET, BOTTOM_INSET,
          0.55, PILL_HEIGHT);
        expect(lifted).assertEqual(SCREEN - 300 - 132 - PILL_HEIGHT);
        expect(lifted + PILL_HEIGHT <= SCREEN - 300 - TAB_BAR - COMPOSER).assertTrue();
        expect(lifted + PILL_HEIGHT <= SCREEN - 300 - TAB_BAR - COMPOSER - TAB_BAR_GAP)
          .assertTrue();
      });

      it('pillAlreadyAboveTheKeyboardDoesNotMove', 0, () => {
        // Ratio 0.10 sits at y=80 — well above a 300vp keyboard.
        const docked: number = clampEdgePillTopForIme(SCREEN, 0, TOP_INSET, BOTTOM_INSET,
          0.10, PILL_HEIGHT);
        expect(clampEdgePillTopForIme(SCREEN, 300, TOP_INSET, BOTTOM_INSET, 0.10, PILL_HEIGHT))
          .assertEqual(docked);
        // ANY positive IME sample reserves the full fixed 132vp clearance
        // band (tab bar + composer + gap), independent of the keyboard size.
        expect(clampEdgePillTopForIme(SCREEN, 1, TOP_INSET, BOTTOM_INSET, 0.84, PILL_HEIGHT))
          .assertEqual(SCREEN - 1 - IME_CLEARANCE - PILL_HEIGHT);
      });

      it('extremeImeStillStaysBelowTheTopInset', 0, () => {
        // A near-fullscreen keyboard floors the lift at topInset + 24: the
        // pill never rides up under the status bar.
        const lifted: number = clampEdgePillTopForIme(SCREEN, 2000, TOP_INSET, BOTTOM_INSET,
          0.84, PILL_HEIGHT);
        expect(lifted).assertEqual(TOP_INSET + 24);
        expect(lifted > TOP_INSET).assertTrue();
      });
    });

    // ------------------------------------------------------------------
    // IME avoid-area resolution (Iteration 29A)
    // ------------------------------------------------------------------
    describe('imeAvoidAreaResolution', () => {
      // AvoidAreaType.TYPE_KEYBOARD = 3 in the API 26 SDK enum.
      const KEYBOARD_TYPE: number = 3;

      it('keyboardAvoidAreaResolvesTheImeHeight', 0, () => {
        // A mid-session candidate-bar / emoji-panel resize (e.g. +141px)
        // resolves to the exact new height; a closed keyboard resolves 0.
        expect(resolveImeHeightFromAvoidArea(KEYBOARD_TYPE, KEYBOARD_TYPE, 987))
          .assertEqual(987);
        expect(resolveImeHeightFromAvoidArea(KEYBOARD_TYPE, KEYBOARD_TYPE, 0))
          .assertEqual(0);
      });

      it('nonKeyboardAvoidAreasAreIgnored', 0, () => {
        // System / cutout / navigation-indicator samples must never be
        // mistaken for an IME height.
        expect(resolveImeHeightFromAvoidArea(0, KEYBOARD_TYPE, 987)).assertNull();
        expect(resolveImeHeightFromAvoidArea(1, KEYBOARD_TYPE, 987)).assertNull();
        expect(resolveImeHeightFromAvoidArea(4, KEYBOARD_TYPE, 987)).assertNull();
      });

      it('negativeAndInvalidHeightsClampToZero', 0, () => {
        expect(resolveImeHeightFromAvoidArea(KEYBOARD_TYPE, KEYBOARD_TYPE, -40))
          .assertEqual(0);
        expect(resolveImeHeightFromAvoidArea(KEYBOARD_TYPE, KEYBOARD_TYPE, NaN))
          .assertEqual(0);
      });
    });

    // ------------------------------------------------------------------
    // Standard-mode Selector discovery (stale activeGroup)
    // ------------------------------------------------------------------
    describe('standardSelectorDiscovery', () => {
      const groups: Array<SelectorGroupInfo> = [
        selectorGroup('Muse · 自动选择', 'URLTest', ['🇺🇸 US 01']),
        selectorGroup('Muse · 出口', 'Selector', ['DIRECT', '🇺🇸 US 01']),
        selectorGroup('自动容灾优选', 'Selector', ['落地出口 | A | 🇺🇸 US 01'])
      ];

      it('stalePreferredGroupFallsBackToTheRealSelector', 0, () => {
        // The remembered activeGroup after a mode toggle is the chained exit
        // group, which does not exist / list the node in standard mode.
        const hit = pickSelectorGroupForNode(groups, '🇺🇸 US 01', 'Muse · 链式出口');
        expect(hit !== null).assertTrue();
        expect(hit!.group).assertEqual('Muse · 出口');
        expect(hit!.node).assertEqual('🇺🇸 US 01');
      });

      it('preferredSelectorWinsWhenItContainsTheNode', 0, () => {
        const hit = pickSelectorGroupForNode(groups, '落地出口 | A | 🇺🇸 US 01', '自动容灾优选');
        expect(hit !== null).assertTrue();
        expect(hit!.group).assertEqual('自动容灾优选');
      });

      it('unicodeEscapedMemberMatchesTheRawName', 0, () => {
        const escaped: string = '\\U0001F1FA\\U0001F1F8 US 01';
        const hit = pickSelectorGroupForNode(groups, escaped, '');
        expect(hit !== null).assertTrue();
        expect(hit!.group).assertEqual('Muse · 出口');
        expect(hit!.node).assertEqual('🇺🇸 US 01');
      });

      it('nonSelectorGroupsAndUnknownNodesAreIgnored', 0, () => {
        expect(pickSelectorGroupForNode(groups, 'ghost-node', '')).assertNull();
        expect(pickSelectorGroupForNode(groups, '', 'Muse · 出口')).assertNull();
      });

      it('busyReasonIsConcreteChinese', 0, () => {
        expect(SELECTION_BUSY_ERROR).assertEqual('正在测速或切换中，请稍候再试');
      });
    });

    // ------------------------------------------------------------------
    // Chained outside-pool rebuild (STRICT 2-hop, never 1-hop)
    // ------------------------------------------------------------------
    describe('chainedOutsidePoolRebuild', () => {
      it('strictLandingChainDetectorRejectsPlainAndTransitNames', 0, () => {
        expect(isStrictLandingChainName('落地出口 | A | US 01')).assertTrue();
        expect(isStrictLandingChainName('自建落地 | A | US 01')).assertTrue();
        // An UNNAMED landing role is the bare server IP: still a landing chain.
        expect(isStrictLandingChainName('203.0.113.7 | example-airport | 🇭🇰 V-HK 01')).assertTrue();
        expect(isStrictLandingChainName('US 01')).assertFalse();
        expect(isStrictLandingChainName('前置 | A | US 01')).assertFalse();
        expect(isStrictLandingChainName('')).assertFalse();
      });

      it('mintsAndMatchesTheConfiguredLandingRole', 0, () => {
        const nodes: Array<ProxyNode> = [makeNode('DE 01', 'de1.alpha.test', '机场A')];
        const members: Array<string> = ['自建落地 | 机场A | DE 01'];
        expect(resolveChainedSelectionTarget('DE 01', members, nodes, '自建落地'))
          .assertEqual('自建落地 | 机场A | DE 01');
        // Outside the live pool still resolves to '' — the caller must never
        // fall back to a plain 1-hop PUT.
        expect(resolveChainedSelectionTarget('DE 01', [], nodes, '自建落地')).assertEqual('');
        expect(resolveChainedSelectionTarget('ghost', members, nodes, '自建落地'))
          .assertEqual('');
      });

      it('preferredNodeIsForcedIntoTheCappedPoolAsA2HopChain', 0, () => {
        const candidates: Array<ProxyNode> = [
          makeNode('HK 01', 'hk1.alpha.test', '机场A'),
          makeNode('JP 01', 'jp1.alpha.test', '机场B'),
          makeNode('SG 01', 'sg1.alpha.test', '机场C'),
          makeNode('DE 01', 'de1.alpha.test', '机场A')
        ];
        const health: Map<string, number> = new Map<string, number>();
        health.set('HK 01', 10);
        health.set('JP 01', 20);
        health.set('SG 01', 30);
        // The preferred node would normally be truncated out of a 2-slot pool.
        health.set('DE 01', 999999);
        const output: ChainBuildOutput = buildChainedPool(candidates,
          chainConfig('自建落地', 2), 'secret', health, new Set<string>(), '', 'DE 01');
        expect(output.fallbackMembers.length).assertEqual(2);
        const expected: string = '自建落地 | 机场A | DE 01';
        expect(output.fallbackMembers.indexOf(expected) >= 0).assertTrue();
        // STRICT 2-hop: the member is a landing chain, never the plain node.
        expect(output.fallbackMembers.indexOf('DE 01') < 0).assertTrue();
        const parsed = parseStructuredName(expected);
        expect(parsed.role).assertEqual('landing');
        expect(parsed.airport).assertEqual('机场A');
        expect(parsed.label).assertEqual('DE 01');
      });
    });

    // ------------------------------------------------------------------
    // Dead 池外 tap recovery (Iteration 15A)
    // ------------------------------------------------------------------
    describe('outOfPoolDeadTapRecovery', () => {
      it('deadTapKeepsVerified2HopChainAndClearsPreference', 0, () => {
        const decision: DeadPreferredTapDecision =
          resolveDeadPreferredTap(-1, '落地出口 | 机场A | HK 01', true);
        expect(decision.fallback).assertTrue();
        expect(decision.clearPreferred).assertTrue();
        // Never stranded in ERROR: the verified chain stays live and the
        // ArkWeb gate stays open.
        expect(decision.state).assertEqual(ProxyRuntimeState.RUNNING);
        expect(decision.verifiedExitReady).assertTrue();
        expect(decision.lastError).assertEqual(OUT_OF_POOL_TIMEOUT_ERROR);
        expect(OUT_OF_POOL_TIMEOUT_ERROR).assertEqual('该节点当前超时，已保持原可用链式线路');
      });

      it('plainOrTransitFallbackIsNeverAccepted', 0, () => {
        // STRICT 2-hop: a plain 1-hop name must never become the fallback.
        const plain: DeadPreferredTapDecision =
          resolveDeadPreferredTap(-1, 'HK 01', true);
        expect(plain.fallback).assertTrue();
        expect(plain.state).assertEqual(ProxyRuntimeState.ERROR);
        expect(plain.verifiedExitReady).assertFalse();
        const transit: DeadPreferredTapDecision =
          resolveDeadPreferredTap(-1, '前置 | 机场A | HK 01', true);
        expect(transit.state).assertEqual(ProxyRuntimeState.ERROR);
        expect(transit.verifiedExitReady).assertFalse();
      });

      it('unverifiedOrMissingFallbackFailsClosed', 0, () => {
        const unverified: DeadPreferredTapDecision =
          resolveDeadPreferredTap(-1, '落地出口 | 机场A | HK 01', false);
        expect(unverified.state).assertEqual(ProxyRuntimeState.ERROR);
        expect(unverified.verifiedExitReady).assertFalse();
        const missing: DeadPreferredTapDecision = resolveDeadPreferredTap(-1, '', true);
        expect(missing.state).assertEqual(ProxyRuntimeState.ERROR);
        expect(missing.verifiedExitReady).assertFalse();
        // Every dead-tap decision still carries the concrete Chinese reason.
        expect(missing.lastError).assertEqual(OUT_OF_POOL_TIMEOUT_ERROR);
      });

      it('alivePreferredChainIsNotClearedOrFallenBack', 0, () => {
        const alive: DeadPreferredTapDecision = resolveDeadPreferredTap(180, '', false);
        expect(alive.fallback).assertFalse();
        expect(alive.clearPreferred).assertFalse();
        expect(alive.state).assertEqual(ProxyRuntimeState.RUNNING);
        expect(alive.lastError).assertEqual('');
        // Zero / negative samples are timeouts, never a healthy route.
        expect(resolveDeadPreferredTap(0, '', false).fallback).assertTrue();
        expect(resolveDeadPreferredTap(-2, '', false).fallback).assertTrue();
      });

      it('errorStateTapIsARecoveryRequest', 0, () => {
        expect(shouldRecoverSelectionFromError(ProxyRuntimeState.ERROR)).assertTrue();
        expect(shouldRecoverSelectionFromError(ProxyRuntimeState.RUNNING)).assertFalse();
        expect(shouldRecoverSelectionFromError(ProxyRuntimeState.IDLE)).assertFalse();
        expect(shouldRecoverSelectionFromError(ProxyRuntimeState.STARTING)).assertFalse();
        expect(shouldRecoverSelectionFromError(ProxyRuntimeState.STOPPING)).assertFalse();
      });
    });

    // ------------------------------------------------------------------
    // Fast failover heartbeat integration
    // ------------------------------------------------------------------
    describe('fastFailoverHeartbeatIntegration', () => {
      it('healthyUsesTheConfiguredInterval', 0, () => {
        expect(computeStickyRescheduleDelayMs(60, 0, true)).assertEqual(60000);
        expect(computeStickyRescheduleDelayMs(180, 0, true)).assertEqual(180000);
      });

      it('firstFailureSchedulesThe10sBurst', 0, () => {
        expect(computeStickyRescheduleDelayMs(60, 1, true)).assertEqual(10000);
        expect(computeStickyRescheduleDelayMs(60, 3, true)).assertEqual(10000);
        // Background healthy cadence floors at 90 s, but a live failure still
        // gets the fast 10 s confirmation burst.
        expect(computeStickyRescheduleDelayMs(90, 1, true)).assertEqual(10000);
      });

      it('recoveryRelaxesImmediately', 0, () => {
        expect(computeStickyRescheduleDelayMs(60, 0, true)).assertEqual(60000);
      });

      it('offlineNeverBursts', 0, () => {
        expect(computeStickyRescheduleDelayMs(60, 2, false)).assertEqual(60000);
        expect(computeStickyRescheduleDelayMs(90, 2, false)).assertEqual(90000);
      });

      it('nonFiniteStreakIsSafe', 0, () => {
        expect(computeStickyRescheduleDelayMs(60, NaN, true)).assertEqual(60000);
      });
    });
  });
}
