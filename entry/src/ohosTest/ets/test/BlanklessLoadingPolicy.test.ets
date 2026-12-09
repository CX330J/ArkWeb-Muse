/**
 * BlanklessLoadingPolicy.test.ets — API 26 blankless privacy isolation suite.
 *
 * Pins the pure decisions that keep persisted first-screen snapshots from
 * ever crossing an account, incognito or proxy-gate boundary:
 *  - opaque bounded key: FNV-1a(profile) + sessionEpoch + https Muse
 *    origin+pathname + theme bit + FNV-1a(visualRevision); zero raw profile
 *    names, queries, fragments, tokens or fingerprint secrets;
 *  - route normalization: query/hash/userinfo/port/escapes/dot segments and
 *    every non-Muse or non-https origin are rejected with '' (fail closed);
 *  - eligibility: disabled → incognito → gate closed → ineligible key, in
 *    that order, with no SDK call before an allowed decision;
 *  - similarity gate: SUCCESS + finite similarity >= 0.35 only, so the
 *    lagging 0 on early loads never activates interpolation;
 *  - lifecycle: `get` before load records snapshots even on cold loads and
 *    EVERY successful get is followed by the paired post-load `set` —
 *    `set(key, true)` for a warm similar frame, `set(key, false)` for a
 *    low-similarity capture (Huawei's documented get+set contract). A failed
 *    get never calls the setter; stale generations (profile switch mid-load)
 *    and incognito/gate-closed loads never reach it either, and every
 *    transition runs the GLOBAL cache clear;
 *  - wrappers degrade silently on unsupported/unbound engines.
 *
 * Pure logic only: no device, no network, no ArkUI tree.
 *
 * Mirrored pair: entry/src/test/BlanklessLoadingPolicy.test.ets and
 * entry/src/ohosTest/ets/test/BlanklessLoadingPolicy.test.ets — keep both
 * in sync; only the import paths differ.
 */

import { describe, it, expect } from '@ohos/hypium';
import { webview } from '@kit.ArkWeb';
import {
  BlanklessActivator,
  BlanklessCacheClearer,
  BlanklessCommitResult,
  BlanklessEligibilityInput,
  BlanklessEligibilityResult,
  BlanklessInfoLike,
  BlanklessInfoProvider,
  BlanklessPrepareResult,
  BlanklessSessionController,
  BlanklessTransitionResult,
  BLANKLESS_CACHE_CAPACITY_MAX_MB,
  BLANKLESS_CACHE_CAPACITY_MB,
  BLANKLESS_ERR_CONTROLLER_NOT_INITED,
  BLANKLESS_ERR_INVALID_PARAM,
  BLANKLESS_ERR_KEY_NOT_MATCH,
  BLANKLESS_ERR_SIGNIFICANT_CHANGE,
  BLANKLESS_ERR_SUCCESS,
  BLANKLESS_ERR_UNKNOWN,
  BLANKLESS_KEY_PREFIX,
  BLANKLESS_MAX_KEY_LENGTH,
  BLANKLESS_MAX_ROUTE_LENGTH,
  BLANKLESS_MIN_SIMILARITY,
  BLANKLESS_REASON_ACTIVATED,
  BLANKLESS_REASON_ACTIVATION_REJECTED,
  BLANKLESS_REASON_ALLOWED,
  BLANKLESS_REASON_DISABLED,
  BLANKLESS_REASON_GATE_CLOSED,
  BLANKLESS_REASON_INCOGNITO,
  BLANKLESS_REASON_INELIGIBLE_KEY,
  BLANKLESS_REASON_NOT_PREPARED,
  BLANKLESS_REASON_SIMILARITY_GATED,
  BLANKLESS_REASON_STALE_GENERATION,
  BLANKLESS_SDK_MAX_KEY_LENGTH,
  buildBlanklessKey,
  clearAllBlanklessCacheSafe,
  configureBlanklessCacheCapacitySafe,
  emptyBlanklessInfo,
  enableBlanklessLoadingSafe,
  evaluateBlanklessEligibility,
  fnv1a32Hex,
  normalizeMuseRoute,
  queryBlanklessInfoSafe,
  resolveBlanklessCacheCapacity,
  shouldActivateBlanklessFromInfo,
  shouldDeferSpinnerForActivatedBlankless
} from '../../../main/ets/web/BlanklessLoadingPolicy';

const M1_PROFILE: string = 'acct-m1-7f3a9c';
const M2_PROFILE: string = 'acct-m2-2b8e11';
const ROUTE_CHAT: string = 'https://muse.ai/chat/abc';
const VISUAL_V1: string = 'fp-locale-en-us-v1';
const SESSION_EPOCH: number = 7;
const SECRET_TOKEN: string = 'SECRET_TOKEN_9f8e7d';
const PINNED_KEY: string = 'muse_bl_v1:86fac59f:7:https://muse.ai/chat/abc:l:10c865af';

function makeInput(profileId: string): BlanklessEligibilityInput {
  const input: BlanklessEligibilityInput = {
    enabledByFeatureFlag: true,
    isIncognito: false,
    proxyGateReady: true,
    profileId: profileId,
    sessionEpoch: SESSION_EPOCH,
    targetUrl: ROUTE_CHAT,
    isDark: false,
    visualRevision: VISUAL_V1
  };
  return input;
}

function makeInfo(errCode: number, similarity: number, loadingTime: number): BlanklessInfoLike {
  const info: BlanklessInfoLike = {
    errCode: errCode,
    similarity: similarity,
    loadingTime: loadingTime
  };
  return info;
}

function warmInfo(): BlanklessInfoLike {
  return makeInfo(BLANKLESS_ERR_SUCCESS, 0.92, 1900);
}

function coldInfo(): BlanklessInfoLike {
  return makeInfo(BLANKLESS_ERR_SUCCESS, 0, 0);
}

function longRoute(prefixPath: string, length: number): string {
  let path: string = prefixPath;
  while (path.length < length) {
    path = path + 'a';
  }
  return 'https://muse.ai' + path;
}

function neverClears(): void {
  // Intentionally empty: used where the clear side effect is irrelevant.
}

export default function blanklessLoadingPolicyTest() {
  describe('blanklessPolicyConstants', () => {
    it('pinsBoundedPrivacyBudgets', 0, () => {
      expect(BLANKLESS_CACHE_CAPACITY_MB).assertEqual(24);
      expect(BLANKLESS_CACHE_CAPACITY_MB <= 30).assertTrue();
      expect(BLANKLESS_CACHE_CAPACITY_MB < BLANKLESS_CACHE_CAPACITY_MAX_MB).assertTrue();
      expect(BLANKLESS_CACHE_CAPACITY_MAX_MB).assertEqual(100);
      expect(BLANKLESS_MIN_SIMILARITY).assertEqual(0.35);
      expect(BLANKLESS_MAX_KEY_LENGTH).assertEqual(256);
      expect(BLANKLESS_MAX_KEY_LENGTH < BLANKLESS_SDK_MAX_KEY_LENGTH).assertTrue();
      expect(BLANKLESS_SDK_MAX_KEY_LENGTH).assertEqual(2048);
      expect(BLANKLESS_KEY_PREFIX).assertEqual('muse_bl_v1:');
      expect(BLANKLESS_MAX_ROUTE_LENGTH).assertEqual(512);
      // Exact numeric mirror of webview.WebBlanklessErrorCode (WV:2344-2411).
      expect(BLANKLESS_ERR_SUCCESS).assertEqual(0);
      expect(BLANKLESS_ERR_UNKNOWN).assertEqual(-1);
      expect(BLANKLESS_ERR_INVALID_PARAM).assertEqual(-2);
      expect(BLANKLESS_ERR_CONTROLLER_NOT_INITED).assertEqual(-3);
      expect(BLANKLESS_ERR_KEY_NOT_MATCH).assertEqual(-4);
      expect(BLANKLESS_ERR_SIGNIFICANT_CHANGE).assertEqual(-5);
    });
  });

  describe('fnv1a32Hex', () => {
    it('matchesStandardFnv1aVectors', 0, () => {
      expect(fnv1a32Hex('')).assertEqual('811c9dc5');
      expect(fnv1a32Hex('a')).assertEqual('e40c292c');
      expect(fnv1a32Hex('foobar')).assertEqual('bf9cf968');
      expect(fnv1a32Hex(M1_PROFILE)).assertEqual('86fac59f');
      expect(fnv1a32Hex(M2_PROFILE)).assertEqual('65164108');
      expect(fnv1a32Hex(VISUAL_V1)).assertEqual('10c865af');
    });

    it('padsShortHashesToEightChars', 0, () => {
      // 0x022c1972 keeps its leading zero nibble in the key material.
      expect(fnv1a32Hex('pad-300')).assertEqual('022c1972');
    });

    it('isDeterministicAndEightLowerHexChars', 0, () => {
      const first: string = fnv1a32Hex('muse-blankless');
      const second: string = fnv1a32Hex('muse-blankless');
      expect(first).assertEqual(second);
      expect(first.length).assertEqual(8);
      expect(first).assertEqual(first.toLowerCase());
    });

    it('distinguishesNearbyInputs', 0, () => {
      expect(fnv1a32Hex('profile-a') === fnv1a32Hex('profile-b')).assertFalse();
      expect(fnv1a32Hex('route') === fnv1a32Hex('route/')).assertFalse();
    });
  });

  describe('normalizeMuseRoute', () => {
    it('keepsOriginAndPathOnly', 0, () => {
      expect(normalizeMuseRoute('https://muse.ai')).assertEqual('https://muse.ai/');
      expect(normalizeMuseRoute('https://muse.ai/')).assertEqual('https://muse.ai/');
      expect(normalizeMuseRoute('https://muse.ai/chat/abc')).assertEqual(ROUTE_CHAT);
      expect(normalizeMuseRoute('https://muse.ai/chat/abc?token=' + SECRET_TOKEN +
        '&email=user%40x#fragment')).assertEqual(ROUTE_CHAT);
      expect(normalizeMuseRoute('https://muse.ai/chat?token=' + SECRET_TOKEN))
        .assertEqual('https://muse.ai/chat');
      expect(normalizeMuseRoute('https://muse.ai#top')).assertEqual('https://muse.ai/');
      expect(normalizeMuseRoute('https://muse.ai?x=1')).assertEqual('https://muse.ai/');
    });

    it('compactsSlashesAndTrailingSlash', 0, () => {
      expect(normalizeMuseRoute('https://muse.ai/chat/')).assertEqual('https://muse.ai/chat');
      expect(normalizeMuseRoute('https://muse.ai//chat///abc//')).assertEqual(ROUTE_CHAT);
      expect(normalizeMuseRoute('https://muse.ai///')).assertEqual('https://muse.ai/');
    });

    it('lowercasesHostButPreservesPathCase', 0, () => {
      expect(normalizeMuseRoute('HTTPS://MUSE.AI/Chat')).assertEqual('https://muse.ai/Chat');
      expect(normalizeMuseRoute('https://AUTH.Muse.AI/Login'))
        .assertEqual('https://auth.muse.ai/Login');
      expect(normalizeMuseRoute('https://www.muse.ai/feed')).assertEqual('https://www.muse.ai/feed');
    });

    it('rejectsNonMuseAndNonHttpsOrigins', 0, () => {
      expect(normalizeMuseRoute('')).assertEqual('');
      expect(normalizeMuseRoute('   ')).assertEqual('');
      expect(normalizeMuseRoute('muse.ai/chat')).assertEqual('');
      expect(normalizeMuseRoute('/chat/abc')).assertEqual('');
      expect(normalizeMuseRoute('http://muse.ai/chat')).assertEqual('');
      expect(normalizeMuseRoute('ftp://muse.ai/chat')).assertEqual('');
      expect(normalizeMuseRoute('javascript:alert(1)')).assertEqual('');
      expect(normalizeMuseRoute('https://evil.com/chat')).assertEqual('');
      expect(normalizeMuseRoute('https://muse.ai.evil.com/chat')).assertEqual('');
      expect(normalizeMuseRoute('https://xmuse.ai/chat')).assertEqual('');
      expect(normalizeMuseRoute('https://evil-muse.ai/chat')).assertEqual('');
      expect(normalizeMuseRoute('https://muse.ai.')).assertEqual('');
      expect(normalizeMuseRoute('https://user@muse.ai/chat')).assertEqual('');
      expect(normalizeMuseRoute('https://muse.ai:443/chat')).assertEqual('');
      expect(normalizeMuseRoute('https://muse.ai.evil.com@evil.com/chat')).assertEqual('');
    });

    it('rejectsUnsafePathsAndDotSegments', 0, () => {
      expect(normalizeMuseRoute('https://muse.ai/%2e%2e/secret')).assertEqual('');
      expect(normalizeMuseRoute('https://muse.ai/chat%2Fhidden')).assertEqual('');
      expect(normalizeMuseRoute('https://muse.ai/a b')).assertEqual('');
      expect(normalizeMuseRoute('https://muse.ai/chat\\windows')).assertEqual('');
      expect(normalizeMuseRoute('https://muse.ai/chat@evil')).assertEqual('');
      expect(normalizeMuseRoute('https://muse.ai/chat:8080')).assertEqual('');
      expect(normalizeMuseRoute('https://muse.ai/../admin')).assertEqual('');
      expect(normalizeMuseRoute('https://muse.ai/./chat')).assertEqual('');
      expect(normalizeMuseRoute('https://muse.ai/chat/../admin')).assertEqual('');
      expect(normalizeMuseRoute('https://muse.ai/chat/..')).assertEqual('');
      const nonAsciiPath: string = 'https://muse.ai/' +
        String.fromCodePoint(0x4E2D, 0x6587);
      expect(normalizeMuseRoute(nonAsciiPath)).assertEqual('');
    });

    it('rejectsOverlongRoutes', 0, () => {
      const route: string = longRoute('/chat/', BLANKLESS_MAX_ROUTE_LENGTH + 40);
      expect(route.length > BLANKLESS_MAX_ROUTE_LENGTH).assertTrue();
      expect(normalizeMuseRoute(route)).assertEqual('');
    });

    it('isIdempotent', 0, () => {
      const normalized: string = normalizeMuseRoute('https://muse.ai//chat/abc/?q=' + SECRET_TOKEN);
      expect(normalized).assertEqual(ROUTE_CHAT);
      expect(normalizeMuseRoute(normalized)).assertEqual(normalized);
      expect(normalizeMuseRoute(normalizeMuseRoute('https://evil.com///'))).assertEqual('');
    });
  });

  describe('buildBlanklessKey', () => {
    it('pinsOpaqueBoundedFormat', 0, () => {
      const key: string = buildBlanklessKey(M1_PROFILE, SESSION_EPOCH, ROUTE_CHAT,
        false, VISUAL_V1);
      expect(key).assertEqual(PINNED_KEY);
      expect(key.startsWith(BLANKLESS_KEY_PREFIX)).assertTrue();
      expect(key.length <= BLANKLESS_MAX_KEY_LENGTH).assertTrue();
    });

    it('isDeterministic', 0, () => {
      const first: string = buildBlanklessKey(M1_PROFILE, SESSION_EPOCH, ROUTE_CHAT,
        true, VISUAL_V1);
      const second: string = buildBlanklessKey(M1_PROFILE, SESSION_EPOCH,
        'https://muse.ai/chat/abc/', true, VISUAL_V1);
      expect(first).assertEqual(second);
    });

    it('isolatesEveryDimension', 0, () => {
      const base: string = buildBlanklessKey(M1_PROFILE, SESSION_EPOCH, ROUTE_CHAT,
        false, VISUAL_V1);
      const otherProfile: string = buildBlanklessKey(M2_PROFILE, SESSION_EPOCH, ROUTE_CHAT,
        false, VISUAL_V1);
      const otherEpoch: string = buildBlanklessKey(M1_PROFILE, SESSION_EPOCH + 1, ROUTE_CHAT,
        false, VISUAL_V1);
      const otherRoute: string = buildBlanklessKey(M1_PROFILE, SESSION_EPOCH,
        'https://muse.ai/feed', false, VISUAL_V1);
      const otherTheme: string = buildBlanklessKey(M1_PROFILE, SESSION_EPOCH, ROUTE_CHAT,
        true, VISUAL_V1);
      const otherVisual: string = buildBlanklessKey(M1_PROFILE, SESSION_EPOCH, ROUTE_CHAT,
        false, 'fp-locale-zh-cn-v2');
      expect(base === otherProfile).assertFalse();
      expect(base === otherEpoch).assertFalse();
      expect(base === otherRoute).assertFalse();
      expect(base === otherTheme).assertFalse();
      expect(base === otherVisual).assertFalse();
    });

    it('leaksNoRawProfileRouteQueryOrSecret', 0, () => {
      const rawRoute: string = 'https://muse.ai/chat/abc?token=' + SECRET_TOKEN +
        '&email=user%40x#fragment';
      const key: string = buildBlanklessKey(M1_PROFILE, SESSION_EPOCH, rawRoute,
        false, VISUAL_V1);
      expect(key.length > 0).assertTrue();
      expect(key.indexOf(M1_PROFILE)).assertEqual(-1);
      expect(key.indexOf(SECRET_TOKEN)).assertEqual(-1);
      expect(key.indexOf('user%40x')).assertEqual(-1);
      expect(key.indexOf('?')).assertEqual(-1);
      expect(key.indexOf('#')).assertEqual(-1);
      expect(key.indexOf('fragment')).assertEqual(-1);
      // The hashed profile id is present, the raw one never is.
      expect(key.indexOf(fnv1a32Hex(M1_PROFILE))).assertLargerOrEqual(0);
      expect(key.indexOf(fnv1a32Hex(VISUAL_V1))).assertLargerOrEqual(0);
    });

    it('rejectsBlankProfiles', 0, () => {
      expect(buildBlanklessKey('', SESSION_EPOCH, ROUTE_CHAT, false, VISUAL_V1)).assertEqual('');
      expect(buildBlanklessKey('   ', SESSION_EPOCH, ROUTE_CHAT, false, VISUAL_V1)).assertEqual('');
      expect(buildBlanklessKey('\t\n', SESSION_EPOCH, ROUTE_CHAT, false, VISUAL_V1)).assertEqual('');
    });

    it('refusesFirstEverAndInvalidSessions', 0, () => {
      expect(buildBlanklessKey(M1_PROFILE, 0, ROUTE_CHAT, false, VISUAL_V1)).assertEqual('');
      expect(buildBlanklessKey(M1_PROFILE, -1, ROUTE_CHAT, false, VISUAL_V1)).assertEqual('');
      expect(buildBlanklessKey(M1_PROFILE, Number.NaN, ROUTE_CHAT, false, VISUAL_V1)).assertEqual('');
      expect(buildBlanklessKey(M1_PROFILE, Number.POSITIVE_INFINITY, ROUTE_CHAT,
        false, VISUAL_V1)).assertEqual('');
      expect(buildBlanklessKey(M1_PROFILE, 1.5, ROUTE_CHAT, false, VISUAL_V1)).assertEqual('');
      expect(buildBlanklessKey(M1_PROFILE, SESSION_EPOCH, ROUTE_CHAT,
        false, VISUAL_V1).length > 0).assertTrue();
    });

    it('rejectsNonMuseRoutes', 0, () => {
      expect(buildBlanklessKey(M1_PROFILE, SESSION_EPOCH, 'https://evil.com/chat',
        false, VISUAL_V1)).assertEqual('');
      expect(buildBlanklessKey(M1_PROFILE, SESSION_EPOCH, 'http://muse.ai/chat',
        false, VISUAL_V1)).assertEqual('');
      expect(buildBlanklessKey(M1_PROFILE, SESSION_EPOCH, '',
        false, VISUAL_V1)).assertEqual('');
    });

    it('hashesOverlongPathsIntoABoundedKey', 0, () => {
      const route: string = longRoute('/chat/', 300);
      expect(route.length <= BLANKLESS_MAX_ROUTE_LENGTH).assertTrue();
      const key: string = buildBlanklessKey(M1_PROFILE, SESSION_EPOCH, route, false, VISUAL_V1);
      expect(key.length > 0).assertTrue();
      expect(key.length <= BLANKLESS_MAX_KEY_LENGTH).assertTrue();
      expect(key.indexOf(':r' + fnv1a32Hex(route))).assertLargerOrEqual(0);
      expect(key.indexOf(route)).assertEqual(-1);
      // A compacted key stays unique per route.
      const otherKey: string = buildBlanklessKey(M1_PROFILE, SESSION_EPOCH,
        longRoute('/feed/', 300), false, VISUAL_V1);
      expect(key === otherKey).assertFalse();
    });

    it('neverExceedsTheSdkBoundForAnyAcceptedRoute', 0, () => {
      // 'https://muse.ai' is 15 chars, so this path fills the 512-char cap.
      const boundaryRoute: string = longRoute('/chat/', BLANKLESS_MAX_ROUTE_LENGTH - 15);
      expect(boundaryRoute.length).assertEqual(BLANKLESS_MAX_ROUTE_LENGTH);
      const key: string = buildBlanklessKey(M1_PROFILE, 9007199254740991, boundaryRoute,
        true, VISUAL_V1);
      expect(key.length > 0).assertTrue();
      expect(key.length <= BLANKLESS_MAX_KEY_LENGTH).assertTrue();
      expect(key.length < BLANKLESS_SDK_MAX_KEY_LENGTH).assertTrue();
    });
  });

  describe('evaluateBlanklessEligibility', () => {
    it('allowsOnlyTheFullyEligibleCombination', 0, () => {
      const result: BlanklessEligibilityResult = evaluateBlanklessEligibility(makeInput(M1_PROFILE));
      expect(result.allowed).assertTrue();
      expect(result.reason).assertEqual(BLANKLESS_REASON_ALLOWED);
      expect(result.key).assertEqual(buildBlanklessKey(M1_PROFILE, SESSION_EPOCH,
        ROUTE_CHAT, false, VISUAL_V1));
    });

    it('refusesWhenFeatureFlagIsOff', 0, () => {
      const input: BlanklessEligibilityInput = makeInput(M1_PROFILE);
      input.enabledByFeatureFlag = false;
      const result: BlanklessEligibilityResult = evaluateBlanklessEligibility(input);
      expect(result.allowed).assertFalse();
      expect(result.reason).assertEqual(BLANKLESS_REASON_DISABLED);
      expect(result.key).assertEqual('');
    });

    it('neverAllowsIncognitoEvenWithEverythingElseReady', 0, () => {
      const input: BlanklessEligibilityInput = makeInput(M1_PROFILE);
      input.isIncognito = true;
      input.proxyGateReady = false;
      const result: BlanklessEligibilityResult = evaluateBlanklessEligibility(input);
      expect(result.allowed).assertFalse();
      expect(result.reason).assertEqual(BLANKLESS_REASON_INCOGNITO);
      expect(result.key).assertEqual('');
    });

    it('refusesBeforeTheProxyGateIsReady', 0, () => {
      const input: BlanklessEligibilityInput = makeInput(M1_PROFILE);
      input.proxyGateReady = false;
      const result: BlanklessEligibilityResult = evaluateBlanklessEligibility(input);
      expect(result.allowed).assertFalse();
      expect(result.reason).assertEqual(BLANKLESS_REASON_GATE_CLOSED);
      expect(result.key).assertEqual('');
    });

    it('refusesFirstEverSessions', 0, () => {
      const input: BlanklessEligibilityInput = makeInput(M1_PROFILE);
      input.sessionEpoch = 0;
      const result: BlanklessEligibilityResult = evaluateBlanklessEligibility(input);
      expect(result.allowed).assertFalse();
      expect(result.reason).assertEqual(BLANKLESS_REASON_INELIGIBLE_KEY);
      expect(result.key).assertEqual('');
    });

    it('refusesForeignOriginsAndBlankProfiles', 0, () => {
      const foreign: BlanklessEligibilityInput = makeInput(M1_PROFILE);
      foreign.targetUrl = 'https://evil.com/chat';
      const foreignResult: BlanklessEligibilityResult = evaluateBlanklessEligibility(foreign);
      expect(foreignResult.allowed).assertFalse();
      expect(foreignResult.reason).assertEqual(BLANKLESS_REASON_INELIGIBLE_KEY);

      const blank: BlanklessEligibilityInput = makeInput('   ');
      const blankResult: BlanklessEligibilityResult = evaluateBlanklessEligibility(blank);
      expect(blankResult.allowed).assertFalse();
      expect(blankResult.reason).assertEqual(BLANKLESS_REASON_INELIGIBLE_KEY);
    });

    it('separatesM1AndM2ForTheIdenticalUrl', 0, () => {
      const m1: BlanklessEligibilityResult = evaluateBlanklessEligibility(makeInput(M1_PROFILE));
      const m2: BlanklessEligibilityResult = evaluateBlanklessEligibility(makeInput(M2_PROFILE));
      expect(m1.allowed).assertTrue();
      expect(m2.allowed).assertTrue();
      expect(m1.key === m2.key).assertFalse();
      expect(m1.key.indexOf(fnv1a32Hex(M1_PROFILE))).assertLargerOrEqual(0);
      expect(m2.key.indexOf(fnv1a32Hex(M2_PROFILE))).assertLargerOrEqual(0);
    });
  });

  describe('shouldActivateBlanklessFromInfo', () => {
    it('acceptsSuccessAtOrAboveTheThreshold', 0, () => {
      expect(shouldActivateBlanklessFromInfo(
        makeInfo(BLANKLESS_ERR_SUCCESS, 1, 1200))).assertTrue();
      expect(shouldActivateBlanklessFromInfo(
        makeInfo(BLANKLESS_ERR_SUCCESS, BLANKLESS_MIN_SIMILARITY, 900))).assertTrue();
      expect(shouldActivateBlanklessFromInfo(
        makeInfo(BLANKLESS_ERR_SUCCESS, 0.3500001, 900))).assertTrue();
    });

    it('rejectsLowHistoricSimilarityIncludingColdLoads', 0, () => {
      expect(shouldActivateBlanklessFromInfo(coldInfo())).assertFalse();
      expect(shouldActivateBlanklessFromInfo(
        makeInfo(BLANKLESS_ERR_SUCCESS, 0.3499, 900))).assertFalse();
      expect(shouldActivateBlanklessFromInfo(
        makeInfo(BLANKLESS_ERR_SUCCESS, -0.1, 900))).assertFalse();
    });

    it('rejectsNonFiniteSimilarity', 0, () => {
      expect(shouldActivateBlanklessFromInfo(
        makeInfo(BLANKLESS_ERR_SUCCESS, Number.NaN, 900))).assertFalse();
      expect(shouldActivateBlanklessFromInfo(
        makeInfo(BLANKLESS_ERR_SUCCESS, Number.POSITIVE_INFINITY, 900))).assertFalse();
      expect(shouldActivateBlanklessFromInfo(
        makeInfo(BLANKLESS_ERR_SUCCESS, Number.NEGATIVE_INFINITY, 900))).assertFalse();
    });

    it('rejectsEveryEngineErrorEvenWithPerfectSimilarity', 0, () => {
      expect(shouldActivateBlanklessFromInfo(makeInfo(
        BLANKLESS_ERR_UNKNOWN, 1, 900))).assertFalse();
      expect(shouldActivateBlanklessFromInfo(makeInfo(
        BLANKLESS_ERR_INVALID_PARAM, 1, 900))).assertFalse();
      expect(shouldActivateBlanklessFromInfo(makeInfo(
        BLANKLESS_ERR_CONTROLLER_NOT_INITED, 1, 900))).assertFalse();
      expect(shouldActivateBlanklessFromInfo(makeInfo(
        BLANKLESS_ERR_KEY_NOT_MATCH, 1, 900))).assertFalse();
      expect(shouldActivateBlanklessFromInfo(makeInfo(
        BLANKLESS_ERR_SIGNIFICANT_CHANGE, 1, 900))).assertFalse();
    });

    it('ignoresLoadingTime', 0, () => {
      expect(shouldActivateBlanklessFromInfo(
        makeInfo(BLANKLESS_ERR_SUCCESS, 0.9, 0))).assertTrue();
      expect(shouldActivateBlanklessFromInfo(
        makeInfo(BLANKLESS_ERR_SUCCESS, 0.9, -1))).assertTrue();
    });
  });

  describe('blanklessSessionController', () => {
    it('coldLoadRecordsSnapshotButNeverActivates', 0, () => {
      const session: BlanklessSessionController = new BlanklessSessionController();
      let infoCalls: number = 0;
      const provider: BlanklessInfoProvider = (key: string): BlanklessInfoLike => {
        infoCalls++;
        return coldInfo();
      };
      const prepared: BlanklessPrepareResult =
        session.prepareBeforeLoad(makeInput(M1_PROFILE), provider);
      expect(prepared.prepared).assertTrue();
      expect(prepared.reason).assertEqual(BLANKLESS_REASON_ALLOWED);
      expect(prepared.activateOnCommit).assertFalse();
      expect(prepared.info.similarity).assertEqual(0);
      expect(infoCalls).assertEqual(1);
      expect(prepared.key).assertEqual(buildBlanklessKey(M1_PROFILE, SESSION_EPOCH,
        ROUTE_CHAT, false, VISUAL_V1));

      let activations: number = 0;
      let lastIsStart: boolean = true;
      const activator: BlanklessActivator = (key: string, isStart: boolean): number => {
        activations++;
        lastIsStart = isStart;
        return BLANKLESS_ERR_SUCCESS;
      };
      const committed: BlanklessCommitResult =
        session.commitAfterLoad(prepared.generation, activator);
      expect(committed.committed).assertTrue();
      expect(committed.activated).assertFalse();
      expect(committed.reason).assertEqual(BLANKLESS_REASON_SIMILARITY_GATED);
      // Huawei's paired contract: a cold-load get is completed by set(key,
      // false) so snapshot detection/capture persists for future loads.
      expect(activations).assertEqual(1);
      expect(lastIsStart).assertFalse();
      expect(committed.errorCode).assertEqual(BLANKLESS_ERR_SUCCESS);
      expect(session.getPendingKey()).assertEqual('');
      expect(session.getActiveKey()).assertEqual('');
    });

    it('warmSimilarFrameActivatesAfterLoadExactlyOnce', 0, () => {
      const session: BlanklessSessionController = new BlanklessSessionController();
      const provider: BlanklessInfoProvider = (key: string): BlanklessInfoLike => {
        return warmInfo();
      };
      const prepared: BlanklessPrepareResult =
        session.prepareBeforeLoad(makeInput(M1_PROFILE), provider);
      expect(prepared.prepared).assertTrue();
      expect(prepared.activateOnCommit).assertTrue();

      let activations: number = 0;
      let activatedKey: string = '';
      let lastIsStart: boolean = false;
      const activator: BlanklessActivator = (key: string, isStart: boolean): number => {
        activations++;
        activatedKey = key;
        lastIsStart = isStart;
        return BLANKLESS_ERR_SUCCESS;
      };
      const committed: BlanklessCommitResult =
        session.commitAfterLoad(prepared.generation, activator);
      // A warm similar frame activates with isStart === true.
      expect(lastIsStart).assertTrue();
      expect(committed.committed).assertTrue();
      expect(committed.activated).assertTrue();
      expect(committed.errorCode).assertEqual(BLANKLESS_ERR_SUCCESS);
      expect(committed.reason).assertEqual(BLANKLESS_REASON_ACTIVATED);
      expect(committed.key).assertEqual(prepared.key);
      expect(activatedKey).assertEqual(prepared.key);
      expect(activations).assertEqual(1);
      expect(session.getActiveKey()).assertEqual(prepared.key);
      expect(session.getActiveGeneration()).assertEqual(prepared.generation);

      const second: BlanklessCommitResult =
        session.commitAfterLoad(prepared.generation, activator);
      expect(second.committed).assertFalse();
      expect(second.reason).assertEqual(BLANKLESS_REASON_NOT_PREPARED);
      expect(activations).assertEqual(1);
    });

    it('cancelsAnInFlightM1LoadWhenM2PreparationSupersedesIt', 0, () => {
      const session: BlanklessSessionController = new BlanklessSessionController();
      const provider: BlanklessInfoProvider = (key: string): BlanklessInfoLike => {
        return warmInfo();
      };
      const m1: BlanklessPrepareResult =
        session.prepareBeforeLoad(makeInput(M1_PROFILE), provider);
      const m2: BlanklessPrepareResult =
        session.prepareBeforeLoad(makeInput(M2_PROFILE), provider);

      let activations: number = 0;
      const activator: BlanklessActivator = (key: string, isStart: boolean): number => {
        activations++;
        return BLANKLESS_ERR_SUCCESS;
      };
      const staleM1: BlanklessCommitResult = session.commitAfterLoad(m1.generation, activator);
      expect(staleM1.committed).assertFalse();
      expect(staleM1.activated).assertFalse();
      expect(staleM1.reason).assertEqual(BLANKLESS_REASON_STALE_GENERATION);
      expect(activations).assertEqual(0);

      const freshM2: BlanklessCommitResult = session.commitAfterLoad(m2.generation, activator);
      expect(freshM2.committed).assertTrue();
      expect(freshM2.activated).assertTrue();
      expect(activations).assertEqual(1);
      expect(freshM2.key.indexOf(fnv1a32Hex(M2_PROFILE))).assertLargerOrEqual(0);
      expect(freshM2.key.indexOf(fnv1a32Hex(M1_PROFILE))).assertEqual(-1);
      expect(freshM2.key === m1.key).assertFalse();
    });

    it('accountSwitchGloballyClearsAndNeverActivatesOldPixels', 0, () => {
      const session: BlanklessSessionController = new BlanklessSessionController();
      const queriedKeys: Array<string> = [];
      const provider: BlanklessInfoProvider = (key: string): BlanklessInfoLike => {
        queriedKeys.push(key);
        return warmInfo();
      };
      let activations: number = 0;
      let activatedKey: string = '';
      const activator: BlanklessActivator = (key: string, isStart: boolean): number => {
        activations++;
        activatedKey = key;
        return BLANKLESS_ERR_SUCCESS;
      };

      const m1: BlanklessPrepareResult =
        session.prepareBeforeLoad(makeInput(M1_PROFILE), provider);
      let clears: number = 0;
      const clearer: BlanklessCacheClearer = (): void => {
        clears++;
      };
      const transition: BlanklessTransitionResult =
        session.invalidateOnTransition('account_switch', clearer);
      expect(transition.cleared).assertTrue();
      expect(transition.reason).assertEqual('account_switch');
      expect(clears).assertEqual(1);
      expect(transition.generation > m1.generation).assertTrue();
      expect(session.getGeneration()).assertEqual(transition.generation);
      expect(session.getPendingKey()).assertEqual('');
      expect(session.getActiveKey()).assertEqual('');

      const stale: BlanklessCommitResult = session.commitAfterLoad(m1.generation, activator);
      expect(stale.committed).assertFalse();
      expect(stale.reason).assertEqual(BLANKLESS_REASON_STALE_GENERATION);
      expect(activations).assertEqual(0);

      const m2: BlanklessPrepareResult =
        session.prepareBeforeLoad(makeInput(M2_PROFILE), provider);
      const m2Commit: BlanklessCommitResult = session.commitAfterLoad(m2.generation, activator);
      expect(m2Commit.activated).assertTrue();
      expect(activations).assertEqual(1);
      expect(activatedKey).assertEqual(m2.key);
      expect(activatedKey === m1.key).assertFalse();
      expect(m2.key.indexOf(fnv1a32Hex(M1_PROFILE))).assertEqual(-1);
      // M1's key was queried before the switch; M2's after — never mixed.
      expect(queriedKeys.length).assertEqual(2);
      expect(queriedKeys[0]).assertEqual(m1.key);
      expect(queriedKeys[1]).assertEqual(m2.key);
    });

    it('incognitoAndGateClosedNeverQueryTheEngine', 0, () => {
      const session: BlanklessSessionController = new BlanklessSessionController();
      let infoCalls: number = 0;
      const provider: BlanklessInfoProvider = (key: string): BlanklessInfoLike => {
        infoCalls++;
        return warmInfo();
      };
      let activations: number = 0;
      const activator: BlanklessActivator = (key: string, isStart: boolean): number => {
        activations++;
        return BLANKLESS_ERR_SUCCESS;
      };

      const incognitoInput: BlanklessEligibilityInput = makeInput(M1_PROFILE);
      incognitoInput.isIncognito = true;
      const incognito: BlanklessPrepareResult =
        session.prepareBeforeLoad(incognitoInput, provider);
      expect(incognito.prepared).assertFalse();
      expect(incognito.reason).assertEqual(BLANKLESS_REASON_INCOGNITO);
      const incognitoCommit: BlanklessCommitResult =
        session.commitAfterLoad(incognito.generation, activator);
      expect(incognitoCommit.committed).assertFalse();
      expect(incognitoCommit.reason).assertEqual(BLANKLESS_REASON_NOT_PREPARED);

      const gatedInput: BlanklessEligibilityInput = makeInput(M1_PROFILE);
      gatedInput.proxyGateReady = false;
      const gated: BlanklessPrepareResult = session.prepareBeforeLoad(gatedInput, provider);
      expect(gated.prepared).assertFalse();
      expect(gated.reason).assertEqual(BLANKLESS_REASON_GATE_CLOSED);

      const firstEverInput: BlanklessEligibilityInput = makeInput(M1_PROFILE);
      firstEverInput.sessionEpoch = 0;
      const firstEver: BlanklessPrepareResult =
        session.prepareBeforeLoad(firstEverInput, provider);
      expect(firstEver.prepared).assertFalse();
      expect(firstEver.reason).assertEqual(BLANKLESS_REASON_INELIGIBLE_KEY);

      expect(infoCalls).assertEqual(0);
      expect(activations).assertEqual(0);
    });

    it('providerFailureDegradesToSnapshotRecordedButNoActivation', 0, () => {
      const session: BlanklessSessionController = new BlanklessSessionController();
      const provider: BlanklessInfoProvider = (key: string): BlanklessInfoLike => {
        throw new Error('controller not bound');
      };
      const prepared: BlanklessPrepareResult =
        session.prepareBeforeLoad(makeInput(M1_PROFILE), provider);
      expect(prepared.prepared).assertTrue();
      expect(prepared.activateOnCommit).assertFalse();
      expect(prepared.info.errCode !== BLANKLESS_ERR_SUCCESS).assertTrue();
      expect(prepared.info.similarity).assertEqual(0);

      let activations: number = 0;
      const activator: BlanklessActivator = (key: string, isStart: boolean): number => {
        activations++;
        return BLANKLESS_ERR_SUCCESS;
      };
      const committed: BlanklessCommitResult =
        session.commitAfterLoad(prepared.generation, activator);
      expect(committed.committed).assertTrue();
      expect(committed.activated).assertFalse();
      // A failed get is NOT part of Huawei's get+set pair: no setter call.
      expect(activations).assertEqual(0);
      expect(committed.errorCode).assertEqual(BLANKLESS_ERR_UNKNOWN);
      expect(committed.reason).assertEqual(BLANKLESS_REASON_SIMILARITY_GATED);
    });

    it('engineErrorOnGetNeverIssuesThePairedSetter', 0, () => {
      const session: BlanklessSessionController = new BlanklessSessionController();
      // Similarity is warm but the ENGINE reported an error: the get did not
      // succeed, so no snapshot-detection state exists to complete.
      const provider: BlanklessInfoProvider = (key: string): BlanklessInfoLike => {
        return makeInfo(BLANKLESS_ERR_SIGNIFICANT_CHANGE, 0.9, 1200);
      };
      const prepared: BlanklessPrepareResult =
        session.prepareBeforeLoad(makeInput(M1_PROFILE), provider);
      expect(prepared.prepared).assertTrue();
      expect(prepared.activateOnCommit).assertFalse();

      let activations: number = 0;
      const activator: BlanklessActivator = (key: string, isStart: boolean): number => {
        activations++;
        return BLANKLESS_ERR_SUCCESS;
      };
      const committed: BlanklessCommitResult =
        session.commitAfterLoad(prepared.generation, activator);
      expect(committed.committed).assertTrue();
      expect(committed.activated).assertFalse();
      expect(activations).assertEqual(0);
      expect(committed.errorCode).assertEqual(BLANKLESS_ERR_UNKNOWN);
      expect(committed.reason).assertEqual(BLANKLESS_REASON_SIMILARITY_GATED);
    });

    it('pairedFalseSetterErrorCodeIsRecordedOnTheCommit', 0, () => {
      const session: BlanklessSessionController = new BlanklessSessionController();
      const provider: BlanklessInfoProvider = (key: string): BlanklessInfoLike => {
        return coldInfo();
      };
      const prepared: BlanklessPrepareResult =
        session.prepareBeforeLoad(makeInput(M1_PROFILE), provider);
      let pairedCalls: number = 0;
      let pairedIsStart: boolean = true;
      const activator: BlanklessActivator = (key: string, isStart: boolean): number => {
        pairedCalls++;
        pairedIsStart = isStart;
        return BLANKLESS_ERR_SIGNIFICANT_CHANGE;
      };
      const committed: BlanklessCommitResult =
        session.commitAfterLoad(prepared.generation, activator);
      expect(pairedCalls).assertEqual(1);
      expect(pairedIsStart).assertFalse();
      expect(committed.committed).assertTrue();
      expect(committed.activated).assertFalse();
      // The paired setter's own error code is surfaced (numeric only).
      expect(committed.errorCode).assertEqual(BLANKLESS_ERR_SIGNIFICANT_CHANGE);
      expect(committed.reason).assertEqual(BLANKLESS_REASON_SIMILARITY_GATED);
      expect(session.getActiveKey()).assertEqual('');
      expect(session.getActiveGeneration()).assertEqual(0);
    });

    it('activatorThrowAndEngineRejectionNeverMarkActivation', 0, () => {
      const session: BlanklessSessionController = new BlanklessSessionController();
      const provider: BlanklessInfoProvider = (key: string): BlanklessInfoLike => {
        return warmInfo();
      };
      const throwing: BlanklessActivator = (key: string, isStart: boolean): number => {
        throw new Error('unsupported');
      };
      const throwingPrepare: BlanklessPrepareResult =
        session.prepareBeforeLoad(makeInput(M1_PROFILE), provider);
      const throwingCommit: BlanklessCommitResult =
        session.commitAfterLoad(throwingPrepare.generation, throwing);
      expect(throwingCommit.committed).assertTrue();
      expect(throwingCommit.activated).assertFalse();
      expect(throwingCommit.errorCode).assertEqual(BLANKLESS_ERR_UNKNOWN);
      expect(throwingCommit.reason).assertEqual(BLANKLESS_REASON_ACTIVATION_REJECTED);
      expect(session.getActiveKey()).assertEqual('');

      const rejecting: BlanklessActivator = (key: string, isStart: boolean): number => {
        return BLANKLESS_ERR_KEY_NOT_MATCH;
      };
      const rejectingPrepare: BlanklessPrepareResult =
        session.prepareBeforeLoad(makeInput(M1_PROFILE), provider);
      const rejectingCommit: BlanklessCommitResult =
        session.commitAfterLoad(rejectingPrepare.generation, rejecting);
      expect(rejectingCommit.committed).assertTrue();
      expect(rejectingCommit.activated).assertFalse();
      expect(rejectingCommit.errorCode)
        .assertEqual(BLANKLESS_ERR_KEY_NOT_MATCH);
      expect(session.getActiveKey()).assertEqual('');
      expect(session.getActiveGeneration()).assertEqual(0);
    });

    it('generationIsMonotonicAcrossRejectedPreparesAndTransitions', 0, () => {
      const session: BlanklessSessionController = new BlanklessSessionController();
      let infoCalls: number = 0;
      const provider: BlanklessInfoProvider = (key: string): BlanklessInfoLike => {
        infoCalls++;
        return warmInfo();
      };
      const input: BlanklessEligibilityInput = makeInput(M1_PROFILE);
      input.sessionEpoch = 0;
      const first: BlanklessPrepareResult = session.prepareBeforeLoad(input, provider);
      const second: BlanklessPrepareResult = session.prepareBeforeLoad(input, provider);
      expect(first.generation).assertEqual(1);
      expect(second.generation).assertEqual(2);
      expect(first.prepared).assertFalse();
      expect(second.prepared).assertFalse();
      const transition: BlanklessTransitionResult =
        session.invalidateOnTransition('session_wipe', neverClears);
      expect(transition.generation).assertEqual(3);
      expect(session.getGeneration()).assertEqual(3);
      expect(infoCalls).assertEqual(0);

      const valid: BlanklessPrepareResult =
        session.prepareBeforeLoad(makeInput(M1_PROFILE), provider);
      expect(valid.generation).assertEqual(4);
      expect(valid.prepared).assertTrue();
      expect(infoCalls).assertEqual(1);
    });

    it('transitionClearFailureStillInvalidatesEverything', 0, () => {
      const session: BlanklessSessionController = new BlanklessSessionController();
      const provider: BlanklessInfoProvider = (key: string): BlanklessInfoLike => {
        return warmInfo();
      };
      const prepared: BlanklessPrepareResult =
        session.prepareBeforeLoad(makeInput(M1_PROFILE), provider);
      let clearAttempts: number = 0;
      const failingClearer: BlanklessCacheClearer = (): void => {
        clearAttempts++;
        throw new Error('engine unavailable');
      };
      const transition: BlanklessTransitionResult =
        session.invalidateOnTransition('incognito_entry', failingClearer);
      expect(clearAttempts).assertEqual(1);
      expect(transition.cleared).assertFalse();
      expect(transition.generation > prepared.generation).assertTrue();
      expect(session.getPendingKey()).assertEqual('');

      let activations: number = 0;
      const activator: BlanklessActivator = (key: string, isStart: boolean): number => {
        activations++;
        return BLANKLESS_ERR_SUCCESS;
      };
      const stale: BlanklessCommitResult = session.commitAfterLoad(prepared.generation, activator);
      expect(stale.committed).assertFalse();
      expect(activations).assertEqual(0);
    });

    it('freshSessionRejectsCommitWithoutPrepare', 0, () => {
      const session: BlanklessSessionController = new BlanklessSessionController();
      let activations: number = 0;
      const activator: BlanklessActivator = (key: string, isStart: boolean): number => {
        activations++;
        return BLANKLESS_ERR_SUCCESS;
      };
      const committed: BlanklessCommitResult = session.commitAfterLoad(0, activator);
      expect(committed.committed).assertFalse();
      expect(committed.reason).assertEqual(BLANKLESS_REASON_NOT_PREPARED);
      expect(activations).assertEqual(0);
    });
  });

  describe('blanklessSafeWrappers', () => {
    it('resolvesCapacityWithinSdkBounds', 0, () => {
      expect(resolveBlanklessCacheCapacity(BLANKLESS_CACHE_CAPACITY_MB)).assertEqual(24);
      expect(resolveBlanklessCacheCapacity(0)).assertEqual(0);
      expect(resolveBlanklessCacheCapacity(-5)).assertEqual(0);
      expect(resolveBlanklessCacheCapacity(-0.4)).assertEqual(0);
      expect(resolveBlanklessCacheCapacity(150)).assertEqual(100);
      expect(resolveBlanklessCacheCapacity(99.4)).assertEqual(99);
      expect(resolveBlanklessCacheCapacity(7.6)).assertEqual(8);
      expect(resolveBlanklessCacheCapacity(Number.NaN)).assertEqual(-1);
      expect(resolveBlanklessCacheCapacity(Number.POSITIVE_INFINITY)).assertEqual(-1);
    });

    it('capacityWrapperRefusesNonFiniteInputWithoutThrowing', 0, () => {
      let threw: boolean = false;
      let result: number = 0;
      try {
        result = configureBlanklessCacheCapacitySafe(Number.NaN);
      } catch (err) {
        threw = true;
      }
      expect(threw).assertFalse();
      expect(result).assertEqual(-1);
    });

    it('capacityWrapperDegradesSilentlyOnThisEngine', 0, () => {
      let threw: boolean = false;
      let result: number = 0;
      try {
        result = configureBlanklessCacheCapacitySafe();
      } catch (err) {
        threw = true;
      }
      expect(threw).assertFalse();
      expect(typeof result === 'number').assertTrue();
    });

    it('queryWrapperReturnsFailClosedFallbacks', 0, () => {
      const nullInfo: BlanklessInfoLike = queryBlanklessInfoSafe(null, 'muse_bl_v1:test');
      expect(nullInfo.errCode).assertEqual(BLANKLESS_ERR_UNKNOWN);
      expect(nullInfo.similarity).assertEqual(0);
      expect(nullInfo.loadingTime).assertEqual(0);

      const emptyKeyInfo: BlanklessInfoLike = queryBlanklessInfoSafe(null, '');
      expect(emptyKeyInfo.errCode).assertEqual(BLANKLESS_ERR_UNKNOWN);

      const neutral: BlanklessInfoLike = emptyBlanklessInfo();
      expect(neutral.errCode !== BLANKLESS_ERR_SUCCESS).assertTrue();
    });

    it('queryWrapperNeverThrowsOnAnUnboundController', 0, () => {
      let threw: boolean = false;
      let info: BlanklessInfoLike = emptyBlanklessInfo();
      try {
        const controller: webview.WebviewController = new webview.WebviewController();
        info = queryBlanklessInfoSafe(controller, 'muse_bl_v1:unbound');
      } catch (err) {
        threw = true;
      }
      expect(threw).assertFalse();
      // Fail-closed contract: even if a stub/unbound engine claims SUCCESS,
      // the similarity gate must refuse to activate a transition frame.
      expect(shouldActivateBlanklessFromInfo(info)).assertFalse();
    });

    it('enableWrapperMirrorsSdkValidation', 0, () => {
      expect(enableBlanklessLoadingSafe(null, 'muse_bl_v1:test', true))
        .assertEqual(BLANKLESS_ERR_CONTROLLER_NOT_INITED);
      expect(enableBlanklessLoadingSafe(null, '', true))
        .assertEqual(BLANKLESS_ERR_CONTROLLER_NOT_INITED);
      let threw: boolean = false;
      try {
        const controller: webview.WebviewController = new webview.WebviewController();
        enableBlanklessLoadingSafe(controller, 'muse_bl_v1:unbound', true);
      } catch (err) {
        threw = true;
      }
      expect(threw).assertFalse();
    });

    it('clearAllWrapperNeverThrowsAndReportsBoolean', 0, () => {
      let threw: boolean = false;
      let cleared: boolean = true;
      try {
        cleared = clearAllBlanklessCacheSafe();
      } catch (err) {
        threw = true;
      }
      expect(threw).assertFalse();
      expect(typeof cleared === 'boolean').assertTrue();
    });
  });

  describe('spinnerDeferral', () => {
    it('defersSpinnerOnlyForActivatedNonIncognitoGatedBlankless', 0, () => {
      expect(shouldDeferSpinnerForActivatedBlankless(true, false, true)).assertTrue();
      expect(shouldDeferSpinnerForActivatedBlankless(false, false, true)).assertFalse();
      expect(shouldDeferSpinnerForActivatedBlankless(true, true, true)).assertFalse();
      expect(shouldDeferSpinnerForActivatedBlankless(true, false, false)).assertFalse();
    });

    it('neverDefersSpinnerWhenEveryInputIsClosed', 0, () => {
      expect(shouldDeferSpinnerForActivatedBlankless(false, true, false)).assertFalse();
      expect(shouldDeferSpinnerForActivatedBlankless(false, false, false)).assertFalse();
    });
  });
}
