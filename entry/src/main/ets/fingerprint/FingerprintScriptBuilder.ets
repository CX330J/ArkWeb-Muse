/**
 * FingerprintScriptBuilder.ets — Phase 1B document-start fingerprint spoofing
 * script generator.
 *
 * Emits a self-contained, strict-mode-safe JavaScript IIFE that is injected
 * via `runJavaScriptOnDocumentStart` BEFORE any website script runs. The
 * profile config is embedded as safely escaped JSON (no template injection).
 *
 * Implemented spoofing surfaces (each gated by its profile toggle):
 *   1.  Seeded mulberry32 PRNG for deterministic per-account noise.
 *   2.  Navigator + userAgentData (mobile Android Chrome, en-US).
 *   3.  Screen / viewport / DPR consistency.
 *   4.  US timezone + Intl + Date virtualization (DST aware for NY/LA/
 *       Chicago/Denver, none for Phoenix/Honolulu). EVERY local-time getter
 *       (getFullYear/getMonth/getDate/getDay/getHours/...) is virtualized and
 *       NaN-safe, so getHours() can never reveal the device wall clock.
 *   5.  Canvas 2D + OffscreenCanvas deterministic ±1 LSB noise, bounded to
 *       a 64×64 probe window so per-call cost is constant.
 *   6.  WebGL / WebGL2 vendor+renderer spoofing + readPixels noise.
 *   7.  AudioBuffer / AnalyserNode deterministic noise.
 *   8.  ClientRects deterministic sub-pixel noise (±0.0001 px). The
 *       per-profile offsets are computed ONCE at script init; the
 *       getBoundingClientRect/getClientRects hot paths (called hundreds of
 *       times per second by virtualized chat lists) only copy rect fields.
 *   9.  WebRTC IP-leak guard (relay-only, candidate + SDP filtering).
 *   10. Cross-iframe patch propagation via contentWindow/contentDocument.
 *
 * All patched functions carry `function ...() { [native code] }` masking so
 * `Function.prototype.toString` checks see them as native.
 */

import { MobileUsFingerprint, SecChBrandVersion } from '../contracts/ProfileContracts';

// ---------------------------------------------------------------------------
// Bounded LRU cache for generated document-start scripts
// ---------------------------------------------------------------------------

/**
 * The full spoofing bundle is ~25–30 KB of assembled JavaScript. A profile
 * switch, a fingerprint edit and every web-host remount call
 * `rebuildDocumentStartScripts()` for the SAME active profile; re-assembling
 * the identical string is pure wasted work on the cold-FCP critical path.
 *
 * The cache is keyed by a deterministic signature that covers EVERY field
 * reaching the emitted bytes (including the noise toggles and the derived
 * DST behaviour) plus `fingerprintHash`, so an edited/regenerated profile
 * always misses and rebuilds. Four entries keep the common "switch back and
 * forth between two accounts" flow warm without unbounded memory.
 */
export const FINGERPRINT_SCRIPT_CACHE_CAPACITY: number = 4;
/** Separator unlikely to appear in any fingerprint scalar (avoids collisions). */
const FP_CACHE_KEY_SEPARATOR: string = '\u0001';

let fpScriptCacheKeys: Array<string> = [];
let fpScriptCacheScripts: Array<string> = [];
let fpScriptCacheHits: number = 0;
let fpScriptCacheMisses: number = 0;

/** Cache counters for diagnostics and unit tests. */
export interface FingerprintScriptCacheStats {
  hits: number;
  misses: number;
  size: number;
}

/** Current cache counters (never exposes the scripts themselves). */
export function getFingerprintScriptCacheStats(): FingerprintScriptCacheStats {
  const stats: FingerprintScriptCacheStats = {
    hits: fpScriptCacheHits,
    misses: fpScriptCacheMisses,
    size: fpScriptCacheKeys.length
  };
  return stats;
}

/** Test hook: drop every cached script and reset the counters. */
export function resetFingerprintScriptCache(): void {
  fpScriptCacheKeys = [];
  fpScriptCacheScripts = [];
  fpScriptCacheHits = 0;
  fpScriptCacheMisses = 0;
}

/**
 * Deterministic cache key covering every spoofing field that reaches the
 * generated script, plus the fingerprint hash. Fields are concatenated in a
 * FIXED order (never object property order), so two equivalent fingerprints
 * constructed by different code paths share one cache entry.
 */
export function buildFingerprintScriptCacheKey(fp: MobileUsFingerprint): string {
  const brands: Array<string> = [];
  for (let i = 0; i < fp.brands.length; i++) {
    brands.push(fp.brands[i].brand + '|' + fp.brands[i].majorVersion
      + '|' + fp.brands[i].fullVersion);
  }
  const parts: Array<string> = [
    fp.fingerprintHash,
    fp.userAgent,
    brands.join(','),
    fp.isMobile ? '1' : '0',
    fp.deviceModel,
    fp.platform,
    fp.platformVersion,
    fp.chromeFullVersion,
    fp.maxTouchPoints.toString(),
    fp.hardwareConcurrency.toString(),
    fp.deviceMemory.toString(),
    fp.screenWidth.toString(),
    fp.screenHeight.toString(),
    fp.devicePixelRatio.toString(),
    fp.timezone,
    fp.timezoneOffsetMinutes.toString(),
    fp.locale,
    fp.languages.join(','),
    fp.seed.toString(),
    fp.canvasNoiseEnabled ? '1' : '0',
    fp.webglNoiseEnabled ? '1' : '0',
    fp.audioNoiseEnabled ? '1' : '0',
    fp.clientRectsNoiseEnabled ? '1' : '0',
    fp.webrtcProtectionEnabled ? '1' : '0',
    fp.hideWebViewArtifacts ? '1' : '0',
    fp.webglVendor,
    fp.webglRenderer
  ];
  return parts.join(FP_CACHE_KEY_SEPARATOR);
}

/** Escapes a string for safe embedding inside a single-quoted JS literal. */
export function escapeJsStringLiteral(raw: string): string {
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
      // Prevent '</script>' style breakout inside HTML embedding contexts.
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

/** Converts a brand list into a safe JS array literal of {brand,version}. */
function jsBrandsLiteral(brands: Array<SecChBrandVersion>): string {
  let out: string = '[';
  for (let i = 0; i < brands.length; i++) {
    if (i > 0) {
      out = out + ',';
    }
    out = out + '{brand:\'' + escapeJsStringLiteral(brands[i].brand)
      + '\',version:\'' + escapeJsStringLiteral(brands[i].majorVersion) + '\'}';
  }
  out = out + ']';
  return out;
}

/** Converts a full brand list into a safe JS array literal of {brand,version}. */
function jsFullBrandsLiteral(brands: Array<SecChBrandVersion>): string {
  let out: string = '[';
  for (let i = 0; i < brands.length; i++) {
    if (i > 0) {
      out = out + ',';
    }
    out = out + '{brand:\'' + escapeJsStringLiteral(brands[i].brand)
      + '\',version:\'' + escapeJsStringLiteral(brands[i].fullVersion) + '\'}';
  }
  out = out + ']';
  return out;
}

/**
 * Deterministic ±1 hash noise shared by the canvas / WebGL / client-rect
 * patches. Hoisted to IIFE scope (once) instead of being redeclared inside
 * the canvas block, so rect and readPixels noise work even when canvas noise
 * is disabled — and so the rect hot path never hashes per call.
 */
function buildNoiseForJs(): string {
  return 'function noiseFor(seed,x,y,idx){'
    + 'var h=Math.imul(x,374761393)^Math.imul(y,668265263)^Math.imul(idx,2246822519)^seed;'
    + 'h=Math.imul(h^(h>>>13),1274126177);'
    + 'return ((h^(h>>>16))&1)*2-1;'
    + '}';
}

/**
 * US DST rules: 2nd Sunday of March 2:00 local → 1st Sunday of November.
 *
 * Weekday arithmetic deliberately uses `Date.UTC(...).getUTCDay()` — the UTC
 * getters are NOT patched, so this stays correct after the local-time getters
 * (`getDay`, `getDate`, ...) are virtualized. Using `new Date(y,m,1).getDay()`
 * here would read the spoofed calendar and could shift the transition day.
 */
function buildUsDstTableJs(): string {
  // NOTE: exactly four params — tzOffsetFor calls (year, month, day, hours).
  // A stray leading parameter here would shift every argument and silently
  // disable DST (month would receive the day-of-month, etc.).
  return 'function __usDstOffsetMinutes(year,month,day,hours){' +
    'var dst=0;' +
    'if(month>2&&month<10){dst=60;}' +
    'else if(month===2){' +
    'var dowMar1=(new Date(Date.UTC(year,2,1))).getUTCDay();' +
    'var secondSun=8+((7-dowMar1)%7);' +
    'if(day>secondSun||(day===secondSun&&hours>=2)){dst=60;}' +
    '}else if(month===10){' +
    'var dowNov1=(new Date(Date.UTC(year,10,1))).getUTCDay();' +
    'var firstSun=1+((7-dowNov1)%7);' +
    // `hours` is STANDARD wall clock (UTC - TZ_OFF). DST ends at 02:00 EDT,
    // i.e. 01:00 EST, so the cutoff is 01:00 — not 02:00.
    'if(day<firstSun||(day===firstSun&&hours<1)){dst=60;}' +
    '}' +
    'return dst;' +
    '}';
}

/**
 * Builds (or returns the cached) complete document-start spoofing script for
 * one profile. The returned string is plain ES5-compatible JavaScript, safe
 * to inject with `runJavaScriptOnDocumentStart`.
 *
 * A cache hit is O(entries) on a 4-item array (~0.01 ms) instead of a full
 * ~25–30 KB string assembly. The LRU touch keeps the active profile hot when
 * the user alternates between accounts.
 */
export function buildFingerprintDocumentStartScript(fp: MobileUsFingerprint): string {
  const key: string = buildFingerprintScriptCacheKey(fp);
  const cachedIndex: number = fpScriptCacheKeys.indexOf(key);
  if (cachedIndex >= 0) {
    fpScriptCacheHits++;
    const cachedScript: string = fpScriptCacheScripts[cachedIndex];
    // LRU touch: move the hit to the tail so eviction drops the coldest entry.
    if (cachedIndex !== fpScriptCacheKeys.length - 1) {
      fpScriptCacheKeys.splice(cachedIndex, 1);
      fpScriptCacheScripts.splice(cachedIndex, 1);
      fpScriptCacheKeys.push(key);
      fpScriptCacheScripts.push(cachedScript);
    }
    return cachedScript;
  }
  fpScriptCacheMisses++;
  const built: string = buildFingerprintDocumentStartScriptUncached(fp);
  if (fpScriptCacheKeys.length >= FINGERPRINT_SCRIPT_CACHE_CAPACITY) {
    fpScriptCacheKeys.splice(0, 1);
    fpScriptCacheScripts.splice(0, 1);
  }
  fpScriptCacheKeys.push(key);
  fpScriptCacheScripts.push(built);
  return built;
}

/** Uncached script assembly (the single source of truth for emitted bytes). */
function buildFingerprintDocumentStartScriptUncached(fp: MobileUsFingerprint): string {
  const cfg: string = escapeJsStringLiteral(JSON.stringify({
    ua: fp.userAgent,
    brands: fp.brands,
    fullVersionList: fp.brands,
    mobile: fp.isMobile,
    model: fp.deviceModel,
    platform: fp.platform,
    platformVersion: fp.platformVersion,
    architecture: '',
    bitness: '',
    wow64: false,
    formFactors: ['Mobile'],
    uaFullVersion: fp.chromeFullVersion,
    maxTouchPoints: fp.maxTouchPoints,
    hardwareConcurrency: fp.hardwareConcurrency,
    deviceMemory: fp.deviceMemory,
    screenWidth: fp.screenWidth,
    screenHeight: fp.screenHeight,
    devicePixelRatio: fp.devicePixelRatio,
    timezone: fp.timezone,
    timezoneOffsetMinutes: fp.timezoneOffsetMinutes,
    locale: fp.locale,
    languages: fp.languages,
    seed: fp.seed,
    canvasNoiseEnabled: fp.canvasNoiseEnabled,
    webglNoiseEnabled: fp.webglNoiseEnabled,
    audioNoiseEnabled: fp.audioNoiseEnabled,
    clientRectsNoiseEnabled: fp.clientRectsNoiseEnabled,
    webrtcProtectionEnabled: fp.webrtcProtectionEnabled,
    hideWebViewArtifacts: fp.hideWebViewArtifacts,
    webglVendor: fp.webglVendor,
    webglRenderer: fp.webglRenderer,
    observesDst: fp.timezone === 'America/New_York'
      || fp.timezone === 'America/Chicago'
      || fp.timezone === 'America/Denver'
      || fp.timezone === 'America/Los_Angeles'
      || fp.timezone === 'America/Anchorage'
  }));

  const js: string = ''
    // ===== header + config =====
    + '(function(){'
    + '"use strict";'
    + 'if(typeof window==="undefined"||!window){return;}'
    + 'try{'
    + 'var G=window;'
    + 'var GUARD=Symbol("__museFpApplied");'
    + 'if(G[GUARD]===true){return;}'
    + 'Object.defineProperty(G,GUARD,{value:true,enumerable:false,configurable:false,writable:false});'
    + 'var CFG=JSON.parse(\'' + cfg + '\');'

    // ===== native-code toString masking =====
    + 'var NATIVE_TOSTRING=Function.prototype.toString;'
    + 'var PATCHED=new WeakSet();'
    + 'function markNative(fn){if(typeof fn==="function"){PATCHED.add(fn);}return fn;}'
    + 'try{'
    + 'Function.prototype.toString=function toString(){'
    + 'try{if(PATCHED.has(this)){return "function "+(this.name||"")+"() { [native code] }";}}catch(_e){}'
    + 'return NATIVE_TOSTRING.call(this);'
    + '};'
    + 'markNative(Function.prototype.toString);'
    + '}catch(_e){}'

    // ===== seeded PRNG (mulberry32) =====
    + 'var SEED=(CFG.seed>>>0)||1;'
    + 'function mulberry32(a){'
    + 'return function(){'
    + 'a|=0;a=(a+0x6D2B79F5)|0;'
    + 'var t=Math.imul(a^(a>>>15),1|a);'
    + 't=(t+Math.imul(t^(t>>>7),61|t))^t;'
    + 'return ((t^(t>>>14))>>>0)/4294967296;'
    + '};}'
    + 'var prng=mulberry32(SEED);'

    // ===== shared deterministic noise (canvas / webgl / rects) =====
    + ((fp.canvasNoiseEnabled || fp.webglNoiseEnabled || fp.clientRectsNoiseEnabled)
      ? buildNoiseForJs() : '')

    // ===== defineProperty helper =====
    + 'function def(obj,prop,value){'
    + 'try{Object.defineProperty(obj,prop,{value:value,writable:true,enumerable:true,configurable:true});}'
    + 'catch(_e){try{obj[prop]=value;}catch(_e2){}}}'
    + 'function defHidden(obj,prop,value){'
    + 'try{Object.defineProperty(obj,prop,{value:value,writable:true,enumerable:false,configurable:true});}'
    + 'catch(_e){try{obj[prop]=value;}catch(_e2){}}}'

    // ===== 2. navigator & userAgentData =====
    + 'var NAV=window.navigator;'
    + 'if(NAV){'
    + 'try{Object.defineProperty(window,"navigator",{value:NAV,configurable:true,enumerable:true,writable:false});}catch(_e){}'
    + 'def(NAV,"userAgent",CFG.ua);'
    + 'def(NAV,"appVersion",CFG.ua.substring(CFG.ua.indexOf("/")+1));'
    + 'def(NAV,"platform","Linux armv8l");'
    + 'def(NAV,"vendor","Google Inc.");'
    + 'def(NAV,"vendorSub","");'
    + 'def(NAV,"product","Gecko");'
    + 'def(NAV,"productSub","20030107");'
    + 'def(NAV,"language","en-US");'
    + 'def(NAV,"languages",Object.freeze(["en-US","en"]));'
    + 'def(NAV,"maxTouchPoints",CFG.maxTouchPoints);'
    + 'def(NAV,"hardwareConcurrency",CFG.hardwareConcurrency);'
    + 'def(NAV,"deviceMemory",CFG.deviceMemory);'
    + 'def(NAV,"webdriver",false);'
    + 'if(CFG.hideWebViewArtifacts){'
    + 'if(!window.chrome){def(window,"chrome",{});}'
    + 'if(window.chrome){'
    + 'if(!window.chrome.runtime){def(window.chrome,"runtime",{});}'
    + 'if(!window.chrome.app){def(window.chrome,"app",{isInstalled:false,InstallState:{DISABLED:"disabled",INSTALLED:"installed",NOT_INSTALLED:"not_installed"},RunningState:{CANNOT_RUN:"cannot_run",READY_TO_RUN:"ready_to_run",RUNNING:"running"}});}}}'
    + 'var BRANDS=' + jsBrandsLiteral(fp.brands) + ';'
    + 'var FULL_BRANDS=' + jsFullBrandsLiteral(fp.brands) + ';'
    + 'var UAD={'
    + 'brands:BRANDS,'
    + 'mobile:true===CFG.mobile,'
    + 'platform:"Android",'
    + 'toJSON:function(){return{brands:BRANDS,mobile:true===CFG.mobile,platform:"Android"};}'
    + '};'
    + 'UAD.getHighEntropyValues=function(hints){'
    + 'return Promise.resolve({'
    + 'architecture:"",bitness:"",brands:BRANDS,fullVersionList:FULL_BRANDS,'
    + 'mobile:true===CFG.mobile,model:CFG.model,platform:"Android",'
    + 'platformVersion:CFG.platformVersion,uaFullVersion:CFG.uaFullVersion,'
    + 'wow64:false,formFactors:["Mobile"]'
    + '});'
    + '};'
    + 'try{Object.defineProperty(NAV,"userAgentData",{value:UAD,configurable:true,enumerable:true,writable:false});}catch(_e){def(NAV,"userAgentData",UAD);}'
    + '}'

    // ===== 3. screen & viewport =====
    + 'try{'
    + 'var SCR=window.screen;'
    + 'if(SCR){'
    + 'def(SCR,"width",CFG.screenWidth);'
    + 'def(SCR,"height",CFG.screenHeight);'
    + 'def(SCR,"availWidth",CFG.screenWidth);'
    + 'def(SCR,"availHeight",CFG.screenHeight);'
    + 'def(SCR,"colorDepth",24);'
    + 'def(SCR,"pixelDepth",24);}'
    + 'def(window,"devicePixelRatio",CFG.devicePixelRatio);'
    + '}catch(_e){}'

    // ===== 4. US timezone & Intl & Date =====
    + 'var TZ=CFG.timezone;'
    + 'var TZ_OFF=CFG.timezoneOffsetMinutes;'
    + 'var OBS_DST=true===CFG.observesDst;'
    + buildUsDstTableJs()
    + 'function tzOffsetFor(utcMs){'
    + 'if(!OBS_DST){return TZ_OFF;}'
    + 'var d=new Date(utcMs);'
    + 'var y=d.getUTCFullYear();'
    // month/day in LOCAL-to-estimate time: approximate via UTC minus std offset
    + 'var shifted=new Date(utcMs-TZ_OFF*60000);'
    + 'var m=shifted.getUTCMonth();'
    + 'var dd=shifted.getUTCDate();'
    + 'var hh=shifted.getUTCHours();'
    + 'void y;'
    + 'return TZ_OFF-__usDstOffsetMinutes(y,m,dd,hh);'
    + '}'
    + 'function fmtOffset(minutes){'
    + 'var sign=minutes>=0?"-":"+";'
    + 'var abs=Math.abs(minutes);'
    + 'var h=Math.floor(abs/60);'
    + 'var m=abs%60;'
    + 'return "GMT"+sign+(h<10?"0":"")+h+(m<10?"0":"")+m;'
    + '}'
    + 'var TZ_NAMES={'
    + '"America/New_York":["Eastern Standard Time","Eastern Daylight Time"],'
    + '"America/Chicago":["Central Standard Time","Central Daylight Time"],'
    + '"America/Denver":["Mountain Standard Time","Mountain Daylight Time"],'
    + '"America/Phoenix":["Mountain Standard Time","Mountain Standard Time"],'
    + '"America/Los_Angeles":["Pacific Standard Time","Pacific Daylight Time"],'
    + '"America/Anchorage":["Alaska Standard Time","Alaska Daylight Time"],'
    + '"Pacific/Honolulu":["Hawaii-Aleutian Standard Time","Hawaii-Aleutian Standard Time"]'
    + '};'
    + 'var TZ_PAIR=TZ_NAMES[TZ]||["Eastern Standard Time","Eastern Daylight Time"];'
    + 'function tzName(utcMs){'
    + 'if(!OBS_DST){return TZ_PAIR[0];}'
    + 'var std=new Date(utcMs+TZ_OFF*60000);'
    + 'var d=new Date(utcMs);'
    + 'void std;'
    + 'var offNow=tzOffsetFor(d.getTime());'
    + 'return offNow===TZ_OFF?TZ_PAIR[0]:TZ_PAIR[1];'
    + '}'
    // 4a. Intl virtualization
    + 'try{'
    + 'var OrigDTF=Intl.DateTimeFormat;'
    + 'var locale=CFG.locale||"en-US";'
    + 'function PatchedDTF(){'
    + 'var args=Array.prototype.slice.call(arguments);'
    + 'if(args.length===0){args=[locale];}'
    + 'else if(typeof args[0]==="undefined"||args[0]===null){args[0]=locale;}'
    + 'else if(Object.prototype.toString.call(args[0])==="[object Array]"&&args[0].length===0){args[0]=locale;}'
    + 'if(args.length>1&&args[1]&&typeof args[1]==="object"){'
    + 'if(!args[1].timeZone){args[1].timeZone=TZ;}'
    + '}else{args[1]={timeZone:TZ};}'
    + 'var inst;'

    + 'if(this instanceof PatchedDTF){inst=new (Function.prototype.bind.apply(OrigDTF,[null].concat(args)))();}'
    + 'else{inst=Function.prototype.bind.apply(OrigDTF,[null].concat(args));}'
    + 'var origRO=inst.resolvedOptions?inst.resolvedOptions.bind(inst):null;'
    + 'inst.resolvedOptions=function(){var r=origRO?origRO():{};r.locale=locale;r.timeZone=TZ;return r;};'
    + 'markNative(inst.resolvedOptions);'
    + 'return inst;'
    + '}'
    + 'PatchedDTF.prototype=OrigDTF.prototype;'
    // P0-APP-4/P1-APP-7: the shared prototype must not expose the native
    // formatter through `.constructor`, or a page can recover the real
    // device timezone via `new (Intl.DateTimeFormat.prototype.constructor)()`.
    + 'try{Object.defineProperty(PatchedDTF.prototype,"constructor",{value:PatchedDTF,writable:true,configurable:true});}catch(_e){}'
    + 'markNative(PatchedDTF);'
    + 'try{Object.defineProperty(PatchedDTF,"name",{value:"DateTimeFormat",enumerable:false});}catch(_e){}'
    + 'def(Intl,"DateTimeFormat",PatchedDTF);'
    + '}catch(_e){}'
    + 'try{'
    + 'var OrigDF=Intl.DateTimeFormat.prototype.format;'
    + '}catch(_e){}'
    // 4b. Date virtualization
    // Invalid dates (new Date(NaN)) must behave like the native engine: every
    // local-time getter returns NaN, string methods return "Invalid Date".
    + 'var OrigGTO=Date.prototype.getTimezoneOffset;'
    + 'Date.prototype.getTimezoneOffset=function(){'
    + 'var t=this.getTime();'
    + 'try{return isNaN(t)?NaN:tzOffsetFor(t);}catch(_e){return TZ_OFF;}};'
    + 'markNative(Date.prototype.getTimezoneOffset);'
    + 'function pad2(n){return (n<10?"0":"")+n;}'
    + 'function dateParts(d){'
    + 'var off=tzOffsetFor(d.getTime());'
    + 'var shifted=new Date(d.getTime()-off*60000);'
    + 'return {y:shifted.getUTCFullYear(),mo:shifted.getUTCMonth(),dd:shifted.getUTCDate(),'
    + 'h:shifted.getUTCHours(),mi:shifted.getUTCMinutes(),s:shifted.getUTCSeconds(),'
    + 'ms:shifted.getUTCMilliseconds(),wd:shifted.getUTCDay(),off:off};'
    + '}'
    + 'var WD=["Sun","Mon","Tue","Wed","Thu","Fri","Sat"];'
    + 'var MO=["Jan","Feb","Mar","Apr","May","Jun","Jul","Aug","Sep","Oct","Nov","Dec"];'
    + 'function usDateString(d){var t=d.getTime();if(isNaN(t)){return "Invalid Date";}var p=dateParts(d);return MO[p.mo]+" "+pad2(p.dd)+" "+p.y;}'
    + 'function usTimeString(d){var t=d.getTime();if(isNaN(t)){return "Invalid Date";}var p=dateParts(d);return pad2(p.h)+":"+pad2(p.mi)+":"+pad2(p.s)+" "+fmtOffset(p.off)+" ("+tzName(t)+")";}'
    + 'var toStrPrefix=function(d){var t=d.getTime();if(isNaN(t)){return "Invalid Date";}var p=dateParts(d);return WD[p.wd]+" "+MO[p.mo]+" "+pad2(p.dd)+" "+p.y+" ";};'
    // Local-time getters: without these a site can compare getHours() (real
    // device wall clock) with getTimezoneOffset() (spoofed) and detect the
    // mismatch instantly. Every getter delegates to the same dateParts().
    + 'Date.prototype.getFullYear=function(){var t=this.getTime();return isNaN(t)?NaN:dateParts(this).y;};'
    + 'markNative(Date.prototype.getFullYear);'
    + 'Date.prototype.getYear=function(){var t=this.getTime();return isNaN(t)?NaN:dateParts(this).y-1900;};'
    + 'markNative(Date.prototype.getYear);'
    + 'Date.prototype.getMonth=function(){var t=this.getTime();return isNaN(t)?NaN:dateParts(this).mo;};'
    + 'markNative(Date.prototype.getMonth);'
    + 'Date.prototype.getDate=function(){var t=this.getTime();return isNaN(t)?NaN:dateParts(this).dd;};'
    + 'markNative(Date.prototype.getDate);'
    + 'Date.prototype.getDay=function(){var t=this.getTime();return isNaN(t)?NaN:dateParts(this).wd;};'
    + 'markNative(Date.prototype.getDay);'
    + 'Date.prototype.getHours=function(){var t=this.getTime();return isNaN(t)?NaN:dateParts(this).h;};'
    + 'markNative(Date.prototype.getHours);'
    + 'Date.prototype.getMinutes=function(){var t=this.getTime();return isNaN(t)?NaN:dateParts(this).mi;};'
    + 'markNative(Date.prototype.getMinutes);'
    + 'Date.prototype.getSeconds=function(){var t=this.getTime();return isNaN(t)?NaN:dateParts(this).s;};'
    + 'markNative(Date.prototype.getSeconds);'
    + 'Date.prototype.getMilliseconds=function(){var t=this.getTime();return isNaN(t)?NaN:dateParts(this).ms;};'
    + 'markNative(Date.prototype.getMilliseconds);'
    + 'Date.prototype.toDateString=function(){var t=this.getTime();return isNaN(t)?"Invalid Date":toStrPrefix(this).trim();};'
    + 'markNative(Date.prototype.toDateString);'
    + 'Date.prototype.toTimeString=function(){var t=this.getTime();return isNaN(t)?"Invalid Date":usTimeString(this);};'
    + 'markNative(Date.prototype.toTimeString);'
    + 'var origToString=Date.prototype.toString;'
    + 'Date.prototype.toString=function(){var t=this.getTime();return isNaN(t)?"Invalid Date":toStrPrefix(this)+usTimeString(this);};'
    + 'markNative(Date.prototype.toString);'
    + 'Date.prototype.toLocaleString=function(l,o){'
    + 'if(isNaN(this.getTime())){return "Invalid Date";}'
    + 'try{var dtf=new (Intl.DateTimeFormat)(l,o);return dtf.format(this);}catch(_e){return toStrPrefix(this)+usTimeString(this);}};'
    + 'markNative(Date.prototype.toLocaleString);'
    + 'Date.prototype.toLocaleDateString=function(l,o){'
    + 'if(isNaN(this.getTime())){return "Invalid Date";}'
    + 'try{var opt=o?Object.assign({},o):{};opt.year=opt.year||"numeric";opt.month=opt.month||"long";opt.day=opt.day||"numeric";'
    + 'var dtf=new (Intl.DateTimeFormat)(l,opt);return dtf.format(this);}catch(_e){return usDateString(this);}};'
    + 'markNative(Date.prototype.toLocaleDateString);'
    + 'Date.prototype.toLocaleTimeString=function(l,o){'
    + 'if(isNaN(this.getTime())){return "Invalid Date";}'
    + 'try{var opt=o?Object.assign({},o):{};opt.hour=opt.hour||"2-digit";opt.minute=opt.minute||"2-digit";opt.second=opt.second||"2-digit";'
    + 'var dtf=new (Intl.DateTimeFormat)(l,opt);return dtf.format(this);}catch(_e){return usTimeString(this).split(" ")[0];}};'
    + 'markNative(Date.prototype.toLocaleTimeString);'

    // ===== 4c. Date constructor + Date.parse virtualization =====
    // P1-APP-7: patching only the getters still lets a site construct a Date
    // from LOCAL components (`new Date(2025,0,1)`) or parse a timezone-less
    // ISO string; both use the ENGINE's real timezone (Asia/Shanghai here)
    // and expose the device location. The constructor and Date.parse are
    // wrapped so components/strings are interpreted in the spoofed US zone.
    + 'try{'
    + 'var OrigDate=Date;'
    + 'var ISO_LOCAL_RE=/^(\\d{4})-(\\d{2})-(\\d{2})[T ](\\d{2}):(\\d{2})(?::(\\d{2})(?:\\.(\\d{1,3}))?)?$/;'
    + 'function isoLocalToUtcMs(str){'
    + 'try{'
    + 'var m=ISO_LOCAL_RE.exec(str);'
    + 'if(!m){return null;}'
    + 'var ms=m[7]?parseInt((m[7]+"00").substring(0,3),10):0;'
    + 'var utc=OrigDate.UTC(parseInt(m[1],10),parseInt(m[2],10)-1,parseInt(m[3],10),'
    + 'parseInt(m[4],10),parseInt(m[5],10),m[6]?parseInt(m[6],10):0,ms);'
    + 'if(isNaN(utc)){return null;}'
    + 'var off=tzOffsetFor(utc);'
    + 'return utc+off*60000;'
    + '}catch(_e){return null;}'
    + '}'
    + 'function PatchedDate(){'
    + 'var args=Array.prototype.slice.call(arguments);'
    + 'if(!(this instanceof PatchedDate)){try{return new PatchedDate().toString();}catch(_e){return OrigDate();}}'
    + 'if(args.length===0){return new OrigDate();}'
    + 'if(args.length===1){'
    + 'var v=args[0];'
    + 'if(typeof v==="string"){var shifted=isoLocalToUtcMs(v);if(shifted!==null){return new OrigDate(shifted);}}'
    + 'return new OrigDate(v);'
    + '}'
    + 'var y=Number(args[0]);'
    + 'var mo=Number(args[1]);'
    + 'var dd=args.length>2?Number(args[2]):1;'
    + 'var hh=args.length>3?Number(args[3]):0;'
    + 'var mi=args.length>4?Number(args[4]):0;'
    + 'var ss=args.length>5?Number(args[5]):0;'
    + 'var mms=args.length>6?Number(args[6]):0;'
    + 'var asUtc=OrigDate.UTC(y,mo,dd,hh,mi,ss,mms);'
    + 'if(isNaN(asUtc)){return new OrigDate(NaN);}'
    + 'var off=tzOffsetFor(asUtc);'
    + 'return new OrigDate(asUtc+off*60000);'
    + '}'
    + 'PatchedDate.prototype=OrigDate.prototype;'
    + 'PatchedDate.now=OrigDate.now;'
    + 'PatchedDate.UTC=OrigDate.UTC;'
    + 'PatchedDate.parse=function(str){'
    + 'try{if(typeof str==="string"){var shifted=isoLocalToUtcMs(str);if(shifted!==null){return shifted;}}}catch(_e){}'
    + 'return OrigDate.parse.apply(OrigDate,arguments);'
    + '};'
    + 'markNative(PatchedDate);markNative(PatchedDate.parse);'
    + 'try{Object.defineProperty(PatchedDate,"name",{value:"Date",enumerable:false});}catch(_e){}'
    // `Date.prototype.constructor` must not recover the native constructor.
    + 'try{Object.defineProperty(OrigDate.prototype,"constructor",{value:PatchedDate,writable:true,configurable:true});}catch(_e){}'
    + 'try{def(window,"Date",PatchedDate);}catch(_e){}'
    + '}catch(_e){}'

    // ===== 5. canvas noise =====
    + (fp.canvasNoiseEnabled ? buildCanvasNoiseJs() : '')

    // ===== 6. webgl spoofing & noise =====
    + (fp.webglNoiseEnabled ? buildWebGLJs() : '')

    // ===== 7. audio noise =====
    + (fp.audioNoiseEnabled ? buildAudioNoiseJs() : '')

    // ===== 8. client rects noise =====
    + (fp.clientRectsNoiseEnabled ? buildClientRectsJs() : '')

    // ===== 9. WebRTC guard =====
    + (fp.webrtcProtectionEnabled ? buildWebRtcGuardJs() : '')

    // ===== 10. iframe propagation =====
    + buildIframePropagationJs()

    // ===== footer =====
    + '}catch(__museErr){}'
    + '})();';
  return js;
}

/** Canvas 2D + OffscreenCanvas deterministic noise patch script. */
function buildCanvasNoiseJs(): string {
  return ''
    + 'try{'
    + 'function perturbCanvas(ctx,w,h){'
    + 'try{'
    + 'var img=ctx.getImageData(0,0,Math.min(w,64),Math.min(h,64));'
    + 'var d=img.data;'
    + 'for(var y=0;y<img.height;y++){for(var x=0;x<img.width;x++){'
    + 'var i=(y*img.width+x)*4;'
    + 'for(var c=0;c<3;c++){var n=noiseFor(SEED,x,y,i+c);if(d[i+c]!==0&&d[i+c]!==255){d[i+c]=Math.max(0,Math.min(255,d[i+c]+n));}}'
    + '}}'
    + 'ctx.putImageData(img,0,0);'
    + '}catch(_e){}}'
    + 'var origToDataURL=HTMLCanvasElement.prototype.toDataURL;'
    + 'HTMLCanvasElement.prototype.toDataURL=function(){'
    + 'try{perturbCanvas(this.getContext("2d"),this.width,this.height);}catch(_e){}'
    + 'return origToDataURL.apply(this,arguments);};'
    + 'markNative(HTMLCanvasElement.prototype.toDataURL);'
    + 'var origToBlob=HTMLCanvasElement.prototype.toBlob;'
    + 'HTMLCanvasElement.prototype.toBlob=function(cb,type,q){'
    + 'try{perturbCanvas(this.getContext("2d"),this.width,this.height);}catch(_e){}'
    + 'return origToBlob.call(this,cb,type,q);};'
    + 'markNative(HTMLCanvasElement.prototype.toBlob);'
    + 'var origGetImageData=CanvasRenderingContext2D.prototype.getImageData;'
    + 'CanvasRenderingContext2D.prototype.getImageData=function(sx,sy,sw,sh){'
    + 'var img=origGetImageData.apply(this,arguments);'
    // Bounded probe window: per-call cost stays at most 64x64x3 noise
    // values even when an app reads a full-screen canvas every frame.
    + 'try{var d=img.data;var w=Math.min(img.width,64);var h=Math.min(img.height,64);'
    + 'for(var y=0;y<h;y++){for(var x=0;x<w;x++){'
    + 'var i=(y*img.width+x)*4;'
    + 'for(var c=0;c<3;c++){var n=noiseFor(SEED,sx+x,sy+y,i+c);if(d[i+c]!==0&&d[i+c]!==255){d[i+c]=Math.max(0,Math.min(255,d[i+c]+n));}}'
    + '}}'
    + '}catch(_e){}'
    + 'return img;};'
    + 'markNative(CanvasRenderingContext2D.prototype.getImageData);'
    + 'if(typeof OffscreenCanvas!=="undefined"&&OffscreenCanvas.prototype&&OffscreenCanvas.prototype.convertToBlob){'
    + 'var origConvert=OffscreenCanvas.prototype.convertToBlob;'
    + 'OffscreenCanvas.prototype.convertToBlob=function(){'
    + 'try{perturbCanvas(this.getContext("2d"),this.width,this.height);}catch(_e){}'
    + 'return origConvert.apply(this,arguments);};'
    + 'markNative(OffscreenCanvas.prototype.convertToBlob);'
    + '}'
    + '}catch(_e){}';
}

/** WebGL vendor/renderer spoof + readPixels noise script. */
function buildWebGLJs(): string {
  return ''
    + 'try{'
    + 'var UNMASKED_VENDOR=37445,UNMASKED_RENDERER=37446,VENDOR=7936,RENDERER=7937;'
    + 'function patchGL(proto){'
    + 'if(!proto){return;}'
    + 'var origGetParameter=proto.getParameter;'
    + 'proto.getParameter=function(p){'
    + 'if(p===UNMASKED_VENDOR||p===VENDOR){return CFG.webglVendor;}'
    + 'if(p===UNMASKED_RENDERER||p===RENDERER){return CFG.webglRenderer;}'
    + 'return origGetParameter.apply(this,arguments);};'
    + 'markNative(proto.getParameter);'
    + 'if(proto.readPixels){'
    + 'var origReadPixels=proto.readPixels;'
    + 'proto.readPixels=function(x,y,w,h,fmt,type,pixels){'
    + 'var r=origReadPixels.apply(this,arguments);'
    + 'try{'
    + 'if(pixels&&pixels.length){'
    + 'var cnt=Math.min(pixels.length,256);'
    + 'for(var i=0;i<cnt;i++){var n=noiseFor(SEED,x+i,y,i);if(pixels[i]!==0&&pixels[i]!==255){pixels[i]=Math.max(0,Math.min(255,pixels[i]+n));}}'
    + '}'
    + '}catch(_e){}'
    + 'return r;};'
    + 'markNative(proto.readPixels);}'
    + '}'
    + 'if(typeof WebGLRenderingContext!=="undefined"){patchGL(WebGLRenderingContext.prototype);}'
    + 'if(typeof WebGL2RenderingContext!=="undefined"){patchGL(WebGL2RenderingContext.prototype);}'
    + '}catch(_e){}';
}

/** AudioContext deterministic noise script. */
function buildAudioNoiseJs(): string {
  return ''
    + 'try{'
    // Deterministic per-profile noise tables built once from the seeded
    // PRNG; per-call work is a bounded add loop with no PRNG churn.
    //
    // Amplitudes are deliberately tiny (sub-audible) but sized to survive
    // Float32 quantization: channel samples near 1.0 resolve at ~1.2e-7 and
    // analyser dB bins near -100 dB resolve at ~7.6e-6. A smaller dither
    // would be rounded away on the hottest paths and make every profile's
    // hash identical.
    + 'var AUDIO_NOISE=new Float32Array(512);'
    + 'for(var an=0;an<512;an++){AUDIO_NOISE[an]=(prng()-0.5)*2e-6;}'
    + 'var ANALYSER_NOISE=new Float32Array(256);'
    + 'for(var bn=0;bn<256;bn++){ANALYSER_NOISE[bn]=(prng()-0.5)*1e-5;}'
    + 'var ANALYSER_FLOOR=-100;'
    + 'function finiteNumber(v){return typeof v==="number"&&isFinite(v);}'
    // getChannelData returns the LIVE backing store, so adding noise on every
    // read would accumulate with the page's call count and drift the samples.
    // A per-(buffer, channel) bitmask makes the dither one-shot and keeps
    // playback intact (pages fill a fresh buffer through the first read; the
    // fingerprint read of a rendered buffer still sees the perturbation).
    + 'var AUDIO_PATCHED=(typeof WeakMap!=="undefined")?new WeakMap():null;'
    + 'if(typeof AudioBuffer!=="undefined"&&AudioBuffer.prototype&&AudioBuffer.prototype.getChannelData){'
    + 'var origGetChannelData=AudioBuffer.prototype.getChannelData;'
    + 'AudioBuffer.prototype.getChannelData=function(ch){'
    + 'var data=origGetChannelData.apply(this,arguments);'
    + 'try{'
    + 'var chIdx=(typeof ch==="number"&&ch>=0)?(ch|0):0;'
    + 'var bit=1<<chIdx;'
    + 'var mask=AUDIO_PATCHED?AUDIO_PATCHED.get(this):undefined;'
    + 'if(typeof mask!=="number"){mask=0;}'
    + 'if(!AUDIO_PATCHED||(mask&bit)===0){'
    + 'for(var i=0;i<data.length&&i<512;i++){'
    + 'var sample=data[i];'
    + 'data[i]=finiteNumber(sample)?sample+AUDIO_NOISE[i]:AUDIO_NOISE[i];'
    + '}'
    + 'if(AUDIO_PATCHED){try{AUDIO_PATCHED.set(this,mask|bit);}catch(_e){}}'
    + '}'
    + '}catch(_e){}'
    + 'return data;};'
    + 'markNative(AudioBuffer.prototype.getChannelData);}'
    + 'if(typeof AnalyserNode!=="undefined"&&AnalyserNode.prototype&&AnalyserNode.prototype.getFloatFrequencyData){'
    + 'var origGetFloatFreq=AnalyserNode.prototype.getFloatFrequencyData;'
    + 'AnalyserNode.prototype.getFloatFrequencyData=function(arr){'
    + 'var r=origGetFloatFreq.apply(this,arguments);'
    + 'try{'
    + 'for(var i=0;i<arr.length&&i<256;i++){'
    // A silent analyser legally reports -Infinity (20*log10(0)). Adding a
    // finite dither to -Infinity leaves -Infinity, which turns any page's
    // weighted sum into Infinity and collapses every profile to one constant
    // hash. Floor the bin at the Web Audio minDecibels default (-100 dB)
    // first, then apply the seed dither so the output is finite and distinct.
    + 'var db=arr[i];'
    + 'arr[i]=(finiteNumber(db)?db:ANALYSER_FLOOR)+ANALYSER_NOISE[i];'
    + '}'
    + '}catch(_e){}'
    + 'return r;};'
    + 'markNative(AnalyserNode.prototype.getFloatFrequencyData);}'
    + '}catch(_e){}';
}

/** ClientRects deterministic sub-pixel noise script. */
function buildClientRectsJs(): string {
  return ''
    + 'try{'
    // Offsets are hashed ONCE from the profile seed. The patched
    // getBoundingClientRect/getClientRects wrappers (called hundreds of
    // times per second during scrolling) only copy numbers — no hashing,
    // no regex, no defineProperty, one small rect object per result.
    //
    // The jitter is a pure sub-pixel TRANSLATION (±0.0001 px): every edge
    // moves by the same offset and width/height stay untouched, so
    // `right-left === width` / `bottom-top === height` still hold. Adding
    // the offset to width/height as well would report a rectangle whose
    // own fields disagree — a trivially detectable and unrealistic shape —
    // while still being far too small to affect layout or scrolling.
    + 'var RECT_DX=noiseFor(SEED,1,0,1)*0.0001;'
    + 'var RECT_DY=noiseFor(SEED,0,1,2)*0.0001;'
    + 'function JRect(rect){'
    + 'this.x=rect.x+RECT_DX;this.y=rect.y+RECT_DY;'
    + 'this.width=rect.width;this.height=rect.height;'
    + 'this.top=rect.top+RECT_DY;this.right=rect.right+RECT_DX;'
    + 'this.bottom=rect.bottom+RECT_DY;this.left=rect.left+RECT_DX;'
    + '}'
    + 'try{Object.defineProperty(JRect.prototype,"toJSON",'
    + '{value:function(){return this;},enumerable:false,configurable:true,writable:true});}'
    + 'catch(_e){JRect.prototype.toJSON=function(){return this;};}'
    + 'function jitterRect(rect){return rect?new JRect(rect):rect;}'
    + 'function listItem(idx){return this[idx];}'
    + 'function jitterList(list){'
    + 'try{var n=list?list.length:0;var out=new Array(n);'
    + 'for(var i=0;i<n;i++){out[i]=new JRect(list[i]);}'
    + 'out.item=listItem;return out;}catch(_e){return list;}}'
    + 'function patchRectProto(proto){'
    + 'if(!proto){return;}'
    + 'var origGBCR=proto.getBoundingClientRect;'
    + 'if(origGBCR){proto.getBoundingClientRect=function(){'
    + 'return jitterRect(origGBCR.call(this));};'
    + 'markNative(proto.getBoundingClientRect);}'
    + 'var origGCRs=proto.getClientRects;'
    + 'if(origGCRs){proto.getClientRects=function(){'
    + 'return jitterList(origGCRs.call(this));};'
    + 'markNative(proto.getClientRects);}'
    + '}'
    + 'if(typeof Element!=="undefined"){patchRectProto(Element.prototype);}'
    + 'if(typeof Range!=="undefined"){patchRectProto(Range.prototype);}'
    + '}catch(_e){}';
}

/**
 * Bulletproof WebRTC IP-leak lockdown.
 *
 * Emitted WITHOUT an outer try/catch on purpose: `patchWebRtcOnWindow` must
 * be declared in the main IIFE `try{}` block so the later iframe-propagation
 * block (strict-mode block scoping) can still see it. All risky work is
 * guarded individually inside the function.
 *
 * Defense in depth, for the main window AND every same-origin iframe:
 *  - constructor: clone config, force `iceServers=[]`,
 *    `iceTransportPolicy='relay'`, `iceCandidatePoolSize=0`;
 *  - `setConfiguration()`: re-force the same lock (a site cannot re-enable
 *    STUN / `all` after construction);
 *  - `addEventListener('icecandidate')`: drop every non-relay candidate;
 *    `icecandidateerror` is silenced;
 *  - `onicecandidate`: registered through the NATIVE prototype descriptor so
 *    end-of-candidates (`ev.candidate === null`) still fires while every
 *    non-relay candidate is dropped; the getter returns the user's own fn;
 *  - `createOffer`/`createAnswer`/`setLocalDescription`: scrub SDP;
 *  - `localDescription`/`currentLocalDescription`/`pendingLocalDescription`:
 *    scrubbed getters;
 *  - `getStats()`: drops `local-candidate`, non-relay `candidate-pair`, and
 *    any `ip`/`address` field.
 *
 * `createDataChannel` is deliberately left working: sites probing WebRTC
 * keep functioning, but no non-relay candidate or IP is ever exposed.
 */
function buildWebRtcGuardJs(): string {
  return ''
    + 'function patchWebRtcOnWindow(win){'
    + 'if(!win){return;}'
    + 'try{'
    + 'if(win.__museRtcPatched===true){return;}'
    + 'Object.defineProperty(win,"__museRtcPatched",{value:true,enumerable:false,configurable:false,writable:false});'
    + '}catch(_markerErr){try{win.__museRtcPatched=true;}catch(_markerErr2){return;}}'
    // ---- SDP scrubbers (relay candidate lines only; wildcard c= lines) ----
    + 'function scrubSdp(sdp){'
    + 'try{'
    + 'if(typeof sdp!=="string"){return sdp;}'
    + 'var lines=sdp.split(/\\r\\n|\\r|\\n/);'
    + 'var out=[];'
    + 'for(var i=0;i<lines.length;i++){'
    + 'var line=lines[i];'
    + 'if(line.indexOf("a=candidate:")===0){'
    + 'if(line.indexOf(" typ relay")<0){continue;}'
    + '}else if(line.indexOf("c=IN IP4 ")===0){'
    + 'if(line.trim()!=="c=IN IP4 0.0.0.0"){line="c=IN IP4 0.0.0.0";}'
    + '}else if(line.indexOf("c=IN IP6 ")===0){'
    + 'if(line.trim()!=="c=IN IP6 ::"){line="c=IN IP6 ::";}'
    + '}'
    + 'out.push(line);'
    + '}'
    + 'return out.join("\\r\\n");'
    + '}catch(_e){return sdp;}'
    + '}'
    + 'function scrubDesc(desc){'
    + 'try{'
    + 'if(!desc||typeof desc!=="object"||typeof desc.sdp!=="string"){return desc;}'
    + 'return{type:desc.type,sdp:scrubSdp(desc.sdp)};'
    + '}catch(_e){return desc;}'
    + '}'
    + 'function isLeakyCandidate(cand){'
    + 'try{'
    + 'if(!cand||!cand.candidate||typeof cand.candidate!=="string"){return false;}'
    + 'if(cand.candidate.length===0){return false;}'
    + 'return cand.candidate.indexOf(" typ relay")<0;'
    + '}catch(_e){return false;}'
    + '}'
    + 'function guardPC(OrigPC){'
    + 'if(typeof OrigPC!=="function"){return OrigPC;}'
    + 'function PatchedPC(cfg,filters){'
    + 'var safe=cfg&&typeof cfg==="object"?Object.assign({},cfg):{};'
    + 'safe.iceServers=[];'
    + 'safe.iceTransportPolicy="relay";'
    + 'safe.iceCandidatePoolSize=0;'
    + 'var inst=new OrigPC(safe,filters);'
    // setConfiguration: cannot re-enable STUN / policy "all"
    + 'try{'
    + 'var origSetConfig=inst.setConfiguration;'
    + 'if(typeof origSetConfig==="function"){'
    + 'inst.setConfiguration=function(config){'
    + 'var next=config&&typeof config==="object"?Object.assign({},config):{};'
    + 'next.iceServers=[];next.iceTransportPolicy="relay";next.iceCandidatePoolSize=0;'
    + 'return origSetConfig.call(inst,next);};'
    + 'markNative(inst.setConfiguration);}'
    + '}catch(_e){}'
    // addEventListener('icecandidate') + silent icecandidateerror
    + 'try{'
    + 'var origAddEventListener=inst.addEventListener?inst.addEventListener.bind(inst):null;'
    + 'if(origAddEventListener){'
    + 'inst.addEventListener=function(type,listener,options){'
    + 'if(type==="icecandidate"&&typeof listener==="function"){'
    + 'var wrapped=function(ev){try{if(ev&&isLeakyCandidate(ev.candidate)){return;}}catch(_e){}return listener.call(this,ev);};'
    + 'return origAddEventListener(type,wrapped,options);}'
    + 'if(type==="icecandidateerror"&&typeof listener==="function"){'
    + 'var silent=function(ev){void ev;return;};'
    + 'return origAddEventListener(type,silent,options);}'
    + 'return origAddEventListener(type,listener,options);};'
    + 'markNative(inst.addEventListener);}'
    + '}catch(_e){}'
    // onicecandidate through the NATIVE prototype descriptor
    + 'try{'
    + 'var proto=OrigPC.prototype;'
    + 'var protoDesc=proto?Object.getOwnPropertyDescriptor(proto,"onicecandidate"):null;'
    + 'var storedHandler=null;'
    + 'var getHandler=function(){return storedHandler;};'
    + 'var setHandler=function(fn){'
    + 'storedHandler=typeof fn==="function"?fn:null;'
    + 'var wrapped=typeof fn==="function"?function(ev){try{if(ev&&isLeakyCandidate(ev.candidate)){return;}}catch(_e){}return fn.call(this,ev);}:fn;'
    + 'if(protoDesc&&protoDesc.set){try{protoDesc.set.call(inst,wrapped);}catch(_e){}}'
    + '};'
    + 'markNative(getHandler);markNative(setHandler);'
    + 'Object.defineProperty(inst,"onicecandidate",{'
    + 'configurable:true,enumerable:true,'
    + 'get:getHandler,set:setHandler'
    + '});'
    + '}catch(_e){}'
    // createOffer / createAnswer -> scrubbed descriptor promise
    + 'try{'
    + 'var origCreateOffer=inst.createOffer;'
    + 'if(typeof origCreateOffer==="function"){'
    + 'inst.createOffer=function(){'
    + 'var p=origCreateOffer.apply(inst,arguments);'
    + 'if(!p||typeof p.then!=="function"){return p;}'
    + 'return p.then(function(desc){return scrubDesc(desc);});};'
    + 'markNative(inst.createOffer);}'
    + '}catch(_e){}'
    + 'try{'
    + 'var origCreateAnswer=inst.createAnswer;'
    + 'if(typeof origCreateAnswer==="function"){'
    + 'inst.createAnswer=function(){'
    + 'var p=origCreateAnswer.apply(inst,arguments);'
    + 'if(!p||typeof p.then!=="function"){return p;}'
    + 'return p.then(function(desc){return scrubDesc(desc);});};'
    + 'markNative(inst.createAnswer);}'
    + '}catch(_e){}'
    // setLocalDescription scrubs the SDP it applies
    + 'try{'
    + 'var origSetLocalDescription=inst.setLocalDescription;'
    + 'if(typeof origSetLocalDescription==="function"){'
    + 'inst.setLocalDescription=function(desc){'
    + 'return origSetLocalDescription.call(inst,desc?scrubDesc(desc):desc);};'
    + 'markNative(inst.setLocalDescription);}'
    + '}catch(_e){}'
    // scrubbed description getters (native getters re-read, then scrub)
    + 'try{'
    + 'var proto2=OrigPC.prototype;'
    + 'function defineScrubbedGetter(name){'
    + 'try{'
    + 'var d=proto2?Object.getOwnPropertyDescriptor(proto2,name):null;'
    + 'if(!d||!d.get){return;}'
    + 'var getter=function(){return scrubDesc(d.get.call(inst));};'
    + 'markNative(getter);'
    + 'Object.defineProperty(inst,name,{configurable:true,enumerable:true,get:getter});'
    + '}catch(_e){}'
    + '}'
    + 'defineScrubbedGetter("localDescription");'
    + 'defineScrubbedGetter("currentLocalDescription");'
    + 'defineScrubbedGetter("pendingLocalDescription");'
    + '}catch(_e){}'
    // getStats(): no local-candidate / non-relay pair / raw ip|address
    + 'try{'
    + 'var origGetStats=inst.getStats;'
    + 'if(typeof origGetStats==="function"){'
    + 'inst.getStats=function(){'
    + 'var p=origGetStats.apply(inst,arguments);'
    + 'if(!p||typeof p.then!=="function"){return p;}'
    + 'return p.then(function(report){'
    + 'try{'
    + 'if(!report||typeof report.forEach!=="function"){return report;}'
    + 'var MapCtor=(win&&win.Map)?win.Map:Map;'
    + 'var filtered=new MapCtor();'
    + 'report.forEach(function(stat,key){'
    + 'try{'
    + 'if(!stat){return;}'
    + 'var t=stat.type;'
    + 'if(t==="local-candidate"){return;}'
    + 'if(t==="candidate-pair"&&stat.candidateType&&stat.candidateType!=="relay"){return;}'
    + 'var clean=stat;'
    + 'if(stat.ip!==undefined||stat.address!==undefined){'
    + 'clean={};'
    + 'for(var k in stat){if(k!=="ip"&&k!=="address"){try{clean[k]=stat[k];}catch(_e2){}}}'
    + '}'
    + 'filtered.set(key,clean);'
    + '}catch(_e){}'
    + '});'
    + 'return filtered;'
    + '}catch(_e){return report;}'
    + '});'
    + '};'
    + 'markNative(inst.getStats);}'
    + '}catch(_e){}'
    + 'return inst;}'
    + 'PatchedPC.prototype=OrigPC.prototype;'
    // ---- P0-APP-4: native prototype hardening ----
    // The instance-level wrappers above are bypassable:
    //   const Native = RTCPeerConnection.prototype.constructor;
    //   RTCPeerConnection.prototype.setConfiguration.call(pc, {policy:'all', …});
    // Patch the NATIVE prototype itself (once per realm) so every route —
    // including `.call`/`.apply` on the prototype — is guarded.
    + 'try{'
    + 'var protoP=OrigPC.prototype;'
    + 'if(protoP&&protoP.__museRtcProtoPatched!==true){'
    + 'try{Object.defineProperty(protoP,"__museRtcProtoPatched",{value:true,enumerable:false,configurable:false,writable:false});}catch(_mp){protoP.__museRtcProtoPatched=true;}'
    // `.constructor` must yield the guarded constructor, never the native one.
    + 'try{Object.defineProperty(protoP,"constructor",{value:PatchedPC,writable:true,configurable:true});}catch(_mc){}'
    + 'function lockRtcConfig(config){'
    + 'var next=config&&typeof config==="object"?Object.assign({},config):{};'
    + 'next.iceServers=[];next.iceTransportPolicy="relay";next.iceCandidatePoolSize=0;'
    + 'return next;'
    + '}'
    + 'function patchProtoMethod(name,factory){'
    + 'try{'
    + 'var orig=protoP[name];'
    + 'if(typeof orig!=="function"){return;}'
    + 'var wrapped=factory(orig);'
    + 'markNative(wrapped);'
    + 'protoP[name]=wrapped;'
    + '}catch(_e){}'
    + '}'
    + 'patchProtoMethod("setConfiguration",function(orig){'
    + 'return function(config){return orig.call(this,lockRtcConfig(config));};'
    + '});'
    + 'patchProtoMethod("createOffer",function(orig){'
    + 'return function(){'
    + 'var p=orig.apply(this,arguments);'
    + 'if(!p||typeof p.then!=="function"){return p;}'
    + 'return p.then(function(desc){return scrubDesc(desc);});'
    + '};'
    + '});'
    + 'patchProtoMethod("createAnswer",function(orig){'
    + 'return function(){'
    + 'var p=orig.apply(this,arguments);'
    + 'if(!p||typeof p.then!=="function"){return p;}'
    + 'return p.then(function(desc){return scrubDesc(desc);});'
    + '};'
    + '});'
    + 'patchProtoMethod("setLocalDescription",function(orig){'
    + 'return function(desc){return orig.call(this,desc?scrubDesc(desc):desc);};'
    + '});'
    + 'patchProtoMethod("getStats",function(orig){'
    + 'return function(){'
    + 'var p=orig.apply(this,arguments);'
    + 'if(!p||typeof p.then!=="function"){return p;}'
    + 'return p.then(function(report){'
    + 'try{'
    + 'if(!report||typeof report.forEach!=="function"){return report;}'
    + 'var MapCtor=(win&&win.Map)?win.Map:Map;'
    + 'var filtered=new MapCtor();'
    + 'report.forEach(function(stat,key){'
    + 'try{'
    + 'if(!stat){return;}'
    + 'var t=stat.type;'
    + 'if(t==="local-candidate"){return;}'
    + 'if(t==="candidate-pair"&&stat.candidateType&&stat.candidateType!=="relay"){return;}'
    + 'var clean=stat;'
    + 'if(stat.ip!==undefined||stat.address!==undefined){'
    + 'clean={};'
    + 'for(var k in stat){if(k!=="ip"&&k!=="address"){try{clean[k]=stat[k];}catch(_e2){}}}'
    + '}'
    + 'filtered.set(key,clean);'
    + '}catch(_e){}'
    + '});'
    + 'return filtered;'
    + '}catch(_e){return report;}'
    + '});'
    + '};'
    + '});'
    + 'function defineProtoGetter(name){'
    + 'try{'
    + 'var d=Object.getOwnPropertyDescriptor(protoP,name);'
    + 'if(!d||!d.get){return;}'
    + 'var getter=function(){return scrubDesc(d.get.call(this));};'
    + 'markNative(getter);'
    + 'Object.defineProperty(protoP,name,{configurable:true,enumerable:true,get:getter});'
    + '}catch(_e){}'
    + '}'
    + 'defineProtoGetter("localDescription");'
    + 'defineProtoGetter("currentLocalDescription");'
    + 'defineProtoGetter("pendingLocalDescription");'
    + '}'
    + '}catch(_e){}'
    + 'try{if(OrigPC.generateCertificate){PatchedPC.generateCertificate=OrigPC.generateCertificate;}}catch(_e){}'
    + 'markNative(PatchedPC);'
    + 'try{Object.defineProperty(PatchedPC,"name",{value:"RTCPeerConnection",enumerable:false});}catch(_e){}'
    + 'return PatchedPC;}'
    + 'try{if(typeof win.RTCPeerConnection!=="undefined"){def(win,"RTCPeerConnection",guardPC(win.RTCPeerConnection));}}catch(_e){}'
    + 'try{if(typeof win.webkitRTCPeerConnection!=="undefined"){def(win,"webkitRTCPeerConnection",guardPC(win.webkitRTCPeerConnection));}}catch(_e){}'
    + 'try{if(typeof win.mozRTCPeerConnection!=="undefined"){def(win,"mozRTCPeerConnection",guardPC(win.mozRTCPeerConnection));}}catch(_e){}'
    + '}'
    + 'try{patchWebRtcOnWindow(window);}catch(_e){}';
}

/**
 * Cross-iframe patch propagation script.
 *
 * Every same-origin child window receives the SAME environment as the top
 * frame: navigator + userAgentData, screen + devicePixelRatio, the full
 * WebRTC shield (`patchWebRtcOnWindow`), and the Date/Intl timezone
 * virtualization. `contentWindow`/`contentDocument` property access is
 * wrapped so any iframe the page touches (including dynamically created
 * ones) is patched on first access. Cross-origin iframes throw on property
 * access; every propagation step is individually try/caught so the getter
 * itself never introduces a new throw.
 */
function buildIframePropagationJs(): string {
  return ''
    + 'try{'
    + 'function applyPatchToWin(win){'
    + 'try{'
    + 'if(!win||win===window){return;}'
    + 'if(win[GUARD]===true){return;}'
    + 'try{Object.defineProperty(win,GUARD,{value:true,enumerable:false,configurable:false,writable:false});}'
    + 'catch(_e){win[GUARD]=true;}'
    // navigator + userAgentData
    + 'try{'
    + 'var nav=win.navigator;'
    + 'if(nav){'
    + 'def(nav,"userAgent",CFG.ua);'
    + 'def(nav,"platform","Linux armv8l");'
    + 'def(nav,"vendor","Google Inc.");'
    + 'def(nav,"language","en-US");'
    + 'def(nav,"languages",Object.freeze(["en-US","en"]));'
    + 'def(nav,"maxTouchPoints",CFG.maxTouchPoints);'
    + 'def(nav,"hardwareConcurrency",CFG.hardwareConcurrency);'
    + 'def(nav,"deviceMemory",CFG.deviceMemory);'
    + 'def(nav,"webdriver",false);'
    + 'try{def(nav,"userAgentData",UAD);}catch(_e){}'
    + '}'
    + '}catch(_e){}'
    // screen + devicePixelRatio
    + 'try{'
    + 'var scr=win.screen;'
    + 'if(scr){'
    + 'def(scr,"width",CFG.screenWidth);'
    + 'def(scr,"height",CFG.screenHeight);'
    + 'def(scr,"availWidth",CFG.screenWidth);'
    + 'def(scr,"availHeight",CFG.screenHeight);'
    + 'def(scr,"colorDepth",24);'
    + 'def(scr,"pixelDepth",24);'
    + '}'
    + 'def(win,"devicePixelRatio",CFG.devicePixelRatio);'
    + '}catch(_e){}'
    // WebRTC shield (no-op when webrtcProtectionEnabled is false)
    + 'try{if(typeof patchWebRtcOnWindow==="function"){patchWebRtcOnWindow(win);}}catch(_e){}'
    // Date timezone virtualization (copy the already-patched main fns; each
    // wrapper calls this.getTime(), which resolves against the iframe realm)
    + 'try{'
    + 'if(win.Date&&win.Date.prototype){'
    // EVERY virtualized Date member is copied — including the local-time
    // getters. A child iframe that only gets getTimezoneOffset/toString still
    // leaks the device wall clock through getHours()/getDate()/getFullYear().
    + 'var dateNames=["getTimezoneOffset","getFullYear","getYear","getMonth","getDate","getDay","getHours","getMinutes","getSeconds","getMilliseconds","toDateString","toString","toTimeString","toLocaleString","toLocaleDateString","toLocaleTimeString"];'
    + 'for(var di=0;di<dateNames.length;di++){try{win.Date.prototype[dateNames[di]]=Date.prototype[dateNames[di]];}catch(_e){}}'
    + '}'
    + '}catch(_e){}'
    // Intl.DateTimeFormat virtualization
    + 'try{if(win.Intl&&typeof Intl!=="undefined"&&Intl.DateTimeFormat){win.Intl.DateTimeFormat=Intl.DateTimeFormat;}}catch(_e){}'
    + '}catch(_e){}'
    + '}'
    + 'if(typeof HTMLIFrameElement!=="undefined"&&HTMLIFrameElement.prototype){'
    + 'var origCW=Object.getOwnPropertyDescriptor(HTMLIFrameElement.prototype,"contentWindow");'
    + 'if(origCW&&origCW.get){'
    + 'try{Object.defineProperty(HTMLIFrameElement.prototype,"contentWindow",{'
    + 'get:function(){var w=origCW.get.call(this);try{applyPatchToWin(w);}catch(_e){}return w;},'
    + 'configurable:true,enumerable:true});}catch(_e){}'
    + '}'
    + 'var origCD=Object.getOwnPropertyDescriptor(HTMLIFrameElement.prototype,"contentDocument");'
    + 'if(origCD&&origCD.get){'
    + 'try{Object.defineProperty(HTMLIFrameElement.prototype,"contentDocument",{'
    + 'get:function(){var d=origCD.get.call(this);try{if(d&&d.defaultView){applyPatchToWin(d.defaultView);}}catch(_e){}return d;},'
    + 'configurable:true,enumerable:true});}catch(_e){}'
    + '}'
    + '}'
    // window.open() child windows (same-origin / about:blank) never pass
    // through the HTMLIFrameElement getters, so patch the opener itself:
    // every returned child realm receives the same environment before the
    // page can run a WebRTC / Date probe in it.
    + 'try{'
    + 'var origOpen=window.open;'
    + 'if(typeof origOpen==="function"&&window.__museOpenPatched!==true){'
    + 'try{Object.defineProperty(window,"__museOpenPatched",{value:true,enumerable:false,configurable:false,writable:false});}catch(_e){window.__museOpenPatched=true;}'
    + 'var patchedOpen=function(){'
    + 'var child=origOpen.apply(window,arguments);'
    + 'try{applyPatchToWin(child);}catch(_e){}'
    + 'return child;'
    + '};'
    + 'markNative(patchedOpen);'
    + 'def(window,"open",patchedOpen);'
    + '}'
    + '}catch(_e){}'
    + '}catch(_e){}';
}
