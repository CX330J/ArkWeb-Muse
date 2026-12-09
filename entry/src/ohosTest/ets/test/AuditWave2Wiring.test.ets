/**
 * AuditWave2Wiring.test.ets — Stage 2 AppCoordinator / ShellPanels wiring.
 *
 * Pins the pure decisions added by the Stage 2 integration pass:
 *  - resolveManualProxyRequirement: a legacy `enabled=true + mode=DIRECT`
 *    with an enabled chain heals to CHAINED (and stays REQUIRED), so the
 *    strict Webshare chain can never boot plain 1-hop airport nodes.
 *  - transitionKeepsProxyRequired: STARTING / STOPPING / ERROR must never
 *    preserve a stale `false`; the gate stays closed unless the user chose
 *    DIRECT.
 *  - chainLandingComplete / chainConfigsEqual: save-time validation and the
 *    "identical config skips the kernel restart" rule.
 *  - Landing credential policy: usernames are trimmed once, VLESS UUIDs and
 *    password protocols map to their exact HUKS fields, and an empty edit
 *    preserves an existing encrypted secret byte-for-byte (Iteration 8B).
 *  - isChainedProbeEligible: a plain row outside the live 60-chain pool is
 *    refused before any probe records a meaningless -1.
 *  - isOAuthPopupTarget: exact host / dot-boundary suffix matching; the bare
 *    `oauth` substring only counts on a Muse host's path.
 *  - planIdlePrefetchRoutes: post-load idle tab prefetch is refused while the
 *    proxy gate is closed, in incognito, on non-Muse pages and after one pass.
 *  - ENABLE_IDLE_TAB_PREFETCH_PAGE: the automatic 4-route idle prefetchPage()
 *    burst is DISABLED by default (Iter 48; Iter 47 proved each call spawns a
 *    full renderer process and blinked the cold-start bottom-tab icons).
 *  - stringArraysEqual: reference fast path + element-wise content/order
 *    equality (the single shared list comparator).
 *  - composeFallbackOrder: airport-bucket alternation over empty / single /
 *    multiple airport buckets (Iteration 22D).
 *  - shouldPollLiveTraffic: the 5 s live traffic poll runs ONLY while the
 *    coordinator is alive, the page is visible, the Control Hub is open and
 *    the kernel is RUNNING (Iteration 24A).
 *  - resolveManualDirectDisable: P1-12 — 关闭代理 records intentional DIRECT
 *    ONLY after disable() was admitted AND the runtime reached IDLE; a busy
 *    rejection keeps the fail-closed requirement armed.
 *  - isSubscriptionCacheFallback / formatSubscriptionRefreshToast: P2-19 —
 *    `ok + error` is a kept local cache, never a fresh "订阅已更新".
 *  - summarizeBatchResults (fresh-succeeded pin): P2-19 — cache fallbacks are
 *    excluded from the 已刷新 X/N count used by the batch toast.
 *  - modeSwitchApplied / formatConfigSavedToast /
 *    formatSubscriptionActivatedToast: P2-21 — a busy-rejected setMode() or a
 *    failed restart must surface "未完成", never a live success.
 *  - shouldFallbackEnableOnRetry: P2-22 — 重试连接 always re-acquires an exit
 *    when automation decides KEEP.
 *  - mapPurityNamesToPlain: P2-24 — chained screening scores are keyed by the
 *    plain NodeExplorer row names.
 *
 * Pure logic only: no Kit API, no device, no network.
 *
 * Mirrored pair: entry/src/test/AuditWave2Wiring.test.ets and
 * entry/src/ohosTest/ets/test/AuditWave2Wiring.test.ets — keep both in sync;
 * only the import paths differ.
 */

import { describe, it, expect } from '@ohos/hypium';
import {
  ChainAdvancedConfig,
  HopAttributionResult,
  HopAttributionStatus,
  LandingExitConfig,
  LandingProtocol,
  ProxyMode,
  ProxyRuntimeState,
  ProxySnapshot,
  ProxyTraffic,
  TransitSelectionMode
} from '../../../main/ets/contracts/ProxyContracts';
import {
  chainConfigsEqual,
  chainLandingComplete,
  chainLandingSecretRequired,
  chainSecretFieldFor,
  ChainSecretField,
  ChainSecretSavePlan,
  formatConfigSavedToast,
  formatSubscriptionActivatedToast,
  formatSubscriptionRefreshToast,
  isChainedProbeEligible,
  isOAuthPopupTarget,
  isSubscriptionCacheFallback,
  ManualDirectDisableOutcome,
  ManualProxyRequirement,
  mapPurityNamesToPlain,
  modeSwitchApplied,
  MUSE_IDLE_PREFETCH_ROUTES,
  normalizeLandingUsername,
  planChainSecretSave,
  planIdlePrefetchRoutes,
  resolveManualDirectDisable,
  resolveManualProxyRequirement,
  shouldFallbackEnableOnRetry,
  stringArraysEqual,
  transitionKeepsProxyRequired
} from '../../../main/ets/app/CoordinatorHelpers';
import {
  BatchRefreshSummary,
  summarizeBatchResults,
  SubscriptionOpResult
} from '../../../main/ets/proxy/subscription/Subscriptions';
import { computeProxyGateView, ProxyGateView } from '../../../main/ets/proxy/core/ProxyRecoveryPolicy';
import { composeFallbackOrder, FallbackRow } from '../../../main/ets/proxy/chain/FallbackComposer';
import {
  ENABLE_IDLE_TAB_PREFETCH_PAGE,
  shouldPollLiveTraffic
} from '../../../main/ets/app/AppCoordinator';

function makeLanding(enabled: boolean, server: string, port: number,
  protocol: LandingProtocol): LandingExitConfig {
  const landing: LandingExitConfig = {
    enabled: enabled,
    name: 'webshare',
    protocol: protocol,
    server: server,
    port: port,
    username: '',
    passwordEncrypted: '',
    uuidOrSecretEncrypted: '',
    sni: '',
    skipCertVerify: false
  };
  return landing;
}

function makeChain(enabled: boolean, landing: LandingExitConfig): ChainAdvancedConfig {
  const chain: ChainAdvancedConfig = {
    enabled: enabled,
    transitMode: TransitSelectionMode.AUTO_FALLBACK_POOL,
    pinnedTransitNode: '',
    landing: landing,
    probeTransitSeparately: true,
    consecutiveFailThreshold: 3,
    switchCooldownSeconds: 180,
    fallbackPoolSize: 60,
    maxSlotsPerSharedHost: 4,
    strictProtocolGate: true,
    rejectOverseasQuic: true,
    bypassAirportDomains: true
  };
  return chain;
}

function emptyTraffic(): ProxyTraffic {
  const traffic: ProxyTraffic = {
    uploadBytes: 0,
    downloadBytes: 0,
    activeConnections: 0
  };
  return traffic;
}

function emptyAttribution(): HopAttributionResult {
  const attribution: HopAttributionResult = {
    status: HopAttributionStatus.UNKNOWN,
    chainDelayMs: -1,
    frontDelayMs: -1,
    overheadMs: -1,
    activeChainName: '',
    activeFrontName: '',
    checkedAt: 0
  };
  return attribution;
}

function gateSnapshot(state: ProxyRuntimeState, mode: ProxyMode): ProxySnapshot {
  const snapshot: ProxySnapshot = {
    state: state,
    mode: mode,
    activeSubscriptionId: '',
    activeGroup: 'Muse · 链式出口',
    activeNode: '',
    activeDelayMs: -1,
    mixedPort: 17890,
    controllerPort: 19090,
    traffic: emptyTraffic(),
    attribution: emptyAttribution(),
    lastError: '出口不可用',
    verifiedExitReady: false,
    gateReason: ''
  };
  return snapshot;
}

/** One healthy, independent NEAR candidate for the composer bucket tests. */
function composerRow(name: string, airport: string, server: string, port: number,
  health: number): FallbackRow {
  const row: FallbackRow = {
    name: name,
    server: server,
    port: port,
    country: 'HK',
    isNear: true,
    isTrojan: false,
    healthScore: health,
    degraded: false,
    airport: airport
  };
  return row;
}

export default function auditWave2WiringTest() {
  describe('auditWave2Wiring', () => {
    describe('resolveManualProxyRequirement', () => {
      it('healsLegacyDirectWhenTheChainIsEnabled', 0, () => {
        // P1-APP-12: the old disableInternal bug persisted DIRECT while the
        // user had an enabled Webshare chain. It must stay REQUIRED + CHAINED.
        const healed: ManualProxyRequirement =
          resolveManualProxyRequirement(true, ProxyMode.DIRECT, true);
        expect(healed.required).assertTrue();
        expect(healed.targetMode).assertEqual(ProxyMode.CHAINED);
      });

      it('enabledStandardBootsStandard', 0, () => {
        const standard: ManualProxyRequirement =
          resolveManualProxyRequirement(true, ProxyMode.STANDARD, false);
        expect(standard.required).assertTrue();
        expect(standard.targetMode).assertEqual(ProxyMode.STANDARD);
      });

      it('enabledChainedBootsChained', 0, () => {
        const chained: ManualProxyRequirement =
          resolveManualProxyRequirement(true, ProxyMode.CHAINED, false);
        expect(chained.required).assertTrue();
        expect(chained.targetMode).assertEqual(ProxyMode.CHAINED);
      });

      it('disabledProxyIsIntentionalDirect', 0, () => {
        const off: ManualProxyRequirement =
          resolveManualProxyRequirement(false, ProxyMode.CHAINED, true);
        expect(off.required).assertFalse();
        expect(off.targetMode).assertEqual(ProxyMode.DIRECT);
      });
    });

    describe('transitionKeepsProxyRequired', () => {
      it('startingAndErrorKeepTheGateClosed', 0, () => {
        // P0-APP-1: a stale `false` must never survive a transitional state.
        expect(transitionKeepsProxyRequired(ProxyMode.CHAINED, false)).assertTrue();
        expect(transitionKeepsProxyRequired(ProxyMode.STANDARD, false)).assertTrue();
        const starting: ProxyGateView = computeProxyGateView(true,
          transitionKeepsProxyRequired(ProxyMode.CHAINED, false),
          gateSnapshot(ProxyRuntimeState.STARTING, ProxyMode.CHAINED), ProxyMode.CHAINED);
        expect(starting.ready).assertFalse();
        const error: ProxyGateView = computeProxyGateView(true,
          transitionKeepsProxyRequired(ProxyMode.STANDARD, false),
          gateSnapshot(ProxyRuntimeState.ERROR, ProxyMode.STANDARD), ProxyMode.STANDARD);
        expect(error.ready).assertFalse();
        expect(error.errorText).assertEqual('出口不可用');
      });

      it('manualDirectAndDirectModeStayOpen', 0, () => {
        expect(transitionKeepsProxyRequired(ProxyMode.CHAINED, true)).assertFalse();
        expect(transitionKeepsProxyRequired(ProxyMode.DIRECT, false)).assertFalse();
      });
    });

    describe('chainLandingComplete', () => {
      it('disabledChainNeedsNoLanding', 0, () => {
        const off: ChainAdvancedConfig =
          makeChain(false, makeLanding(false, '', 0, LandingProtocol.VLESS));
        expect(chainLandingComplete(off)).assertTrue();
      });

      it('acceptsACompleteLanding', 0, () => {
        const ok: ChainAdvancedConfig =
          makeChain(true, makeLanding(true, 'land.example.com', 443, LandingProtocol.VLESS));
        expect(chainLandingComplete(ok)).assertTrue();
      });

      it('rejectsMissingServerPortOrDisabledLanding', 0, () => {
        expect(chainLandingComplete(
          makeChain(true, makeLanding(true, '', 443, LandingProtocol.VLESS)))).assertFalse();
        expect(chainLandingComplete(
          makeChain(true, makeLanding(true, 'land.example.com', 0, LandingProtocol.VLESS))))
          .assertFalse();
        expect(chainLandingComplete(
          makeChain(true, makeLanding(true, 'land.example.com', 70000, LandingProtocol.VLESS))))
          .assertFalse();
        expect(chainLandingComplete(
          makeChain(true, makeLanding(false, 'land.example.com', 443, LandingProtocol.VLESS))))
          .assertFalse();
      });
    });

    describe('chainConfigsEqual', () => {
      it('identicalConfigsSkipTheRestart', 0, () => {
        const a: ChainAdvancedConfig =
          makeChain(true, makeLanding(true, 'land.example.com', 443, LandingProtocol.TROJAN));
        const b: ChainAdvancedConfig = JSON.parse(JSON.stringify(a)) as ChainAdvancedConfig;
        expect(chainConfigsEqual(a, b)).assertTrue();
      });

      it('detectsMeaningfulChanges', 0, () => {
        const a: ChainAdvancedConfig =
          makeChain(true, makeLanding(true, 'land.example.com', 443, LandingProtocol.TROJAN));
        const b: ChainAdvancedConfig = JSON.parse(JSON.stringify(a)) as ChainAdvancedConfig;
        b.enabled = false;
        expect(chainConfigsEqual(a, b)).assertFalse();
        const c: ChainAdvancedConfig = JSON.parse(JSON.stringify(a)) as ChainAdvancedConfig;
        c.landing.port = 8443;
        expect(chainConfigsEqual(a, c)).assertFalse();
      });
    });

    // ----------------------------------------------------------------------
    // Landing credentials: username normalization + HUKS secret preservation
    // (Iteration 8B — Webshare HTTP / SOCKS5 / Trojan / VLESS).
    // ----------------------------------------------------------------------

    describe('landingCredentials', () => {
      const HUKS: string = 'huks1:';

      it('trimsUsernameButKeepsInnerSpacesAndTheSecretUntouched', 0, () => {
        // Copy-pasted Webshare usernames routinely carry trailing whitespace;
        // an untrimmed value corrupts the basic-auth header.
        expect(normalizeLandingUsername('  webshare-user \r\n')).assertEqual('webshare-user');
        expect(normalizeLandingUsername('user name')).assertEqual('user name');
        expect(normalizeLandingUsername('')).assertEqual('');
      });

      it('mapsEveryProtocolToItsExactCipherField', 0, () => {
        // VLESS carries a UUID; every password protocol uses passwordEncrypted.
        expect(chainSecretFieldFor(LandingProtocol.VLESS)).assertEqual(ChainSecretField.UUID);
        expect(chainSecretFieldFor(LandingProtocol.TROJAN)).assertEqual(ChainSecretField.PASSWORD);
        expect(chainSecretFieldFor(LandingProtocol.HTTP)).assertEqual(ChainSecretField.PASSWORD);
        expect(chainSecretFieldFor(LandingProtocol.SOCKS5)).assertEqual(ChainSecretField.PASSWORD);
      });

      it('requiresSecretsForProtocolsAndUsernamedHttp', 0, () => {
        expect(chainLandingSecretRequired(LandingProtocol.VLESS, '')).assertTrue();
        expect(chainLandingSecretRequired(LandingProtocol.TROJAN, '')).assertTrue();
        expect(chainLandingSecretRequired(LandingProtocol.HTTP, '')).assertFalse();
        expect(chainLandingSecretRequired(LandingProtocol.SOCKS5, '')).assertFalse();
        // HTTP/SOCKS5 with a configured username DO need the password.
        expect(chainLandingSecretRequired(LandingProtocol.HTTP, '  webshare ')).assertTrue();
        expect(chainLandingSecretRequired(LandingProtocol.SOCKS5, 'u')).assertTrue();
      });

      it('preservesHttpEnvelopeOnAnUnrelatedEdit', 0, () => {
        // Changing only transitMode / fallbackPoolSize passes an empty secret:
        // the existing passwordEncrypted envelope must survive byte-for-byte.
        const plan: ChainSecretSavePlan =
          planChainSecretSave(LandingProtocol.HTTP, '', 'huks1:AAAA', '', HUKS);
        expect(plan.plaintextToEncrypt).assertEqual('');
        expect(plan.preserveExisting).assertTrue();
        expect(plan.targetField).assertEqual(ChainSecretField.PASSWORD);
        expect(plan.clearUnusedPlaintextField).assertFalse();
      });

      it('preservesVlessEnvelopeOnAnUnrelatedEdit', 0, () => {
        const plan: ChainSecretSavePlan =
          planChainSecretSave(LandingProtocol.VLESS, '', '', 'huks1:BBBB', HUKS);
        expect(plan.plaintextToEncrypt).assertEqual('');
        expect(plan.preserveExisting).assertTrue();
        expect(plan.targetField).assertEqual(ChainSecretField.UUID);
      });

      it('encryptsAnExplicitSecretIntoTheProtocolField', 0, () => {
        const httpPlan: ChainSecretSavePlan =
          planChainSecretSave(LandingProtocol.HTTP, 's3cret!', 'huks1:OLD', 'huks1:STALE', HUKS);
        expect(httpPlan.plaintextToEncrypt).assertEqual('s3cret!');
        expect(httpPlan.targetField).assertEqual(ChainSecretField.PASSWORD);
        expect(httpPlan.preserveExisting).assertFalse();
        // The unused field holds an ENVELOPE, not plaintext — it is cleared by
        // the encryption branch, not by the plaintext guard.
        expect(httpPlan.clearUnusedPlaintextField).assertFalse();

        const vlessPlan: ChainSecretSavePlan =
          planChainSecretSave(LandingProtocol.VLESS, 'uuid-1234', 'huks1:OLD', '', HUKS);
        expect(vlessPlan.plaintextToEncrypt).assertEqual('uuid-1234');
        expect(vlessPlan.targetField).assertEqual(ChainSecretField.UUID);
      });

      it('encryptsPlaintextMirroredIntoTheDraftField', 0, () => {
        // ChainedProxyCard.emitConfig mirrors a typed secret into BOTH fields
        // while newPlainSecret stays ''. The save path must still encrypt it.
        const plan: ChainSecretSavePlan =
          planChainSecretSave(LandingProtocol.HTTP, '', 'typed-secret', 'typed-secret', HUKS);
        expect(plan.plaintextToEncrypt).assertEqual('typed-secret');
        expect(plan.preserveExisting).assertFalse();
        expect(plan.clearUnusedPlaintextField).assertTrue();
      });

      it('clearsAnUnusedPlaintextFieldButKeepsTheActiveEnvelope', 0, () => {
        // Edge: the active protocol field holds a HUKS envelope while the
        // unused field still carries a plaintext mirror. Preserve the envelope
        // and clear the plaintext so it never reaches preferences.
        const plan: ChainSecretSavePlan =
          planChainSecretSave(LandingProtocol.HTTP, '', 'huks1:ENV', 'plain-mirror', HUKS);
        expect(plan.plaintextToEncrypt).assertEqual('');
        expect(plan.preserveExisting).assertTrue();
        expect(plan.clearUnusedPlaintextField).assertTrue();
      });

      it('treatsAnExplicitPrefixLikePasswordAsPlaintext', 0, () => {
        // An explicitly entered secret is ALWAYS encrypted — even if the user
        // happens to type a value that starts with the HUKS prefix.
        const plan: ChainSecretSavePlan =
          planChainSecretSave(LandingProtocol.TROJAN, 'huks1:not-an-envelope', '', '', HUKS);
        expect(plan.plaintextToEncrypt).assertEqual('huks1:not-an-envelope');
        expect(plan.preserveExisting).assertFalse();
      });

      it('keepsMissingSecretsEmptySoInjectionFailsClosed', 0, () => {
        const plan: ChainSecretSavePlan =
          planChainSecretSave(LandingProtocol.HTTP, '', '', '', HUKS);
        expect(plan.plaintextToEncrypt).assertEqual('');
        expect(plan.preserveExisting).assertFalse();
        expect(plan.targetField).assertEqual(ChainSecretField.PASSWORD);
        // The injection gate refuses to boot when a required secret is empty.
        expect(chainLandingSecretRequired(LandingProtocol.HTTP, 'webshare')).assertTrue();
      });
    });

    describe('isChainedProbeEligible', () => {
      const eligible: Array<string> = ['🇺🇸 US 01', '🇯🇵 JP 02'];

      it('standardModeAlwaysEligible', 0, () => {
        expect(isChainedProbeEligible(ProxyMode.STANDARD, eligible, 'DE 01')).assertTrue();
      });

      it('unknownPoolIsPermissive', 0, () => {
        expect(isChainedProbeEligible(ProxyMode.CHAINED, [], 'DE 01')).assertTrue();
      });

      it('knownPoolRejectsOutsiders', 0, () => {
        expect(isChainedProbeEligible(ProxyMode.CHAINED, eligible, '🇺🇸 US 01')).assertTrue();
        expect(isChainedProbeEligible(ProxyMode.CHAINED, eligible, 'DE 01')).assertFalse();
      });
    });

    describe('isOAuthPopupTarget', () => {
      it('blankWindowsAndKnownProvidersKeepTheOpener', 0, () => {
        expect(isOAuthPopupTarget('')).assertTrue();
        expect(isOAuthPopupTarget('about:blank')).assertTrue();
        expect(isOAuthPopupTarget('https://accounts.google.com/o/oauth2/v2/auth')).assertTrue();
        expect(isOAuthPopupTarget('https://login.microsoftonline.com/common/oauth2')).assertTrue();
        expect(isOAuthPopupTarget('https://m.facebook.com/dialog/oauth')).assertTrue();
        expect(isOAuthPopupTarget('https://user@appleid.apple.com:443/auth')).assertTrue();
      });

      it('museHostsKeepOAuthPaths', 0, () => {
        expect(isOAuthPopupTarget('https://muse.ai/oauth/callback')).assertTrue();
        expect(isOAuthPopupTarget('https://auth.muse.ai/login')).assertTrue();
      });

      it('rejectsLookalikeHostsAndForeignOAuthPaths', 0, () => {
        // P2-APP-11: exact host or dot-boundary suffix ONLY.
        expect(isOAuthPopupTarget('https://accounts.google.com.evil.com/oauth')).assertFalse();
        expect(isOAuthPopupTarget('https://github.com.evil.com/login')).assertFalse();
        expect(isOAuthPopupTarget('https://notfacebook.com/login')).assertFalse();
        expect(isOAuthPopupTarget('https://muse.ai.evil.com/oauth')).assertFalse();
        // The bare `oauth` substring only counts on a Muse host PATH.
        expect(isOAuthPopupTarget('https://evil.com/oauth')).assertFalse();
        expect(isOAuthPopupTarget('https://evil.com/?next=https://muse.ai/oauth')).assertFalse();
        // A plain article link is handled by the in-app browser sheet.
        expect(isOAuthPopupTarget('https://example.com/article/123')).assertFalse();
      });
    });

    // ----------------------------------------------------------------------
    // Iter 16D: post-load idle prefetch of the fixed Muse tab routes.
    // ----------------------------------------------------------------------

    describe('planIdlePrefetchRoutes', () => {
      it('closedGateNeverPrefetches', 0, () => {
        // A prefetch opens a REAL socket through the tunnel: it must never
        // run before the fail-closed gate opened.
        expect(planIdlePrefetchRoutes('https://muse.ai/', false, false, false).length)
          .assertEqual(0);
      });

      it('incognitoNeverPrefetches', 0, () => {
        expect(planIdlePrefetchRoutes('https://muse.ai/', true, true, false).length)
          .assertEqual(0);
      });

      it('nonMuseUrlNeverPrefetches', 0, () => {
        expect(planIdlePrefetchRoutes('https://example.com/', true, false, false).length)
          .assertEqual(0);
        // Lookalike hosts and plain HTTP are not Muse origins.
        expect(planIdlePrefetchRoutes('https://muse.ai.evil.com/', true, false, false).length)
          .assertEqual(0);
        expect(planIdlePrefetchRoutes('http://muse.ai/feed', true, false, false).length)
          .assertEqual(0);
      });

      it('runsAtMostOncePerMount', 0, () => {
        expect(planIdlePrefetchRoutes('https://muse.ai/', true, false, true).length)
          .assertEqual(0);
      });

      it('warmsAllFourTabsFromTheHomePage', 0, () => {
        const routes: Array<string> =
          planIdlePrefetchRoutes('https://muse.ai/', true, false, false);
        expect(routes.length).assertEqual(MUSE_IDLE_PREFETCH_ROUTES.length);
        expect(routes.length).assertEqual(4);
        expect(routes[0]).assertEqual('https://muse.ai/feed');
        expect(routes[1]).assertEqual('https://muse.ai/ideas');
        expect(routes[2]).assertEqual('https://muse.ai/goals');
        expect(routes[3]).assertEqual('https://muse.ai/library/artifacts');
      });

      it('skipsTheCurrentTab', 0, () => {
        const routes: Array<string> =
          planIdlePrefetchRoutes('https://muse.ai/feed', true, false, false);
        expect(routes.length).assertEqual(3);
        expect(routes.indexOf('https://muse.ai/feed')).assertEqual(-1);
        expect(routes.indexOf('https://muse.ai/ideas')).assertEqual(0);
        expect(routes.indexOf('https://muse.ai/goals')).assertEqual(1);
        expect(routes.indexOf('https://muse.ai/library/artifacts')).assertEqual(2);
        // Query / fragment / trailing-slash variants still identify the tab.
        const withQuery: Array<string> =
          planIdlePrefetchRoutes('https://muse.ai/feed/?tab=latest#top', true, false, false);
        expect(withQuery.length).assertEqual(3);
        expect(withQuery.indexOf('https://muse.ai/feed')).assertEqual(-1);
      });
    });

    // ----------------------------------------------------------------------
    // Iter 48: the automatic idle prefetchPage() burst is OFF by default.
    // ----------------------------------------------------------------------

    describe('idleTabPrefetchPageDisabledByDefault', () => {
      it('flagIsOff', 0, () => {
        // Iter 47: in ArkWeb API 26 MULTIPLE mode each prefetchPage() spawns a
        // full web_render child process (isBrowserInitiated:1,
        // is_same_document:0); the 4-route cold-start burst flushed
        // GpuChannelExt and caused 12/54 frames of bottom-tab icon ghosting.
        expect(ENABLE_IDLE_TAB_PREFETCH_PAGE).assertFalse();
      });

      it('plannerStillWarmsTabsWhenExplicitlyEnabled', 0, () => {
        // Disabling production scheduling must NOT regress the pure planner:
        // it stays intact for genuine user-intent / future re-enable.
        expect(planIdlePrefetchRoutes('https://muse.ai/', true, false, false).length)
          .assertEqual(MUSE_IDLE_PREFETCH_ROUTES.length);
      });
    });

    // ----------------------------------------------------------------------
    // Iter 22D: shared string-list equality + airport-bucket alternation.
    // ----------------------------------------------------------------------

    describe('stringArraysEqual', () => {
      it('matchesReferenceContentAndOrder', 0, () => {
        const shared: Array<string> = ['alpha', 'beta'];
        // Reference fast path, equal contents, and empty/empty.
        expect(stringArraysEqual(shared, shared)).assertTrue();
        expect(stringArraysEqual(['alpha', 'beta'], ['alpha', 'beta'])).assertTrue();
        expect(stringArraysEqual([], [])).assertTrue();
        // Length, order and element changes are all detectable.
        expect(stringArraysEqual(['alpha'], ['alpha', 'beta'])).assertFalse();
        expect(stringArraysEqual(['alpha', 'beta'], ['beta', 'alpha'])).assertFalse();
        expect(stringArraysEqual(['alpha', 'beta'], ['alpha', 'gamma'])).assertFalse();
      });
    });

    describe('fallbackComposerAirportBuckets', () => {
      it('emptyPoolComposesNothing', 0, () => {
        expect(composeFallbackOrder([], 20, 4, '').length).assertEqual(0);
      });

      it('singleAirportBucketIsHealthOrdered', 0, () => {
        const rows: Array<FallbackRow> = [
          composerRow('a-high', 'AirportA', 'srv-a2', 443, 40),
          composerRow('a-low', 'AirportA', 'srv-a1', 443, 10),
          composerRow('a-mid', 'AirportA', 'srv-a3', 443, 20)
        ];
        const picked: Array<FallbackRow> = composeFallbackOrder(rows, 20, 4, '');
        expect(picked.length).assertEqual(3);
        expect(picked[0].name).assertEqual('a-low');
        expect(picked[1].name).assertEqual('a-mid');
        expect(picked[2].name).assertEqual('a-high');
      });

      it('multiAirportBucketsAlternateByHealth', 0, () => {
        // Two airports, each holding two independent hosts: Pass 1 must take
        // the healthiest node of each bucket in turn, never both from one
        // airport back-to-back.
        const rows: Array<FallbackRow> = [
          composerRow('a-low', 'AirportA', 'srv-a1', 443, 10),
          composerRow('b-low', 'AirportB', 'srv-b1', 443, 20),
          composerRow('b-high', 'AirportB', 'srv-b2', 443, 30),
          composerRow('a-high', 'AirportA', 'srv-a2', 443, 40)
        ];
        const picked: Array<FallbackRow> = composeFallbackOrder(rows, 20, 4, '');
        expect(picked.length).assertEqual(4);
        expect(picked[0].name).assertEqual('a-low');
        expect(picked[1].name).assertEqual('b-low');
        expect(picked[2].name).assertEqual('b-high');
        expect(picked[3].name).assertEqual('a-high');
      });
    });

    // ----------------------------------------------------------------------
    // Iter 24A: the hub-gated 5 s live traffic poll (P1-1).
    // ----------------------------------------------------------------------

    describe('shouldPollLiveTraffic', () => {
      it('pollsOnlyWhenAllFourGatesHold', 0, () => {
        expect(shouldPollLiveTraffic(false, true, true, ProxyRuntimeState.RUNNING))
          .assertTrue();
      });

      it('closedHubNeverPolls', 0, () => {
        // The hero card is the only consumer: a closed hub must cost zero
        // `/connections` probes on the local controller.
        expect(shouldPollLiveTraffic(false, true, false, ProxyRuntimeState.RUNNING))
          .assertFalse();
      });

      it('hiddenPageNeverPolls', 0, () => {
        expect(shouldPollLiveTraffic(false, false, true, ProxyRuntimeState.RUNNING))
          .assertFalse();
      });

      it('disposedCoordinatorNeverPolls', 0, () => {
        expect(shouldPollLiveTraffic(true, true, true, ProxyRuntimeState.RUNNING))
          .assertFalse();
      });

      it('nonRunningStatesNeverPoll', 0, () => {
        expect(shouldPollLiveTraffic(false, true, true, ProxyRuntimeState.IDLE)).assertFalse();
        expect(shouldPollLiveTraffic(false, true, true, ProxyRuntimeState.STARTING))
          .assertFalse();
        expect(shouldPollLiveTraffic(false, true, true, ProxyRuntimeState.STOPPING))
          .assertFalse();
        expect(shouldPollLiveTraffic(false, true, true, ProxyRuntimeState.ERROR)).assertFalse();
      });
    });

    // ----------------------------------------------------------------------
    // audit-1 P1-12: 关闭代理 may only record intentional DIRECT after IDLE.
    // ----------------------------------------------------------------------

    describe('manualDirectDisableOutcome', () => {
      it('commitsOnlyAfterDisableReachedIdle', 0, () => {
        const idle: ManualDirectDisableOutcome =
          resolveManualDirectDisable(ProxyRuntimeState.IDLE, false);
        expect(idle.commitDirectIntent).assertTrue();
        expect(idle.proxyRequired).assertFalse();
        expect(idle.toast).assertEqual('');
      });

      it('keepsTheGateArmedForEveryNonIdleOutcome', 0, () => {
        // disable() may be rejected (busy) or fail to stop the kernel: the
        // tunnel can still be live, so DIRECT intent must never be recorded.
        const running: ManualDirectDisableOutcome =
          resolveManualDirectDisable(ProxyRuntimeState.RUNNING, false);
        expect(running.commitDirectIntent).assertFalse();
        expect(running.proxyRequired).assertTrue();
        expect(running.toast.length > 0).assertTrue();
        const error: ManualDirectDisableOutcome =
          resolveManualDirectDisable(ProxyRuntimeState.ERROR, false);
        expect(error.commitDirectIntent).assertFalse();
        expect(error.proxyRequired).assertTrue();
        const stopping: ManualDirectDisableOutcome =
          resolveManualDirectDisable(ProxyRuntimeState.STOPPING, false);
        expect(stopping.commitDirectIntent).assertFalse();
        const starting: ManualDirectDisableOutcome =
          resolveManualDirectDisable(ProxyRuntimeState.STARTING, false);
        expect(starting.commitDirectIntent).assertFalse();
      });

      it('treatsABusyRejectionAsNotAppliedEvenWhenIdle', 0, () => {
        // A concurrent enable owns the kernel: disable() was rejected, so an
        // IDLE-looking snapshot must not become a user DIRECT intent.
        const busy: ManualDirectDisableOutcome =
          resolveManualDirectDisable(ProxyRuntimeState.IDLE, true);
        expect(busy.commitDirectIntent).assertFalse();
        expect(busy.proxyRequired).assertTrue();
        expect(busy.toast.length > 0).assertTrue();
      });
    });

    // ----------------------------------------------------------------------
    // audit-1 P2-19: cache-fallback refreshes are NOT fresh updates.
    // ----------------------------------------------------------------------

    describe('subscriptionRefreshReporting', () => {
      it('classifiesCacheFallbackAsNotUpdated', 0, () => {
        expect(isSubscriptionCacheFallback(true,
          'fetch failed, using local cache (HTTP 500)')).assertTrue();
        expect(isSubscriptionCacheFallback(true, '')).assertFalse();
        expect(isSubscriptionCacheFallback(true, '   ')).assertFalse();
        expect(isSubscriptionCacheFallback(false, 'fetch failed')).assertFalse();
      });

      it('neverClaimsAnUpdateForACacheFallback', 0, () => {
        const cache: string = formatSubscriptionRefreshToast(true,
          'fetch failed, using local cache (HTTP 500)');
        expect(cache.indexOf('已保留本地缓存') >= 0).assertTrue();
        expect(cache.indexOf('订阅已更新') < 0).assertTrue();
        expect(cache.indexOf('HTTP 500') >= 0).assertTrue();
        expect(formatSubscriptionRefreshToast(true, '')).assertEqual('订阅已更新');
        const hard: string = formatSubscriptionRefreshToast(false, 'timeout');
        expect(hard.indexOf('订阅更新失败') >= 0).assertTrue();
        expect(hard.indexOf('timeout') >= 0).assertTrue();
        expect(formatSubscriptionRefreshToast(false, '').indexOf('未知错误') >= 0)
          .assertTrue();
      });

      it('excludesCacheFallbacksFromTheBatchFreshCount', 0, () => {
        const fallback: SubscriptionOpResult = {
          ok: true,
          error: 'fetch failed, using local cache (HTTP 500)'
        };
        const hardFail: SubscriptionOpResult = { ok: false, error: 'HTTP 500' };
        const fresh: SubscriptionOpResult = { ok: true };
        const summary: BatchRefreshSummary =
          summarizeBatchResults(['a', 'b', 'c'], [fallback, hardFail, fresh]);
        expect(summary.total).assertEqual(3);
        // ONLY the genuinely fresh provider counts as succeeded; the cache
        // fallback must never inflate a 已刷新全部 N 个订阅 message.
        expect(summary.succeeded).assertEqual(1);
        expect(summary.failed).assertEqual(2);
        expect(summary.failedNames.length).assertEqual(2);
        const allFallback: BatchRefreshSummary =
          summarizeBatchResults(['a', 'b'], [fallback, fallback]);
        expect(allFallback.succeeded).assertEqual(0);
        expect(allFallback.failed).assertEqual(2);
      });
    });

    // ----------------------------------------------------------------------
    // audit-1 P2-21: persist success must not masquerade as live success.
    // ----------------------------------------------------------------------

    describe('modeSwitchApplied', () => {
      it('reportsBusyRejectionsAndRestartFailuresAsUnapplied', 0, () => {
        // A changed mode is rejected outright while another op owns the kernel.
        expect(modeSwitchApplied(ProxyMode.STANDARD, ProxyMode.CHAINED, true, true,
          ProxyRuntimeState.RUNNING)).assertFalse();
        // A failed internal restart reverts the mode and leaves the runtime
        // ERROR (or STARTING while unwinding).
        expect(modeSwitchApplied(ProxyMode.STANDARD, ProxyMode.CHAINED, false, true,
          ProxyRuntimeState.ERROR)).assertFalse();
        expect(modeSwitchApplied(ProxyMode.STANDARD, ProxyMode.CHAINED, false, true,
          ProxyRuntimeState.STARTING)).assertFalse();
      });

      it('reportsGenuineModeChangesAsApplied', 0, () => {
        expect(modeSwitchApplied(ProxyMode.STANDARD, ProxyMode.CHAINED, false, true,
          ProxyRuntimeState.RUNNING)).assertTrue();
        // Idle mode changes persist without a restart.
        expect(modeSwitchApplied(ProxyMode.STANDARD, ProxyMode.CHAINED, false, false,
          ProxyRuntimeState.IDLE)).assertTrue();
        // Same-mode saves never depend on the busy flag: setMode() no-ops
        // BEFORE its busy check, and no live switch is required.
        expect(modeSwitchApplied(ProxyMode.CHAINED, ProxyMode.CHAINED, true, true,
          ProxyRuntimeState.RUNNING)).assertTrue();
      });

      it('toastsHonestlyWhenTheLiveSwitchDidNotComplete', 0, () => {
        expect(formatConfigSavedToast('链式配置', true, true))
          .assertEqual('链式配置已保存');
        const busy: string = formatConfigSavedToast('链式配置', false, true);
        expect(busy.indexOf('已保存') >= 0).assertTrue();
        expect(busy.indexOf('未完成') >= 0).assertTrue();
        const restart: string = formatConfigSavedToast('筛选配置', true, false);
        expect(restart.indexOf('已保存') >= 0).assertTrue();
        expect(restart.indexOf('未完成') >= 0).assertTrue();
        expect(formatSubscriptionActivatedToast(true)).assertEqual('已切换当前订阅');
        const activation: string = formatSubscriptionActivatedToast(false);
        expect(activation.indexOf('已切换当前订阅') >= 0).assertTrue();
        expect(activation.indexOf('未完成') >= 0).assertTrue();
      });
    });

    // ----------------------------------------------------------------------
    // audit-1 P2-22: 重试连接 must always attempt a real acquisition.
    // ----------------------------------------------------------------------

    describe('retryProxyGateFallback', () => {
      it('alwaysRetriesWhenArmedAndNotRunning', 0, () => {
        // automation KEEP (the default Wi-Fi action) leaves the dead runtime
        // untouched: the explicit retry must still call enable().
        expect(shouldFallbackEnableOnRetry(true, ProxyRuntimeState.ERROR)).assertTrue();
        expect(shouldFallbackEnableOnRetry(true, ProxyRuntimeState.IDLE)).assertTrue();
        expect(shouldFallbackEnableOnRetry(true, ProxyRuntimeState.STARTING)).assertTrue();
        expect(shouldFallbackEnableOnRetry(true, ProxyRuntimeState.STOPPING)).assertTrue();
      });

      it('neverFightsAHealthyOrIntentionalDirectRuntime', 0, () => {
        expect(shouldFallbackEnableOnRetry(true, ProxyRuntimeState.RUNNING)).assertFalse();
        expect(shouldFallbackEnableOnRetry(false, ProxyRuntimeState.ERROR)).assertFalse();
        expect(shouldFallbackEnableOnRetry(false, ProxyRuntimeState.IDLE)).assertFalse();
      });
    });

    // ----------------------------------------------------------------------
    // audit-1 P2-24: chained purity scores are keyed by PLAIN row names.
    // ----------------------------------------------------------------------

    describe('purityPlainNameMapping', () => {
      it('mapsChainedVerdictsBackToPlainRows', 0, () => {
        const plain: Map<string, string> = new Map<string, string>();
        plain.set('落地出口 | AirportA | JP-01', 'JP-01');
        plain.set('落地出口 | AirportB | US-02', 'US-02');
        const names: Array<string> = mapPurityNamesToPlain([
          '落地出口 | AirportA | JP-01',
          '落地出口 | AirportB | US-02'
        ], plain);
        expect(names.length).assertEqual(2);
        expect(names[0]).assertEqual('JP-01');
        expect(names[1]).assertEqual('US-02');
      });

      it('keepsUnresolvedNamesFailClosed', 0, () => {
        // An unmapped chain keeps its own key: the chip simply stays hidden
        // instead of lighting up an unrelated plain row.
        const empty: Map<string, string> = new Map<string, string>();
        const names: Array<string> =
          mapPurityNamesToPlain(['落地出口 | AirportA | OFFLINE'], empty);
        expect(names[0]).assertEqual('落地出口 | AirportA | OFFLINE');
        const guarded: Map<string, string> = new Map<string, string>();
        guarded.set('落地出口 | AirportA | JP-01', '');
        expect(mapPurityNamesToPlain(['落地出口 | AirportA | JP-01'], guarded)[0])
          .assertEqual('落地出口 | AirportA | JP-01');
      });
    });
  });
}
