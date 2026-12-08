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
  SessionIsolator
} from '../../../main/ets/profiles/SessionIsolator';
import {
  IProfileRepository,
  MobileUsFingerprint,
  MuseAccountProfile,
  ProfileVaultPayload,
  UsTimezoneId
} from '../../../main/ets/contracts/ProfileContracts';
import { ILogger } from '../../../main/ets/contracts/CoreContracts';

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
        expect(js.indexOf('resolve(JSON.stringify({caches:CACHES,dbs:DBS,localStorage:LS,sessionStorage:SS}))'))
          .assertLargerOrEqual(0);
        expect(js.indexOf('setTimeout(finish,4000)')).assertLargerOrEqual(0);
        expect(js.indexOf('clearTimeout(timer)')).assertLargerOrEqual(0);
        // A rejected store promise must never escape as an unhandled error.
        expect(js.indexOf('then(step,step)')).assertLargerOrEqual(0);
        expect(js.indexOf('throw')).assertEqual(-1);
        expect(js.indexOf('})();')).assertLargerOrEqual(0);
      });
    });

    /**
     * P1-4 wiring: AppCoordinator.wipeSandbox passes the live controller's
     * runJs as the second sanitizeWebSandbox() argument. Pin that the
     * isolator actually EXECUTES the page-context purge (CacheStorage +
     * IndexedDB) through that hook before the native cookie/WebStorage wipe.
     */
    describe('sanitizeWebSandboxRunJsWiring', () => {
      it('runsInjectedPagePurgeScript', 0, async () => {
        const isolator: SessionIsolator = new SessionIsolator(
          new StubProfileRepository(), new SilentLogger());
        let purgeScript: string = '';
        let purgeCalls: number = 0;
        try {
          await isolator.sanitizeWebSandbox((): void => {
          }, (script: string): Promise<string> => {
            purgeCalls++;
            purgeScript = script;
            return Promise.resolve('{"caches":0,"dbs":0,"localStorage":false,"sessionStorage":false}');
          });
        } catch (err) {
          // The native ArkWeb cookie APIs are stubs in the local JSVM; the
          // injected purge contract is the behaviour pinned by this case.
        }
        expect(purgeCalls).assertEqual(1);
        expect(purgeScript).assertEqual(buildIndexedDbAndCachePurgeScript());
      });
    });
  });
}
