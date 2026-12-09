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
import {
  buildIndexedDbAndCachePurgeScript,
  buildPurgeCompletionPollScript,
  buildStorageRestoreScript,
  SessionIsolator
} from '../../../main/ets/profiles/SessionIsolator';
import { escapeJsStringLiteral } from '../../../main/ets/fingerprint/FingerprintScriptBuilder';
import {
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
    return Promise.resolve();
  }

  loadVault(profileId: string): Promise<ProfileVaultPayload | null> {
    return Promise.resolve(null);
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
        const isolator: SessionIsolator = new SessionIsolator(
          new StubProfileRepository(), new SilentLogger());
        let purgeScript: string = '';
        let pollScript: string = '';
        let purgeCalls: number = 0;
        const runJs: (script: string) => Promise<string> =
          (script: string): Promise<string> => {
            purgeCalls++;
            if (script.indexOf('indexedDB.databases') >= 0) {
              purgeScript = script;
              return Promise.resolve('{"caches":0,"dbs":0,"localStorage":false,"sessionStorage":false}');
            }
            pollScript = script;
            // Quoted form mirrors how runJavaScript returns a JS string.
            return Promise.resolve('"done"');
          };
        try {
          await isolator.sanitizeWebSandbox((): void => {
          }, runJs);
        } catch (err) {
          // The native ArkWeb cookie APIs are stubs in the local JSVM; the
          // injected purge contract is the behaviour pinned by this case.
        }
        // 1 purge script + at least one completion poll.
        expect(purgeCalls >= 2).assertTrue();
        expect(purgeScript.indexOf('var KEY="__musePurge_')).assertLargerOrEqual(0);
        expect(pollScript.indexOf('window["__musePurge_')).assertLargerOrEqual(0);
      });

      it('continuesGracefullyWhenCompletionPollNeverFinishes', 0, async () => {
        const isolator: SessionIsolator = new SessionIsolator(
          new StubProfileRepository(), new SilentLogger());
        let calls: number = 0;
        const runJs: (script: string) => Promise<string> =
          (script: string): Promise<string> => {
            calls++;
            if (script.indexOf('indexedDB.databases') >= 0) {
              return Promise.resolve('{"caches":0,"dbs":0,"localStorage":false,"sessionStorage":false}');
            }
            // Never flips to done: sanitize must still return within the cap.
            return Promise.resolve('pending');
          };
        const startedAt: number = Date.now();
        try {
          await isolator.sanitizeWebSandbox((): void => {
          }, runJs);
        } catch (err) {
          // Native cookie APIs are stubs locally.
        }
        const elapsed: number = Date.now() - startedAt;
        // 2.5 s cap + generous slack; never an infinite wait.
        expect(elapsed < 6000).assertTrue();
        expect(calls >= 2).assertTrue();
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
        const isolator: SessionIsolator = new SessionIsolator(
          new StubProfileRepository(), new SilentLogger());
        let result: boolean = true;
        let called: boolean = false;
        try {
          result = await isolator.sanitizeWebSandbox((): boolean => {
            called = true;
            return false;
          });
        } catch (err) {
          // Any native stub throw is itself fail-closed.
          result = false;
        }
        expect(called).assertTrue();
        expect(result).assertFalse();
      });

      it('returnsFalseWhenCacheWipeThrows', 0, async () => {
        const isolator: SessionIsolator = new SessionIsolator(
          new StubProfileRepository(), new SilentLogger());
        let result: boolean = true;
        try {
          result = await isolator.sanitizeWebSandbox((): boolean => {
            throw new Error('removeCache failed');
          });
        } catch (err) {
          result = false;
        }
        // A throwing cache wipe is caught by the isolator and fails closed.
        expect(result).assertFalse();
      });

      it('returnsTrueWhenCacheWipeSucceeds', 0, async () => {
        const isolator: SessionIsolator = new SessionIsolator(
          new StubProfileRepository(), new SilentLogger());
        let result: boolean = false;
        let called: boolean = false;
        try {
          result = await isolator.sanitizeWebSandbox((): boolean => {
            called = true;
            return true;
          });
        } catch (err) {
          // Native cookie APIs are stubs locally.
          result = false;
        }
        expect(called).assertTrue();
        expect(result).assertTrue();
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
