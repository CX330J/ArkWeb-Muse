/**
 * PrivacyIsolation.test.ets — P1-4 purge-script contract.
 *
 * `WebStorage.deleteAllData` and cookie clearing do NOT touch CacheStorage or
 * IndexedDB, so a profile switch used to leave the previous account's cached
 * API responses and IndexedDB records readable to the next account. The
 * injected purge script is pinned structurally here (it cannot run in the
 * local JSVM because it needs a real page realm):
 *  - deletes every CacheStorage entry;
 *  - enumerates + deletes every IndexedDB database (Chromium databases());
 *  - defensively clears localStorage / sessionStorage;
 *  - always resolves with a bounded watchdog and never throws.
 *
 * Mirrored pair: entry/src/test/PrivacyIsolation.test.ets and
 * entry/src/ohosTest/ets/test/PrivacyIsolation.test.ets — keep both in sync;
 * only the import paths differ.
 */
import { describe, it, expect } from '@ohos/hypium';
import { webview } from '@kit.ArkWeb';
import {
  AUTHENTICATED_VAULT_COOKIE_THRESHOLD,
  buildIndexedDbAndCachePurgeScript,
  buildPurgeCompletionPollScript,
  buildStorageRestoreScript,
  SessionIsolator,
  shouldSkipSuspiciousEmptyVaultOverwrite,
  WebSandboxOps
} from '../../../main/ets/profiles/SessionIsolator';
import { escapeJsStringLiteral } from '../../../main/ets/fingerprint/FingerprintScriptBuilder';
import {
  CookieRecord,
  IProfileRepository,
  MobileUsFingerprint,
  MuseAccountProfile,
  ProfileVaultPayload,
  StorageSnapshot,
  UsTimezoneId
} from '../../../main/ets/contracts/ProfileContracts';
import { ILogger } from '../../../main/ets/contracts/CoreContracts';
import { redactSensitiveText } from '../../../main/ets/core/logging/SafeLogger';

/**
 * One literal backslash, built without a source-level escape sequence so the
 * assertion strings survive any editor/tool escaping of `\\`.
 */
const BACKSLASH: string = String.fromCodePoint(0x5C);

/**
 * Minimal IProfileRepository stub: sanitizeWebSandbox() never touches the
 * repository, so unused members fail loudly if that contract ever changes.
 */
class StubProfileRepository implements IProfileRepository {
  /** Vault returned by loadVault() and mutated by saveVault() in tests. */
  storedVault: ProfileVaultPayload | null = null;
  /** Every payload passed to saveVault(), in order. */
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
    this.savedVaults.push(payload);
    this.storedVault = payload;
    return Promise.resolve();
  }

  loadVault(profileId: string): Promise<ProfileVaultPayload | null> {
    return Promise.resolve(this.storedVault);
  }

  clearVault(profileId: string): Promise<void> {
    return Promise.resolve();
  }
}

/** Silent ILogger stub — the purge contract is the only thing under test. */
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
 * Iter 44B P0: in-memory `WebSandboxOps`. Every destructive ArkWeb call the
 * isolator makes is recorded here instead of touching the live shared jar, so
 * running this suite on a device can NEVER wipe the user's session.
 */
class MockWebSandboxOps implements WebSandboxOps {
  clearAllCalls: number = 0;
  clearSessionCalls: number = 0;
  deleteStorageCalls: number = 0;
  deleteAuthCalls: number = 0;
  saveCalls: number = 0;
  configCalls: number = 0;
  fetchCalls: number = 0;
  lastClearIncognito: boolean = true;
  residualCookie: boolean = false;
  fetchedCookies: Array<webview.WebHttpCookie> = [];

  fetchAllCookies(incognito: boolean): Promise<Array<webview.WebHttpCookie>> {
    this.fetchCalls++;
    return Promise.resolve(this.fetchedCookies);
  }

  configCookieSync(url: string, header: string, incognito: boolean,
    includeHttpOnly: boolean): void {
    this.configCalls++;
  }

  saveCookieSync(): void {
    this.saveCalls++;
  }

  clearAllCookiesSync(incognito: boolean): void {
    this.clearAllCalls++;
    this.lastClearIncognito = incognito;
  }

  clearSessionCookieSync(): void {
    this.clearSessionCalls++;
  }

  deleteAllStorageData(incognito: boolean): void {
    this.deleteStorageCalls++;
  }

  deleteHttpAuthCredentials(): void {
    this.deleteAuthCalls++;
  }

  existCookie(incognito: boolean): boolean {
    return this.residualCookie;
  }

  listCalls: number = 0;
  listFails: boolean = false;
  deleteOriginFails: boolean = false;
  storageOrigins: Array<string> = ['https://muse.ai', 'resource://rawfile'];
  deletedOrigins: Array<string> = [];

  listStorageOrigins(): Promise<Array<string>> {
    this.listCalls++;
    if (this.listFails) {
      return Promise.reject(new Error('origin list unavailable'));
    }
    return Promise.resolve(this.storageOrigins);
  }

  deleteStorageOrigin(origin: string): void {
    if (this.deleteOriginFails) {
      throw new Error('17100011 invalid origin');
    }
    this.deletedOrigins.push(origin);
  }
}

/**
 * P1-1: answers like a live page on `origin`. The origin probe returns the
 * JSON-quoted origin, the guarded purge returns "started" only for that
 * origin, and the completion poll returns `pollState`.
 */
function pageRunJs(origin: string, pollState: string, scripts: Array<string>): (script: string) => Promise<string> {
  return (script: string): Promise<string> => {
    scripts.push(script);
    if (script.indexOf('return "started";') >= 0) {
      return Promise.resolve(script.indexOf('!=="' + origin + '"') >= 0 ? '"started"' : '"wrong-origin"');
    }
    if (script.indexOf('__musePurge_') >= 0) {
      return Promise.resolve(pollState);
    }
    return Promise.resolve(JSON.stringify(origin));
  };
}

/** Records the order of the dirty callback vs. the first destructive wipe. */
class OrderTrackingOps extends MockWebSandboxOps {
  events: Array<string> = [];

  clearAllCookiesSync(incognito: boolean): void {
    this.events.push('clear');
    super.clearAllCookiesSync(incognito);
  }
}

/** Builds one typed CookieRecord (test fixture). */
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

/** Builds a typed vault payload holding `count` cookies. */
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

/** A runJs that returns an empty but well-formed storage snapshot. */
function emptyStorageRunJs(): (script: string) => Promise<string> {
  return (script: string): Promise<string> =>
    Promise.resolve('{"origin":"https://muse.ai","localStorage":[],"sessionStorage":[],"capturedAt":1}');
}

export default function privacyIsolationTest() {
  describe('privacyIsolation', () => {
    describe('indexedDbAndCachePurgeScript', () => {
      it('deletesEveryCacheStorageEntry', 0, () => {
        const js: string = buildIndexedDbAndCachePurgeScript();
        expect(js.indexOf('typeof window.caches.keys==="function"')).assertLargerOrEqual(0);
        expect(js.indexOf('window.caches.keys()')).assertLargerOrEqual(0);
        expect(js.indexOf('window.caches.delete(k)')).assertLargerOrEqual(0);
        expect(js.indexOf('CACHES++')).assertLargerOrEqual(0);
      });

      it('enumeratesAndDeletesEveryIndexedDbDatabase', 0, () => {
        const js: string = buildIndexedDbAndCachePurgeScript();
        expect(js.indexOf('typeof window.indexedDB.databases==="function"'))
          .assertLargerOrEqual(0);
        expect(js.indexOf('window.indexedDB.databases()')).assertLargerOrEqual(0);
        expect(js.indexOf('window.indexedDB.deleteDatabase(name)')).assertLargerOrEqual(0);
        // onsuccess/onerror/onblocked all settle so the promise never hangs.
        expect(js.indexOf('req.onsuccess=function(){DBS++;res();}')).assertLargerOrEqual(0);
        expect(js.indexOf('req.onerror=function(){res();}')).assertLargerOrEqual(0);
        expect(js.indexOf('req.onblocked=function(){res();}')).assertLargerOrEqual(0);
      });

      it('clearsWebStorageDefensively', 0, () => {
        const js: string = buildIndexedDbAndCachePurgeScript();
        expect(js.indexOf('window.localStorage.clear()')).assertLargerOrEqual(0);
        expect(js.indexOf('window.sessionStorage.clear()')).assertLargerOrEqual(0);
      });

      it('alwaysResolvesNeverThrowsAndIsBounded', 0, () => {
        const js: string = buildIndexedDbAndCachePurgeScript();
        expect(js.indexOf('new Promise(function(resolve)')).assertLargerOrEqual(0);
        // P1-4: the report carries the purge document's origin so the native
        // side can prove WHICH page the page-context wipe actually ran on.
        expect(js.indexOf('resolve(JSON.stringify({caches:CACHES,dbs:DBS,localStorage:LS,'
          + 'sessionStorage:SS,origin:ORIGIN}))')).assertLargerOrEqual(0);
        expect(js.indexOf('setTimeout(finish,4000)')).assertLargerOrEqual(0);
        expect(js.indexOf('clearTimeout(timer)')).assertLargerOrEqual(0);
        // A rejected store promise must never escape as an unhandled error.
        expect(js.indexOf('then(step,step)')).assertLargerOrEqual(0);
        expect(js.indexOf('throw')).assertEqual(-1);
        expect(js.indexOf('})();')).assertLargerOrEqual(0);
      });

      it('publishesUniqueCompletionSentinel', 0, () => {
        // P1-APP-1: runJavaScript does not await the returned Promise, so the
        // script exposes window['__musePurge_<token>'] for native polling.
        const js: string = buildIndexedDbAndCachePurgeScript('tok123');
        expect(js.indexOf('var KEY="__musePurge_tok123";')).assertLargerOrEqual(0);
        expect(js.indexOf('window[KEY]="pending"')).assertLargerOrEqual(0);
        expect(js.indexOf('window[KEY]="done"')).assertLargerOrEqual(0);
        // Generated tokens are unique per script build.
        expect(buildIndexedDbAndCachePurgeScript() === buildIndexedDbAndCachePurgeScript())
          .assertFalse();
        const poll: string = buildPurgeCompletionPollScript('tok123');
        expect(poll.indexOf('window["__musePurge_tok123"]')).assertLargerOrEqual(0);
        expect(poll.indexOf('String(')).assertLargerOrEqual(0);
      });
    });

    /**
     * P1-4 wiring: AppCoordinator.wipeSandbox passes the live controller's
     * runJs as the second sanitizeWebSandbox() argument. Pin that the
     * isolator actually EXECUTES the page-context purge (CacheStorage +
     * IndexedDB) through that hook before the native cookie/WebStorage wipe.
     */
    describe('sanitizeWebSandboxRunJsWiring', () => {
      it('runsInjectedPagePurgeScriptAndPollsCompletion', 0, async () => {
        const ops: MockWebSandboxOps = new MockWebSandboxOps();
        const isolator: SessionIsolator = new SessionIsolator(
          new StubProfileRepository(), new SilentLogger(), ops);
        const scripts: Array<string> = [];
        // Iter 44B: the injected mock ops prove the purge contract WITHOUT
        // touching the real shared jar. Quoted '"done"' mirrors runJavaScript.
        const clean: boolean = await isolator.sanitizeWebSandbox((): void => {
        }, pageRunJs('https://muse.ai', '"done"', scripts));
        expect(clean).assertTrue();
        // Origin probe + origin-guarded purge + at least one completion poll.
        expect(scripts.length >= 3).assertTrue();
        expect(scripts[1].indexOf('window.location.origin!=="https://muse.ai"')).assertLargerOrEqual(0);
        expect(scripts[1].indexOf('var KEY="__musePurge_')).assertLargerOrEqual(0);
        expect(scripts[1].indexOf('indexedDB.databases')).assertLargerOrEqual(0);
        expect(scripts[2].indexOf('window["__musePurge_')).assertLargerOrEqual(0);
        // P1-1 native backstop: network origins only, local resources skipped.
        expect(ops.listCalls).assertEqual(1);
        expect(ops.deletedOrigins.length).assertEqual(1);
        expect(ops.deletedOrigins[0]).assertEqual('https://muse.ai');
        // Every destructive native call went through the injected mock.
        expect(ops.clearAllCalls).assertEqual(1);
        expect(ops.clearSessionCalls).assertEqual(1);
        expect(ops.deleteStorageCalls).assertEqual(1);
        expect(ops.deleteAuthCalls).assertEqual(1);
      });

      it('failsClosedWhenCompletionPollNeverFinishes', 0, async () => {
        const ops: MockWebSandboxOps = new MockWebSandboxOps();
        const isolator: SessionIsolator = new SessionIsolator(
          new StubProfileRepository(), new SilentLogger(), ops);
        const scripts: Array<string> = [];
        const startedAt: number = Date.now();
        // Never flips to done: sanitize returns within the cap and refuses.
        const clean: boolean = await isolator.sanitizeWebSandbox((): void => {
        }, pageRunJs('https://muse.ai', '"pending"', scripts));
        const elapsed: number = Date.now() - startedAt;
        // 2.5 s cap + generous slack; never an infinite wait.
        expect(elapsed < 6000).assertTrue();
        expect(scripts.length >= 3).assertTrue();
        expect(clean).assertFalse();
        // P1-1: nothing destructive ran, so the outgoing jar stays usable.
        expect(ops.listCalls).assertEqual(0);
        expect(ops.clearAllCalls).assertEqual(0);
        expect(ops.deleteStorageCalls).assertEqual(0);
      });

      it('failsClosedWhenPurgeRunsOnBlankOrForeignOrigin', 0, async () => {
        const origins: Array<string> = ['null', '', 'about:blank', 'https://evil.example'];
        for (let i = 0; i < origins.length; i++) {
          const ops: MockWebSandboxOps = new MockWebSandboxOps();
          const isolator: SessionIsolator = new SessionIsolator(
            new StubProfileRepository(), new SilentLogger(), ops);
          const scripts: Array<string> = [];
          const clean: boolean = await isolator.sanitizeWebSandbox((): boolean => true,
            pageRunJs(origins[i], '"done"', scripts));
          expect(clean).assertFalse();
          // Only the read-only origin probe ran; no purge was credited.
          expect(scripts.length).assertEqual(1);
          expect(ops.listCalls).assertEqual(0);
          expect(ops.clearAllCalls).assertEqual(0);
        }
      });

      it('failsClosedWhenOriginBackstopFails', 0, async () => {
        const listing: MockWebSandboxOps = new MockWebSandboxOps();
        listing.listFails = true;
        const scripts: Array<string> = [];
        expect(await new SessionIsolator(new StubProfileRepository(), new SilentLogger(), listing)
          .sanitizeWebSandbox((): boolean => true, pageRunJs('https://muse.ai', '"done"', scripts))).assertFalse();
        expect(listing.clearAllCalls).assertEqual(0);
        const deleting: MockWebSandboxOps = new MockWebSandboxOps();
        deleting.deleteOriginFails = true;
        expect(await new SessionIsolator(new StubProfileRepository(), new SilentLogger(), deleting)
          .sanitizeWebSandbox((): boolean => true, pageRunJs('https://muse.ai', '"done"', scripts))).assertFalse();
        expect(deleting.clearAllCalls).assertEqual(0);
      });
    });

    /**
     * P0-1: the HTTP cache wipe is FAIL-CLOSED. A `clearCacheFn` that reports
     * failure (or throws) must abort `sanitizeWebSandbox`, so the account
     * switch never restores the target into a sandbox still holding the
     * previous account's cached HTTP responses. A successful wipe proceeds.
     */
    describe('sanitizeWebSandboxCacheWipeFailClosed', () => {
      it('returnsFalseWhenCacheWipeReportsFailure', 0, async () => {
        const ops: MockWebSandboxOps = new MockWebSandboxOps();
        const isolator: SessionIsolator = new SessionIsolator(
          new StubProfileRepository(), new SilentLogger(), ops);
        let called: boolean = false;
        const result: boolean = await isolator.sanitizeWebSandbox((): boolean => {
          called = true;
          return false;
        });
        expect(called).assertTrue();
        expect(result).assertFalse();
      });

      it('returnsFalseWhenCacheWipeThrows', 0, async () => {
        const ops: MockWebSandboxOps = new MockWebSandboxOps();
        const isolator: SessionIsolator = new SessionIsolator(
          new StubProfileRepository(), new SilentLogger(), ops);
        const result: boolean = await isolator.sanitizeWebSandbox((): boolean => {
          throw new Error('removeCache failed');
        });
        // A throwing cache wipe is caught by the isolator and fails closed.
        expect(result).assertFalse();
      });

      it('returnsTrueWhenCacheWipeSucceeds', 0, async () => {
        const ops: MockWebSandboxOps = new MockWebSandboxOps();
        const isolator: SessionIsolator = new SessionIsolator(
          new StubProfileRepository(), new SilentLogger(), ops);
        let called: boolean = false;
        const result: boolean = await isolator.sanitizeWebSandbox((): boolean => {
          called = true;
          return true;
        });
        expect(called).assertTrue();
        expect(result).assertTrue();
      });
    });

    /**
     * Iter 44B P0: `ohosTest` MUST never clear a real user's cookies or
     * WebStorage. Every ArkWeb mutation is routed through the injected
     * `WebSandboxOps`; the local and on-device mirrors use the in-memory mock.
     */
    describe('webSandboxOpsIsolation', () => {
      it('routesEveryWipeThroughInjectedOps', 0, async () => {
        const ops: MockWebSandboxOps = new MockWebSandboxOps();
        const isolator: SessionIsolator = new SessionIsolator(
          new StubProfileRepository(), new SilentLogger(), ops);
        const clean: boolean = await isolator.sanitizeWebSandbox((): boolean => true);
        expect(clean).assertTrue();
        expect(ops.clearAllCalls).assertEqual(1);
        // Non-incognito shared jar.
        expect(ops.lastClearIncognito).assertFalse();
        expect(ops.clearSessionCalls).assertEqual(1);
        expect(ops.deleteStorageCalls).assertEqual(1);
        expect(ops.deleteAuthCalls).assertEqual(1);
        expect(ops.saveCalls).assertEqual(1);
      });

      it('failsClosedWhenResidualCookiesRemain', 0, async () => {
        const ops: MockWebSandboxOps = new MockWebSandboxOps();
        ops.residualCookie = true;
        const isolator: SessionIsolator = new SessionIsolator(
          new StubProfileRepository(), new SilentLogger(), ops);
        const clean: boolean = await isolator.sanitizeWebSandbox((): boolean => true);
        expect(clean).assertFalse();
      });

      it('marksJarDirtyBeforeTheFirstWipe', 0, async () => {
        const ops: OrderTrackingOps = new OrderTrackingOps();
        const isolator: SessionIsolator = new SessionIsolator(
          new StubProfileRepository(), new SilentLogger(), ops);
        await isolator.sanitizeWebSandbox((): boolean => true, undefined,
          (): void => {
            ops.events.push('dirty');
          });
        expect(ops.events.length >= 2).assertTrue();
        // The dirty marker is persisted BEFORE the destructive wipe starts.
        expect(ops.events[0]).assertEqual('dirty');
        expect(ops.events[1]).assertEqual('clear');
      });
    });

    /**
     * Iter 44B P0 vault-overwrite shield: a capture must never replace a
     * healthy authenticated vault with an empty / aborted one. Explicit
     * clear/logout/delete bypass this path (they call clearVault directly).
     */
    describe('suspiciousVaultOverwriteGuard', () => {
      it('predicateBoundaries', 0, () => {
        // Below the authenticated threshold never blocks (fresh profiles).
        expect(shouldSkipSuspiciousEmptyVaultOverwrite(
          AUTHENTICATED_VAULT_COOKIE_THRESHOLD - 1, 0, false)).assertFalse();
        // Authenticated vault + empty capture always blocks.
        expect(shouldSkipSuspiciousEmptyVaultOverwrite(
          AUTHENTICATED_VAULT_COOKIE_THRESHOLD, 0, true)).assertTrue();
        // Unloaded outgoing page + smaller capture blocks.
        expect(shouldSkipSuspiciousEmptyVaultOverwrite(40, 10, false)).assertTrue();
        // A page that completed loading may legitimately shrink the vault.
        expect(shouldSkipSuspiciousEmptyVaultOverwrite(40, 10, true)).assertFalse();
        // A larger capture with an unloaded page is not suspicious.
        expect(shouldSkipSuspiciousEmptyVaultOverwrite(30, 35, false)).assertFalse();
        // Non-finite / negative captures degrade to empty -> preserve.
        expect(shouldSkipSuspiciousEmptyVaultOverwrite(40, NaN, false)).assertTrue();
        expect(shouldSkipSuspiciousEmptyVaultOverwrite(40, -3, false)).assertTrue();
        // A non-finite stored count is never trusted as authenticated.
        expect(shouldSkipSuspiciousEmptyVaultOverwrite(NaN, 0, false)).assertFalse();
      });

      it('capturePreservesVaultWhenLiveJarWasWipedEmpty', 0, async () => {
        const repo: StubProfileRepository = new StubProfileRepository();
        repo.storedVault = vaultWithCookies(43);
        const ops: MockWebSandboxOps = new MockWebSandboxOps();
        ops.fetchedCookies = [];
        const isolator: SessionIsolator = new SessionIsolator(
          repo, new SilentLogger(), ops);
        const result: ProfileVaultPayload = await isolator.captureActiveProfile(
          'profile-a', 'https://muse.ai/', emptyStorageRunJs(), false);
        // The stored 43-cookie session is preserved (not overwritten by 0).
        expect(result.cookies.length).assertEqual(43);
        expect(repo.savedVaults.length).assertEqual(0);
        expect(ops.fetchCalls).assertEqual(1);
      });

      it('captureStillWritesWhenNoAuthenticatedVaultExists', 0, async () => {
        const repo: StubProfileRepository = new StubProfileRepository();
        repo.storedVault = null;
        const ops: MockWebSandboxOps = new MockWebSandboxOps();
        const isolator: SessionIsolator = new SessionIsolator(
          repo, new SilentLogger(), ops);
        const result: ProfileVaultPayload = await isolator.captureActiveProfile(
          'profile-a', 'https://muse.ai/', emptyStorageRunJs(), false);
        expect(result.cookies.length).assertEqual(0);
        expect(repo.savedVaults.length).assertEqual(1);
      });

      it('captureAllowsOverwriteWhenOutgoingPageLoadedAndNonEmpty', 0, async () => {
        const repo: StubProfileRepository = new StubProfileRepository();
        repo.storedVault = vaultWithCookies(10);
        const ops: MockWebSandboxOps = new MockWebSandboxOps();
        const isolator: SessionIsolator = new SessionIsolator(
          repo, new SilentLogger(), ops);
        // A below-threshold vault is always rewritten (not "authenticated").
        const result: ProfileVaultPayload = await isolator.captureActiveProfile(
          'profile-a', 'https://muse.ai/', emptyStorageRunJs(), true);
        expect(result.cookies.length).assertEqual(0);
        expect(repo.savedVaults.length).assertEqual(1);
      });
    });

    /**
     * P0-3: short URL query secrets (`?token=abc`, `?pwd=123`) used to slip
     * past the 16-char TOKEN_PATTERN. The new query rule redacts any value
     * under a secret-bearing key regardless of length, keeps benign params
     * (locked CoreSecurity contract pins `plan=pro`), and is idempotent.
     */
    describe('redactSensitiveTextUrlQuerySecrets', () => {
      it('redactsShortUrlQuerySecretsRegardlessOfLength', 0, () => {
        const url: string = 'https://example.com/sub?token=abc&flag=1';
        const once: string = redactSensitiveText(url);
        expect(once.includes('token=abc')).assertFalse();
        expect(once.indexOf('token=<redacted>')).assertLargerOrEqual(0);
        // Non-secret diagnostic params survive.
        expect(once.indexOf('flag=1')).assertLargerOrEqual(0);
        // Idempotent: a second pass is a no-op.
        expect(redactSensitiveText(once)).assertEqual(once);

        const shortPwd: string = redactSensitiveText(
          'https://example.com/login?pwd=123&user=bob');
        expect(shortPwd.includes('pwd=123')).assertFalse();
        expect(shortPwd.indexOf('pwd=<redacted>')).assertLargerOrEqual(0);

        const longToken: string = redactSensitiveText(
          'https://example.com/cb?token=AbCdEf123456789012345678');
        expect(longToken.includes('AbCdEf123456789012345678')).assertFalse();
      });
    });

    /**
     * The restore script embeds captured storage keys/values inside
     * single-quoted JS literals. It must reuse the shared
     * `escapeJsStringLiteral()` (single source of truth with the fingerprint
     * builder) so hostile values can never break out of the literal, close
     * the surrounding `<script>` tag, or inject raw control characters.
     */
    describe('storageRestoreScriptEscaping', () => {
      it('escapesQuotesBackslashesAndAngleBrackets', 0, () => {
        const snap: StorageSnapshot = {
          origin: 'https://muse.ai',
          localStorage: [{ key: 'k' + String.fromCodePoint(0x22) + '1', value: '</script><b>' }],
          sessionStorage: [{ key: 'it' + String.fromCodePoint(0x27) + 's', value: 'a' + BACKSLASH + 'b' }],
          capturedAt: 1
        };
        const js: string = buildStorageRestoreScript(snap);
        // Double / single quotes are backslash-escaped.
        expect(js.indexOf(BACKSLASH + '"1')).assertLargerOrEqual(0);
        expect(js.indexOf('it' + BACKSLASH + "'s")).assertLargerOrEqual(0);
        // Angle brackets become unicode escapes: no literal script-close tag survives.
        expect(js.indexOf(BACKSLASH + 'u003Cb' + BACKSLASH + 'u003E')).assertLargerOrEqual(0);
        expect(js.indexOf('</script>')).assertEqual(-1);
        // A literal backslash is doubled.
        expect(js.indexOf('a' + BACKSLASH + BACKSLASH + 'b')).assertLargerOrEqual(0);
      });

      it('escapesNewlinesTabsAndControlCharacters', 0, () => {
        const snap: StorageSnapshot = {
          origin: '',
          localStorage: [{
            key: 'n',
            value: 'l1' + String.fromCodePoint(0x0A) + 'l2'
              + String.fromCodePoint(0x0D) + String.fromCodePoint(0x09) + 't'
          }],
          sessionStorage: [{
            key: 'c',
            value: String.fromCodePoint(0x01) + String.fromCodePoint(0x1F)
          }],
          capturedAt: 2
        };
        const js: string = buildStorageRestoreScript(snap);
        // \n / \r / \t become two-character escape sequences.
        expect(js.indexOf('l1' + BACKSLASH + 'nl2' + BACKSLASH + 'r'
          + BACKSLASH + 'tt')).assertLargerOrEqual(0);
        // No raw control characters leak into the emitted JS.
        expect(js.indexOf(String.fromCodePoint(0x01))).assertEqual(-1);
        expect(js.indexOf(String.fromCodePoint(0x1F))).assertEqual(-1);
        expect(js.indexOf(String.fromCodePoint(0x0A))).assertEqual(-1);
        // Sub-0x20 code units are emitted as lowercase \u00XX escapes.
        expect(js.indexOf(BACKSLASH + 'u0001')).assertLargerOrEqual(0);
        expect(js.indexOf(BACKSLASH + 'u001f')).assertLargerOrEqual(0);
      });

      it('matchesUnifiedEscapeJsStringLiteralOutput', 0, () => {
        // A single hostile payload covering every escaped class.
        const hostile: string = String.fromCodePoint(0x22) + String.fromCodePoint(0x27)
          + String.fromCodePoint(0x3C) + String.fromCodePoint(0x3E) + BACKSLASH
          + String.fromCodePoint(0x0A) + String.fromCodePoint(0x0D)
          + String.fromCodePoint(0x09) + String.fromCodePoint(0x02);
        const snap: StorageSnapshot = {
          origin: '',
          localStorage: [{ key: 'hostile', value: hostile }],
          sessionStorage: [],
          capturedAt: 3
        };
        const js: string = buildStorageRestoreScript(snap);
        // The embedded form is exactly the shared escaper's output.
        expect(js.indexOf(escapeJsStringLiteral(hostile))).assertLargerOrEqual(0);
      });
    });
  });
}
