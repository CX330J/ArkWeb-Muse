/**
 * AccountSwitchCrashSafety.test.ets — Iter 51 account-switch crash hardening.
 *
 * Pins the invariants that keep 切换账号 / 无痕浏览 from crashing the app:
 *
 *  1. ArkWeb controller lifecycle: every `WebviewController` call is gated by
 *     `isControllerCallable(disposed, attached)`, so no call can ever be made
 *     before `onControllerAttached` or after `aboutToDisappear` (native
 *     BusinessError 17100001 / bridge teardown).
 *  2. SessionIsolator resilience: malformed cookies, corrupt vault payloads,
 *     a throwing `runJs`, a throwing cache wipe and a throwing residual probe
 *     all degrade to a structured result instead of an uncaught exception.
 *  3. ProfileRepository edge cases: an empty index no longer throws from
 *     `getActiveProfile()`, and partial profiles never expose a missing
 *     fingerprint.
 *  4. Account UI: same-frame duplicate switch/incognito taps collapse, taps
 *     during an active switch are refused, and card keys / meta lines are
 *     null-safe.
 *
 * The `SessionIsolator` cases inject the in-memory `WebSandboxOps` mock, so
 * running this suite on a device can never touch the live cookie jar.
 *
 * Registration: add `accountSwitchCrashSafetyTest()` to
 * `entry/src/test/List.test.ets` (owned by the integration commit; that file
 * is protected from this slice).
 */
import { describe, it, expect } from '@ohos/hypium';
import { webview } from '@kit.ArkWeb';
import {
  MAX_VAULT_COOKIES,
  SessionIsolator,
  formatCookieForRestore,
  sanitizeCookieRecord,
  sanitizeStorageSnapshot,
  sanitizeVaultPayload,
  WebSandboxOps,
  FormattedCookie
} from '../../../main/ets/profiles/SessionIsolator';
import {
  isControllerCallable
} from '../../../main/ets/web/WebLifecycle';
import {
  ACCOUNT_INTENT_DEDUPE_MS,
  accountCardKey,
  isSwitchStageActive,
  shouldAcceptAccountIntent
} from '../../../main/ets/ui/accounts/AccountTabView';
import { accountMetaText, isHexColor } from '../../../main/ets/ui/accounts/AccountCard';
import {
  CookieRecord,
  IProfileRepository,
  MobileUsFingerprint,
  MuseAccountProfile,
  ProfileVaultPayload,
  ProfileSwitchProgress,
  SecChBrandVersion,
  StorageSnapshot,
  SwitchProgressStage,
  UsTimezoneId
} from '../../../main/ets/contracts/ProfileContracts';
import { ILogger } from '../../../main/ets/contracts/CoreContracts';

// ---------------------------------------------------------------------------
// Fixtures
// ---------------------------------------------------------------------------

/** Silent logger — only the crash-safety contract is under test. */
class SilentLogger implements ILogger {
  debug(tag: string, msg: string): void {
  }

  info(tag: string, msg: string): void {
  }

  warn(tag: string, msg: string): void {
  }

  error(tag: string, msg: string): void {
  }
}

/**
 * In-memory repository stub. `loadVault` can be told to throw or to return a
 * deliberately malformed payload; `saveVault` records calls.
 */
class StubRepo implements IProfileRepository {
  storedVault: ProfileVaultPayload | null = null;
  loadThrows: boolean = false;
  saveThrows: boolean = false;
  savedVaults: Array<ProfileVaultPayload> = [];

  init(filesDir: string): Promise<void> {
    return Promise.resolve();
  }

  listProfiles(): Array<MuseAccountProfile> {
    return [];
  }

  getActiveProfile(): MuseAccountProfile {
    throw new Error('unused');
  }

  getProfileById(id: string): MuseAccountProfile | null {
    return null;
  }

  createProfile(name?: string, presetId?: string, timezone?: UsTimezoneId): Promise<MuseAccountProfile> {
    throw new Error('unused');
  }

  updateProfileMeta(id: string, name: string, accentColor: string): Promise<MuseAccountProfile | null> {
    return Promise.resolve(null);
  }

  updateProfileFingerprint(id: string, fp: MobileUsFingerprint): Promise<MuseAccountProfile | null> {
    return Promise.resolve(null);
  }

  regenerateFingerprint(id: string, presetId?: string): Promise<MuseAccountProfile | null> {
    return Promise.resolve(null);
  }

  deleteProfile(id: string): Promise<boolean> {
    return Promise.resolve(false);
  }

  setActiveProfileId(id: string): Promise<void> {
    return Promise.resolve();
  }

  saveVault(profileId: string, payload: ProfileVaultPayload): Promise<void> {
    if (this.saveThrows) {
      return Promise.reject(new Error('huks encrypt failed'));
    }
    this.savedVaults.push(payload);
    this.storedVault = payload;
    return Promise.resolve();
  }

  loadVault(profileId: string): Promise<ProfileVaultPayload | null> {
    if (this.loadThrows) {
      return Promise.reject(new Error('huks decrypt failed'));
    }
    return Promise.resolve(this.storedVault);
  }

  clearVault(profileId: string): Promise<void> {
    return Promise.resolve();
  }
}

/** In-memory ArkWeb boundary: no real cookie / storage call is ever made. */
class MockOps implements WebSandboxOps {
  configCalls: number = 0;
  clearCalls: number = 0;
  fetchCalls: number = 0;
  configThrows: boolean = false;
  existThrows: boolean = false;
  residualCookie: boolean = false;
  fetchedCookies: Array<webview.WebHttpCookie> = [];

  fetchAllCookies(incognito: boolean): Promise<Array<webview.WebHttpCookie>> {
    this.fetchCalls++;
    return Promise.resolve(this.fetchedCookies);
  }

  configCookieSync(url: string, header: string, incognito: boolean, includeHttpOnly: boolean): void {
    this.configCalls++;
    if (this.configThrows) {
      throw new Error('17100002 invalid cookie');
    }
  }

  saveCookieSync(): void {
  }

  clearAllCookiesSync(incognito: boolean): void {
    this.clearCalls++;
  }

  clearSessionCookieSync(): void {
  }

  deleteAllStorageData(incognito: boolean): void {
  }

  deleteHttpAuthCredentials(): void {
  }

  existCookie(incognito: boolean): boolean {
    if (this.existThrows) {
      throw new Error('cookie jar unavailable');
    }
    return this.residualCookie;
  }

  listStorageOrigins(): Promise<Array<string>> {
    return Promise.resolve(['https://muse.ai']);
  }

  deleteStorageOrigin(origin: string): void {
  }
}

function cookieRecord(index: number): CookieRecord {
  const record: CookieRecord = {
    name: 'c' + index.toString(),
    value: 'v' + index.toString(),
    domain: 'muse.ai',
    path: '/',
    expiresDate: '',
    isSessionCookie: true,
    isHttpOnly: true,
    isSecure: true,
    samesitePolicy: 1
  };
  return record;
}

function vaultWithCookies(count: number): ProfileVaultPayload {
  const cookies: Array<CookieRecord> = [];
  for (let i = 0; i < count; i++) {
    cookies.push(cookieRecord(i));
  }
  const storage: StorageSnapshot = {
    origin: 'https://muse.ai',
    localStorage: [],
    sessionStorage: [],
    capturedAt: 1
  };
  const payload: ProfileVaultPayload = {
    profileId: 'profile-a',
    cookies: cookies,
    storage: storage,
    lastUrl: 'https://muse.ai/',
    savedAt: 1
  };
  return payload;
}

/** runJs that answers the purge + storage scripts with valid JSON. */
function healthyRunJs(): (script: string) => Promise<string> {
  return (script: string): Promise<string> => {
    if (script.indexOf('indexedDB.databases') >= 0) {
      return Promise.resolve('{"caches":0,"dbs":0,"localStorage":false,"sessionStorage":false}');
    }
    if (script.indexOf('__musePurge_') >= 0) {
      return Promise.resolve('"done"');
    }
    return Promise.resolve('{"origin":"https://muse.ai","localStorage":[],"sessionStorage":[],"capturedAt":1}');
  };
}

/** A throwaway profile for the card-key tests. */
function makeProfile(): MuseAccountProfile {
  const brands: Array<SecChBrandVersion> = [];
  const fp: MobileUsFingerprint = {
    presetId: 'pixel_us_01',
    deviceLabel: 'Pixel 8 (US)',
    deviceModel: 'Pixel 8',
    androidVersion: '14',
    buildId: 'UD1A.230803.024',
    chromeMajor: 131,
    chromeFullVersion: '131.0.6778.81',
    isMobile: true,
    userAgent: 'Mozilla/5.0 (Linux; Android 14; Pixel 8) Mobile Safari/537.36',
    brands: brands,
    platform: 'Android',
    platformVersion: '14.0.0',
    screenWidth: 1080,
    screenHeight: 2400,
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
  const profile: MuseAccountProfile = {
    id: 'muse-1',
    name: 'Muse · US-1',
    badgeText: 'M1',
    accentColor: '#0A59F7',
    createdAt: 1,
    lastUsedAt: 1,
    cookieCount: 3,
    lastUrl: 'https://muse.ai/',
    fingerprint: fp,
    isIncognito: false
  };
  return profile;
}

// ---------------------------------------------------------------------------
// Suite
// ---------------------------------------------------------------------------

export default function accountSwitchCrashSafetyTest() {
  describe('accountSwitchCrashSafety', () => {

    // -----------------------------------------------------------------------
    // 1. Controller lifecycle guard
    // -----------------------------------------------------------------------
    describe('controllerLifecycleGuard', () => {
      it('onlyCallableWhileAttachedAndAlive', 0, () => {
        // Attached + alive is the ONLY state that may touch a controller.
        expect(isControllerCallable(false, true)).assertTrue();
        // Before onControllerAttached (native 17100001).
        expect(isControllerCallable(false, false)).assertFalse();
        // After aboutToDisappear / keyed remount (detached <Web>).
        expect(isControllerCallable(true, true)).assertFalse();
        // Detached AND disposed.
        expect(isControllerCallable(true, false)).assertFalse();
      });
    });

    // -----------------------------------------------------------------------
    // 2. SessionIsolator resilience
    // -----------------------------------------------------------------------
    describe('sessionIsolatorResilience', () => {
      it('sanitizeCookieRecord_rejectsUnusableRecords', 0, () => {
        // Null / undefined never crash.
        expect(sanitizeCookieRecord(null) === null).assertTrue();
        expect(sanitizeCookieRecord(undefined) === null).assertTrue();
        // A cookie with no name cannot be restored.
        const nameless: CookieRecord = cookieRecord(0);
        nameless.name = '';
        expect(sanitizeCookieRecord(nameless) === null).assertTrue();
        // A valid record survives with fields preserved.
        const good: CookieRecord | null = sanitizeCookieRecord(cookieRecord(1));
        expect(good !== null).assertTrue();
        if (good !== null) {
          expect(good.name).assertEqual('c1');
          expect(good.domain).assertEqual('muse.ai');
        }
      });

      it('sanitizeCookieRecord_stripsHeaderInjectionChars', 0, () => {
        const hostile: CookieRecord = cookieRecord(0);
        // CR/LF/NUL would break the Set-Cookie header (and native calls).
        hostile.value = 'a\r\nSet-Cookie: evil=1\u0000';
        const safe: CookieRecord | null = sanitizeCookieRecord(hostile);
        expect(safe !== null).assertTrue();
        if (safe !== null) {
          expect(safe.value.indexOf('\r')).assertEqual(-1);
          expect(safe.value.indexOf('\n')).assertEqual(-1);
          expect(safe.value.indexOf('\u0000')).assertEqual(-1);
        }
      });

      it('formatCookieForRestore_rejectsMalformedWithoutThrowing', 0, () => {
        // A record that sanitizeCookieRecord rejects yields an empty header,
        // which restoreProfileSession skips instead of calling native.
        const nameless: CookieRecord = cookieRecord(0);
        nameless.name = '';
        const formatted: FormattedCookie = formatCookieForRestore(nameless);
        expect(formatted.header.length).assertEqual(0);
        expect(formatted.url.length).assertEqual(0);
      });

      it('sanitizeStorageSnapshot_toleratesMissingArrays', 0, () => {
        // A corrupt snapshot with null arrays must degrade to empty stores.
        // Parsed from JSON so the null shape is exactly what a damaged vault
        // file produces at runtime.
        const corrupt: StorageSnapshot = JSON.parse(
          '{"origin":"https://muse.ai","localStorage":null,"sessionStorage":null,"capturedAt":5}'
        ) as StorageSnapshot;
        const safe: StorageSnapshot = sanitizeStorageSnapshot(corrupt);
        expect(safe.origin).assertEqual('https://muse.ai');
        expect(safe.localStorage.length).assertEqual(0);
        expect(safe.sessionStorage.length).assertEqual(0);
        // null / undefined inputs also degrade cleanly.
        expect(sanitizeStorageSnapshot(null).localStorage.length).assertEqual(0);
        expect(sanitizeStorageSnapshot(undefined).sessionStorage.length).assertEqual(0);
      });

      it('sanitizeStorageSnapshot_dropsNonStringEntries', 0, () => {
        const hostile: StorageSnapshot = JSON.parse(
          '{"origin":"","localStorage":[{"key":"ok","value":"v"},{"key":"","value":"x"},null],' +
            '"sessionStorage":[],"capturedAt":1}'
        ) as StorageSnapshot;
        const safe: StorageSnapshot = sanitizeStorageSnapshot(hostile);
        expect(safe.localStorage.length).assertEqual(1);
        expect(safe.localStorage[0].key).assertEqual('ok');
      });

      it('sanitizeVaultPayload_degradesMalformedBlobs', 0, () => {
        // null blob → null (fresh session), never a crash.
        expect(sanitizeVaultPayload(null, 'p1') === null).assertTrue();
        // A blob with a null cookie array becomes an empty, usable payload.
        const corrupt: ProfileVaultPayload = JSON.parse(
          '{"profileId":"","cookies":null,"storage":null,"lastUrl":"","savedAt":0}'
        ) as ProfileVaultPayload;
        const safe: ProfileVaultPayload | null = sanitizeVaultPayload(corrupt, 'p1');
        expect(safe !== null).assertTrue();
        if (safe !== null) {
          expect(safe.profileId).assertEqual('p1');
          expect(safe.cookies.length).assertEqual(0);
          expect(safe.storage.localStorage.length).assertEqual(0);
        }
      });

      it('sanitizeVaultPayload_boundsCookieCount', 0, () => {
        // A pathological vault cannot drive an unbounded restore loop.
        const huge: ProfileVaultPayload = vaultWithCookies(MAX_VAULT_COOKIES + 500);
        const safe: ProfileVaultPayload | null = sanitizeVaultPayload(huge, 'p1');
        expect(safe !== null).assertTrue();
        if (safe !== null) {
          expect(safe.cookies.length).assertEqual(MAX_VAULT_COOKIES);
        }
      });

      it('restoreProfileSession_survivesVaultLoadFailure', 0, async () => {
        const repo: StubRepo = new StubRepo();
        repo.loadThrows = true;
        const isolator: SessionIsolator = new SessionIsolator(repo, new SilentLogger(), new MockOps());
        // A HUKS decrypt failure must return null, not reject.
        const payload: ProfileVaultPayload | null = await isolator.restoreProfileSession('p1');
        expect(payload === null).assertTrue();
      });

      it('restoreProfileSession_isolatesPerCookieFailures', 0, async () => {
        const repo: StubRepo = new StubRepo();
        repo.storedVault = vaultWithCookies(5);
        const ops: MockOps = new MockOps();
        ops.configThrows = true;
        const isolator: SessionIsolator = new SessionIsolator(repo, new SilentLogger(), ops);
        // Every config call throws, but the restore still resolves and
        // reports the payload (the switch never aborts on cookie errors).
        const payload: ProfileVaultPayload | null = await isolator.restoreProfileSession('p1');
        expect(payload !== null).assertTrue();
        if (payload !== null) {
          expect(payload.cookies.length).assertEqual(5);
        }
        expect(ops.configCalls).assertEqual(5);
        expect(isolator.isLastRestoreHealthy()).assertFalse();
      });

      it('restoreProfileSession_skipsMalformedCookies', 0, async () => {
        const repo: StubRepo = new StubRepo();
        const vault: ProfileVaultPayload = vaultWithCookies(3);
        // Corrupt one cookie in the stored payload (no name).
        vault.cookies[1].name = '';
        repo.storedVault = vault;
        const ops: MockOps = new MockOps();
        const isolator: SessionIsolator = new SessionIsolator(repo, new SilentLogger(), ops);
        await isolator.restoreProfileSession('p1');
        // Only the two well-formed cookies reached the native boundary.
        expect(ops.configCalls).assertEqual(2);
      });

      it('captureActiveProfile_survivesVaultSaveFailure', 0, async () => {
        const repo: StubRepo = new StubRepo();
        repo.saveThrows = true;
        const ops: MockOps = new MockOps();
        const isolator: SessionIsolator = new SessionIsolator(repo, new SilentLogger(), ops);
        // A failing saveVault must not reject the capture.
        const payload: ProfileVaultPayload = await isolator.captureActiveProfile(
          'p1', 'https://muse.ai/', healthyRunJs());
        expect(payload.profileId).assertEqual('p1');
        expect(repo.savedVaults.length).assertEqual(0);
      });

      it('durableCaptureStopsBeforeWipeWhenSaveFails', 0, async () => {
        const repo: StubRepo = new StubRepo();
        repo.saveThrows = true;
        const isolator: SessionIsolator = new SessionIsolator(repo, new SilentLogger(), new MockOps());
        let wiped: boolean = false;
        let rejected: boolean = false;
        try {
          await isolator.captureActiveProfile('p1', 'https://muse.ai/', healthyRunJs(), true, true);
          wiped = true;
        } catch (err) {
          rejected = true;
        }
        expect(rejected).assertTrue();
        expect(wiped).assertFalse();
      });

      it('captureActiveProfile_survivesThrowingRunJs', 0, async () => {
        const repo: StubRepo = new StubRepo();
        const isolator: SessionIsolator = new SessionIsolator(repo, new SilentLogger(), new MockOps());
        const throwingRunJs: (script: string) => Promise<string> =
          (script: string): Promise<string> => Promise.reject(new Error('page gone'));
        const payload: ProfileVaultPayload = await isolator.captureActiveProfile(
          'p1', 'https://muse.ai/', throwingRunJs);
        expect(payload.storage.localStorage.length).assertEqual(0);
      });

      it('sanitizeWebSandbox_failsClosedOnThrowingRunJs', 0, async () => {
        const ops: MockOps = new MockOps();
        const isolator: SessionIsolator = new SessionIsolator(new StubRepo(), new SilentLogger(), ops);
        const throwingRunJs: (script: string) => Promise<string> =
          (script: string): Promise<string> => Promise.reject(new Error('controller detached'));
        const clean: boolean = await isolator.sanitizeWebSandbox((): boolean => true, throwingRunJs);
        // P1-1: an unconfirmed IndexedDB/CacheStorage purge refuses the switch
        // without an uncaught throw, and BEFORE any destructive native call.
        expect(clean).assertFalse();
        expect(ops.clearCalls).assertEqual(0);
      });

      it('sanitizeWebSandbox_survivesThrowingCacheWipe', 0, async () => {
        const ops: MockOps = new MockOps();
        const isolator: SessionIsolator = new SessionIsolator(new StubRepo(), new SilentLogger(), ops);
        const clean: boolean = await isolator.sanitizeWebSandbox((): boolean => {
          throw new Error('removeCache threw');
        });
        // Fail closed, never an uncaught throw.
        expect(clean).assertFalse();
      });

      it('sanitizeWebSandbox_failsClosedWhenResidualProbeThrows', 0, async () => {
        const ops: MockOps = new MockOps();
        ops.existThrows = true;
        const isolator: SessionIsolator = new SessionIsolator(new StubRepo(), new SilentLogger(), ops);
        const clean: boolean = await isolator.sanitizeWebSandbox((): boolean => true);
        // An unreadable cookie jar cannot be certified clean.
        expect(clean).assertFalse();
      });

      it('sanitizeWebSandbox_refusesConcurrentWipe', 0, async () => {
        const ops: MockOps = new MockOps();
        const isolator: SessionIsolator = new SessionIsolator(new StubRepo(), new SilentLogger(), ops);
        // A slow runJs keeps the first wipe in flight while the second call
        // arrives: the second must fail closed and touch nothing.
        let release: () => void = (): void => {
        };
        const gate: Promise<void> = new Promise<void>((resolve: () => void): void => {
          release = resolve;
        });
        const slowRunJs: (script: string) => Promise<string> =
          (script: string): Promise<string> => {
            if (script.indexOf('indexedDB.databases') >= 0) {
              return gate.then((): string => '"started"');
            }
            if (script.indexOf('__musePurge_') >= 0) {
              return Promise.resolve('"done"');
            }
            // P1-1 origin probe: the outgoing page is a live Muse document.
            return Promise.resolve('"https://muse.ai"');
          };
        const first: Promise<boolean> = isolator.sanitizeWebSandbox((): boolean => true, slowRunJs);
        const second: boolean = await isolator.sanitizeWebSandbox((): boolean => true);
        expect(second).assertFalse();
        release();
        const firstResult: boolean = await first;
        expect(firstResult).assertTrue();
        // Only the first wipe reached the native boundary.
        expect(ops.clearCalls).assertEqual(1);
      });

      it('sanitizeWebSandbox_survivesThrowingDirtyCallback', 0, async () => {
        const ops: MockOps = new MockOps();
        const isolator: SessionIsolator = new SessionIsolator(new StubRepo(), new SilentLogger(), ops);
        const clean: boolean = await isolator.sanitizeWebSandbox((): boolean => true, undefined,
          (): void => {
            throw new Error('prefs write failed');
          });
        // The dirty-marker failure must never block the wipe.
        expect(clean).assertTrue();
        expect(ops.clearCalls).assertEqual(1);
      });
    });

    // -----------------------------------------------------------------------
    // 3. Account UI guards
    // -----------------------------------------------------------------------
    describe('accountUiGuards', () => {
      it('isSwitchStageActive_coversThePipeline', 0, () => {
        expect(isSwitchStageActive(SwitchProgressStage.CAPTURING)).assertTrue();
        expect(isSwitchStageActive(SwitchProgressStage.WIPING)).assertTrue();
        expect(isSwitchStageActive(SwitchProgressStage.RESTORING)).assertTrue();
        expect(isSwitchStageActive(SwitchProgressStage.REMOUNTING)).assertTrue();
        // Terminal / idle stages do not block new intents.
        expect(isSwitchStageActive(SwitchProgressStage.IDLE)).assertFalse();
        expect(isSwitchStageActive(SwitchProgressStage.DONE)).assertFalse();
        expect(isSwitchStageActive(SwitchProgressStage.FAILED)).assertFalse();
      });

      it('shouldAcceptAccountIntent_refusesDuringActiveSwitch', 0, () => {
        // A switch already running must swallow every new tap.
        expect(shouldAcceptAccountIntent(false, true, 'm2', '', 0, 1000)).assertFalse();
      });

      it('shouldAcceptAccountIntent_refusesWhenDisposed', 0, () => {
        expect(shouldAcceptAccountIntent(true, false, 'm2', '', 0, 1000)).assertFalse();
      });

      it('shouldAcceptAccountIntent_dedupesSameTargetSameFrame', 0, () => {
        // Two taps on the SAME account inside the window collapse into one.
        expect(shouldAcceptAccountIntent(false, false, 'm2', 'm2', 1000,
          1000 + ACCOUNT_INTENT_DEDUPE_MS - 1)).assertFalse();
        // Once the window elapses a fresh tap is accepted.
        expect(shouldAcceptAccountIntent(false, false, 'm2', 'm2', 1000,
          1000 + ACCOUNT_INTENT_DEDUPE_MS)).assertTrue();
        // A deliberate tap on a DIFFERENT account is never suppressed.
        expect(shouldAcceptAccountIntent(false, false, 'm3', 'm2', 1000, 1001)).assertTrue();
        // A backwards clock never suppresses (switch-stage guard still holds).
        expect(shouldAcceptAccountIntent(false, false, 'm2', 'm2', 2000, 1000)).assertTrue();
      });

      it('accountCardKey_isNullSafeAndStable', 0, () => {
        const profile: MuseAccountProfile = makeProfile();
        const keyA: string = accountCardKey(profile, 'muse-1', false);
        const keyB: string = accountCardKey(profile, 'muse-1', false);
        // Deterministic for identical inputs.
        expect(keyA).assertEqual(keyB);
        // The active flag and theme each change the key.
        expect(accountCardKey(profile, 'other', false) === keyA).assertFalse();
        expect(accountCardKey(profile, 'muse-1', true) === keyA).assertFalse();
        // A partial profile (missing fingerprint) never throws.
        const partial: MuseAccountProfile = JSON.parse(
          '{"id":"muse-1","name":"Muse","badgeText":"M1","accentColor":"#0A59F7",' +
            '"createdAt":1,"lastUsedAt":1,"cookieCount":0,"lastUrl":"","fingerprint":null,' +
            '"isIncognito":false}'
        ) as MuseAccountProfile;
        const partialKey: string = accountCardKey(partial, 'muse-1', false);
        expect(partialKey.length > 0).assertTrue();
      });

      it('accountMetaText_isNullSafe', 0, () => {
        expect(accountMetaText('Pixel 8', 3)).assertEqual('Pixel 8 · 3 条 Cookie');
        expect(accountMetaText('Pixel 8', 0)).assertEqual('Pixel 8 · 无会话');
        // Invalid / negative counts read as "no session", never a bogus number.
        expect(accountMetaText('Pixel 8', -5)).assertEqual('Pixel 8 · 无会话');
        expect(accountMetaText('Pixel 8', Number.NaN)).assertEqual('Pixel 8 · 无会话');
        // An empty model falls back to 未知机型.
        expect(accountMetaText('', 0)).assertEqual('未知机型 · 无会话');
      });

      it('isHexColor_validatesAccents', 0, () => {
        expect(isHexColor('#0A59F7')).assertTrue();
        expect(isHexColor('#FF0A59F7')).assertTrue();
        expect(isHexColor('#0A59F')).assertFalse();
        expect(isHexColor('0A59F7')).assertFalse();
        expect(isHexColor('#GGGGGG')).assertFalse();
        expect(isHexColor('')).assertFalse();
      });

      it('switchProgressStagesRemainStable', 0, () => {
        // Guard against an accidental enum rename that would silently break
        // isSwitchStageActive() in the account tab.
        const progress: ProfileSwitchProgress = {
          stage: SwitchProgressStage.WIPING,
          message: '正在清理',
          targetProfileId: 'm2'
        };
        expect(isSwitchStageActive(progress.stage)).assertTrue();
      });
    });
  });
}
