/**
 * SessionIsolator.ets — Phase 1B atomic capture → sanitize → restore engine
 * over ArkWeb's application-global cookie jar / storage.
 *
 * ArkWeb exposes exactly ONE persistent browser profile per app (no
 * partitions on API 26 — see _refs/analysis-arkweb-sdk26.md §0/§6), so
 * per-account isolation is built as a logical switch:
 *   capture  — fetchAllCookies(false) full dump + JS storage snapshot
 *   sanitize — [optional JS] CacheStorage + IndexedDB purge, then
 *              clearAllCookiesSync + clearSessionCookieSync +
 *              WebStorage.deleteAllData + WebDataBase.deleteHttpAuthCredentials
 *              + cache wipe + saveCookieSync
 *   restore  — configCookieSync per cookie (with HttpOnly) + storage replay
 *              script injected on document start
 */

import { webview } from '@kit.ArkWeb';
import { ILogger } from '../contracts/CoreContracts';
import {
  CookieRecord,
  IProfileRepository,
  ISessionIsolator,
  ProfileVaultPayload,
  StorageEntry,
  StorageSnapshot
} from '../contracts/ProfileContracts';

const TAG: string = 'SessionIsolator';

/** Result of formatting one cookie for restore. */
export interface FormattedCookie {
  url: string;
  header: string;
}

/**
 * Pure helper: converts a captured CookieRecord into the canonical origin
 * URL + RFC-compliant Set-Cookie header pair for configCookieSync.
 *
 * URL rules: the origin URL must be a valid host URL — leading-dot domain
 * cookies (e.g. `.muse.ai`) are stripped to `muse.ai` (a literal
 * `https://.muse.ai/` makes configCookieSync throw 17100002), and `path`
 * always starts with `/`.
 * Header rules: `Domain=` is emitted ONLY for domain cookies (leading-dot)
 * and NEVER for `__Host-`-prefixed cookies (RFC 6265bis: browsers reject
 * `__Host-` cookies carrying a Domain attribute). `SameSite=None` always
 * carries `Secure` (browsers reject None without it).
 */
export function formatCookieForRestore(c: CookieRecord): FormattedCookie {
  let domain: string = c.domain.trim();
  if (domain.length === 0) {
    domain = 'localhost';
  }
  let path: string = c.path.trim();
  if (path.length === 0) {
    path = '/';
  }
  if (!path.startsWith('/')) {
    path = '/' + path;
  }
  let urlHost: string = domain;
  while (urlHost.startsWith('.')) {
    urlHost = urlHost.substring(1);
  }
  if (urlHost.length === 0) {
    urlHost = 'localhost';
  }
  const url: string = 'https://' + urlHost + path;
  const isHostPrefixed: boolean = c.name.startsWith('__Host-');
  let header: string = c.name + '=' + c.value;
  if (domain.startsWith('.') && !isHostPrefixed) {
    header = header + '; Domain=' + domain;
  }
  header = header + '; Path=' + path;
  if (!c.isSessionCookie && c.expiresDate.length > 0) {
    header = header + '; Expires=' + c.expiresDate;
  }
  if (c.isSecure) {
    header = header + '; Secure';
  } else if (c.samesitePolicy === 0) {
    // SameSite=None is invalid without Secure; force it.
    header = header + '; Secure';
  }
  if (c.isHttpOnly) {
    header = header + '; HttpOnly';
  }
  // samesitePolicy: 0 = NONE, 1 = LAX, 2 = STRICT (WebHttpCookieSameSitePolicy)
  if (c.samesitePolicy === 0) {
    header = header + '; SameSite=None';
  } else if (c.samesitePolicy === 2) {
    header = header + '; SameSite=Strict';
  } else {
    header = header + '; SameSite=Lax';
  }
  const out: FormattedCookie = { url: url, header: header };
  return out;
}

/** Pure helper: builds the JS snippet that dumps storage from the page. */
export function buildStorageCaptureJs(): string {
  return '(function(){'
    + 'try{'
    + 'var out={origin:window.location.origin,localStorage:[],sessionStorage:[],capturedAt:Date.now()};'
    + 'function dump(store,list){'
    + 'try{var n=store.length;for(var i=0;i<n;i++){var k=store.key(i);if(k!==null){var v="";try{v=store.getItem(k);}catch(e){v="";}list.push({key:k,value:(v===null?"":v)});}}}catch(e){}'
    + '}'
    + 'try{dump(window.localStorage,out.localStorage);}catch(e){}'
    + 'try{dump(window.sessionStorage,out.sessionStorage);}catch(e){}'
    + 'return JSON.stringify(out);'
    + '}catch(e){'
    + 'return JSON.stringify({origin:"",localStorage:[],sessionStorage:[],capturedAt:Date.now()});'
    + '}'
    + '})();';
}

/** Escapes a string for embedding inside a single-quoted JS literal. */
function escapeForJs(raw: string): string {
  let out: string = '';
  for (let i = 0; i < raw.length; i++) {
    const ch: string = raw.charAt(i);
    const code: number = raw.charCodeAt(i);
    if (ch === '\\') {
      out = out + '\\\\';
    } else if (ch === '\'') {
      out = out + '\\\'';
    } else if (ch === '"') {
      out = out + '\\"';
    } else if (ch === '\n') {
      out = out + '\\n';
    } else if (ch === '\r') {
      out = out + '\\r';
    } else if (ch === '\t') {
      out = out + '\\t';
    } else if (ch === '<') {
      out = out + '\\u003C';
    } else if (ch === '>') {
      out = out + '\\u003E';
    } else if (code < 0x20) {
      let hex: string = code.toString(16);
      while (hex.length < 4) {
        hex = '0' + hex;
      }
      out = out + '\\u' + hex;
    } else {
      out = out + ch;
    }
  }
  return out;
}

/**
 * Parses the raw JSON returned by buildStorageCaptureJs into a
 * StorageSnapshot. Returns an empty snapshot on any parse problem
 * (blank pages, error pages, or hostile output).
 */
export function parseStorageCaptureJson(raw: string): StorageSnapshot {
  const emptySnapshot: StorageSnapshot = {
    origin: '',
    localStorage: [],
    sessionStorage: [],
    capturedAt: Date.now()
  };
  if (raw === null || raw === undefined || raw.length === 0) {
    return emptySnapshot;
  }
  let text: string = raw.trim();
  // runJavaScript may wrap results in quotes when the page returns a string.
  if (text.length >= 2 && text.charAt(0) === '"'
    && text.charAt(text.length - 1) === '"') {
    try {
      const inner: string = JSON.parse(text) as string;
      text = inner;
    } catch (err) {
      return emptySnapshot;
    }
  }
  if (text.length === 0 || text === 'null' || text === 'undefined') {
    return emptySnapshot;
  }
  try {
    const parsed: StorageSnapshot = JSON.parse(text) as StorageSnapshot;
    const entriesL: Array<StorageEntry> = [];
    const entriesS: Array<StorageEntry> = [];
    if (parsed.localStorage) {
      for (let i = 0; i < parsed.localStorage.length; i++) {
        const e: StorageEntry | undefined = parsed.localStorage[i];
        if (e !== undefined && typeof e.key === 'string') {
          const safe: StorageEntry = {
            key: e.key,
            value: typeof e.value === 'string' ? e.value : ''
          };
          entriesL.push(safe);
        }
      }
    }
    if (parsed.sessionStorage) {
      for (let i = 0; i < parsed.sessionStorage.length; i++) {
        const e: StorageEntry | undefined = parsed.sessionStorage[i];
        if (e !== undefined && typeof e.key === 'string') {
          const safe: StorageEntry = {
            key: e.key,
            value: typeof e.value === 'string' ? e.value : ''
          };
          entriesS.push(safe);
        }
      }
    }
    const snapshot: StorageSnapshot = {
      origin: typeof parsed.origin === 'string' ? parsed.origin : '',
      localStorage: entriesL,
      sessionStorage: entriesS,
      capturedAt: typeof parsed.capturedAt === 'number' ? parsed.capturedAt : Date.now()
    };
    return snapshot;
  } catch (err) {
    return emptySnapshot;
  }
}

/**
 * Pure helper: builds the document-start storage replay script for a
 * snapshot. Guards `location.origin` and replays every entry inside
 * try/catch so hostile keys/values can never break the page.
 */
export function buildStorageRestoreScript(snapshot: StorageSnapshot): string {
  const origin: string = escapeForJs(snapshot.origin);
  let items: string = '';
  let count: number = 0;
  for (let i = 0; i < snapshot.localStorage.length; i++) {
    const e: StorageEntry = snapshot.localStorage[i];
    items = items + 'L[' + count.toString() + ']=["'
      + escapeForJs(e.key) + '","' + escapeForJs(e.value) + '"];';
    count++;
  }
  let scount: number = 0;
  for (let i = 0; i < snapshot.sessionStorage.length; i++) {
    const e: StorageEntry = snapshot.sessionStorage[i];
    items = items + 'S[' + scount.toString() + ']=["'
      + escapeForJs(e.key) + '","' + escapeForJs(e.value) + '"];';
    scount++;
  }
  return '(function(){'
    + 'try{'
    + 'var ORIGIN=\'' + origin + '\';'
    + 'if(ORIGIN!==""&&window.location.origin!==ORIGIN){return;}'
    + 'var L=[];var S=[];'
    + items
    + 'function replay(store,list){'
    + 'try{for(var i=0;i<list.length;i++){try{store.setItem(list[i][0],list[i][1]);}catch(e){}}}catch(e){}'
    + '}'
    + 'try{replay(window.localStorage,L);}catch(e){}'
    + 'try{replay(window.sessionStorage,S);}catch(e){}'
    + '}catch(e){}'
    + '})();';
}

/**
 * Pure helper: builds the async purge script for the two browser stores that
 * `WebStorage.deleteAllData` / cookie clearing do NOT touch — CacheStorage
 * (`caches`) and IndexedDB.
 *
 * The script resolves (never rejects, never throws) with a small JSON count
 * report: `{"caches":N,"dbs":N,"localStorage":bool,"sessionStorage":bool}`.
 * A 4 s watchdog resolves with partial counts if a store hangs, so an account
 * switch can never deadlock on a blocked IndexedDB delete.
 *
 * Note: `indexedDB.databases()` is Chromium-only (ArkWeb is Chromium based);
 * when unavailable the database enumeration is skipped and reported as 0.
 */
export function buildIndexedDbAndCachePurgeScript(): string {
  return '(function(){'
    + 'try{'
    + 'return new Promise(function(resolve){'
    + 'var DONE=false,CACHES=0,DBS=0,LS=false,SS=false;'
    + 'var timer=null;'
    + 'function finish(){'
    + 'if(DONE){return;}DONE=true;'
    + 'try{if(timer!==null){clearTimeout(timer);}}catch(e){}'
    + 'try{resolve(JSON.stringify({caches:CACHES,dbs:DBS,localStorage:LS,sessionStorage:SS}));}'
    + 'catch(e){resolve("{}");}'
    + '}'
    + 'var pending=1;'
    + 'function step(){pending--;if(pending<=0){finish();}}'
    + 'try{timer=setTimeout(finish,4000);}catch(e){timer=null;}'
    // CacheStorage: delete every named cache.
    + 'try{'
    + 'if(window.caches&&typeof window.caches.keys==="function"){'
    + 'pending++;'
    + 'window.caches.keys().then(function(keys){'
    + 'keys=keys||[];var waits=[];'
    + 'for(var i=0;i<keys.length;i++){(function(k){'
    + 'waits.push(window.caches.delete(k).then(function(ok){if(ok){CACHES++;}},function(){}));'
    + '})(keys[i]);}'
    + 'if(waits.length===0){step();}else{Promise.all(waits).then(step,step);}'
    + '},step);'
    + '}'
    + '}catch(e){}'
    // IndexedDB: enumerate databases (Chromium) and delete each one.
    + 'try{'
    + 'if(window.indexedDB&&typeof window.indexedDB.databases==="function"){'
    + 'pending++;'
    + 'window.indexedDB.databases().then(function(dbs){'
    + 'dbs=dbs||[];var waits=[];'
    + 'for(var i=0;i<dbs.length;i++){(function(name){'
    + 'if(!name){return;}'
    + 'waits.push(new Promise(function(res){'
    + 'try{var req=window.indexedDB.deleteDatabase(name);'
    + 'if(!req){res();return;}'
    + 'req.onsuccess=function(){DBS++;res();};'
    + 'req.onerror=function(){res();};'
    + 'req.onblocked=function(){res();};'
    + '}catch(e){res();}'
    + '}));'
    + '})(dbs[i]&&dbs[i].name);}'
    + 'if(waits.length===0){step();}else{Promise.all(waits).then(step,step);}'
    + '},step);'
    + '}'
    + '}catch(e){}'
    // Defensive WebStorage wipe (WebStorage.deleteAllData is authoritative,
    // but a page can repopulate between calls).
    + 'try{window.localStorage.clear();LS=true;}catch(e){}'
    + 'try{window.sessionStorage.clear();SS=true;}catch(e){}'
    + 'step();'
    + '});'
    + '}catch(e){'
    + 'return JSON.stringify({caches:0,dbs:0,localStorage:false,sessionStorage:false});'
    + '}'
    + '})();';
}

/**
 * Session isolation engine. One ArkWeb profile per app means accounts take
 * turns: capture the outgoing session, wipe the sandbox, restore the
 * incoming session.
 */
export class SessionIsolator implements ISessionIsolator {
  private repo: IProfileRepository;
  private logger: ILogger;

  constructor(repo: IProfileRepository, logger: ILogger) {
    this.repo = repo;
    this.logger = logger;
  }

  async captureActiveProfile(
    profileId: string,
    activeUrl: string,
    runJs: (script: string) => Promise<string>
  ): Promise<ProfileVaultPayload> {
    // 1. Full cookie dump (API 23+): includes HttpOnly/Secure/SameSite.
    let cookies: Array<CookieRecord> = [];
    try {
      const rawCookies: Array<webview.WebHttpCookie> =
        await webview.WebCookieManager.fetchAllCookies(false);
      cookies = SessionIsolator.mapWebCookies(rawCookies);
    } catch (err) {
      this.logger.error(TAG, 'fetchAllCookies failed: ' + JSON.stringify(err));
    }
    // 2. Storage snapshot via injected JS (graceful on blank/error pages).
    let snapshot: StorageSnapshot = {
      origin: '',
      localStorage: [],
      sessionStorage: [],
      capturedAt: Date.now()
    };
    try {
      const raw: string = await runJs(buildStorageCaptureJs());
      snapshot = parseStorageCaptureJson(raw);
    } catch (err) {
      this.logger.warn(TAG, 'storage capture failed: ' + JSON.stringify(err));
    }
    const payload: ProfileVaultPayload = {
      profileId: profileId,
      cookies: cookies,
      storage: snapshot,
      lastUrl: activeUrl,
      savedAt: Date.now()
    };
    await this.repo.saveVault(profileId, payload);
    this.logger.info(TAG, 'captured profile ' + profileId
      + ' cookies=' + cookies.length.toString()
      + ' ls=' + snapshot.localStorage.length.toString()
      + ' ss=' + snapshot.sessionStorage.length.toString());
    return payload;
  }

  private static mapWebCookies(raw: Array<webview.WebHttpCookie>): Array<CookieRecord> {
    const out: Array<CookieRecord> = [];
    for (let i = 0; i < raw.length; i++) {
      const c: webview.WebHttpCookie = raw[i];
      const rec: CookieRecord = {
        name: c.name,
        value: c.value,
        domain: c.domain,
        path: c.path,
        expiresDate: c.expiresDate,
        isSessionCookie: c.isSessionCookie,
        isHttpOnly: c.isHttpOnly,
        isSecure: c.isSecure,
        samesitePolicy: c.samesitePolicy
      };
      out.push(rec);
    }
    return out;
  }

  /**
   * Wipes the single ArkWeb browser profile before switching accounts.
   *
   * `runJs` is optional only for backward compatibility: when provided (the
   * Pass 4 wiring injects the live WebviewController), the async IndexedDB /
   * CacheStorage purge runs FIRST while the old page is still alive. Cookies,
   * HTTP auth, WebStorage and the HTTP cache are then cleared natively.
   */
  async sanitizeWebSandbox(clearCacheFn?: () => void,
    runJs?: (script: string) => Promise<string>): Promise<boolean> {
    if (runJs !== null && runJs !== undefined) {
      try {
        const report: string = await runJs(buildIndexedDbAndCachePurgeScript());
        this.logger.info(TAG, 'storage purge report: ' + report);
      } catch (err) {
        // A hostile/broken page must never block the cookie/WebStorage wipe.
        this.logger.warn(TAG, 'storage purge failed: ' + JSON.stringify(err));
      }
    }
    try {
      webview.WebCookieManager.clearAllCookiesSync(false);
      webview.WebCookieManager.clearSessionCookieSync();
      webview.WebStorage.deleteAllData(false);
      webview.WebDataBase.deleteHttpAuthCredentials();
      if (clearCacheFn !== null && clearCacheFn !== undefined) {
        clearCacheFn();
      }
      webview.WebCookieManager.saveCookieSync();
    } catch (err) {
      this.logger.error(TAG, 'sanitizeWebSandbox failed: ' + JSON.stringify(err));
      return false;
    }
    const residual: boolean = webview.WebCookieManager.existCookie(false);
    if (residual) {
      this.logger.warn(TAG, 'residual cookies remain after sanitize');
    }
    return !residual;
  }

  async restoreProfileSession(profileId: string): Promise<ProfileVaultPayload | null> {
    const payload: ProfileVaultPayload | null = await this.repo.loadVault(profileId);
    if (payload === null) {
      this.logger.info(TAG, 'no vault for profile ' + profileId + ' (fresh session)');
      return null;
    }
    try {
      for (let i = 0; i < payload.cookies.length; i++) {
        const item: FormattedCookie = formatCookieForRestore(payload.cookies[i]);
        // (url, header, incognito=false, includeHttpOnly=true) — API 14+ overload.
        webview.WebCookieManager.configCookieSync(item.url, item.header, false, true);
      }
      webview.WebCookieManager.saveCookieSync();
    } catch (err) {
      this.logger.error(TAG, 'cookie restore failed: ' + JSON.stringify(err));
    }
    this.logger.info(TAG, 'restored profile ' + profileId
      + ' cookies=' + payload.cookies.length.toString());
    return payload;
  }

  buildStorageRestoreScript(snapshot: StorageSnapshot): string {
    return buildStorageRestoreScript(snapshot);
  }
}
