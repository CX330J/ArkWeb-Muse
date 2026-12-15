/**
 * NotificationPhaseATest.test.ets — Hypium coverage for the Phase A
 * notification models and the hardened `window.Notification` bridge.
 *
 * Pure helpers only: NotificationModels imports AppConfig (no @kit), and
 * WebEnhancementScripts only exposes strings + ScriptItem literals, so the
 * suite runs without NotificationKit / ArkWeb stubs.
 */
import { describe, it, expect } from '@ohos/hypium';
import {
  APP_FOREGROUND_KEY,
  FormattedNotificationContent,
  MAX_TRACKED_EVENT_IDS,
  NOTIFICATION_ROUTE_KEY,
  NOTIFICATION_THROTTLE_MAX_KEYS,
  NOTIFY_PAYLOAD_SENTINEL,
  NotificationPayload,
  NotificationRoute,
  NotificationThrottle,
  NotificationDeliveryQueue,
  NotificationHostScope,
  NotificationKind,
  NotificationSource,
  PendingNotificationResolution,
  SESSION_COOLDOWN_MS,
  TAG_COOLDOWN_MS,
  TITLE_STARTUP_GRACE_MS,
  formatNotificationDisplay,
  isCurrentNotificationHost,
  isBrandOnlyEmptyTitle,
  notificationGroupName,
  notificationIdForPayload,
  notificationIdForSession,
  parseBridgePayload,
  parseNotificationRoute,
  resolveNotificationThrottleTag,
  resolvePendingNotificationUrl,
  sanitizeNotificationDisplayText,
  sanitizeNotificationTargetUrl,
  sanitizeNotificationUrl,
  serializeNotificationRoute,
  titleUnreadMarker
} from '../../../main/ets/core/notifications/NotificationModels';
import {
  buildDefaultEnhancementScripts,
  WEB_NOTIFICATION_BRIDGE_JS
} from '../../../main/ets/web/WebEnhancementScripts';
import {
  applyDelaysToNodes,
  BATCH_PING_CONCURRENCY,
  countPositiveDelays,
  DelayBatchCollector,
  formatBatchPingSummary,
  NotificationProfileResolution,
  resolveNotificationTargetProfile,
  runBoundedBatch
} from '../../../main/ets/app/CoordinatorHelpers';
import { PROBE_TIMEOUT_MS } from '../../../main/ets/proxy/core/ProxyConstants';
import {
  ProxyNode,
  ProxySnapshot,
  RegionTier
} from '../../../main/ets/contracts/ProxyContracts';
import { ProxyManagerImpl } from '../../../main/ets/proxy/core/ProxyManager';
import { MuseAccountProfile, MobileUsFingerprint } from '../../../main/ets/contracts/ProfileContracts';

/** Structured payload emitted by the upgraded JS shim. */
const STRUCTURED_JSON: string = '{"eventId":"evt-1","source":"websocket","profileId":"m1",'
  + '"sessionId":"s1","messageId":"msg-1","title":"Muse","body":"Muse 有新回复",'
  + '"url":"https://muse.ai/chat/s1","kind":"task","silent":true,"unreadCount":3,'
  + '"timestamp":1700000000000}';

function buildRouteFixture(url: string): NotificationRoute {
  const route: NotificationRoute = {
    profileId: 'm1',
    sessionId: 's1',
    url: url,
    notificationId: 42,
    action: 'open'
  };
  return route;
}

function buildNonceRouteFixture(url: string, nonce: number): NotificationRoute {
  const route: NotificationRoute = {
    profileId: 'm1',
    sessionId: 's1',
    url: url,
    notificationId: 42,
    action: 'open',
    nonce: nonce
  };
  return route;
}

function buildPayloadFixture(): NotificationPayload {
  const payload: NotificationPayload = {
    eventId: 'evt-1',
    source: 'websocket',
    profileId: 'm1',
    sessionId: 's1',
    messageId: 'msg-1',
    title: 'Muse',
    body: '',
    url: '',
    kind: 'chat',
    silent: false,
    unreadCount: 0,
    timestamp: 1
  };
  return payload;
}

/** Payload fixture for display-formatting tests (kind/source configurable). */
function buildDisplayPayload(source: NotificationSource, title: string, body: string,
  kind: NotificationKind, unreadCount: number, profileId?: string): NotificationPayload {
  const payload: NotificationPayload = {
    eventId: 'display-evt',
    source: source,
    profileId: profileId !== undefined ? profileId : 'm1',
    sessionId: 's1',
    messageId: 'msg-1',
    title: title,
    body: body,
    url: '',
    kind: kind,
    silent: false,
    unreadCount: unreadCount,
    timestamp: 1
  };
  return payload;
}

/** Counts non-overlapping occurrences of `needle` inside `haystack`. */
function countOccurrences(haystack: string, needle: string): number {
  let count: number = 0;
  let from: number = 0;
  while (true) {
    const at: number = haystack.indexOf(needle, from);
    if (at < 0) {
      break;
    }
    count++;
    from = at + needle.length;
  }
  return count;
}

// ---------- CoordinatorHelpers fixtures ----------

function makeProxyNode(name: string, delayMs: number, alive: boolean): ProxyNode {
  const node: ProxyNode = {
    name: name,
    type: 'vless',
    server: name + '.node.test',
    port: 443,
    lines: ['- name: ' + name, '  type: vless'],
    airport: 'Fixture',
    regionCode: 'US',
    regionLabel: 'US',
    regionTier: RegionTier.UNITED_STATES,
    isNativeTag: false,
    delayMs: delayMs,
    alive: alive
  };
  return node;
}

function buildProfileFingerprintFixture(): MobileUsFingerprint {
  const fp: MobileUsFingerprint = {
    presetId: 'pixel_us_01',
    deviceLabel: 'Pixel 8 (US)',
    deviceModel: 'Pixel 8',
    androidVersion: '14',
    buildId: 'UD1A.230803.024',
    chromeMajor: 131,
    chromeFullVersion: '131.0.6778.81',
    isMobile: true,
    userAgent: 'Mozilla/5.0 (Linux; Android 14; Pixel 8)',
    brands: [{ brand: 'Google Chrome', majorVersion: '131', fullVersion: '131.0.6778.81' }],
    platform: 'Android',
    platformVersion: '14.0.0',
    screenWidth: 412,
    screenHeight: 915,
    devicePixelRatio: 2.625,
    hardwareConcurrency: 8,
    deviceMemory: 8,
    maxTouchPoints: 5,
    webglVendor: 'Qualcomm',
    webglRenderer: 'Adreno (TM) 740',
    timezone: 'America/New_York',
    timezoneOffsetMinutes: 300,
    locale: 'en-US',
    languages: ['en-US', 'en'],
    acceptLanguage: 'en-US,en;q=0.9',
    seed: 123456789,
    fingerprintHash: 'deadbeef',
    canvasNoiseEnabled: true,
    webglNoiseEnabled: true,
    audioNoiseEnabled: true,
    clientRectsNoiseEnabled: true,
    webrtcProtectionEnabled: true,
    hideWebViewArtifacts: true
  };
  return fp;
}

function makeAccountProfile(id: string): MuseAccountProfile {
  const profile: MuseAccountProfile = {
    id: id,
    name: 'Account ' + id,
    badgeText: 'M',
    accentColor: '#0A59F7',
    createdAt: 0,
    lastUsedAt: 0,
    cookieCount: 0,
    lastUrl: '',
    fingerprint: buildProfileFingerprintFixture(),
    isIncognito: false
  };
  return profile;
}

/** In-flight counter for the bounded-concurrency assertion. */
class BatchCounter {
  inFlight: number = 0;
  maxInFlight: number = 0;
  handled: number = 0;
}

/**
 * Worker that yields for 2 ms so overlap between workers is observable.
 * `failAt` is the index of the one item whose worker rejects.
 */
function delayedBatchWorker(counter: BatchCounter, failAt: number): (item: string) => Promise<void> {
  return (item: string): Promise<void> => {
    counter.inFlight++;
    if (counter.inFlight > counter.maxInFlight) {
      counter.maxInFlight = counter.inFlight;
    }
    const index: number = parseInt(item.substring('item-'.length), 10);
    return new Promise<void>((resolve: () => void, reject: (err: Error) => void): void => {
      setTimeout((): void => {
        counter.inFlight--;
        counter.handled++;
        if (index === failAt) {
          reject(new Error('worker failure at ' + item));
          return;
        }
        resolve();
      }, 2);
    });
  };
}

export default function notificationPhaseATest() {
  describe('notificationPhaseA', () => {

    it('nativeScopeRejectsOldAccountsMountsAndDisposedHosts', 0, () => {
      const scope: NotificationHostScope = new NotificationHostScope('m1', 'mount1');
      expect(isCurrentNotificationHost(scope, 'm1', 'mount1', false, false)).assertTrue();
      expect(isCurrentNotificationHost(scope, 'm2', 'mount1', false, false)).assertFalse();
      expect(isCurrentNotificationHost(scope, 'm1', 'mount2', false, false)).assertFalse();
      expect(isCurrentNotificationHost(scope, 'm1', 'mount1', true, false)).assertFalse();
      expect(isCurrentNotificationHost(scope, 'm1', 'mount1', false, true)).assertFalse();
      expect(isCurrentNotificationHost(undefined, 'm1', 'mount1', false, false)).assertFalse();
    });

    it('finalAndSafetyReplacementOverridePreviewWithoutReverting', 0, () => {
      const gate: NotificationThrottle = new NotificationThrottle();
      const preview: NotificationPayload = buildPayloadFixture();
      preview.body = '初始预览';
      preview.contentStage = 'preview';
      expect(gate.allowPayload('', preview, 1)).assertTrue();
      const final: NotificationPayload = buildPayloadFixture();
      final.body = '完整回复';
      final.contentStage = 'final';
      expect(gate.allowPayload('', final, 60000)).assertTrue();
      expect(final.isUpdate === true).assertTrue();
      const replacement: NotificationPayload = buildPayloadFixture();
      replacement.body = '最终替换';
      replacement.contentStage = 'replacement';
      expect(gate.allowPayload('', replacement, 60001)).assertTrue();
      expect(gate.allowPayload('', preview, 60002)).assertFalse();
    });

    it('failedPublishDoesNotConsumeDedupOpportunity', 0, async () => {
      const queue: NotificationDeliveryQueue = new NotificationDeliveryQueue(new NotificationThrottle());
      let attempts: number = 0;
      const publish: (payload: NotificationPayload) => Promise<boolean> =
        async (payload: NotificationPayload): Promise<boolean> => {
          attempts++;
          return attempts > 1;
        };
      const first: boolean = await queue.deliver('', buildPayloadFixture(), (): boolean => true, publish);
      const second: boolean = await queue.deliver('', buildPayloadFixture(), (): boolean => true, publish);
      expect(first).assertFalse();
      expect(second).assertTrue();
      expect(attempts).assertEqual(2);
    });

    // ---------- storage keys ----------

    it('storageKeysAreStable', 0, () => {
      expect(NOTIFICATION_ROUTE_KEY).assertEqual('muse_notification_route');
      expect(APP_FOREGROUND_KEY).assertEqual('muse_app_foreground');
    });

    // ---------- NotificationRoute serialize / parse ----------

    it('routeRoundTrips', 0, () => {
      const route: NotificationRoute = buildRouteFixture('https://muse.ai/chat/s1?x=1');
      const parsed: NotificationRoute | null =
        parseNotificationRoute(serializeNotificationRoute(route));
      expect(parsed !== null).assertTrue();
      if (parsed !== null) {
        expect(parsed.profileId).assertEqual('m1');
        expect(parsed.sessionId).assertEqual('s1');
        // Query strings are stripped before the route is persisted.
        expect(parsed.url).assertEqual('https://muse.ai/chat/s1');
        expect(parsed.notificationId).assertEqual(42);
        expect(parsed.action).assertEqual('open');
      }
    });

    it('sanitizeUrlStripsQueryFragmentUserinfoAndPort', 0, () => {
      expect(sanitizeNotificationUrl('https://muse.ai/chat/s1?x=1')).assertEqual(
        'https://muse.ai/chat/s1');
      expect(sanitizeNotificationUrl('https://muse.ai/oauth/callback?code=SECRET&state=42'))
        .assertEqual('https://muse.ai/oauth/callback');
      expect(sanitizeNotificationUrl('https://app.muse.ai/p#access_token=SECRET'))
        .assertEqual('https://app.muse.ai/p');
      expect(sanitizeNotificationUrl('https://muse.ai?token=SECRET')).assertEqual(
        'https://muse.ai/');
      expect(sanitizeNotificationUrl('https://user:pass@muse.ai/x?a=1')).assertEqual(
        'https://muse.ai/x');
      expect(sanitizeNotificationUrl('https://muse.ai:443/x')).assertEqual('https://muse.ai/x');
      expect(sanitizeNotificationUrl('')).assertEqual('');
      expect(sanitizeNotificationUrl('   ')).assertEqual('');
      expect(sanitizeNotificationUrl('https://evil.example/x?token=SECRET')).assertEqual('');
      expect(sanitizeNotificationUrl('http://muse.ai/x')).assertEqual('');
    });

    it('routeSerializationAndParsingNeverPersistQueryOrFragment', 0, () => {
      const serialized: string = serializeNotificationRoute(
        buildRouteFixture('https://muse.ai/oauth?code=SECRET#access_token=SECRET'));
      expect(serialized.indexOf('SECRET')).assertEqual(-1);
      expect(serialized.indexOf('?')).assertEqual(-1);
      expect(serialized.indexOf('#')).assertEqual(-1);
      const parsed: NotificationRoute | null = parseNotificationRoute(serialized);
      expect(parsed !== null).assertTrue();
      if (parsed !== null) {
        expect(parsed.url).assertEqual('https://muse.ai/oauth');
      }
      // A hostile hand-written record is scrubbed on parse too.
      const hostile: NotificationRoute | null = parseNotificationRoute(
        '{"profileId":"m1","url":"https://muse.ai/x?code=SECRET#tok"}');
      expect(hostile !== null).assertTrue();
      if (hostile !== null) {
        expect(hostile.url).assertEqual('https://muse.ai/x');
      }
    });

    it('routeAllowsSubdomainAndEmptyUrl', 0, () => {
      const sub: NotificationRoute | null =
        parseNotificationRoute(serializeNotificationRoute(buildRouteFixture('https://app.muse.ai/x')));
      expect(sub !== null).assertTrue();
      const empty: NotificationRoute | null =
        parseNotificationRoute(serializeNotificationRoute(buildRouteFixture('')));
      expect(empty !== null).assertTrue();
      if (empty !== null) {
        expect(empty.url).assertEqual('');
        expect(empty.profileId).assertEqual('m1');
      }
    });

    it('routeRejectsUnsafeUrls', 0, () => {
      expect(parseNotificationRoute(
        '{"profileId":"m1","url":"https://evil.example/x"}') === null).assertTrue();
      expect(parseNotificationRoute(
        '{"profileId":"m1","url":"http://muse.ai/x"}') === null).assertTrue();
      expect(parseNotificationRoute(
        '{"profileId":"m1","url":"javascript:alert(1)"}') === null).assertTrue();
      expect(parseNotificationRoute(
        '{"profileId":"m1","url":"https://muse.ai.evil.example/x"}') === null).assertTrue();
    });

    it('routeRejectsMalformedOrEmptyInput', 0, () => {
      expect(parseNotificationRoute('') === null).assertTrue();
      expect(parseNotificationRoute('not-json') === null).assertTrue();
      expect(parseNotificationRoute('{}') === null).assertTrue();
      expect(parseNotificationRoute('{"profileId":"","sessionId":"","url":""}') === null).assertTrue();
    });

    it('routeSerializationDropsUnsafeUrl', 0, () => {
      const serialized: string =
        serializeNotificationRoute(buildRouteFixture('https://evil.example/x'));
      const parsed: NotificationRoute | null = parseNotificationRoute(serialized);
      expect(parsed !== null).assertTrue();
      if (parsed !== null) {
        expect(parsed.url).assertEqual('');
        expect(parsed.profileId).assertEqual('m1');
      }
    });

    // ---------- nonce: identical-target tap dedup ----------

    it('routeDistinctNoncesSerializeDistinctly', 0, () => {
      // Two taps on notifications that target the same muse.ai URL must
      // never serialize to the same string, or AppStorage's @Watch (and
      // EntryAbility.onNewWant's changed-route guard) swallows the second.
      const first: string = serializeNotificationRoute(
        buildNonceRouteFixture('https://muse.ai/thread/123', 1700000000001));
      const second: string = serializeNotificationRoute(
        buildNonceRouteFixture('https://muse.ai/thread/123', 1700000000002));
      expect(first === second).assertFalse();
      expect(first.indexOf('"nonce":1700000000001')).assertLargerOrEqual(0);
      expect(second.indexOf('"nonce":1700000000002')).assertLargerOrEqual(0);
      const parsedFirst: NotificationRoute | null = parseNotificationRoute(first);
      const parsedSecond: NotificationRoute | null = parseNotificationRoute(second);
      expect(parsedFirst !== null).assertTrue();
      expect(parsedSecond !== null).assertTrue();
      if (parsedFirst !== null && parsedSecond !== null) {
        expect(parsedFirst.url).assertEqual('https://muse.ai/thread/123');
        expect(parsedSecond.url).assertEqual('https://muse.ai/thread/123');
        expect(parsedFirst.nonce === 1700000000001).assertTrue();
        expect(parsedSecond.nonce === 1700000000002).assertTrue();
      }
    });

    it('routeSerializationStampsFreshMonotonicNonce', 0, () => {
      // EntryAbility builds routes without a nonce on every tap; the
      // serializer itself must make each serialization unique and ordered.
      const route: NotificationRoute = buildRouteFixture('https://muse.ai/thread/123');
      const first: string = serializeNotificationRoute(route);
      const second: string = serializeNotificationRoute(route);
      expect(first === second).assertFalse();
      const parsedFirst: NotificationRoute | null = parseNotificationRoute(first);
      const parsedSecond: NotificationRoute | null = parseNotificationRoute(second);
      expect(parsedFirst !== null).assertTrue();
      expect(parsedSecond !== null).assertTrue();
      if (parsedFirst !== null && parsedSecond !== null) {
        const firstNonce: number | undefined = parsedFirst.nonce;
        const secondNonce: number | undefined = parsedSecond.nonce;
        expect(firstNonce !== undefined).assertTrue();
        expect(secondNonce !== undefined).assertTrue();
        if (firstNonce !== undefined && secondNonce !== undefined) {
          expect(secondNonce > firstNonce).assertTrue();
        }
      }
    });

    it('routeParsesLegacyPayloadWithoutNonce', 0, () => {
      // 100% backward compatibility with pre-nonce serialized payloads.
      const parsed: NotificationRoute | null = parseNotificationRoute(
        '{"profileId":"m1","sessionId":"s1","url":"https://muse.ai/thread/123",'
          + '"notificationId":7,"action":"open"}');
      expect(parsed !== null).assertTrue();
      if (parsed !== null) {
        expect(parsed.url).assertEqual('https://muse.ai/thread/123');
        expect(parsed.notificationId).assertEqual(7);
        expect(parsed.nonce === undefined).assertTrue();
      }
    });

    // ---------- target URL fidelity ----------

    it('sanitizeTargetPreservesPathQueryAndHash', 0, () => {
      expect(sanitizeNotificationTargetUrl('https://muse.ai/thread/123')).assertEqual(
        'https://muse.ai/thread/123');
      expect(sanitizeNotificationTargetUrl(
        'https://muse.ai/thread/123?thread=123&session_id=s-1')).assertEqual(
        'https://muse.ai/thread/123?thread=123&session_id=s-1');
      expect(sanitizeNotificationTargetUrl('https://app.muse.ai/chat/1#/chat/1')).assertEqual(
        'https://app.muse.ai/chat/1#/chat/1');
      expect(sanitizeNotificationTargetUrl('https://muse.ai/?thread=9#/thread/9')).assertEqual(
        'https://muse.ai/?thread=9#/thread/9');
      expect(sanitizeNotificationTargetUrl('https://muse.ai:443/thread/1?thread=1')).assertEqual(
        'https://muse.ai/thread/1?thread=1');
    });

    it('sanitizeTargetDropsSecretsAndUnsafeParts', 0, () => {
      // Whitelisted routing ids survive; OAuth/token parameters never do.
      expect(sanitizeNotificationTargetUrl(
        'https://muse.ai/oauth/callback?code=SECRET&state=42')).assertEqual(
        'https://muse.ai/oauth/callback');
      expect(sanitizeNotificationTargetUrl(
        'https://muse.ai/p#access_token=SECRET')).assertEqual('https://muse.ai/p');
      expect(sanitizeNotificationTargetUrl(
        'https://muse.ai/p?token=SECRET&thread=7')).assertEqual('https://muse.ai/p?thread=7');
      // Credentials, raw control characters and encoded CR/LF poison it.
      expect(sanitizeNotificationTargetUrl('https://user:pass@muse.ai/x')).assertEqual('');
      expect(sanitizeNotificationTargetUrl('https://muse.ai/x\nInjected: 1')).assertEqual('');
      expect(sanitizeNotificationTargetUrl('https://muse.ai/x%0d%0aInjected')).assertEqual('');
    });

    it('sanitizeTargetRejectsNonMuseOriginsAndSchemes', 0, () => {
      expect(sanitizeNotificationTargetUrl('')).assertEqual('');
      expect(sanitizeNotificationTargetUrl('   ')).assertEqual('');
      expect(sanitizeNotificationTargetUrl('http://muse.ai/thread/1')).assertEqual('');
      expect(sanitizeNotificationTargetUrl('https://evil.example/thread/1')).assertEqual('');
      expect(sanitizeNotificationTargetUrl('https://muse.ai.evil.example/thread/1'))
        .assertEqual('');
      expect(sanitizeNotificationTargetUrl('javascript:alert(1)')).assertEqual('');
      expect(sanitizeNotificationTargetUrl('data:text/html,<script>alert(1)</script>'))
        .assertEqual('');
      expect(sanitizeNotificationTargetUrl('file:///etc/passwd')).assertEqual('');
      expect(sanitizeNotificationTargetUrl('https://muse.ai:8443/thread/1')).assertEqual('');
    });

    it('routeKeepsSafeThreadQueryAndHash', 0, () => {
      const route: NotificationRoute = buildRouteFixture(
        'https://muse.ai/?thread=123#/chat/123');
      const parsed: NotificationRoute | null =
        parseNotificationRoute(serializeNotificationRoute(route));
      expect(parsed !== null).assertTrue();
      if (parsed !== null) {
        expect(parsed.url).assertEqual('https://muse.ai/?thread=123#/chat/123');
      }
    });

    // ---------- gate-aware deferred jump ----------

    it('pendingNotificationHeldWhileGateClosed', 0, () => {
      const resolution: PendingNotificationResolution = resolvePendingNotificationUrl(
        'https://muse.ai/thread/123?thread=123#/chat/123', false);
      // Nothing may load through a closed proxy gate…
      expect(resolution.navigateUrl).assertEqual('');
      // …but the exact target must survive until the gate opens.
      expect(resolution.remainingPendingUrl).assertEqual(
        'https://muse.ai/thread/123?thread=123#/chat/123');
    });

    it('pendingNotificationReleasedTheInstantGateOpens', 0, () => {
      const resolution: PendingNotificationResolution = resolvePendingNotificationUrl(
        'https://muse.ai/thread/123?thread=123', true);
      expect(resolution.navigateUrl).assertEqual('https://muse.ai/thread/123?thread=123');
      expect(resolution.remainingPendingUrl).assertEqual('');
    });

    it('pendingNotificationDropsUnsafeTargets', 0, () => {
      const unsafe: PendingNotificationResolution =
        resolvePendingNotificationUrl('https://evil.example/thread/1', false);
      expect(unsafe.navigateUrl).assertEqual('');
      expect(unsafe.remainingPendingUrl).assertEqual('');
      const empty: PendingNotificationResolution = resolvePendingNotificationUrl('', true);
      expect(empty.navigateUrl).assertEqual('');
      expect(empty.remainingPendingUrl).assertEqual('');
    });

    it('pendingNotificationHoldSurvivesRepeatedClosedGatePolls', 0, () => {
      // The coordinator re-evaluates the hold on every gate projection; the
      // exact target must never drift or get truncated while the gate is shut.
      let held: string = 'https://muse.ai/thread/9?thread=9#/chat/9';
      for (let i: number = 0; i < 3; i++) {
        const poll: PendingNotificationResolution = resolvePendingNotificationUrl(held, false);
        expect(poll.navigateUrl).assertEqual('');
        held = poll.remainingPendingUrl;
      }
      expect(held).assertEqual('https://muse.ai/thread/9?thread=9#/chat/9');
      // First open-gate poll releases the identical target and clears the hold.
      const opened: PendingNotificationResolution = resolvePendingNotificationUrl(held, true);
      expect(opened.navigateUrl).assertEqual('https://muse.ai/thread/9?thread=9#/chat/9');
      expect(opened.remainingPendingUrl).assertEqual('');
    });

    it('pendingNotificationReleaseStripsTokensButKeepsLocator', 0, () => {
      const withSecret: string =
        'https://muse.ai/thread/7?thread=7&token=SECRET&access_token=ALSO_SECRET#/chat/7';
      const held: PendingNotificationResolution = resolvePendingNotificationUrl(withSecret, false);
      expect(held.navigateUrl).assertEqual('');
      // Secrets never survive the hold; the route locator does.
      expect(held.remainingPendingUrl.indexOf('SECRET')).assertEqual(-1);
      expect(held.remainingPendingUrl.indexOf('thread=7')).assertLarger(-1);
      const released: PendingNotificationResolution =
        resolvePendingNotificationUrl(held.remainingPendingUrl, true);
      expect(released.remainingPendingUrl).assertEqual('');
      expect(released.navigateUrl.indexOf('SECRET')).assertEqual(-1);
    });

    // ---------- parseBridgePayload ----------

    it('bridgePayloadParsesStructuredJson', 0, () => {
      const payload: NotificationPayload =
        parseBridgePayload(STRUCTURED_JSON, 'fallback', 'fallback-tag', 'fallback-profile');
      expect(payload.eventId).assertEqual('evt-1');
      expect(payload.source).assertEqual('websocket');
      expect(payload.profileId).assertEqual('m1');
      expect(payload.sessionId).assertEqual('s1');
      expect(payload.messageId).assertEqual('msg-1');
      expect(payload.title).assertEqual('Muse');
      expect(payload.body).assertEqual('Muse 有新回复');
      expect(payload.url).assertEqual('https://muse.ai/chat/s1');
      expect(payload.kind).assertEqual('task');
      expect(payload.silent).assertTrue();
      expect(payload.unreadCount).assertEqual(3);
      expect(payload.timestamp).assertEqual(1700000000000);
    });

    it('bridgePayloadParsesLegacyTriple', 0, () => {
      const payload: NotificationPayload =
        parseBridgePayload('Legacy title', 'Legacy body', 'tag-1', 'm1');
      expect(payload.title).assertEqual('Legacy title');
      expect(payload.body).assertEqual('Legacy body');
      expect(payload.sessionId).assertEqual('tag-1');
      expect(payload.messageId).assertEqual('tag-1');
      expect(payload.profileId).assertEqual('m1');
      expect(payload.source).assertEqual('web-notification');
      expect(payload.kind).assertEqual('chat');
      expect(payload.eventId.length > 0).assertTrue();
    });

    it('bridgePayloadFallsBackOnMalformedJson', 0, () => {
      const payload: NotificationPayload =
        parseBridgePayload('{broken', 'body', 'tag', 'm1');
      expect(payload.title).assertEqual('{broken');
      expect(payload.body).assertEqual('body');
      expect(payload.sessionId).assertEqual('tag');
    });

    it('bridgePayloadDropsUnsafeUrl', 0, () => {
      const payload: NotificationPayload = parseBridgePayload(
        '{"eventId":"e1","title":"Muse","url":"https://evil.example/x","kind":"chat"}',
        '', '', 'm1');
      expect(payload.url).assertEqual('');
      expect(payload.kind).assertEqual('chat');
    });

    it('bridgePayloadStripsQueryAndFragmentFromUrl', 0, () => {
      const payload: NotificationPayload = parseBridgePayload(
        '{"eventId":"e1","title":"Muse","url":"https://muse.ai/cb?code=SECRET#tok","kind":"chat"}',
        '', '', 'm1');
      expect(payload.url).assertEqual('https://muse.ai/cb');
    });

    it('bridgePayloadPreservesSafeRoutingQueryAndHash', 0, () => {
      const payload: NotificationPayload = parseBridgePayload(
        '{"eventId":"e1","title":"Muse",'
          + '"url":"https://muse.ai/thread/123?thread=123#/chat/123","kind":"chat"}',
        '', '', 'm1');
      expect(payload.url).assertEqual('https://muse.ai/thread/123?thread=123#/chat/123');
    });

    it('bridgePayloadFillsMissingEventId', 0, () => {
      const payload: NotificationPayload = parseBridgePayload(
        '{"title":"Muse","sessionId":"s1","messageId":"m1","timestamp":1700000000000}',
        '', '', 'm1');
      expect(payload.eventId.length > 0).assertTrue();
      expect(payload.eventId.indexOf('s1')).assertLargerOrEqual(0);
    });

    // ---------- P1-1: real tag preserved through parse + throttle key ----------

    it('bridgePayloadPreservesRealTagFromJsonAndLegacyTriple', 0, () => {
      // Structured JSON carries a real tag alongside the payload.
      const structured: NotificationPayload = parseBridgePayload(
        '{"eventId":"e1","title":"Muse","sessionId":"s1","tag":"thread-42"}', '', '', 'm1');
      expect(structured.tag).assertEqual('thread-42');
      // Legacy triple: fallbackTag becomes the payload's tag.
      const legacy: NotificationPayload =
        parseBridgePayload('Legacy title', 'body', 'tag-legacy', 'm1');
      expect(legacy.tag).assertEqual('tag-legacy');
    });

    it('resolveThrottleTagStripsSentinelAndPreservesRealTag', 0, () => {
      // The structured-payload transport marker is NOT a tag.
      expect(NOTIFY_PAYLOAD_SENTINEL).assertEqual('__payload__');
      const structured: NotificationPayload = parseBridgePayload(
        '{"eventId":"e1","title":"Muse","sessionId":"s1","tag":"thread-42"}',
        '', NOTIFY_PAYLOAD_SENTINEL, 'm1');
      expect(resolveNotificationThrottleTag(structured, NOTIFY_PAYLOAD_SENTINEL))
        .assertEqual('thread-42');
      // No real tag + sentinel callback → '' (no per-tag cooldown).
      const noTag: NotificationPayload = parseBridgePayload(
        '{"eventId":"e2","title":"Muse","sessionId":"s1"}',
        '', NOTIFY_PAYLOAD_SENTINEL, 'm1');
      expect(resolveNotificationThrottleTag(noTag, NOTIFY_PAYLOAD_SENTINEL)).assertEqual('');
      // A genuine legacy callback tag is preserved verbatim.
      const legacy: NotificationPayload =
        parseBridgePayload('Legacy title', 'body', 'tag-legacy', 'm1');
      expect(resolveNotificationThrottleTag(legacy, 'tag-legacy')).assertEqual('tag-legacy');
    });

    // ---------- NotificationThrottle ----------

    it('throttlePerTagCooldown', 0, () => {
      const throttle: NotificationThrottle = new NotificationThrottle();
      expect(throttle.allow('tag-a', 's1', 'e1', 1000)).assertTrue();
      expect(throttle.allow('tag-a', 's2', 'e2', 1000 + TAG_COOLDOWN_MS - 1)).assertFalse();
      expect(throttle.allow('tag-a', 's2', 'e3', 1000 + TAG_COOLDOWN_MS)).assertTrue();
    });

    it('throttlePerSessionCooldown', 0, () => {
      const throttle: NotificationThrottle = new NotificationThrottle();
      expect(throttle.allow('tag-a', 's1', 'e1', 0)).assertTrue();
      expect(throttle.allow('tag-b', 's1', 'e2', SESSION_COOLDOWN_MS - 1)).assertFalse();
      expect(throttle.allow('tag-b', 's1', 'e3', SESSION_COOLDOWN_MS)).assertTrue();
    });

    it('throttleDedupesEventIds', 0, () => {
      const throttle: NotificationThrottle = new NotificationThrottle();
      expect(throttle.allow('tag-a', 's1', 'evt-1', 0)).assertTrue();
      // Same event, different tag/session and far outside both cooldowns.
      expect(throttle.allow('tag-b', 's2', 'evt-1', 60000)).assertFalse();
    });

    it('throttleEventRingBufferKeepsLast64', 0, () => {
      const throttle: NotificationThrottle = new NotificationThrottle();
      for (let i = 0; i < MAX_TRACKED_EVENT_IDS + 1; i++) {
        const allowed: boolean = throttle.allow('t' + i.toString(), 's' + i.toString(),
          'evt-' + i.toString(), i * 60000);
        expect(allowed).assertTrue();
      }
      // evt-0 fell out of the ring buffer and may notify again…
      expect(throttle.allow('t-new', 's-new', 'evt-0', 10000000)).assertTrue();
      // …while the newest id is still remembered.
      expect(throttle.allow('t-other', 's-other',
        'evt-' + MAX_TRACKED_EVENT_IDS.toString(), 10000000)).assertFalse();
    });

    it('throttleResetClearsAllState', 0, () => {
      const throttle: NotificationThrottle = new NotificationThrottle();
      expect(throttle.allow('tag-a', 's1', 'evt-1', 0)).assertTrue();
      throttle.reset();
      expect(throttle.allow('tag-a', 's1', 'evt-1', 10)).assertTrue();
    });

    // ---------- P2-7: cooldown rejection never poisons the dedup ring ----------

    it('throttleTagCooldownRejectionDoesNotPoisonEventId', 0, () => {
      const throttle: NotificationThrottle = new NotificationThrottle();
      // First event opens the tag cooldown window.
      expect(throttle.allow('tag-a', 's1', 'evt-1', 1000)).assertTrue();
      // A DIFFERENT event on the same tag inside the window is rejected…
      expect(throttle.allow('tag-a', 's2', 'evt-2', 1000 + TAG_COOLDOWN_MS - 1)).assertFalse();
      // …but evt-2 was never published, so once the tag cooldown expires it
      // must still be eligible (the old code had already burned it).
      expect(throttle.allow('tag-a', 's2', 'evt-2', 1000 + TAG_COOLDOWN_MS)).assertTrue();
    });

    it('throttleSessionCooldownRejectionDoesNotPoisonEventId', 0, () => {
      const throttle: NotificationThrottle = new NotificationThrottle();
      expect(throttle.allow('tag-a', 's1', 'evt-1', 0)).assertTrue();
      // Same session, different tag/event, inside the session window.
      expect(throttle.allow('tag-b', 's1', 'evt-2', SESSION_COOLDOWN_MS - 1)).assertFalse();
      // After the session window the rejected event is still deliverable.
      expect(throttle.allow('tag-b', 's1', 'evt-2', SESSION_COOLDOWN_MS)).assertTrue();
      // A genuine duplicate of an ACCEPTED id is still deduped.
      expect(throttle.allow('tag-c', 's9', 'evt-2', SESSION_COOLDOWN_MS * 3)).assertFalse();
    });

    it('throttleBoundsTagAndSessionMapsTo256', 0, () => {
      const throttle: NotificationThrottle = new NotificationThrottle();
      // 400 distinct tag/session bursts all inside their cooldown windows
      // (same timestamp, empty eventId so the dedup ring never interferes).
      // The maps must evict FIFO rather than grow without bound.
      const nowMs: number = 1000;
      for (let i = 0; i < 400; i++) {
        expect(throttle.allow('tag-' + i.toString(), 'session-' + i.toString(), '',
          nowMs)).assertTrue();
      }
      expect(throttle.trackedTagCount() <= NOTIFICATION_THROTTLE_MAX_KEYS).assertTrue();
      expect(throttle.trackedSessionCount() <= NOTIFICATION_THROTTLE_MAX_KEYS).assertTrue();
      expect(NOTIFICATION_THROTTLE_MAX_KEYS).assertEqual(256);
      // The newest entries survived the FIFO eviction, so their cooldowns are
      // still enforced one millisecond later.
      expect(throttle.allow('tag-399', 'fresh-session', '', nowMs + 1)).assertFalse();
      expect(throttle.allow('fresh-tag', 'session-399', '', nowMs + 1)).assertFalse();
    });

    it('throttleStaysBoundedAcrossExpiredBurstWindow', 0, () => {
      // Interleaved bursts spread far past both cooldown windows exercise the
      // expired-entry prune path as well as the hard cap.
      const throttle: NotificationThrottle = new NotificationThrottle();
      const stepMs: number = SESSION_COOLDOWN_MS * 2;
      for (let i = 0; i < 400; i++) {
        const nowMs: number = 1000000 + i * stepMs;
        expect(throttle.allow('t-' + i.toString(), 's-' + i.toString(), '',
          nowMs)).assertTrue();
      }
      expect(throttle.trackedTagCount() <= NOTIFICATION_THROTTLE_MAX_KEYS).assertTrue();
      expect(throttle.trackedSessionCount() <= NOTIFICATION_THROTTLE_MAX_KEYS).assertTrue();
      const lastMs: number = 1000000 + 399 * stepMs;
      expect(throttle.allow('t-399', 'other-session', '', lastMs + 1)).assertFalse();
      expect(throttle.allow('other-tag', 's-399', '', lastMs + 1)).assertFalse();
    });

    // ---------- ProxyManagerImpl.shutdown ----------

    it('proxyManagerShutdownIsIdempotentAndClearsListeners', 0, async () => {
      const manager: ProxyManagerImpl = new ProxyManagerImpl(null);
      let callbacks: number = 0;
      const listener: (snap: ProxySnapshot) => void = (_snap: ProxySnapshot): void => {
        callbacks++;
      };
      const unsubscribe: () => void = manager.subscribe(listener);
      // Subscribe alone never pushes a snapshot.
      expect(callbacks).assertEqual(0);
      // Double shutdown must be a harmless no-op (idempotent teardown).
      manager.shutdown();
      manager.shutdown();
      // The cleared listener must never fire again: a not-wired enable()
      // publishes an ERROR snapshot internally.
      expect(await manager.enable()).assertFalse();
      expect(callbacks).assertEqual(0);
      // A listener registered AFTER shutdown is honoured again.
      const after: () => void = manager.subscribe(listener);
      expect(await manager.enable()).assertFalse();
      expect(callbacks).assertEqual(1);
      after();
      unsubscribe();
    });

    // ---------- title fallback ----------

    it('titleStartupGraceSuppresses', 0, () => {
      const throttle: NotificationThrottle = new NotificationThrottle();
      expect(throttle.isMeaningfulTitleChange('Muse', '(1) Muse',
        TITLE_STARTUP_GRACE_MS - 1)).assertFalse();
      expect(throttle.isMeaningfulTitleChange('Muse', '(1) Muse',
        TITLE_STARTUP_GRACE_MS)).assertTrue();
    });

    it('titleIgnoresNavigationAndIdentical', 0, () => {
      const throttle: NotificationThrottle = new NotificationThrottle();
      expect(throttle.isMeaningfulTitleChange('Muse', 'Muse', 10000)).assertFalse();
      expect(throttle.isMeaningfulTitleChange('Muse', 'Chats', 10000)).assertFalse();
      expect(throttle.isMeaningfulTitleChange('Muse', '', 10000)).assertFalse();
    });

    it('titleDetectsUnreadBadges', 0, () => {
      const throttle: NotificationThrottle = new NotificationThrottle();
      expect(throttle.isMeaningfulTitleChange('(1) Muse', '(2) Muse', 10000)).assertTrue();
      expect(throttle.isMeaningfulTitleChange('(1) Muse', 'Muse', 10000)).assertTrue();
      expect(throttle.isMeaningfulTitleChange('Muse', '• 新消息', 10000)).assertTrue();
      expect(throttle.isMeaningfulTitleChange('Muse', 'Muse (1)', 10000)).assertTrue();
      expect(throttle.isMeaningfulTitleChange('Muse (1)', 'Muse (2)', 10000)).assertTrue();
      expect(titleUnreadMarker('(12) Muse')).assertEqual('(12)');
      expect(titleUnreadMarker('[3] Muse')).assertEqual('[3]');
      expect(titleUnreadMarker('Muse (2)')).assertEqual('(2)');
      expect(titleUnreadMarker('Muse [4]')).assertEqual('[4]');
      expect(titleUnreadMarker('• 新消息')).assertEqual('•');
      expect(titleUnreadMarker('Muse 新消息')).assertEqual('新消息');
      expect(titleUnreadMarker('Muse')).assertEqual('');
    });

    // ---------- ids / grouping ----------

    it('notificationIdsAreStableAndGrouped', 0, () => {
      const payload: NotificationPayload = buildPayloadFixture();
      const first: number = notificationIdForPayload(payload);
      const second: number = notificationIdForPayload(payload);
      expect(first).assertEqual(second);
      expect(first > 0).assertTrue();
      expect(notificationIdForSession('m1', 's1')).assertEqual(first);
      expect(notificationGroupName('m1')).assertEqual('muse:m1');
      expect(notificationGroupName('')).assertEqual('muse:default');
    });

    // ---------- WEB_NOTIFICATION_BRIDGE_JS ----------

    it('bridgeScriptIsMuseOriginScoped', 0, () => {
      const scripts: Array<ScriptItem> = buildDefaultEnhancementScripts();
      let bridgeFound: boolean = false;
      for (let i = 0; i < scripts.length; i++) {
        const rules: Array<string> = scripts[i].scriptRules;
        // NEVER inject any enhancement script on '*' again.
        expect(rules.indexOf('*')).assertEqual(-1);
        if (scripts[i].script === WEB_NOTIFICATION_BRIDGE_JS) {
          bridgeFound = true;
          expect(rules.length).assertEqual(2);
          expect(rules[0]).assertEqual('https://muse.ai');
          expect(rules[1]).assertEqual('https://*.muse.ai');
        }
      }
      expect(bridgeFound).assertTrue();
    });

    it('bridgeScriptAvoidsConstructorOnclick', 0, () => {
      // The old shim called opts.onclick during construction — never again.
      expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf('opts.onclick.call(this)')).assertEqual(-1);
      expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf(
        'this.onclick=(typeof opts.onclick==="function")?opts.onclick:null')).assertLargerOrEqual(0);
    });

    it('bridgeScriptGuardsHostnameAndPermission', 0, () => {
      // IIFE-level origin guard + real permission getter.
      expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf('(^|\\.)muse\\.ai$')).assertLargerOrEqual(0);
      expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf('isEnabled')).assertLargerOrEqual(0);
      expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf('"granted":"denied"')).assertLargerOrEqual(0);
      expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf('notifyPayload')).assertLargerOrEqual(0);
      expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf('isForeground')).assertLargerOrEqual(0);
    });

    it('bridgeScriptEmbedsNotificationModelConstants', 0, () => {
      // Single source of truth (5B-8): the JS shim embeds the exact numeric
      // values exported by NotificationModels, so the shim and the native
      // NotificationThrottle can never drift apart.
      expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf(
        'if(now-lastTagNotifyAt<' + TAG_COOLDOWN_MS.toString() + '){return;}')).assertLargerOrEqual(0);
      expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf(
        'if(now-lastSessionNotifyAt<' + SESSION_COOLDOWN_MS.toString() + '){return;}')).assertLargerOrEqual(0);
      expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf(
        'graceUntil=Date.now()+' + TITLE_STARTUP_GRACE_MS.toString() + ';')).assertLargerOrEqual(0);
    });

    it('bridgeScriptObservesWebSocketSafely', 0, () => {
      expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf('new Proxy')).assertLargerOrEqual(0);
      expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf('delta.text_append')).assertLargerOrEqual(0);
      expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf('message.assistant')).assertLargerOrEqual(0);
      expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf('delta.message_done')).assertLargerOrEqual(0);
      expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf('approval_request')).assertLargerOrEqual(0);
      expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf('task.status')).assertLargerOrEqual(0);
      expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf('65536')).assertLargerOrEqual(0);
      // No prompt / token / message text is ever logged.
      expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf('console.log')).assertEqual(-1);
    });

    it('bridgeScriptWebSocketFastPathPrecedesJsonParse', 0, () => {
      const parseAt: number = WEB_NOTIFICATION_BRIDGE_JS.indexOf('JSON.parse(raw)');
      expect(parseAt).assertLarger(0);
      // Stage 1: type/size guard.
      expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf(
        'typeof raw!=="string"||raw.length<12||raw.length>65536')).assertLargerOrEqual(0);
      expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf('raw.length===0')).assertEqual(-1);
      // Stage 2: O(1) pure-JS streaming-delta rejection + actionable-marker
      // gate — no native IPC on the ~99 % non-actionable streaming frames.
      const deltaAt: number =
        WEB_NOTIFICATION_BRIDGE_JS.indexOf('raw.indexOf("delta.text_append")>=0');
      expect(deltaAt).assertLargerOrEqual(0);
      expect(deltaAt < parseAt).assertTrue();
      const markerAt: number = WEB_NOTIFICATION_BRIDGE_JS.indexOf('raw.indexOf("approval")<0');
      expect(markerAt).assertLargerOrEqual(0);
      expect(markerAt < parseAt).assertTrue();
      // Stage 3: the foreground (native bridge) guard runs only for frames
      // that survived the pre-filter, and still before JSON.parse.
      const handlerAt: number = WEB_NOTIFICATION_BRIDGE_JS.indexOf('var handleMessage');
      expect(handlerAt).assertLargerOrEqual(0);
      const foregroundInHandlerAt: number =
        WEB_NOTIFICATION_BRIDGE_JS.indexOf('var fg=(!hidden)&&isForeground();', handlerAt);
      expect(foregroundInHandlerAt).assertLargerOrEqual(0);
      expect(deltaAt < foregroundInHandlerAt).assertTrue();
      expect(markerAt < foregroundInHandlerAt).assertTrue();
      expect(foregroundInHandlerAt < parseAt).assertTrue();
      expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf('raw.indexOf("task.status")<0')).assertLargerOrEqual(0);
      expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf('raw.indexOf("message.assistant")<0')).assertLargerOrEqual(0);
      expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf('raw.indexOf("delta.message_done")<0')).assertLargerOrEqual(0);
    });

    it('bridgeScriptTitleObserverIsTargetedNotHeadSubtree', 0, () => {
      // Direct observation of the <title> element only.
      expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf('document.querySelector("title")')).assertLargerOrEqual(0);
      expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf(
        'titleObserver.observe(title,{subtree:true,childList:true,characterData:true})'))
        .assertLargerOrEqual(0);
      // The head observer is minimal: direct children only, never subtree.
      expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf(
        'headObserver.observe(head,{childList:true})')).assertLargerOrEqual(0);
      expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf(
        'observer.observe(target,{subtree:true,childList:true,characterData:true})')).assertEqual(-1);
      expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf('var target=document.head||document.documentElement'))
        .assertEqual(-1);
      expect(countOccurrences(WEB_NOTIFICATION_BRIDGE_JS, 'subtree:true')).assertEqual(2);
      expect(WEB_NOTIFICATION_BRIDGE_JS.includes('domObserver.observe(log,{childList:true,subtree:true,characterData:true})')).assertTrue();
      expect(WEB_NOTIFICATION_BRIDGE_JS.includes('observe(document.documentElement,{childList:true,subtree:true}')).assertFalse();
      // Rebinding disconnects the previous observers: zero observer leaks.
      expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf('titleObserver.disconnect()')).assertLargerOrEqual(0);
      expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf('headObserver.disconnect()')).assertLargerOrEqual(0);
      // Head churn only rebinds when a TITLE node actually appears/disappears.
      expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf('nodeName==="TITLE"')).assertLargerOrEqual(0);
    });

    // ---------- CoordinatorHelpers: runBoundedBatch ----------

    it('boundedBatchRespectsConcurrencyAndHandlesAll', 0, async () => {
      const items: Array<string> = [];
      for (let i = 0; i < 20; i++) {
        items.push('item-' + i.toString());
      }
      const counter: BatchCounter = new BatchCounter();
      await runBoundedBatch<string>(items, BATCH_PING_CONCURRENCY,
        delayedBatchWorker(counter, -1));
      // Never more than 4 in flight, and the pool actually saturates it.
      expect(BATCH_PING_CONCURRENCY).assertEqual(4);
      expect(counter.maxInFlight <= BATCH_PING_CONCURRENCY).assertTrue();
      expect(counter.maxInFlight).assertEqual(BATCH_PING_CONCURRENCY);
      expect(counter.handled).assertEqual(items.length);
    });

    it('boundedBatchIsolatesWorkerErrors', 0, async () => {
      const items: Array<string> = [];
      for (let i = 0; i < 12; i++) {
        items.push('item-' + i.toString());
      }
      const counter: BatchCounter = new BatchCounter();
      const handledNames: Array<string> = [];
      // item-5 rejects; every sibling must still run.
      await runBoundedBatch<string>(items, BATCH_PING_CONCURRENCY,
        async (item: string): Promise<void> => {
          if (item === 'item-5') {
            throw new Error('boom');
          }
          handledNames.push(item);
          await delayedBatchWorker(counter, -1)(item);
        });
      expect(handledNames.length).assertEqual(11);
      expect(handledNames.indexOf('item-5')).assertEqual(-1);
      expect(handledNames.indexOf('item-11')).assertLargerOrEqual(0);
    });

    it('boundedBatchHandlesEmptyAndTinyInput', 0, async () => {
      let calls: number = 0;
      await runBoundedBatch<string>([], 6, async (item: string): Promise<void> => {
        calls++;
      });
      expect(calls).assertEqual(0);
      await runBoundedBatch<string>(['only'], 6, async (item: string): Promise<void> => {
        calls++;
      });
      expect(calls).assertEqual(1);
    });

    it('batchPingUsesEmpiricalTwoHopBudget', 0, () => {
      // iter31 cold-start profile: 4-way concurrency + a 6 s per-probe budget
      // recovered 38/48 concurrent 2-hop chains (4000 ms measured 0/48).
      expect(PROBE_TIMEOUT_MS).assertEqual(6000);
      expect(BATCH_PING_CONCURRENCY).assertEqual(4);
    });

    // ---------- CoordinatorHelpers: DelayBatchCollector ----------

    it('batchCollectorFlushesEverySixCompletions', 0, () => {
      const collector: DelayBatchCollector = new DelayBatchCollector(6);
      for (let i = 0; i < 5; i++) {
        expect(collector.record('n' + i.toString(), 100 + i)).assertFalse();
      }
      expect(collector.hasPending()).assertTrue();
      // 6th completion triggers a flush.
      expect(collector.record('n5', 105)).assertTrue();
      const flushed: Map<string, number> = collector.take();
      expect(flushed.size).assertEqual(6);
      const n0: number | undefined = flushed.get('n0');
      const n5: number | undefined = flushed.get('n5');
      expect(n0 !== undefined && n0 === 100).assertTrue();
      expect(n5 !== undefined && n5 === 105).assertTrue();
      // take() drains: no double-flush of the same batch.
      expect(collector.hasPending()).assertFalse();
      expect(collector.take().size).assertEqual(0);
      expect(collector.completedCount()).assertEqual(6);
    });

    // ---------- CoordinatorHelpers: applyDelaysToNodes ----------

    it('applyDelaysUpdatesOnlyTargetsInOnePass', 0, () => {
      const originals: Array<ProxyNode> = [
        makeProxyNode('a', 0, true),
        makeProxyNode('b', 120, true),
        makeProxyNode('c', 0, true)
      ];
      const delays: Map<string, number> = new Map<string, number>();
      delays.set('a', 88);
      delays.set('c', -1);
      const next: Array<ProxyNode> = applyDelaysToNodes(originals, delays);

      expect(next.length).assertEqual(3);
      expect(next[0].delayMs).assertEqual(88);
      expect(next[0].alive).assertTrue();
      // Negative delay = probe failure.
      expect(next[2].delayMs).assertEqual(-1);
      expect(next[2].alive).assertFalse();
      // Untouched node keeps its identity and value.
      expect(next[1] === originals[1]).assertTrue();
      expect(next[1].delayMs).assertEqual(120);
      // Inputs are never mutated.
      expect(originals[0].delayMs).assertEqual(0);
      expect(originals[2].alive).assertTrue();
      // Changed nodes are fresh copies, not aliases of the originals.
      expect(next[0] === originals[0]).assertFalse();
    });

    it('applyDelaysWithNoMatchesReturnsSameValues', 0, () => {
      const originals: Array<ProxyNode> = [makeProxyNode('a', 10, true)];
      const next: Array<ProxyNode> = applyDelaysToNodes(originals, new Map<string, number>());
      expect(next.length).assertEqual(1);
      expect(next[0] === originals[0]).assertTrue();
    });

    // ---------- iter34a: chained batch summary counts OUTCOMES ----------

    it('batchSummaryCountsProbeOutcomesNotNodeNames', 0, () => {
      // CHAINED batch targets are structured `落地出口 | 机场 | 标签` names,
      // while the rendered rows carry PLAIN names. Re-counting the targets
      // against the plain rows matched zero nodes and pinned the caption at
      // `最近测速：0 / 49 可用` even when dozens of chains probed alive.
      const plainRows: Array<ProxyNode> = [
        makeProxyNode('V-TW 01', 0, true),
        makeProxyNode('V-TW 02', 0, true)
      ];
      const chainDelays: Map<string, number> = new Map<string, number>();
      chainDelays.set('203.0.113.7 | example-airport | V-TW 01', 120);
      chainDelays.set('203.0.113.7 | example-airport | V-TW 02', -1);
      const merged: Array<ProxyNode> = applyDelaysToNodes(plainRows, chainDelays);
      // Structured chain names never equal a plain ProxyNode.name: the direct
      // merge is a documented no-op (refreshProxyData's mirror owns this path).
      expect(merged[0] === plainRows[0]).assertTrue();
      expect(merged[1] === plainRows[1]).assertTrue();
      // The summary is derived from the probe results themselves instead.
      const probeResults: Array<number> = [120, -1, 0, 88, 45];
      expect(countPositiveDelays(probeResults)).assertEqual(3);
      expect(formatBatchPingSummary(3, 5)).assertEqual('最近测速：3 / 5 可用');
      expect(formatBatchPingSummary(35, 49)).assertEqual('最近测速：35 / 49 可用');
      // A genuinely dead pass still reports 0 — the fix only removes the
      // name-mismatch false zero.
      expect(formatBatchPingSummary(0, 49)).assertEqual('最近测速：0 / 49 可用');
    });

    // ---------- CoordinatorHelpers: resolveNotificationTargetProfile ----------

    it('notificationRouteKeepsActiveOnEmptyRequest', 0, () => {
      const profiles: Array<MuseAccountProfile> = [
        makeAccountProfile('m1'), makeAccountProfile('m2')
      ];
      const keep: NotificationProfileResolution =
        resolveNotificationTargetProfile(profiles, 'm1', '');
      expect(keep.targetProfileId).assertEqual('m1');
      expect(keep.shouldSwitch).assertFalse();
      expect(keep.missingTarget).assertFalse();
      // Requesting the already-active profile is a no-op, never a remount.
      const same: NotificationProfileResolution =
        resolveNotificationTargetProfile(profiles, 'm1', 'm1');
      expect(same.shouldSwitch).assertFalse();
      expect(same.missingTarget).assertFalse();
    });

    it('notificationRouteSwitchesToKnownProfile', 0, () => {
      const profiles: Array<MuseAccountProfile> = [
        makeAccountProfile('m1'), makeAccountProfile('m2')
      ];
      const target: NotificationProfileResolution =
        resolveNotificationTargetProfile(profiles, 'm1', 'm2');
      expect(target.targetProfileId).assertEqual('m2');
      expect(target.shouldSwitch).assertTrue();
      expect(target.missingTarget).assertFalse();
    });

    it('notificationRouteFlagsDeletedProfileAndStaysActive', 0, () => {
      const profiles: Array<MuseAccountProfile> = [
        makeAccountProfile('m1'), makeAccountProfile('m2')
      ];
      const deleted: NotificationProfileResolution =
        resolveNotificationTargetProfile(profiles, 'm1', 'gone');
      expect(deleted.targetProfileId).assertEqual('m1');
      expect(deleted.shouldSwitch).assertFalse();
      expect(deleted.missingTarget).assertTrue();
    });

    it('notificationRouteNeverInventsDeletedBeforeProfilesLoad', 0, () => {
      // Empty list = profiles not loaded yet: an unknown id must NOT be
      // reported as deleted (no misleading toast during cold start).
      const pending: NotificationProfileResolution =
        resolveNotificationTargetProfile([], 'm1', 'm2');
      expect(pending.targetProfileId).assertEqual('m1');
      expect(pending.shouldSwitch).assertFalse();
      expect(pending.missingTarget).assertFalse();
    });

    // ---------- display formatting: suppress brand-only spam ----------

    it('displaySuppressesBareBrandTitleOnlyEvent', 0, () => {
      // The user-reported bug: opening the chat clears the unread marker, the
      // title fallback fires "Muse" with no body, and the shade showed a bare
      // "Muse Web" row. That event must never be published.
      const bare: NotificationPayload = buildDisplayPayload('title', 'Muse', '', 'chat', 0);
      expect(isBrandOnlyEmptyTitle('Muse', '', 0, 'title')).assertTrue();
      expect(formatNotificationDisplay(bare).suppress).assertTrue();
      // Same for the legacy "Muse Web" placeholder title.
      expect(formatNotificationDisplay(
        buildDisplayPayload('title', 'Muse Web', '   ', 'chat', 0)).suppress).assertTrue();
      // Non-title sources are never suppressed (they carry real page events).
      expect(formatNotificationDisplay(
        buildDisplayPayload('websocket', 'Muse', '', 'chat', 0)).suppress).assertFalse();
      expect(isBrandOnlyEmptyTitle('Muse', '', 0, 'websocket')).assertFalse();
    });

    it('displayKeepsUnreadTitleEventWithInformativeBody', 0, () => {
      // "(3) Muse" with no body is real unread signal: never suppressed, and
      // the body must explain the unread count instead of saying "Muse Web".
      const unread: NotificationPayload = buildDisplayPayload('title', '(3) Muse', '', 'chat', 0);
      expect(isBrandOnlyEmptyTitle('(3) Muse', '', 0, 'title')).assertFalse();
      const formatted: FormattedNotificationContent = formatNotificationDisplay(unread);
      expect(formatted.suppress).assertFalse();
      expect(formatted.title).assertEqual('(3) Muse');
      expect(formatted.text).assertEqual('收到 3 条新消息，点击查看详情');
      expect(formatted.text.indexOf('Muse Web')).assertEqual(-1);
      // Explicit payload unread counts drive the same fallback.
      expect(formatNotificationDisplay(
        buildDisplayPayload('websocket', 'Muse', '', 'chat', 2)).text)
        .assertEqual('收到 2 条新消息，点击查看详情');
    });

    // ---------- display formatting: long-text upgrade ----------

    it('displaySelectsLongTextForRichPreview', 0, () => {
      const longBody: string = '我已经完成了你要求的代码审查，主要发现三处潜在的空指针风险，'
        + '另外还有两个命名不一致的问题需要确认。详细报告已经生成，点击查看完整内容。';
      const rich: NotificationPayload =
        buildDisplayPayload('websocket', 'Muse · 任务已完成', longBody, 'task', 0);
      const formatted: FormattedNotificationContent = formatNotificationDisplay(rich);
      expect(formatted.useLongText).assertTrue();
      expect(formatted.title).assertEqual('Muse · 任务已完成');
      expect(formatted.longText).assertEqual(longBody);
      expect(formatted.text.length <= 80).assertTrue();
      expect(formatted.briefText.length <= 48).assertTrue();
      expect(formatted.expandedTitle).assertEqual('Muse · 任务已完成');
      expect(formatted.longText.indexOf('Muse Web')).assertEqual(-1);
      expect(formatted.briefText.indexOf('Muse Web')).assertEqual(-1);
      expect(formatted.additionalText.indexOf('Muse Web')).assertEqual(-1);
      // A short single-line preview stays a compact basic-text row.
      const short: NotificationPayload =
        buildDisplayPayload('websocket', 'Muse · 新回复', '好的，马上处理', 'chat', 0);
      expect(formatNotificationDisplay(short).useLongText).assertFalse();
      // Multiline content always upgrades even when each line is short.
      expect(formatNotificationDisplay(
        buildDisplayPayload('websocket', 'Muse', '第一行\n第二行', 'chat', 0)).useLongText)
        .assertTrue();
    });

    // ---------- display formatting: sanitization / redaction ----------

    it('displayRedactsTokensAndControlCharacters', 0, () => {
      const dirty: string = 'Token mgst_ABC123-def 已过期\r\n请用 Bearer sk-live-42 重新登录\t'
        + '或访问 access_token=SECRET99 页面';
      const formatted: FormattedNotificationContent = formatNotificationDisplay(
        buildDisplayPayload('websocket', 'Muse · 登录提醒', dirty, 'system', 0));
      expect(formatted.longText.indexOf('mgst_')).assertEqual(-1);
      expect(formatted.longText.indexOf('sk-live-42')).assertEqual(-1);
      expect(formatted.longText.indexOf('SECRET99')).assertEqual(-1);
      expect(formatted.longText.indexOf('[REDACTED]')).assertLargerOrEqual(0);
      // Control chars become separators; the text stays one display line.
      expect(formatted.longText.indexOf('\n')).assertEqual(-1);
      expect(formatted.longText.indexOf('\r')).assertEqual(-1);
      expect(formatted.longText.indexOf('\t')).assertEqual(-1);
      // Pure helper honours the cap and marks truncation.
      const clamped: string = sanitizeNotificationDisplayText('x'.repeat(60), 16);
      expect(clamped.length).assertEqual(16);
      expect(clamped.charAt(15)).assertEqual('…');
      expect(sanitizeNotificationDisplayText('  a \n\n b  ', 100)).assertEqual('a b');
      expect(sanitizeNotificationDisplayText('', 100)).assertEqual('');
    });

    // ---------- display formatting: kind-aware fallbacks ----------

    it('displayKindFallbacksAreInformative', 0, () => {
      const approval: FormattedNotificationContent = formatNotificationDisplay(
        buildDisplayPayload('websocket', 'Muse', '', 'approval', 0));
      expect(approval.title).assertEqual('Muse · 需要确认');
      expect(approval.text).assertEqual('有一项操作等待你的确认，点击查看详情');
      const task: FormattedNotificationContent = formatNotificationDisplay(
        buildDisplayPayload('websocket', 'Muse', '', 'task', 0));
      expect(task.title).assertEqual('Muse · 任务更新');
      expect(task.text).assertEqual('后台任务状态已更新，点击查看结果');
      const chat: FormattedNotificationContent = formatNotificationDisplay(
        buildDisplayPayload('websocket', 'Muse', '', 'chat', 0));
      expect(chat.title).assertEqual('Muse · 新回复');
      expect(chat.text).assertEqual('收到一条新回复，点击进入会话查看');
      const system: FormattedNotificationContent = formatNotificationDisplay(
        buildDisplayPayload('websocket', 'Muse', '', 'system', 0));
      expect(system.title).assertEqual('Muse');
      expect(system.text).assertEqual('点击查看最新状态');
      // Multiple unread chat messages upgrade the title with the count.
      expect(formatNotificationDisplay(
        buildDisplayPayload('websocket', 'Muse', '', 'chat', 4)).title)
        .assertEqual('Muse · 4 条未读消息');
      // Every fallback body is real text — never the old placeholder.
      expect(approval.text.indexOf('Muse Web')).assertEqual(-1);
      expect(task.text.indexOf('Muse Web')).assertEqual(-1);
      expect(chat.text.indexOf('Muse Web')).assertEqual(-1);
      expect(system.text.indexOf('Muse Web')).assertEqual(-1);
    });

    it('displayAdditionalTextIsCleanProfileBadge', 0, () => {
      expect(formatNotificationDisplay(
        buildDisplayPayload('websocket', 'Muse', 'hi', 'chat', 0, 'm1')).additionalText)
        .assertEqual('m1');
      // Overlong profile ids fall back to the short brand label, never junk.
      expect(formatNotificationDisplay(
        buildDisplayPayload('websocket', 'Muse', 'hi', 'chat', 0,
          'profile-with-a-very-long-id')).additionalText).assertEqual('Muse');
      // No profile at all falls back to the short brand label.
      expect(formatNotificationDisplay(
        buildDisplayPayload('websocket', 'Muse', 'hi', 'chat', 0, '')).additionalText)
        .assertEqual('Muse');
    });
  });
}
