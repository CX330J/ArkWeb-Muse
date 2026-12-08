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
import { buildIndexedDbAndCachePurgeScript } from '../../../main/ets/profiles/SessionIsolator';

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
  });
}
