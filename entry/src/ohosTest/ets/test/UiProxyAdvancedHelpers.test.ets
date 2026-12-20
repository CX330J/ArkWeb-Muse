/**
 * UiProxyAdvancedHelpers.test.ets — Hypium unit tests for the pure
 * formatting / parsing / decision helpers in ui/proxy/ProxyUiModels.ets.
 *
 * Covers:
 *   - formatByteSize (0 B / KB / MB / GB)
 *   - formatDelayText (ms / 超时 / 未测速)
 *   - delayStatusColor (green / amber / red / gray bands)
 *   - formatAttributionLabel (all six statuses)
 *   - landingProtocolLabel / landingSecretStateOf (collapsed landing summary)
 *   - shouldShowHomeShortcut (Control Hub header ⌂ policy)
 *   - toNodeSortMode (node sort SegmentedBar mapping)
 *   - nodeBadgePrefix (no duplicate flag emoji in node rows)
 *   - parseQuickLandingPreview (bare / http / socks5 / invalid forms)
 *   - normalizeScoreWeightsSum (renormalize + all-zero)
 *   - wildcardMatch / ssidRuleMatches / resolveNetworkAction
 *   - shouldReplaceCandidate (OpenWrt +15 / ×1.25 hysteresis)
 *
 * The trailing side-effect imports of ProxyTabView / AdvancedProxyTabView
 * pull the full ui/proxy + ui/advanced component graph into the unit-test
 * compile unit so `hvigor test` type-checks every new UI file (the HAP
 * compile graph is rooted at pages/Index, which Phase 2D does not touch).
 */

import { describe, it, expect } from '@ohos/hypium';
import {
  HopAttributionStatus,
  LandingExitConfig,
  LandingProtocol,
  ProxyMode,
  ProxyNode,
  ProxyRuntimeState,
  RegionTier,
  ScoreWeights,
  SubscriptionRecord
} from '../../../main/ets/contracts/ProxyContracts';
import {
  filterAndSortNodes,
  isNodeMatchingActive,
  NodeExplorerDataSource,
  NodePurityEntry,
  NodeSortMode,
  NODE_PAGE_INITIAL,
  NODE_PAGE_STEP,
  sliceVisibleWindow,
  toNodeSortMode,
  nodeBadgePrefix
} from '../../../main/ets/ui/proxy/NodeExplorerView';
import { clampFabTop, pillRingColor, pillRouteSummary } from '../../../main/ets/ui/shell/EdgeControlPill';
import {
  ProxyTabView,
  chainedSubscriptionDisplayName,
  chainedSubscriptionNodeCount,
  countEnabledSubscriptions,
  defaultSnapshot,
  heroModeColor,
  heroModeLabel,
  heroModePillBackground,
  heroNodeText,
  modeLabel
} from '../../../main/ets/ui/proxy/ProxyTabView';
import { AdvancedProxyTabView } from '../../../main/ets/ui/advanced/AdvancedProxyTabView';
import {
  defaultChainConfig,
  landingProtocolLabel,
  landingSecretStateOf,
  quickDraftToEditor,
  LandingEditorDraft
} from '../../../main/ets/ui/advanced/ChainedProxyCard';
import {
  computeSegmentThumbOffsetPercent,
  HUB_HEADER_BUTTON_GAP_VP,
  HUB_HEADER_BUTTON_HIT_HEIGHT_VP,
  HUB_HEADER_BUTTON_HIT_WIDTH_VP,
  HUB_HEADER_BUTTON_HIT_X_VP,
  HUB_HEADER_BUTTON_VISUAL_VP,
  HubTab,
  hubTabIndex,
  shouldShowHomeShortcut
} from '../../../main/ets/ui/hub/ControlHubSheet';
import {
  computeSegmentThumbGeometry,
  SegmentThumbGeometry
} from '../../../main/ets/ui/proxy/ProxyUiWidgets';
import { defaultFilterConfig } from '../../../main/ets/proxy/filter/FilterEngine';
import {
  landingConfigFromQuick,
  parseLandingQuickString,
  ParsedLandingInput
} from '../../../main/ets/proxy/chain/ChainModel';
import {
  ProxyUiColors,
  contrastRatio,
  formatByteSize,
  formatDelayText,
  delayStatusColor,
  delayStatusFill,
  formatAttributionLabel,
  parseQuickLandingPreview,
  quickDraftIsComplete,
  quickImportSuccessMessage,
  inferRegionCodeFromName,
  nodeRegionBadge,
  NodeRegionBadge,
  normalizeScoreWeightsSum,
  readableForegroundOn,
  regionCodeToFlagEmoji,
  toUserFacingProxyError,
  wildcardMatch,
  ssidRuleMatches,
  resolveNetworkAction,
  shouldReplaceCandidate,
  transportLabel,
  actionLabel,
  networkPillText,
  screeningPercent,
  regionBadgeText,
  nodeSubTagText,
  formatUpdatedTime,
  strictUnknownPenalty,
  UiNetworkAutomationState,
  UiNetworkEnv,
  UiNetworkAutoAction,
  UiSsidMatchMode,
  UiWifiSsidRule
} from '../../../main/ets/ui/proxy/ProxyUiModels';

function makeRule(
  id: string,
  pattern: string,
  matchMode: UiSsidMatchMode,
  action: UiNetworkAutoAction,
  enabled: boolean
): UiWifiSsidRule {
  const rule: UiWifiSsidRule = {
    id: id,
    pattern: pattern,
    matchMode: matchMode,
    action: action,
    enabled: enabled,
    note: ''
  };
  return rule;
}

/** Typed ProxyNode fixture for the node-explorer filter/sort/data-source tests. */
function makeNode(name: string, regionCode: string, delayMs: number, alive: boolean): ProxyNode {
  const node: ProxyNode = {
    name: name,
    type: 'vless',
    server: name.toLowerCase() + '.example.com',
    port: 443,
    lines: [],
    airport: 'unit-test',
    regionCode: regionCode,
    regionLabel: regionCode + ' Region',
    regionTier: RegionTier.SUPPORTED,
    isNativeTag: false,
    delayMs: delayMs,
    alive: alive
  };
  return node;
}

/** Typed purity snapshot fixture. */
function makePurity(nodeName: string, score: number): NodePurityEntry {
  const entry: NodePurityEntry = {
    nodeName: nodeName,
    compositeScore: score
  };
  return entry;
}

/** Typed subscription fixture for the ProxyTabView pool-summary tests. */
function makePoolSub(id: string, name: string, nodeCount: number): SubscriptionRecord {
  const record: SubscriptionRecord = {
    id: id,
    name: name,
    url: '',
    updatedAt: 0,
    nodeCount: nodeCount,
    updateIntervalHours: 24,
    active: false,
    enabled: true
  };
  return record;
}

/** Builds `count` name-sortable nodes ("n000", "n001", ...). */
function makeNumberedNodes(count: number): Array<ProxyNode> {
  const nodes: Array<ProxyNode> = [];
  for (let i = 0; i < count; i++) {
    let digits: string = i.toString();
    while (digits.length < 3) {
      digits = '0' + digits;
    }
    nodes.push(makeNode('n' + digits, 'US', 100, true));
  }
  return nodes;
}

/**
 * DataChangeListener double: counts `onDataReloaded` notifications and keeps
 * the full interface surface implemented (required by ArkTS `implements`).
 */
class RecordingDataListener implements DataChangeListener {
  reloadCount: number = 0;
  addCount: number = 0;
  moveCount: number = 0;
  deleteCount: number = 0;
  changeCount: number = 0;
  datasetChangeCount: number = 0;

  onDataReloaded(): void {
    this.reloadCount = this.reloadCount + 1;
  }

  onDataAdded(index: number): void {
    this.addCount = this.addCount + 1;
  }

  onDataAdd(index: number): void {
    this.addCount = this.addCount + 1;
  }

  onDataMoved(from: number, to: number): void {
    this.moveCount = this.moveCount + 1;
  }

  onDataMove(from: number, to: number): void {
    this.moveCount = this.moveCount + 1;
  }

  onDataDeleted(index: number): void {
    this.deleteCount = this.deleteCount + 1;
  }

  onDataDelete(index: number): void {
    this.deleteCount = this.deleteCount + 1;
  }

  onDataChanged(index: number): void {
    this.changeCount = this.changeCount + 1;
  }

  onDataChange(index: number): void {
    this.changeCount = this.changeCount + 1;
  }

  onDatasetChange(dataOperations: DataOperation[]): void {
    this.datasetChangeCount = this.datasetChangeCount + 1;
  }
}

export default function uiProxyAdvancedHelpersTest() {
  describe('uiProxyAdvancedHelpers', () => {
    // ------------------------------------------------------------------
    // formatByteSize
    // ------------------------------------------------------------------
    it('byteSizeZero', 0, () => {
      expect(formatByteSize(0)).assertEqual('0 B');
    });

    it('byteSizeNegativeIsZero', 0, () => {
      expect(formatByteSize(-5)).assertEqual('0 B');
    });

    it('byteSizeBytes', 0, () => {
      expect(formatByteSize(100)).assertEqual('100 B');
      expect(formatByteSize(1023)).assertEqual('1023 B');
    });

    it('byteSizeKilobytes', 0, () => {
      expect(formatByteSize(1024)).assertEqual('1 KB');
      expect(formatByteSize(512 * 1024)).assertEqual('512 KB');
      expect(formatByteSize(1536)).assertEqual('1.5 KB');
    });

    it('byteSizeMegabytes', 0, () => {
      // 1.24 MB = 1300234.24 → floor at two decimals is 1.24
      expect(formatByteSize(1300234)).assertEqual('1.24 MB');
      expect(formatByteSize(1024 * 1024)).assertEqual('1 MB');
    });

    it('byteSizeGigabytes', 0, () => {
      expect(formatByteSize(1073741824)).assertEqual('1 GB');
      expect(formatByteSize(3.5 * 1073741824)).assertEqual('3.5 GB');
    });

    // ------------------------------------------------------------------
    // formatDelayText
    // ------------------------------------------------------------------
    it('delayTextMeasured', 0, () => {
      expect(formatDelayText(128)).assertEqual('128 ms');
      expect(formatDelayText(42)).assertEqual('42 ms');
    });

    it('delayTextTimeout', 0, () => {
      expect(formatDelayText(0)).assertEqual('超时');
    });

    it('delayTextUnmeasured', 0, () => {
      expect(formatDelayText(-1)).assertEqual('未测速');
      expect(formatDelayText(-100)).assertEqual('未测速');
    });

    // ------------------------------------------------------------------
    // delayStatusColor
    // ------------------------------------------------------------------
    it('delayColorBands', 0, () => {
      expect(delayStatusColor(-1)).assertEqual('#475569');   // unmeasured neutral slate
      expect(delayStatusColor(0)).assertEqual('#DC2626');    // timeout red
      // Deepened light-mode bands: white ink clears WCAG AA on the solid pill.
      expect(delayStatusColor(150)).assertEqual('#15803D');  // fast green
      expect(delayStatusColor(199)).assertEqual('#15803D');
      expect(delayStatusColor(200)).assertEqual('#B45309');  // amber boundary
      expect(delayStatusColor(499)).assertEqual('#B45309');
      expect(delayStatusColor(500)).assertEqual('#DC2626');  // slow red
      expect(delayStatusColor(2000)).assertEqual('#DC2626');
    });

    it('delayStatusFillIsThemeAwareAndAaSafe', 0, () => {
      // Light mode: deepened bands + crisp WHITE ink (the live E2E screenshot
      // showed muddy dark ink on `运行中` / `269 ms`).
      expect(delayStatusFill(150, false)).assertEqual('#15803D');
      expect(delayStatusFill(269, false)).assertEqual('#B45309');
      expect(delayStatusFill(0, false)).assertEqual('#DC2626');
      expect(readableForegroundOn(delayStatusFill(150, false))).assertEqual('#FFFFFF');
      expect(readableForegroundOn(delayStatusFill(269, false))).assertEqual('#FFFFFF');
      expect(contrastRatio('#FFFFFF', '#15803D') >= 4.5).assertTrue();
      expect(contrastRatio('#FFFFFF', '#B45309') >= 4.5).assertTrue();
      // Dark mode: bright pastels keep the near-black ink at >= 7:1.
      expect(delayStatusFill(150, true)).assertEqual('#4ADE80');
      expect(delayStatusFill(269, true)).assertEqual('#FBBF24');
      expect(delayStatusFill(0, true)).assertEqual('#F87171');
      expect(readableForegroundOn(delayStatusFill(150, true))).assertEqual('#0B1F12');
      expect(contrastRatio('#0B1F12', '#4ADE80') >= 7).assertTrue();
      expect(contrastRatio('#0B1F12', '#FBBF24') >= 7).assertTrue();
      // Bright red pastel is ~6.2:1 with the near-black ink (still AA).
      expect(contrastRatio('#0B1F12', '#F87171') >= 4.5).assertTrue();
      // Unmeasured stays a neutral slate dot in both themes.
      expect(delayStatusFill(-1, false)).assertEqual('#94A3B8');
      expect(delayStatusFill(-1, true)).assertEqual('#94A3B8');
    });

    // ------------------------------------------------------------------
    // formatAttributionLabel
    // ------------------------------------------------------------------
    it('attributionLabels', 0, () => {
      expect(formatAttributionLabel(HopAttributionStatus.OK)).assertEqual('链路正常');
      expect(formatAttributionLabel(HopAttributionStatus.FRONT_FAIL)).assertEqual('前置中转故障');
      expect(formatAttributionLabel(HopAttributionStatus.EXIT_OR_TRANSIT_FAIL))
        .assertEqual('落地出口故障');
      expect(formatAttributionLabel(HopAttributionStatus.TRANSIENT)).assertEqual('临时波动');
      expect(formatAttributionLabel(HopAttributionStatus.OFFLINE)).assertEqual('网络离线');
      expect(formatAttributionLabel(HopAttributionStatus.UNKNOWN)).assertEqual('未诊断');
    });

    // ------------------------------------------------------------------
    // Collapsed landing summary helpers
    // ------------------------------------------------------------------
    it('landingProtocolBadges', 0, () => {
      expect(landingProtocolLabel(LandingProtocol.HTTP)).assertEqual('HTTP');
      expect(landingProtocolLabel(LandingProtocol.SOCKS5)).assertEqual('SOCKS5');
      expect(landingProtocolLabel(LandingProtocol.VLESS)).assertEqual('VLESS');
      expect(landingProtocolLabel(LandingProtocol.TROJAN)).assertEqual('Trojan');
    });

    it('landingSecretStateBands', 0, () => {
      // HTTP / SOCKS5 / Trojan authenticate with the password slot only.
      expect(landingSecretStateOf(LandingProtocol.HTTP, '', '')).assertEqual(0);
      expect(landingSecretStateOf(LandingProtocol.HTTP, 'plain-secret', '')).assertEqual(1);
      expect(landingSecretStateOf(LandingProtocol.HTTP, 'huks1:cipher', '')).assertEqual(2);
      expect(landingSecretStateOf(LandingProtocol.SOCKS5, 'huks1:cipher', '')).assertEqual(2);
      expect(landingSecretStateOf(LandingProtocol.TROJAN, 'plain-secret', '')).assertEqual(1);
      // A stale UUID mirror must NOT claim a password exists for these.
      expect(landingSecretStateOf(LandingProtocol.HTTP, '', 'huks1:stale-uuid')).assertEqual(0);
      expect(landingSecretStateOf(LandingProtocol.TROJAN, '', 'plain-uuid')).assertEqual(0);

      // VLESS authenticates with the UUID slot only.
      expect(landingSecretStateOf(LandingProtocol.VLESS, '', '')).assertEqual(0);
      expect(landingSecretStateOf(LandingProtocol.VLESS, '', 'plain-uuid')).assertEqual(1);
      expect(landingSecretStateOf(LandingProtocol.VLESS, '', 'huks1:cipher')).assertEqual(2);
      // A stale password mirror must NOT claim a UUID exists for VLESS.
      expect(landingSecretStateOf(LandingProtocol.VLESS, 'huks1:stale-password', '')).assertEqual(0);
    });

    // ------------------------------------------------------------------
    // Control Hub header home shortcut (⌂ only off the Muse home origin)
    // ------------------------------------------------------------------
    it('hubHomeShortcutPolicy', 0, () => {
      expect(shouldShowHomeShortcut('')).assertFalse();
      expect(shouldShowHomeShortcut('   ')).assertFalse();
      expect(shouldShowHomeShortcut('https://muse.ai')).assertFalse();
      expect(shouldShowHomeShortcut('https://muse.ai/videos')).assertFalse();
      expect(shouldShowHomeShortcut('https://MUSE.AI/home')).assertFalse();
      expect(shouldShowHomeShortcut('resource://rawfile/fp_selftest.html')).assertTrue();
      expect(shouldShowHomeShortcut('https://auth.muse.ai/login')).assertTrue();
    });

    // ------------------------------------------------------------------
    // Control Hub segmented switcher — single sliding thumb geometry
    // ------------------------------------------------------------------
    it('hubTabIndexMapsAllThreeTabs', 0, () => {
      expect(hubTabIndex(HubTab.ACCOUNTS)).assertEqual(0);
      expect(hubTabIndex(HubTab.PROXY)).assertEqual(1);
      expect(hubTabIndex(HubTab.ADVANCED)).assertEqual(2);
    });

    it('hubThumbOffsetPercentCoversAllThreeSlots', 0, () => {
      expect(computeSegmentThumbOffsetPercent(0, 3)).assertEqual('0%');
      expect(computeSegmentThumbOffsetPercent(1, 3)).assertEqual('33.33%');
      expect(computeSegmentThumbOffsetPercent(2, 3)).assertEqual('66.67%');
    });

    it('hubThumbOffsetPercentClampsOutOfRangeAndZeroCount', 0, () => {
      // Negative / too-large / non-finite indices clamp into the track.
      expect(computeSegmentThumbOffsetPercent(-4, 3)).assertEqual('0%');
      expect(computeSegmentThumbOffsetPercent(9, 3)).assertEqual('66.67%');
      expect(computeSegmentThumbOffsetPercent(Number.NaN, 3)).assertEqual('0%');
      expect(computeSegmentThumbOffsetPercent(1, 0)).assertEqual('0%');
      expect(computeSegmentThumbOffsetPercent(1, -3)).assertEqual('0%');
    });

    // ------------------------------------------------------------------
    // SegmentedBar — computeSegmentThumbGeometry (single sliding thumb)
    // ------------------------------------------------------------------
    it('segmentThumbGeometryTwoSegments', 0, () => {
      const first: SegmentThumbGeometry = computeSegmentThumbGeometry(0, 2, 300);
      expect(first.valid).assertTrue();
      expect(first.widthVp).assertEqual(150);
      expect(first.offsetVp).assertEqual(0);

      const second: SegmentThumbGeometry = computeSegmentThumbGeometry(1, 2, 300);
      expect(second.valid).assertTrue();
      expect(second.widthVp).assertEqual(150);
      expect(second.offsetVp).assertEqual(150);
      // Edge-to-edge: offset(last) + width === track.
      expect(second.offsetVp + second.widthVp).assertEqual(300);
      expect(second.widthVp * 2).assertEqual(300);
    });

    it('segmentThumbGeometryThreeSegments', 0, () => {
      const first: SegmentThumbGeometry = computeSegmentThumbGeometry(0, 3, 360);
      const second: SegmentThumbGeometry = computeSegmentThumbGeometry(1, 3, 360);
      const third: SegmentThumbGeometry = computeSegmentThumbGeometry(2, 3, 360);
      expect(first.widthVp).assertEqual(120);
      expect(first.offsetVp).assertEqual(0);
      expect(second.widthVp).assertEqual(120);
      expect(second.offsetVp).assertEqual(120);
      expect(third.widthVp).assertEqual(120);
      expect(third.offsetVp).assertEqual(240);
      // Exact edge-to-edge alignment on the last segment.
      expect(third.offsetVp + third.widthVp).assertEqual(360);
      expect(third.widthVp * 3).assertEqual(360);
    });

    it('segmentThumbGeometryClampsAndFlagsInvalidTracks', 0, () => {
      // Out-of-range indices clamp to the first / last segment.
      const under: SegmentThumbGeometry = computeSegmentThumbGeometry(-7, 3, 360);
      expect(under.valid).assertTrue();
      expect(under.offsetVp).assertEqual(0);
      const over: SegmentThumbGeometry = computeSegmentThumbGeometry(99, 3, 360);
      expect(over.valid).assertTrue();
      expect(over.offsetVp).assertEqual(240);
      // Zero / negative / non-finite track width -> invalid fallback.
      expect(computeSegmentThumbGeometry(1, 3, 0).valid).assertFalse();
      expect(computeSegmentThumbGeometry(1, 3, -20).valid).assertFalse();
      expect(computeSegmentThumbGeometry(1, 3, Number.NaN).valid).assertFalse();
      expect(computeSegmentThumbGeometry(1, 0, 360).valid).assertFalse();
      expect(computeSegmentThumbGeometry(1, -2, 360).valid).assertFalse();
    });

    it('segmentThumbGeometryArbitraryCountStaysExact', 0, () => {
      // 4 options / 200vp track: every slot lines up edge-to-edge.
      const last: SegmentThumbGeometry = computeSegmentThumbGeometry(3, 4, 200);
      expect(last.widthVp).assertEqual(50);
      expect(last.offsetVp).assertEqual(150);
      expect(last.offsetVp + last.widthVp).assertEqual(200);
      expect(last.widthVp * 4).assertEqual(200);
      // Fractional widths never accumulate drift.
      const odd: SegmentThumbGeometry = computeSegmentThumbGeometry(2, 3, 100);
      expect(odd.widthVp * 3).assertEqual(100);
      expect(odd.offsetVp + odd.widthVp).assertEqual(100);
    });

    // ------------------------------------------------------------------
    // parseQuickLandingPreview — bare host:port:user:pass
    // ------------------------------------------------------------------
    it('quickParseBareWithCreds', 0, () => {
      const draft = parseQuickLandingPreview('203.0.113.7:8080:alice:s3cret');
      expect(draft !== null).assertTrue();
      if (draft !== null) {
        expect(draft.protocol).assertEqual(LandingProtocol.HTTP);
        expect(draft.server).assertEqual('203.0.113.7');
        expect(draft.port).assertEqual(8080);
        expect(draft.username).assertEqual('alice');
        expect(draft.secret).assertEqual('s3cret');
        expect(quickDraftIsComplete(draft)).assertTrue();
      }
    });

    it('quickParseBareHostPort', 0, () => {
      const draft = parseQuickLandingPreview('exit.example.com:9090');
      expect(draft !== null).assertTrue();
      if (draft !== null) {
        expect(draft.server).assertEqual('exit.example.com');
        expect(draft.port).assertEqual(9090);
        expect(draft.username).assertEqual('');
        expect(draft.secret).assertEqual('');
      }
    });

    it('quickParseBareWithWhitespace', 0, () => {
      const draft = parseQuickLandingPreview('  10.0.0.1:3128 ');
      expect(draft !== null).assertTrue();
      if (draft !== null) {
        expect(draft.server).assertEqual('10.0.0.1');
        expect(draft.port).assertEqual(3128);
      }
    });

    // ------------------------------------------------------------------
    // parseQuickLandingPreview — http / socks5 schemes
    // ------------------------------------------------------------------
    it('quickParseHttpWithCreds', 0, () => {
      const draft = parseQuickLandingPreview('http://bob:hunter2@192.0.2.5:8080');
      expect(draft !== null).assertTrue();
      if (draft !== null) {
        expect(draft.protocol).assertEqual(LandingProtocol.HTTP);
        expect(draft.server).assertEqual('192.0.2.5');
        expect(draft.port).assertEqual(8080);
        expect(draft.username).assertEqual('bob');
        expect(draft.secret).assertEqual('hunter2');
      }
    });

    it('quickParseHttpNoCreds', 0, () => {
      const draft = parseQuickLandingPreview('http://proxy.muse.dev:8888');
      expect(draft !== null).assertTrue();
      if (draft !== null) {
        expect(draft.protocol).assertEqual(LandingProtocol.HTTP);
        expect(draft.server).assertEqual('proxy.muse.dev');
        expect(draft.port).assertEqual(8888);
        expect(draft.username).assertEqual('');
      }
    });

    it('quickParseSocks5WithCreds', 0, () => {
      const draft = parseQuickLandingPreview('socks5://carol:pw@10.1.2.3:1080');
      expect(draft !== null).assertTrue();
      if (draft !== null) {
        expect(draft.protocol).assertEqual(LandingProtocol.SOCKS5);
        expect(draft.server).assertEqual('10.1.2.3');
        expect(draft.port).assertEqual(1080);
        expect(draft.username).assertEqual('carol');
        expect(draft.secret).assertEqual('pw');
      }
    });

    it('quickParseSocks5NoCreds', 0, () => {
      const draft = parseQuickLandingPreview('socks5://172.16.0.9:1080');
      expect(draft !== null).assertTrue();
      if (draft !== null) {
        expect(draft.protocol).assertEqual(LandingProtocol.SOCKS5);
        expect(draft.port).assertEqual(1080);
        expect(draft.username).assertEqual('');
        expect(draft.secret).assertEqual('');
      }
    });

    it('quickParsePasswordWithColon', 0, () => {
      // Bare form: host:port:user:pass where the pass itself keeps colons
      // (everything after the third field is rejoined, never rejected).
      const draft = parseQuickLandingPreview('10.9.8.7:8080:dave:pa:ss:word');
      expect(draft !== null).assertTrue();
      if (draft !== null) {
        expect(draft.protocol).assertEqual(LandingProtocol.HTTP);
        expect(draft.server).assertEqual('10.9.8.7');
        expect(draft.port).assertEqual(8080);
        expect(draft.username).assertEqual('dave');
        expect(draft.secret).assertEqual('pa:ss:word');
      }
    });

    it('quickParsePasswordWithAtSignAndBareUserinfo', 0, () => {
      // The LAST '@' separates userinfo from the host, so a password may
      // itself contain '@' in both bare and scheme forms.
      const bare = parseQuickLandingPreview('alice:p@ss@203.0.113.9:8443');
      expect(bare !== null).assertTrue();
      if (bare !== null) {
        expect(bare.server).assertEqual('203.0.113.9');
        expect(bare.port).assertEqual(8443);
        expect(bare.username).assertEqual('alice');
        expect(bare.secret).assertEqual('p@ss');
      }
      const scheme = parseQuickLandingPreview('http://alice:p@ss@203.0.113.9:8443');
      expect(scheme !== null).assertTrue();
      if (scheme !== null) {
        expect(scheme.username).assertEqual('alice');
        expect(scheme.secret).assertEqual('p@ss');
      }
    });

    it('quickParseHttpsAndCaseInsensitiveSchemes', 0, () => {
      const https = parseQuickLandingPreview('https://bob:hunter2@198.51.100.7:443');
      expect(https !== null).assertTrue();
      if (https !== null) {
        expect(https.protocol).assertEqual(LandingProtocol.HTTP);
        expect(https.server).assertEqual('198.51.100.7');
        expect(https.port).assertEqual(443);
        expect(https.username).assertEqual('bob');
        expect(https.secret).assertEqual('hunter2');
      }
      const upper = parseQuickLandingPreview('SOCKS5://carol:pw@10.1.2.3:1080');
      expect(upper !== null).assertTrue();
      if (upper !== null) {
        expect(upper.protocol).assertEqual(LandingProtocol.SOCKS5);
        expect(upper.username).assertEqual('carol');
        expect(upper.secret).assertEqual('pw');
      }
      const socks5h = parseQuickLandingPreview('socks5h://10.1.2.3:1080');
      expect(socks5h !== null).assertTrue();
      if (socks5h !== null) {
        expect(socks5h.protocol).assertEqual(LandingProtocol.SOCKS5);
      }
    });

    it('quickDraftPopulatesFullEditorState', 0, () => {
      // Regression guard for the live E2E defect: pasting
      // `203.0.113.7:6590:<user>:<pass>` and tapping 解析 must carry
      // protocol + server + port + username + secret into the editor intact.
      const draft = parseQuickLandingPreview('203.0.113.7:6590:webshare_user:w@p:ss');
      expect(draft !== null).assertTrue();
      if (draft !== null) {
        const editor: LandingEditorDraft = quickDraftToEditor(draft);
        expect(editor.protocol).assertEqual(LandingProtocol.HTTP);
        expect(editor.server).assertEqual('203.0.113.7');
        expect(editor.portText).assertEqual('6590');
        expect(editor.username).assertEqual('webshare_user');
        expect(editor.secret).assertEqual('w@p:ss');
        // Unnamed landing: the editor stays blank so the bare server IP is
        // shown (never a synthesized `落地出口 203.0.113.7`).
        expect(editor.name).assertEqual('');
        expect(quickImportSuccessMessage(draft))
          .assertEqual('已填入 203.0.113.7:6590 · 用户名 webshare_user');
      }
      // No credentials -> the caption omits the username hint.
      const anon = parseQuickLandingPreview('203.0.113.7:8080');
      expect(anon !== null).assertTrue();
      if (anon !== null) {
        expect(quickImportSuccessMessage(anon)).assertEqual('已填入 203.0.113.7:8080');
      }
    });

    it('chainModelQuickStringKeepsColonPassword', 0, () => {
      // Direct ChainModel grammar test (the persisted landing path).
      const parsed: ParsedLandingInput | null =
        parseLandingQuickString('203.0.113.7:6590:alice:pa:ss:word');
      expect(parsed !== null).assertTrue();
      if (parsed !== null) {
        expect(parsed.protocol).assertEqual(LandingProtocol.HTTP);
        expect(parsed.server).assertEqual('203.0.113.7');
        expect(parsed.port).assertEqual(6590);
        expect(parsed.username).assertEqual('alice');
        expect(parsed.password).assertEqual('pa:ss:word');
      }
      // Bare passwords may also contain '@' (no userinfo separator there).
      const atPassword: ParsedLandingInput | null =
        parseLandingQuickString('203.0.113.7:6590:alice:w@p:ss');
      expect(atPassword !== null).assertTrue();
      if (atPassword !== null) {
        expect(atPassword.username).assertEqual('alice');
        expect(atPassword.password).assertEqual('w@p:ss');
      }
    });

    it('chainModelQuickStringHandlesHttpsAndWhitespace', 0, () => {
      const https: ParsedLandingInput | null =
        parseLandingQuickString('  https://bob:pw@198.51.100.7:443  ');
      expect(https !== null).assertTrue();
      if (https !== null) {
        expect(https.protocol).assertEqual(LandingProtocol.HTTP);
        expect(https.server).assertEqual('198.51.100.7');
        expect(https.port).assertEqual(443);
        expect(https.username).assertEqual('bob');
        expect(https.password).assertEqual('pw');
      }
      const socks: ParsedLandingInput | null =
        parseLandingQuickString('SOCKS5://10.1.2.3:1080');
      expect(socks !== null).assertTrue();
      if (socks !== null) {
        expect(socks.protocol).assertEqual(LandingProtocol.SOCKS5);
        expect(socks.username).assertEqual('');
        expect(socks.password).assertEqual('');
      }
      // Malformed inputs still fail closed.
      expect(parseLandingQuickString('')).assertNull();
      expect(parseLandingQuickString('host:0')).assertNull();
      expect(parseLandingQuickString('host:99999')).assertNull();
    });

    it('landingConfigFromQuickKeepsAllParsedFields', 0, () => {
      const parsed: ParsedLandingInput | null =
        parseLandingQuickString('socks5://carol:hunter2@10.1.2.3:1080');
      expect(parsed !== null).assertTrue();
      if (parsed !== null) {
        const cfg: LandingExitConfig = landingConfigFromQuick(parsed, '落地出口 10.1.2.3',
          'vault://cipher');
        expect(cfg.enabled).assertTrue();
        expect(cfg.name).assertEqual('落地出口 10.1.2.3');
        expect(cfg.protocol).assertEqual(LandingProtocol.SOCKS5);
        expect(cfg.server).assertEqual('10.1.2.3');
        expect(cfg.port).assertEqual(1080);
        expect(cfg.username).assertEqual('carol');
        expect(cfg.passwordEncrypted).assertEqual('vault://cipher');
        expect(cfg.uuidOrSecretEncrypted).assertEqual('');
      }
    });

    it('quickParseHttpTrailingPath', 0, () => {
      const draft = parseQuickLandingPreview('http://u:p@example.com:8080/some/path?x=1');
      expect(draft !== null).assertTrue();
      if (draft !== null) {
        expect(draft.server).assertEqual('example.com');
        expect(draft.port).assertEqual(8080);
        expect(draft.username).assertEqual('u');
        expect(draft.secret).assertEqual('p');
      }
    });

    // ------------------------------------------------------------------
    // parseQuickLandingPreview — invalid inputs
    // ------------------------------------------------------------------
    it('quickParseInvalidEmpty', 0, () => {
      expect(parseQuickLandingPreview('')).assertNull();
      expect(parseQuickLandingPreview('    ')).assertNull();
    });

    it('quickParseInvalidNoPort', 0, () => {
      expect(parseQuickLandingPreview('onlyhost')).assertNull();
    });

    it('quickParseInvalidPortRange', 0, () => {
      expect(parseQuickLandingPreview('host:0')).assertNull();
      expect(parseQuickLandingPreview('host:99999')).assertNull();
      expect(parseQuickLandingPreview('host:abc')).assertNull();
    });

    it('quickParseInvalidGarbage', 0, () => {
      expect(parseQuickLandingPreview('a:b:c:d:e:f')).assertNull();
    });

    it('quickParsePasswordColonInSchemeForm', 0, () => {
      // In scheme form the password comes from user:pass@ — the split at the
      // FIRST colon keeps the remainder of the password intact.
      const draft = parseQuickLandingPreview('http://dave:pa:ss@10.0.0.1:8080');
      expect(draft !== null).assertTrue();
      if (draft !== null) {
        expect(draft.username).assertEqual('dave');
        expect(draft.secret).assertEqual('pa:ss');
      }
    });

    // ------------------------------------------------------------------
    // normalizeScoreWeightsSum
    // ------------------------------------------------------------------
    it('weightsNormalizeToHundred', 0, () => {
      const w: ScoreWeights = {
        ai: 10, ipure: 20, quality: 15, ipcece: 10, social: 10,
        streaming: 10, gaming: 5, ecommerce: 10, email: 10
      };
      const sum: number = normalizeScoreWeightsSum(w);
      expect(sum).assertEqual(100);
      expect(w.ai).assertEqual(10);
      expect(w.ipure).assertEqual(20);
    });

    it('weightsRenormalizeScaled', 0, () => {
      const w: ScoreWeights = {
        ai: 40, ipure: 35, quality: 20, ipcece: 5, social: 0,
        streaming: 0, gaming: 0, ecommerce: 0, email: 0
      };
      const sum: number = normalizeScoreWeightsSum(w);
      expect(sum).assertEqual(100);
      expect(w.ai).assertEqual(40);
    });

    it('weightsDoublingKeepsRatios', 0, () => {
      const w: ScoreWeights = {
        ai: 2, ipure: 1, quality: 1, ipcece: 0, social: 0,
        streaming: 0, gaming: 0, ecommerce: 0, email: 0
      };
      normalizeScoreWeightsSum(w);
      expect(w.ai).assertEqual(50);
      expect(w.ipure).assertEqual(25);
    });

    it('weightsAllZeroStaysZero', 0, () => {
      const w: ScoreWeights = {
        ai: 0, ipure: 0, quality: 0, ipcece: 0, social: 0,
        streaming: 0, gaming: 0, ecommerce: 0, email: 0
      };
      const sum: number = normalizeScoreWeightsSum(w);
      expect(sum).assertEqual(0);
      expect(w.ai).assertEqual(0);
    });

    // ------------------------------------------------------------------
    // wildcardMatch
    // ------------------------------------------------------------------
    it('wildcardBasics', 0, () => {
      expect(wildcardMatch('MyOpenWrt-5G', 'MyOpenWrt-5G')).assertTrue();
      expect(wildcardMatch('MyOpenWrt-5G', 'myopenwrt-5g')).assertTrue(); // case-insensitive
      expect(wildcardMatch('MyOpenWrt-5G', 'MyOpenWrt*')).assertTrue();
      expect(wildcardMatch('MyOpenWrt-5G', '*-5G')).assertTrue();
      expect(wildcardMatch('MyOpenWrt-5G', 'My?penWrt-5G')).assertTrue();
      expect(wildcardMatch('MyOpenWrt-5G', 'Other*')).assertFalse();
      expect(wildcardMatch('Home', 'Home*Extra')).assertFalse();
    });

    // ------------------------------------------------------------------
    // ssidRuleMatches
    // ------------------------------------------------------------------
    it('ssidRuleMatchModes', 0, () => {
      const exact: UiWifiSsidRule = makeRule('r1', 'HomeNet', 'exact', 'disable_proxy', true);
      const prefix: UiWifiSsidRule = makeRule('r2', 'Office', 'prefix', 'enable_standard', true);
      const contains: UiWifiSsidRule = makeRule('r3', 'OpenWrt', 'contains', 'enable_chained', true);
      const wildcard: UiWifiSsidRule = makeRule('r4', 'Guest-*', 'wildcard', 'keep', true);
      const disabled: UiWifiSsidRule = makeRule('r5', 'HomeNet', 'exact', 'disable_proxy', false);
      const empty: UiWifiSsidRule = makeRule('r6', '', 'exact', 'disable_proxy', true);

      expect(ssidRuleMatches(exact, 'HomeNet')).assertTrue();
      expect(ssidRuleMatches(exact, 'HomeNet-5G')).assertFalse();
      expect(ssidRuleMatches(prefix, 'Office-2F')).assertTrue();
      expect(ssidRuleMatches(prefix, 'XOffice')).assertFalse();
      expect(ssidRuleMatches(contains, 'MyOpenWrt-5G')).assertTrue();
      expect(ssidRuleMatches(contains, 'openwrt-guest')).assertTrue();
      expect(ssidRuleMatches(wildcard, 'Guest-Alpha')).assertTrue();
      expect(ssidRuleMatches(wildcard, 'Staff-1')).assertFalse();
      expect(ssidRuleMatches(disabled, 'HomeNet')).assertFalse();
      expect(ssidRuleMatches(empty, 'HomeNet')).assertFalse();
    });

    // ------------------------------------------------------------------
    // resolveNetworkAction
    // ------------------------------------------------------------------
    it('networkActionWifiRulePriority', 0, () => {
      const state: UiNetworkAutomationState = {
        enabled: true,
        respectManualOverrideUntilNetworkChanges: false,
        cellularAction: 'enable_standard',
        defaultWifiAction: 'enable_chained',
        ethernetAction: 'keep',
        offlineAction: 'disable_proxy',
        ssidRules: [makeRule('r1', 'HomeNet', 'exact', 'disable_proxy', true)],
        lastDecisionText: ''
      };
      const homeEnv: UiNetworkEnv = {
        transport: 'wifi', ssid: 'HomeNet', networkKey: 'k1', online: true
      };
      const otherEnv: UiNetworkEnv = {
        transport: 'wifi', ssid: 'CoffeeShop', networkKey: 'k2', online: true
      };
      // SSID rule wins over default Wi-Fi action.
      expect(resolveNetworkAction(state, homeEnv)).assertEqual('disable_proxy');
      // Unmatched Wi-Fi falls back to the default.
      expect(resolveNetworkAction(state, otherEnv)).assertEqual('enable_chained');
    });

    it('networkActionCellularAndOffline', 0, () => {
      const state: UiNetworkAutomationState = {
        enabled: true,
        respectManualOverrideUntilNetworkChanges: false,
        cellularAction: 'enable_standard',
        defaultWifiAction: 'keep',
        ethernetAction: 'enable_chained',
        offlineAction: 'disable_proxy',
        ssidRules: [],
        lastDecisionText: ''
      };
      const cellularEnv: UiNetworkEnv = {
        transport: 'cellular', ssid: '', networkKey: 'k3', online: true
      };
      const ethernetEnv: UiNetworkEnv = {
        transport: 'ethernet', ssid: '', networkKey: 'k4', online: true
      };
      const offlineEnv: UiNetworkEnv = {
        transport: 'offline', ssid: '', networkKey: '', online: false
      };
      expect(resolveNetworkAction(state, cellularEnv)).assertEqual('enable_standard');
      expect(resolveNetworkAction(state, ethernetEnv)).assertEqual('enable_chained');
      expect(resolveNetworkAction(state, offlineEnv)).assertEqual('disable_proxy');
    });

    it('networkActionDisabledKeepsEverything', 0, () => {
      const state: UiNetworkAutomationState = {
        enabled: false,
        respectManualOverrideUntilNetworkChanges: false,
        cellularAction: 'enable_standard',
        defaultWifiAction: 'enable_chained',
        ethernetAction: 'keep',
        offlineAction: 'disable_proxy',
        ssidRules: [makeRule('r1', 'HomeNet', 'exact', 'disable_proxy', true)],
        lastDecisionText: ''
      };
      const env: UiNetworkEnv = {
        transport: 'wifi', ssid: 'HomeNet', networkKey: 'k1', online: true
      };
      expect(resolveNetworkAction(state, env)).assertEqual('keep');
    });

    // ------------------------------------------------------------------
    // shouldReplaceCandidate (OpenWrt hysteresis)
    // ------------------------------------------------------------------
    it('replaceHysteresis', 0, () => {
      // Both +15 and ×1.25 required: 95 >= 80+15 but 95 < 80×1.25=100 → no.
      expect(shouldReplaceCandidate(80, 95, 15, 1.25)).assertFalse();
      // 100 >= 95 and 100 >= 100 → boundary replace.
      expect(shouldReplaceCandidate(80, 100, 15, 1.25)).assertTrue();
      // 114 >= 100+15 but 114 < 125 → ratio fails, no replace.
      expect(shouldReplaceCandidate(100, 114, 15, 1.25)).assertFalse();
      // 125 >= 100+15 and 125 >= 125 → boundary replace.
      expect(shouldReplaceCandidate(100, 125, 15, 1.25)).assertTrue();
      // Ratio satisfied but absolute delta not.
      expect(shouldReplaceCandidate(40, 55, 20, 1.25)).assertFalse();
    });

    // ------------------------------------------------------------------
    // misc labels
    // ------------------------------------------------------------------
    it('transportAndActionLabels', 0, () => {
      expect(transportLabel('wifi')).assertEqual('Wi-Fi');
      expect(transportLabel('cellular')).assertEqual('蜂窝移动网络');
      expect(transportLabel('offline')).assertEqual('离线');
      expect(actionLabel('disable_proxy')).assertEqual('关代理(直连)');
      expect(actionLabel('enable_standard')).assertEqual('普通代理');
      expect(actionLabel('enable_chained')).assertEqual('链式代理');
      expect(actionLabel('keep')).assertEqual('保持');
    });

    it('networkPillText', 0, () => {
      const env: UiNetworkEnv = {
        transport: 'wifi', ssid: 'MyOpenWrt-5G', networkKey: 'k', online: true
      };
      expect(networkPillText(env)).assertEqual('Wi-Fi · MyOpenWrt-5G');
      const offline: UiNetworkEnv = {
        transport: 'offline', ssid: '', networkKey: '', online: false
      };
      expect(networkPillText(offline)).assertEqual('离线');
    });

    it('screeningPercentClamps', 0, () => {
      expect(screeningPercent(0, 0)).assertEqual(0);
      expect(screeningPercent(5, 10)).assertEqual(50);
      expect(screeningPercent(12, 10)).assertEqual(100);
      expect(screeningPercent(3, 0)).assertEqual(0);
    });

    it('regionBadgeExtractsFlags', 0, () => {
      expect(regionBadgeText('🇺🇸 US-Los Angeles-01').length).assertEqual(4); // 2 surrogate pairs
      expect(regionBadgeText('plain node name')).assertEqual('');
    });

    it('nodeBadgeSkipsEmbeddedFlag', 0, () => {
      // The name already carries its flag → no separate prefix, so the row
      // never renders `🇯🇵 🇯🇵AWS日本09`.
      expect(nodeBadgePrefix('🇯🇵AWS日本09')).assertEqual('');
      expect(nodeBadgePrefix('🇺🇸 US-Los Angeles-01')).assertEqual('');
      expect(nodeBadgePrefix('plain node name')).assertEqual('');
    });

    it('nodeSubTagText', 0, () => {
      expect(nodeSubTagText('vless', 0.1, '电信', false)).assertEqual('VLESS · 0.1x · 电信');
      expect(nodeSubTagText('trojan', 0, '', true)).assertEqual('TROJAN · 家宽');
      expect(nodeSubTagText('ss', 0, '', false)).assertEqual('SS');
    });

    it('updatedTimeBands', 0, () => {
      const now: number = 1000000000000;
      expect(formatUpdatedTime(0, now)).assertEqual('未更新');
      expect(formatUpdatedTime(now - 30 * 1000, now)).assertEqual('刚刚更新');
      expect(formatUpdatedTime(now - 5 * 60 * 1000, now)).assertEqual('5 分钟前更新');
      expect(formatUpdatedTime(now - 3 * 3600 * 1000, now)).assertEqual('3 小时前更新');
      expect(formatUpdatedTime(now - 2 * 86400 * 1000, now)).assertEqual('2 天前更新');
    });

    it('strictUnknownPenaltyApplies', 0, () => {
      expect(strictUnknownPenalty(0, true)).assertEqual(0);
      expect(strictUnknownPenalty(2, false)).assertEqual(0);
      expect(strictUnknownPenalty(2, true)).assertEqual(30);
    });

    // ------------------------------------------------------------------
    // ProxyTabView hero card — chained mode labels
    // ------------------------------------------------------------------
    it('proxyModeHeroLabels', 0, () => {
      // CHAINED must read 链式出口 and never degrade to 直连.
      expect(modeLabel(ProxyMode.CHAINED)).assertEqual('链式出口');
      expect(modeLabel(ProxyMode.STANDARD)).assertEqual('普通');
      expect(modeLabel(ProxyMode.DIRECT)).assertEqual('直连');
      // Dual-mode hero labels: Clash vs the chained exit are explicit while
      // running. The landing name is dynamic — no personal brand hardcoded.
      expect(heroModeLabel(ProxyMode.STANDARD, ProxyRuntimeState.RUNNING, false))
        .assertEqual('普通 · Clash');
      expect(heroModeLabel(ProxyMode.STANDARD, ProxyRuntimeState.RUNNING, true))
        .assertEqual('普通 · Clash');
      expect(heroModeLabel(ProxyMode.CHAINED, ProxyRuntimeState.RUNNING, false))
        .assertEqual('链式代理');
      expect(heroModeLabel(ProxyMode.CHAINED, ProxyRuntimeState.RUNNING, true))
        .assertEqual('链式代理');
      // The resolved landing name (custom OR the bare server IP) is appended.
      expect(heroModeLabel(ProxyMode.CHAINED, ProxyRuntimeState.RUNNING, true, 'Webshare'))
        .assertEqual('链式 · Webshare');
      expect(heroModeLabel(ProxyMode.CHAINED, ProxyRuntimeState.RUNNING, true, '自建落地'))
        .assertEqual('链式 · 自建落地');
      expect(heroModeLabel(ProxyMode.CHAINED, ProxyRuntimeState.RUNNING, true, '203.0.113.7'))
        .assertEqual('链式 · 203.0.113.7');
      expect(heroModeLabel(ProxyMode.CHAINED, ProxyRuntimeState.RUNNING, true, '  '))
        .assertEqual('链式代理');
      // Idle: a configured chain reads 链式待启, NEVER 直连.
      expect(heroModeLabel(ProxyMode.DIRECT, ProxyRuntimeState.IDLE, false)).assertEqual('直连');
      expect(heroModeLabel(ProxyMode.DIRECT, ProxyRuntimeState.IDLE, true)).assertEqual('链式待启');
      expect(heroModeLabel(ProxyMode.CHAINED, ProxyRuntimeState.IDLE, false)).assertEqual('链式待启');
      expect(heroModeLabel(ProxyMode.STANDARD, ProxyRuntimeState.IDLE, false))
        .assertEqual('普通代理');
      // CHAINED gets the amber soft pill; STANDARD blue soft; DIRECT neutral.
      expect(heroModePillBackground(ProxyMode.CHAINED, ProxyRuntimeState.IDLE, true, false))
        .assertEqual(ProxyUiColors.warnSoft(false));
      expect(heroModePillBackground(ProxyMode.CHAINED, ProxyRuntimeState.IDLE, true, true))
        .assertEqual(ProxyUiColors.warnSoft(true));
      expect(heroModePillBackground(ProxyMode.STANDARD, ProxyRuntimeState.RUNNING, false, false))
        .assertEqual(ProxyUiColors.primarySoft(false));
      expect(heroModePillBackground(ProxyMode.DIRECT, ProxyRuntimeState.RUNNING, false, false))
        .assertEqual(ProxyUiColors.chipRest(false));
      expect(heroModeColor(ProxyMode.CHAINED, ProxyRuntimeState.IDLE, true, true))
        .assertEqual(ProxyUiColors.warn(true));
      expect(heroModeColor(ProxyMode.STANDARD, ProxyRuntimeState.RUNNING, false, false))
        .assertEqual(ProxyUiColors.primary(false));
    });

    it('heroNodeTextNeverDirectWhenChained', 0, () => {
      expect(heroNodeText(ProxyMode.CHAINED, '🇯🇵AWS日本09')).assertEqual('🇯🇵AWS日本09');
      expect(heroNodeText(ProxyMode.CHAINED, '')).assertEqual('未选择链式出口');
      expect(heroNodeText(ProxyMode.CHAINED, '直连')).assertEqual('未选择链式出口');
      expect(heroNodeText(ProxyMode.CHAINED, 'DIRECT')).assertEqual('未选择链式出口');
      expect(heroNodeText(ProxyMode.STANDARD, '')).assertEqual('未选择节点');
      expect(heroNodeText(ProxyMode.DIRECT, 'DIRECT')).assertEqual('DIRECT');
    });

    // ------------------------------------------------------------------
    // NodeExplorerView — chained-name matching for the ✓ checkmark
    // ------------------------------------------------------------------
    it('nodeMatchesChainedActiveName', 0, () => {
      const chained: string =
        'Webshare | ExampleAirport | 🇯🇵AWS-JP10 | ISP-Recommended';
      expect(isNodeMatchingActive('🇯🇵AWS-JP10', chained)).assertTrue();
      expect(isNodeMatchingActive('Webshare', chained)).assertTrue();
      expect(isNodeMatchingActive('ISP-Recommended', chained)).assertTrue();
      // Prefix trap: the shorter node name must not match a longer segment.
      expect(isNodeMatchingActive('🇯🇵AWS日本1', chained)).assertFalse();
      expect(isNodeMatchingActive('AWS-JP10', chained)).assertFalse();
      // Plain equality still works; empty inputs never match.
      expect(isNodeMatchingActive('Node-A', 'Node-A')).assertTrue();
      expect(isNodeMatchingActive('Node-A', 'Node-B')).assertFalse();
      expect(isNodeMatchingActive('', chained)).assertFalse();
      expect(isNodeMatchingActive('Node-A', '')).assertFalse();
    });

    // ------------------------------------------------------------------
    // EdgeControlPill — route summary never renders 0ms / -1ms
    // ------------------------------------------------------------------
    it('pillRouteSummaryDelayGuard', 0, () => {
      expect(pillRouteSummary(ProxyRuntimeState.RUNNING, ProxyMode.CHAINED, 0))
        .assertEqual('链式 · 已连接');
      expect(pillRouteSummary(ProxyRuntimeState.RUNNING, ProxyMode.CHAINED, -1))
        .assertEqual('链式 · 已连接');
      expect(pillRouteSummary(ProxyRuntimeState.RUNNING, ProxyMode.STANDARD, 0))
        .assertEqual('代理 · 已连接');
      expect(pillRouteSummary(ProxyRuntimeState.RUNNING, ProxyMode.STANDARD, -5))
        .assertEqual('代理 · 已连接');
      expect(pillRouteSummary(ProxyRuntimeState.RUNNING, ProxyMode.CHAINED, 88))
        .assertEqual('链式 · 88ms');
      expect(pillRouteSummary(ProxyRuntimeState.RUNNING, ProxyMode.STANDARD, 128))
        .assertEqual('代理 · 128ms');
      expect(pillRouteSummary(ProxyRuntimeState.IDLE, ProxyMode.DIRECT, 0)).assertEqual('直连');
      expect(pillRouteSummary(ProxyRuntimeState.ERROR, ProxyMode.DIRECT, 0)).assertEqual('异常');
    });

    // ------------------------------------------------------------------
    // EdgeControlPill — DIRECT while RUNNING keeps the neutral slate ring
    // ------------------------------------------------------------------
    it('pillRingColorDirectNeutral', 0, () => {
      expect(pillRingColor(ProxyRuntimeState.RUNNING, ProxyMode.DIRECT)).assertEqual('#64748B');
      expect(pillRingColor(ProxyRuntimeState.RUNNING, ProxyMode.STANDARD)).assertEqual('#22C55E');
      expect(pillRingColor(ProxyRuntimeState.RUNNING, ProxyMode.CHAINED)).assertEqual('#38BDF8');
      expect(pillRingColor(ProxyRuntimeState.IDLE, ProxyMode.DIRECT)).assertEqual('#64748B');
      expect(pillRingColor(ProxyRuntimeState.ERROR, ProxyMode.CHAINED)).assertEqual('#EF4444');
    });

    // ------------------------------------------------------------------
    // StatusPill — readable solid foreground in both themes
    // ------------------------------------------------------------------
    it('solidPillReadableForeground', 0, () => {
      // Bright dark-mode accents need near-black ink (>= 7:1).
      expect(readableForegroundOn('#4ADE80')).assertEqual('#0B1F12'); // dark success
      expect(readableForegroundOn('#FBBF24')).assertEqual('#0B1F12'); // dark warning
      expect(readableForegroundOn('#F87171')).assertEqual('#0B1F12'); // dark danger
      // Deepened light-mode accents keep crisp WHITE ink (>= 4.5:1).
      expect(readableForegroundOn('#15803D')).assertEqual('#FFFFFF'); // light success
      expect(readableForegroundOn('#B45309')).assertEqual('#FFFFFF'); // light warning
      expect(readableForegroundOn('#DC2626')).assertEqual('#FFFFFF'); // light danger
      expect(readableForegroundOn('#0A59F7')).assertEqual('#FFFFFF'); // light primary
      expect(readableForegroundOn('#111317')).assertEqual('#FFFFFF'); // page dark
      // The semantic tokens themselves resolve to the AA-safe pairs.
      expect(readableForegroundOn(ProxyUiColors.success(false))).assertEqual('#FFFFFF');
      expect(readableForegroundOn(ProxyUiColors.warn(false))).assertEqual('#FFFFFF');
      expect(readableForegroundOn(ProxyUiColors.success(true))).assertEqual('#0B1F12');
      expect(readableForegroundOn(ProxyUiColors.warn(true))).assertEqual('#0B1F12');
      expect(contrastRatio('#FFFFFF', ProxyUiColors.success(false)) >= 4.5).assertTrue();
      expect(contrastRatio('#FFFFFF', ProxyUiColors.warn(false)) >= 4.5).assertTrue();
      expect(contrastRatio('#0B1F12', ProxyUiColors.success(true)) >= 7).assertTrue();
      expect(contrastRatio('#0B1F12', ProxyUiColors.warn(true)) >= 7).assertTrue();
      // Alpha hex is tolerated; garbage falls back to white.
      expect(readableForegroundOn('#FF4ADE80')).assertEqual('#0B1F12');
      expect(readableForegroundOn('not-a-color')).assertEqual('#FFFFFF');
    });

    // ------------------------------------------------------------------
    // Region code -> flag emoji / name inference (node explorer badges)
    // ------------------------------------------------------------------
    it('regionCodeToFlagEmojiMapsIso2Codes', 0, () => {
      expect(regionCodeToFlagEmoji('HK')).assertEqual('🇭🇰');
      expect(regionCodeToFlagEmoji('TW')).assertEqual('🇹🇼');
      expect(regionCodeToFlagEmoji('JP')).assertEqual('🇯🇵');
      expect(regionCodeToFlagEmoji('KR')).assertEqual('🇰🇷');
      expect(regionCodeToFlagEmoji('SG')).assertEqual('🇸🇬');
      expect(regionCodeToFlagEmoji('US')).assertEqual('🇺🇸');
      expect(regionCodeToFlagEmoji('GB')).assertEqual('🇬🇧');
      expect(regionCodeToFlagEmoji('UK')).assertEqual('🇬🇧');
      expect(regionCodeToFlagEmoji('DE')).assertEqual('🇩🇪');
      expect(regionCodeToFlagEmoji('fr')).assertEqual('🇫🇷');
      expect(regionCodeToFlagEmoji(' nl ')).assertEqual('🇳🇱');
      // Any 2-letter A-Z code maps algorithmically; invalid input -> ''.
      expect(regionCodeToFlagEmoji('ZZ')).assertEqual('🇿🇿');
      expect(regionCodeToFlagEmoji('')).assertEqual('');
      expect(regionCodeToFlagEmoji('USA')).assertEqual('');
      expect(regionCodeToFlagEmoji('1A')).assertEqual('');
    });

    it('inferRegionCodeFromNameHandlesRealAirportLabels', 0, () => {
      // Live E2E rows: names without inline flags and empty regionCode.
      expect(inferRegionCodeFromName('日本高速1')).assertEqual('JP');
      expect(inferRegionCodeFromName('台湾家宽4-Netflix')).assertEqual('TW');
      expect(inferRegionCodeFromName('🇭🇰香港01')).assertEqual('HK');
      expect(inferRegionCodeFromName('新加坡01')).assertEqual('SG');
      expect(inferRegionCodeFromName('V 新加坡 01')).assertEqual('SG');
      expect(inferRegionCodeFromName('US 01')).assertEqual('US');
      // ASCII tokens use letter-only boundaries: never Russia -> US.
      expect(inferRegionCodeFromName('Russia 01')).assertEqual('RU');
      expect(inferRegionCodeFromName('Australia 01')).assertEqual('AU');
      expect(inferRegionCodeFromName('Germany IEPL')).assertEqual('DE');
      expect(inferRegionCodeFromName('神秘节点')).assertEqual('');
      expect(inferRegionCodeFromName('')).assertEqual('');
    });

    it('nodeRegionBadgeNeverFallsBackToAGlobeForKnownRegions', 0, () => {
      // Name carries its own flag -> no duplicate badge.
      const carried: NodeRegionBadge = nodeRegionBadge('', '🇯🇵AWS日本09');
      expect(carried.text).assertEqual('');
      // Region inferred from the name when regionCode is empty.
      const jp: NodeRegionBadge = nodeRegionBadge('', '日本高速1');
      expect(jp.text).assertEqual('🇯🇵');
      expect(jp.pill).assertFalse();
      // TW renders a compact pill: the CN ROM font has no 🇹🇼 glyph.
      const tw: NodeRegionBadge = nodeRegionBadge('TW', '台湾家宽4-Netflix');
      expect(tw.text).assertEqual('TW');
      expect(tw.pill).assertTrue();
      const twInferred: NodeRegionBadge = nodeRegionBadge('', '台湾家宽4-Netflix');
      expect(twInferred.text).assertEqual('TW');
      expect(twInferred.pill).assertTrue();
      // Explicit region code wins over name inference.
      const explicit: NodeRegionBadge = nodeRegionBadge('JP', 'Node 01');
      expect(explicit.text).assertEqual('🇯🇵');
      // Non-ISO placeholders (`OTHER`) fall back to name inference.
      const other: NodeRegionBadge = nodeRegionBadge('OTHER', '日本高速1');
      expect(other.text).assertEqual('🇯🇵');
      // Unknown -> globe pill.
      const unknown: NodeRegionBadge = nodeRegionBadge('', '神秘节点');
      expect(unknown.text).assertEqual('🌍');
      expect(unknown.pill).assertTrue();
    });

    // ------------------------------------------------------------------
    // ProxyTabView — raw engine errors are sanitized into Chinese
    // ------------------------------------------------------------------
    it('userFacingProxyErrorSanitized', 0, () => {
      expect(toUserFacingProxyError('')).assertEqual('');
      expect(toUserFacingProxyError('   ')).assertEqual('');
      expect(toUserFacingProxyError('dial tcp 1.2.3.4:443: i/o timeout'))
        .assertEqual('连接超时，请检查网络或更换节点');
      expect(toUserFacingProxyError('connect: connection refused'))
        .assertEqual('连接被拒绝，请检查落地代理是否可用');
      expect(toUserFacingProxyError('lookup example.com: no such host'))
        .assertEqual('域名解析失败，请检查网络连接');
      expect(toUserFacingProxyError('tls: failed to verify certificate'))
        .assertEqual('证书校验失败，请检查节点配置');
      expect(toUserFacingProxyError('401 Unauthorized'))
        .assertEqual('认证失败，请检查订阅或代理配置');
      expect(toUserFacingProxyError('network is unreachable'))
        .assertEqual('网络不可达，请检查网络连接');
      expect(toUserFacingProxyError('device offline')).assertEqual('网络已离线');
      // Already-localized host messages survive untouched.
      expect(toUserFacingProxyError('代理启动失败')).assertEqual('代理启动失败');
      // Unknown English never leaks verbatim.
      const generic: string = toUserFacingProxyError('segmentation fault in core');
      expect(generic).assertEqual('代理运行异常，请重试');
    });

    // ------------------------------------------------------------------
    // filterAndSortNodes — country buckets
    // ------------------------------------------------------------------
    it('nodeFilterCountryBuckets', 0, () => {
      const nodes: Array<ProxyNode> = [
        makeNode('us-1', 'US', 100, true),
        makeNode('jp-1', 'JP', 100, true),
        makeNode('de-1', 'DE', 100, true),
        makeNode('none-1', '', 100, true)
      ];
      const all: Array<ProxyNode> = filterAndSortNodes(nodes, [], 'all', '', false,
        NodeSortMode.NAME, '');
      expect(all.length).assertEqual(4);

      const us: Array<ProxyNode> = filterAndSortNodes(nodes, [], 'US', '', false,
        NodeSortMode.NAME, '');
      expect(us.length).assertEqual(1);
      expect(us[0].name).assertEqual('us-1');

      // 'other' = everything outside the core six + GB/DE pills. DE now has
      // its own (conditionally rendered) pill, so only the unknown remains.
      const other: Array<ProxyNode> = filterAndSortNodes(nodes, [], 'other', '', false,
        NodeSortMode.NAME, '');
      expect(other.length).assertEqual(1);
      expect(other[0].name).assertEqual('none-1');
    });

    // ------------------------------------------------------------------
    // filterAndSortNodes — availability + case-insensitive search
    // ------------------------------------------------------------------
    it('nodeFilterAvailableOnly', 0, () => {
      // 3-state semantics: only delayMs > 0 is 可用. Both a timed-out row
      // (0) and a never-tested row (-1) are hidden by 仅看可用.
      const nodes: Array<ProxyNode> = [
        makeNode('live-1', 'US', 120, true),
        makeNode('dead-1', 'US', 0, false),
        makeNode('untested-1', 'JP', -1, false)
      ];
      const live: Array<ProxyNode> = filterAndSortNodes(nodes, [], 'all', '', true,
        NodeSortMode.NAME, '');
      expect(live.length).assertEqual(1);
      expect(live[0].name).assertEqual('live-1');
    });

    it('nodeFilterSearchCaseInsensitive', 0, () => {
      const nodes: Array<ProxyNode> = [
        makeNode('NASA-Los Angeles-01', 'US', 120, true),
        makeNode('Tokyo-Edge', 'JP', 90, true)
      ];
      const nasa: Array<ProxyNode> = filterAndSortNodes(nodes, [], 'all', '  nasa  ', false,
        NodeSortMode.NAME, '');
      expect(nasa.length).assertEqual(1);
      expect(nasa[0].name).assertEqual('NASA-Los Angeles-01');

      const tokyo: Array<ProxyNode> = filterAndSortNodes(nodes, [], 'all', 'TOKYO', false,
        NodeSortMode.NAME, '');
      expect(tokyo.length).assertEqual(1);
      expect(tokyo[0].name).assertEqual('Tokyo-Edge');

      // Protocol containment still works (haystack includes node.type).
      const protocol: Array<ProxyNode> = filterAndSortNodes(nodes, [], 'all', 'VLE', false,
        NodeSortMode.NAME, '');
      expect(protocol.length).assertEqual(2);

      const missing: Array<ProxyNode> = filterAndSortNodes(nodes, [], 'all', 'nowhere', false,
        NodeSortMode.NAME, '');
      expect(missing.length).assertEqual(0);
    });

    // ------------------------------------------------------------------
    // filterAndSortNodes — sort modes
    // ------------------------------------------------------------------
    it('nodeSortByName', 0, () => {
      const nodes: Array<ProxyNode> = [
        makeNode('bravo', 'US', 100, true),
        makeNode('alpha', 'US', 100, true),
        makeNode('charlie', 'US', 100, true)
      ];
      const sorted: Array<ProxyNode> = filterAndSortNodes(nodes, [], 'all', '', false,
        NodeSortMode.NAME, '');
      expect(sorted[0].name).assertEqual('alpha');
      expect(sorted[1].name).assertEqual('bravo');
      expect(sorted[2].name).assertEqual('charlie');
    });

    it('nodeSortByDelay', 0, () => {
      const nodes: Array<ProxyNode> = [
        makeNode('slow', 'US', 300, true),
        makeNode('fast', 'US', 90, true),
        makeNode('timeout', 'US', 0, true),
        makeNode('unmeasured', 'US', -1, true)
      ];
      const sorted: Array<ProxyNode> = filterAndSortNodes(nodes, [], 'all', '', false,
        NodeSortMode.DELAY, '');
      expect(sorted[0].name).assertEqual('fast');
      expect(sorted[1].name).assertEqual('slow');
      expect(sorted[2].name).assertEqual('timeout');
      expect(sorted[3].name).assertEqual('unmeasured');
    });

    it('nodeSortCurrentFirst', 0, () => {
      const nodes: Array<ProxyNode> = [
        makeNode('a', 'US', 100, true),
        makeNode('b', 'JP', 50, true),
        makeNode('c', 'SG', 200, true)
      ];
      const sorted: Array<ProxyNode> = filterAndSortNodes(nodes, [], 'all', '', false,
        NodeSortMode.CURRENT, 'b');
      // Active node first; ties after that keep the legacy delay-desc order.
      expect(sorted[0].name).assertEqual('b');
      expect(sorted[1].name).assertEqual('c');
      expect(sorted[2].name).assertEqual('a');
    });

    it('nodeSortByPurityUsesOneMap', 0, () => {
      const nodes: Array<ProxyNode> = [
        makeNode('a', 'US', 10, true),
        makeNode('b', 'US', 20, true),
        makeNode('c', 'US', 30, true),
        makeNode('d', 'US', 40, true)
      ];
      const entries: Array<NodePurityEntry> = [
        makePurity('a', 60),
        makePurity('b', 95),
        makePurity('c', 30)
      ];
      const sorted: Array<ProxyNode> = filterAndSortNodes(nodes, entries, 'all', '', false,
        NodeSortMode.IPURE, '');
      expect(sorted[0].name).assertEqual('b');
      expect(sorted[1].name).assertEqual('a');
      expect(sorted[2].name).assertEqual('c');
      // No snapshot → -1, always last.
      expect(sorted[3].name).assertEqual('d');
    });

    it('nodeSortByCompositeScore', 0, () => {
      const nodes: Array<ProxyNode> = [
        makeNode('purityHigh', 'US', 900, true),
        makeNode('purityLow', 'US', 10, true),
        makeNode('noPurity', 'US', 10, true)
      ];
      const entries: Array<NodePurityEntry> = [
        makePurity('purityHigh', 88),
        makePurity('purityLow', 20)
      ];
      const sorted: Array<ProxyNode> = filterAndSortNodes(nodes, entries, 'all', '', false,
        NodeSortMode.SCORE, '');
      // noPurity has no snapshot → 100 - 10/10 = 99 composite, above 88.
      expect(sorted[0].name).assertEqual('noPurity');
      expect(sorted[1].name).assertEqual('purityHigh');
      expect(sorted[2].name).assertEqual('purityLow');
    });

    // ------------------------------------------------------------------
    // Sort SegmentedBar mapping (推荐 / 延迟 / 纯净度 / 稳定性)
    // ------------------------------------------------------------------
    it('nodeSortSegmentMapping', 0, () => {
      expect(toNodeSortMode('score')).assertEqual(NodeSortMode.SCORE);
      expect(toNodeSortMode('delay')).assertEqual(NodeSortMode.DELAY);
      expect(toNodeSortMode('ipure')).assertEqual(NodeSortMode.IPURE);
      expect(toNodeSortMode('ipcece')).assertEqual(NodeSortMode.IPCECE);
      // Unknown / legacy values fall back to the recommended sort.
      expect(toNodeSortMode('current')).assertEqual(NodeSortMode.SCORE);
      expect(toNodeSortMode('')).assertEqual(NodeSortMode.SCORE);
    });

    // ------------------------------------------------------------------
    // filterAndSortNodes — row cap
    // ------------------------------------------------------------------
    it('nodeFilterCapsAt250', 0, () => {
      const nodes: Array<ProxyNode> = makeNumberedNodes(260);
      const capped: Array<ProxyNode> = filterAndSortNodes(nodes, [], 'all', '', false,
        NodeSortMode.NAME, '', 250);
      expect(capped.length).assertEqual(250);
      expect(capped[0].name).assertEqual('n000');
      expect(capped[249].name).assertEqual('n249');
    });

    it('nodeFilterDefaultCapCovers228Pool', 0, () => {
      // 3 airports × 76 nodes = 228 — the default 250 cap must not truncate.
      const nodes: Array<ProxyNode> = makeNumberedNodes(228);
      const all: Array<ProxyNode> = filterAndSortNodes(nodes, [], 'all', '', false,
        NodeSortMode.NAME, '');
      expect(all.length).assertEqual(228);
    });

    // ------------------------------------------------------------------
    // NodeExplorerDataSource
    // ------------------------------------------------------------------
    it('nodeDataSourceReplaceAllAndGetData', 0, () => {
      const source: NodeExplorerDataSource = new NodeExplorerDataSource();
      expect(source.totalCount()).assertEqual(0);
      const first: Array<ProxyNode> = [
        makeNode('a', 'US', 100, true),
        makeNode('b', 'JP', 200, false)
      ];
      source.replaceAll(first);
      expect(source.totalCount()).assertEqual(2);
      expect(source.getData(0).node.name).assertEqual('a');
      expect(source.getData(1).node.name).assertEqual('b');
      // Defensive clamping: out-of-range indices resolve to a real node.
      expect(source.getData(-5).node.name).assertEqual('a');
      expect(source.getData(99).node.name).assertEqual('b');
      // replaceAll snapshots the array — later caller mutation is invisible.
      first.push(makeNode('c', 'DE', 300, true));
      expect(source.totalCount()).assertEqual(2);
    });

    it('nodeDataSourceListenerLifecycle', 0, () => {
      const source: NodeExplorerDataSource = new NodeExplorerDataSource();
      const listener: RecordingDataListener = new RecordingDataListener();
      source.registerDataChangeListener(listener);
      source.replaceAll([makeNode('a', 'US', 100, true)]);
      expect(listener.reloadCount).assertEqual(1);

      // Duplicate registration stays idempotent (one notification per reload).
      source.registerDataChangeListener(listener);
      source.replaceAll([makeNode('b', 'US', 110, true)]);
      expect(listener.reloadCount).assertEqual(2);

      source.unregisterDataChangeListener(listener);
      source.replaceAll([]);
      expect(listener.reloadCount).assertEqual(2);
      expect(source.totalCount()).assertEqual(0);
    });

    // ------------------------------------------------------------------
    // Paginated row window (no nested scrollable List inside Tab 2)
    // ------------------------------------------------------------------
    it('nodeDataSourceSliceWindow', 0, () => {
      const source: NodeExplorerDataSource = new NodeExplorerDataSource();
      const nodes: Array<ProxyNode> = makeNumberedNodes(100);
      source.replaceAll(nodes);

      // Initial page window.
      const first: Array<ProxyNode> = source.slice(0, NODE_PAGE_INITIAL);
      expect(first.length).assertEqual(NODE_PAGE_INITIAL);
      expect(first[0].name).assertEqual('n000');

      // One "展开更多节点" step.
      const grown: Array<ProxyNode> = source.slice(0, NODE_PAGE_INITIAL + NODE_PAGE_STEP);
      expect(grown.length).assertEqual(NODE_PAGE_INITIAL + NODE_PAGE_STEP);
      expect(grown[grown.length - 1].name).assertEqual('n099');

      // An over-long window clamps to the snapshot size (never undefined rows).
      const clamped: Array<ProxyNode> = source.slice(0, 500);
      expect(clamped.length).assertEqual(100);
      expect(source.slice(0, 0).length).assertEqual(0);
    });

    // ------------------------------------------------------------------
    // Reactive row window (regression: filters appeared dead when the row
    // COUNT did not change, because ForEach read a plain data source)
    // ------------------------------------------------------------------
    it('sliceVisibleWindowAlwaysReturnsAFreshArray', 0, () => {
      const all: Array<ProxyNode> = makeNumberedNodes(100);
      const first: Array<ProxyNode> = sliceVisibleWindow(all, NODE_PAGE_INITIAL);
      expect(first.length).assertEqual(NODE_PAGE_INITIAL);
      expect(first[0].name).assertEqual('n000');

      // SAME inputs -> equal CONTENT but a NEW array identity. This identity
      // change is what makes ArkUI re-evaluate ForEach after a filter tap.
      const again: Array<ProxyNode> = sliceVisibleWindow(all, NODE_PAGE_INITIAL);
      expect(again === first).assertFalse();
      expect(again.length).assertEqual(first.length);

      // Growing the window and clamping to the snapshot both behave.
      expect(sliceVisibleWindow(all, NODE_PAGE_INITIAL + NODE_PAGE_STEP).length)
        .assertEqual(NODE_PAGE_INITIAL + NODE_PAGE_STEP);
      expect(sliceVisibleWindow(all, 500).length).assertEqual(100);
      expect(sliceVisibleWindow(all, 0).length).assertEqual(0);
      expect(sliceVisibleWindow([], NODE_PAGE_INITIAL).length).assertEqual(0);
    });

    it('countryFilterSwapRepaintsEvenWithUnchangedRowCount', 0, () => {
      // Two countries with the SAME number of nodes: tapping HK -> JP keeps
      // resultCount at 3, which is exactly the case that used to leave the
      // list stale (visibleCount never changed).
      const nodes: Array<ProxyNode> = [
        makeNode('hk1', 'HK', 100, true),
        makeNode('hk2', 'HK', 110, true),
        makeNode('hk3', 'HK', 120, true),
        makeNode('jp1', 'JP', 100, true),
        makeNode('jp2', 'JP', 110, true),
        makeNode('jp3', 'JP', 120, true)
      ];
      const hkRows: Array<ProxyNode> = filterAndSortNodes(nodes, [], 'HK', '', false,
        NodeSortMode.DELAY, '');
      const jpRows: Array<ProxyNode> = filterAndSortNodes(nodes, [], 'JP', '', false,
        NodeSortMode.DELAY, '');
      expect(hkRows.length).assertEqual(jpRows.length);

      const hkWindow: Array<ProxyNode> = sliceVisibleWindow(hkRows, NODE_PAGE_INITIAL);
      const jpWindow: Array<ProxyNode> = sliceVisibleWindow(jpRows, NODE_PAGE_INITIAL);
      expect(hkWindow === jpWindow).assertFalse();
      expect(hkWindow[0].name).assertEqual('hk1');
      expect(jpWindow[0].name).assertEqual('jp1');
    });

    // ------------------------------------------------------------------
    // clampFabTop — phone + unfolded tablet bounds
    // ------------------------------------------------------------------
    it('clampFabTopPhoneBounds', 0, () => {
      // 800vp phone: status bar 36, gesture bar 20, pill 42.
      expect(clampFabTop(100, 36, 20, 800, 42)).assertEqual(100);
      expect(clampFabTop(5000, 36, 20, 800, 42)).assertEqual(682);
      expect(clampFabTop(-40, 36, 20, 800, 42)).assertEqual(92);
    });

    it('clampFabTopUnfoldedTabletBounds', 0, () => {
      // 900vp unfolded tablet: top inset 24, no bottom inset.
      expect(clampFabTop(400, 24, 0, 900, 42)).assertEqual(400);
      expect(clampFabTop(5000, 24, 0, 900, 42)).assertEqual(802);
      expect(clampFabTop(-100, 24, 0, 900, 42)).assertEqual(80);
      // Fold back to a 500vp window: the old tablet max lands on the new max.
      expect(clampFabTop(802, 24, 0, 500, 42)).assertEqual(402);
    });

    // ------------------------------------------------------------------
    // ProxyTabView chained pool summary — empty host list means DISABLED
    // (audit-3 P1-1: all-disabled pool must never render as all-enabled)
    // ------------------------------------------------------------------
    it('enabledSubscriptionCountTreatsEmptyListAsDisabled', 0, () => {
      const subs: Array<SubscriptionRecord> = [
        makePoolSub('a', '机场 A', 4),
        makePoolSub('b', '机场 B', 3)
      ];
      // Authoritative empty selection = the user disabled every subscription.
      expect(countEnabledSubscriptions(subs, [])).assertEqual(0);
      expect(countEnabledSubscriptions(subs, ['a'])).assertEqual(1);
      expect(countEnabledSubscriptions(subs, ['a', 'b'])).assertEqual(2);
      // Unknown/stale ids never resurrect a count.
      expect(countEnabledSubscriptions(subs, ['ghost'])).assertEqual(0);
      expect(countEnabledSubscriptions([], [])).assertEqual(0);
    });

    it('chainedPoolSummaryReportsAllDisabledTruthfully', 0, () => {
      const subs: Array<SubscriptionRecord> = [
        makePoolSub('a', '机场 A', 4),
        makePoolSub('b', '机场 B', 3)
      ];
      expect(chainedSubscriptionDisplayName(subs, [], '机场 A')).assertEqual('已停用全部订阅');
      expect(chainedSubscriptionNodeCount(subs, [], 99)).assertEqual(0);
      expect(chainedSubscriptionDisplayName(subs, ['a'], '机场 A'))
        .assertEqual('已启用 1/2 订阅');
      expect(chainedSubscriptionNodeCount(subs, ['a'], 99)).assertEqual(4);
      expect(chainedSubscriptionDisplayName(subs, ['a', 'b'], '机场 A'))
        .assertEqual('机场 A 等 2 订阅');
      expect(chainedSubscriptionNodeCount(subs, ['a', 'b'], 99)).assertEqual(7);
      expect(chainedSubscriptionDisplayName([], [], '机场 A')).assertEqual('未设置订阅');
      // No subscriptions: the active subscription's count is still the bar.
      expect(chainedSubscriptionNodeCount([], [], 12)).assertEqual(12);
    });

    // ------------------------------------------------------------------
    // Control Hub header hit regions — adjacent targets never overlap
    // (audit-3 P2-3: ✕ must never steal a tap meant for ↻)
    // ------------------------------------------------------------------
    it('hubHeaderHitRegionsDoNotOverlapHorizontally', 0, () => {
      // Region of one button, relative to its own left edge.
      const regionRight: number = HUB_HEADER_BUTTON_HIT_X_VP + HUB_HEADER_BUTTON_HIT_WIDTH_VP;
      // The next button starts one visual width + the row gap away.
      const nextVisualLeft: number = HUB_HEADER_BUTTON_VISUAL_VP + HUB_HEADER_BUTTON_GAP_VP;
      const nextRegionLeft: number = nextVisualLeft + HUB_HEADER_BUTTON_HIT_X_VP;
      expect(regionRight <= nextRegionLeft).assertTrue();
      // Full 44vp vertical touch band survives the horizontal trim.
      expect(HUB_HEADER_BUTTON_HIT_HEIGHT_VP).assertEqual(44);
      expect(HUB_HEADER_BUTTON_HIT_WIDTH_VP).assertEqual(38);
    });
  });
}

// ---------------------------------------------------------------------------
// Compile-graph anchors: the imports of ProxyTabView / AdvancedProxyTabView
// (and their default-factory siblings) at the top of this file transitively
// pull every ui/proxy + ui/advanced component file into the unit-test compile
// unit, so `hvigor test` type-checks the full Phase 2D UI surface (the HAP
// compile graph is rooted at pages/Index, which this phase must not touch).
// The anchor component below references the imported structs so the imports
// are not tree-shaken.
// ---------------------------------------------------------------------------

describe('uiProxyAdvancedCompileAnchors', () => {
  it('factoriesConstruct', 0, () => {
    expect(defaultSnapshot().state).assertEqual('idle');
    expect(defaultChainConfig().fallbackPoolSize).assertEqual(60);
    expect(defaultChainConfig().maxSlotsPerSharedHost).assertEqual(4);
    expect(defaultChainConfig().switchCooldownSeconds).assertEqual(180);
    expect(defaultFilterConfig().minSamples).assertEqual(6);
  });
});

@Component
struct UiProxyAdvancedAnchor {
  build() {
    Column() {
      ProxyTabView()
      AdvancedProxyTabView()
    }
  }
}
