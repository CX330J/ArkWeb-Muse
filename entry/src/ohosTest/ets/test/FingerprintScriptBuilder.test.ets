/**
 * FingerprintScriptBuilder.test.ets — bulletproof WebRTC shield + iframe
 * propagation structural contract.
 *
 * The generated document-start script cannot be executed in the local JSVM
 * test runtime, so these tests pin the emitted code contract:
 *  - constructor config is cloned and STUN/`all` are force-disabled;
 *  - `setConfiguration()` re-locks `iceServers=[]` / `'relay'`;
 *  - `onicecandidate` is wired through the NATIVE prototype descriptor;
 *  - `createOffer`/`createAnswer`/`setLocalDescription`/description getters
 *    and `getStats()` all scrub non-relay candidates and raw IP fields;
 *  - every vendor constructor (standard/webkit/moz) is wrapped;
 *  - iframes get the same WebRTC shield, navigator, screen, DPR, Date/Intl.
 *  - the bounded generated-script LRU: hits return identical bytes, any
 *    spoofing-field / hash edit invalidates, and eviction is bounded.
 *  - zero-jank hot paths: precomputed rect offsets + native DOMRect, an
 *    allocation-free Date decomposition with a per-year DST bounds cache and
 *    a one-entry same-timestamp memo, a bounded Intl formatter LRU scanned
 *    newest-first, the captured native Date#getTime for every virtualized
 *    method, and no observers / polling / input listeners in the injected
 *    script.
 *  - `escapeJsStringLiteral` escapes U+2028/U+2029 (raw JS line terminators)
 *    while leaving CJK, accented text and emoji untouched.
 *
 * Mirrored pair: entry/src/test/FingerprintScriptBuilder.test.ets and
 * entry/src/ohosTest/ets/test/FingerprintScriptBuilder.test.ets — keep both
 * in sync; only the import paths differ.
 */
import { describe, it, expect } from '@ohos/hypium';
import {
  MobileUsFingerprint,
  SecChBrandVersion,
  UsTimezoneId
} from '../../../main/ets/contracts/ProfileContracts';
import {
  buildFingerprintDocumentStartScript,
  buildFingerprintScriptCacheKey,
  escapeJsStringLiteral,
  FINGERPRINT_SCRIPT_CACHE_CAPACITY,
  FingerprintScriptCacheStats,
  getFingerprintScriptCacheStats,
  resetFingerprintScriptCache
} from '../../../main/ets/fingerprint/FingerprintScriptBuilder';

/** Complete, typed fixture (no presets/generator dependency). */
function makeFingerprint(webrtcEnabled: boolean): MobileUsFingerprint {
  const tz: UsTimezoneId = 'America/New_York';
  const chromiumBrand: SecChBrandVersion = {
    brand: 'Chromium', majorVersion: '131', fullVersion: '131.0.6778.81'
  };
  const chromeBrand: SecChBrandVersion = {
    brand: 'Google Chrome', majorVersion: '131', fullVersion: '131.0.6778.81'
  };
  const brands: Array<SecChBrandVersion> = [chromiumBrand, chromeBrand];
  const fp: MobileUsFingerprint = {
    presetId: 'pixel_us_01',
    deviceLabel: 'Pixel 8 (US)',
    deviceModel: 'Pixel 8',
    androidVersion: '14',
    buildId: 'UD1A.230803.024',
    chromeMajor: 131,
    chromeFullVersion: '131.0.6778.81',
    isMobile: true,
    userAgent: 'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 ' +
      '(KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36',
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
    timezone: tz,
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
    webrtcProtectionEnabled: webrtcEnabled,
    hideWebViewArtifacts: true
  };
  return fp;
}

export default function fingerprintScriptBuilderTest() {
  describe('fingerprintScriptBuilder', () => {
    describe('webRtcShield', () => {
      it('installsGuardForMainWindowAndAllVendorConstructors', 0, () => {
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        expect(script.indexOf('function patchWebRtcOnWindow(win)')).assertLargerOrEqual(0);
        expect(script.indexOf('patchWebRtcOnWindow(window)')).assertLargerOrEqual(0);
        expect(script.indexOf('__museRtcPatched')).assertLargerOrEqual(0);
        expect(script.indexOf('RTCPeerConnection')).assertLargerOrEqual(0);
        expect(script.indexOf('webkitRTCPeerConnection')).assertLargerOrEqual(0);
        expect(script.indexOf('mozRTCPeerConnection')).assertLargerOrEqual(0);
      });

      it('forcesEmptyIceServersAndRelayPolicyInConstructor', 0, () => {
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        expect(script.indexOf('safe.iceServers=[];')).assertLargerOrEqual(0);
        expect(script.indexOf('safe.iceTransportPolicy="relay";')).assertLargerOrEqual(0);
        expect(script.indexOf('safe.iceCandidatePoolSize=0;')).assertLargerOrEqual(0);
      });

      it('reLocksSetConfigurationAgainstReEnable', 0, () => {
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        expect(script.indexOf('inst.setConfiguration=function(config)')).assertLargerOrEqual(0);
        expect(script.indexOf('next.iceServers=[];')).assertLargerOrEqual(0);
        expect(script.indexOf('next.iceTransportPolicy="relay";')).assertLargerOrEqual(0);
        expect(script.indexOf('next.iceCandidatePoolSize=0;')).assertLargerOrEqual(0);
      });

      it('wrapsOnIceCandidateThroughNativePrototypeDescriptor', 0, () => {
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        // The old bug was a local `_onicecandidate` variable that never
        // reached the real event target. The fix MUST read the native
        // prototype accessor and delegate to its setter.
        expect(script.indexOf('Object.getOwnPropertyDescriptor(proto,"onicecandidate")'))
          .assertLargerOrEqual(0);
        expect(script.indexOf('protoDesc.set.call(inst,wrapped)')).assertLargerOrEqual(0);
        expect(script.indexOf('var getHandler=function(){return storedHandler;};')).assertLargerOrEqual(0);
        // Non-relay candidates are dropped, end-of-candidates (null) survives.
        expect(script.indexOf('isLeakyCandidate')).assertLargerOrEqual(0);
        expect(script.indexOf(' typ relay')).assertLargerOrEqual(0);
        expect(script.indexOf('icecandidateerror')).assertLargerOrEqual(0);
      });

      it('scrubsOfferAnswerLocalDescriptionAndAllDescriptionGetters', 0, () => {
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        expect(script.indexOf('inst.createOffer=function()')).assertLargerOrEqual(0);
        expect(script.indexOf('inst.createAnswer=function()')).assertLargerOrEqual(0);
        expect(script.indexOf('inst.setLocalDescription=function(desc)')).assertLargerOrEqual(0);
        expect(script.indexOf('defineScrubbedGetter("localDescription")')).assertLargerOrEqual(0);
        expect(script.indexOf('defineScrubbedGetter("currentLocalDescription")')).assertLargerOrEqual(0);
        expect(script.indexOf('defineScrubbedGetter("pendingLocalDescription")')).assertLargerOrEqual(0);
        expect(script.indexOf('scrubDesc')).assertLargerOrEqual(0);
      });

      it('scrubSdpStripsNonRelayCandidatesAndWildcardsConnectionLines', 0, () => {
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        expect(script.indexOf('function scrubSdp(sdp)')).assertLargerOrEqual(0);
        // CRLF, CR and LF-only SDP are all handled.
        expect(script.indexOf('sdp.split(/\\r\\n|\\r|\\n/)')).assertLargerOrEqual(0);
        expect(script.indexOf('a=candidate:')).assertLargerOrEqual(0);
        expect(script.indexOf('c=IN IP4 0.0.0.0')).assertLargerOrEqual(0);
        expect(script.indexOf('c=IN IP6 ::')).assertLargerOrEqual(0);
      });

      it('scrubsGetStatsLocalCandidatesPairsAndRawIpFields', 0, () => {
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        expect(script.indexOf('inst.getStats=function()')).assertLargerOrEqual(0);
        expect(script.indexOf('local-candidate')).assertLargerOrEqual(0);
        expect(script.indexOf('candidate-pair')).assertLargerOrEqual(0);
        expect(script.indexOf('candidateType!=="relay"')).assertLargerOrEqual(0);
        expect(script.indexOf('clean[k]=stat[k]')).assertLargerOrEqual(0);
        // Raw ip/address fields are copied only when they do not exist.
        expect(script.indexOf('stat.ip!==undefined||stat.address!==undefined')).assertLargerOrEqual(0);
      });

      it('pinsPrototypeConstructorToPatchedPC', 0, () => {
        // `new (RTCPeerConnection.prototype.constructor)(…)` must yield the
        // GUARDED constructor, never the native one (P0-APP-4).
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        expect(script.indexOf('protoP.__museRtcProtoPatched')).assertLargerOrEqual(0);
        expect(script.indexOf(
          'Object.defineProperty(protoP,"constructor",{value:PatchedPC,writable:true,configurable:true})'))
          .assertLargerOrEqual(0);
      });

      it('patchesNativePrototypeMethodsDirectly', 0, () => {
        // `.prototype.setConfiguration.call(pc, …)` / `.createOffer.call(…)`
        // bypass instance wrappers; the native prototype itself is patched.
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        expect(script.indexOf('patchProtoMethod("setConfiguration",function(orig){'))
          .assertLargerOrEqual(0);
        expect(script.indexOf('patchProtoMethod("createOffer",function(orig){'))
          .assertLargerOrEqual(0);
        expect(script.indexOf('patchProtoMethod("createAnswer",function(orig){'))
          .assertLargerOrEqual(0);
        expect(script.indexOf('patchProtoMethod("setLocalDescription",function(orig){'))
          .assertLargerOrEqual(0);
        expect(script.indexOf('patchProtoMethod("getStats",function(orig){'))
          .assertLargerOrEqual(0);
        // The prototype setConfiguration forces relay-only on every call.
        expect(script.indexOf('return orig.call(this,lockRtcConfig(config));'))
          .assertLargerOrEqual(0);
      });

      it('definesScrubbedDescriptionGettersOnPrototype', 0, () => {
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        expect(script.indexOf('defineProtoGetter("localDescription")')).assertLargerOrEqual(0);
        expect(script.indexOf('defineProtoGetter("currentLocalDescription")')).assertLargerOrEqual(0);
        expect(script.indexOf('defineProtoGetter("pendingLocalDescription")')).assertLargerOrEqual(0);
      });
    });

    describe('dateVirtualization', () => {
      // A site comparing getHours()/getDate() (device wall clock) against the
      // spoofed getTimezoneOffset() detects Beijing UTC+8 instantly. Every
      // local-time getter must be virtualized and NaN-safe.
      it('patchesAndMasksEveryLocalTimeGetter', 0, () => {
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        const names: Array<string> = [
          'getFullYear', 'getYear', 'getMonth', 'getDate', 'getDay',
          'getHours', 'getMinutes', 'getSeconds', 'getMilliseconds'
        ];
        for (let i = 0; i < names.length; i++) {
          expect(script.indexOf('Date.prototype.' + names[i] + '=function()'))
            .assertLargerOrEqual(0);
          expect(script.indexOf('markNative(Date.prototype.' + names[i] + ')'))
            .assertLargerOrEqual(0);
        }
        // Hot path: ONE internal-slot read per getter (the captured native
        // getTime); dateParts() is NaN-safe (invalid dates produce NaN
        // fields) and allocation-free.
        expect(script.indexOf(
          'Date.prototype.getFullYear=function(){return dateParts(NativeGetTime.call(this)).y;};'))
          .assertLargerOrEqual(0);
        expect(script.indexOf(
          'Date.prototype.getYear=function(){return dateParts(NativeGetTime.call(this)).y-1900;};'))
          .assertLargerOrEqual(0);
        expect(script.indexOf(
          'Date.prototype.getHours=function(){return dateParts(NativeGetTime.call(this)).h;};'))
          .assertLargerOrEqual(0);
      });

      it('invalidDatesReturnNaNAndInvalidDateString', 0, () => {
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        expect(script.indexOf('return isNaN(t)?NaN:tzOffsetFor(t);')).assertLargerOrEqual(0);
        expect(script.indexOf(
          'Date.prototype.toDateString=function(){var t=NativeGetTime.call(this);return isNaN(t)?"Invalid Date":toStrPrefix(t).trim();};'))
          .assertLargerOrEqual(0);
        // toTimeString/toString and the locale family are invalid-safe too.
        expect(script.indexOf(
          'Date.prototype.toTimeString=function(){var t=NativeGetTime.call(this);return isNaN(t)?"Invalid Date":usTimeString(t);};'))
          .assertLargerOrEqual(0);
        // toString runs dateParts() once and builds every field from it.
        expect(script.indexOf(
          'Date.prototype.toString=function(){var t=NativeGetTime.call(this);if(isNaN(t)){return "Invalid Date";}var p=dateParts(t);'))
          .assertLargerOrEqual(0);
        expect(script.indexOf('tzNameOf(p.off)')).assertLargerOrEqual(0);
      });

      it('iframePropagationCopiesEveryDateGetter', 0, () => {
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        expect(script.indexOf(
          '"getFullYear","getYear","getMonth","getDate","getDay","getHours",'
          + '"getMinutes","getSeconds","getMilliseconds","toDateString"'))
          .assertLargerOrEqual(0);
        expect(script.indexOf(
          'win.Date.prototype[dateNames[di]]=Date.prototype[dateNames[di]]'))
          .assertLargerOrEqual(0);
      });

      it('dstTableUsesUnpatchedUtcWeekdayArithmetic', 0, () => {
        // Using new Date(y,m,1).getDay() would read the spoofed calendar
        // (getDay is patched above); the captured NATIVE Date/UTC getters are
        // timezone-independent AND immune to page tampering.
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        expect(script.indexOf('NativeGetUTCDay.call(new NativeDate(NativeDateUTC(year,2,1)))'))
          .assertLargerOrEqual(0);
        expect(script.indexOf('NativeGetUTCDay.call(new NativeDate(NativeDateUTC(year,10,1)))'))
          .assertLargerOrEqual(0);
        expect(script.indexOf('14-((new Date(year,2,1)).getDay())')).assertEqual(-1);
        expect(script.indexOf('7-((new Date(year,10,1)).getDay())')).assertEqual(-1);
        // The transition instants are zone-correct UTC bounds: 02:00 local
        // standard for the start and 02:00 local daylight for the end.
        expect(script.indexOf('__dstStart=NativeDateUTC(year,2,secondSun,2,0,0)+TZ_OFF*60000;'))
          .assertLargerOrEqual(0);
        expect(script.indexOf('__dstEnd=NativeDateUTC(year,10,firstSun,2,0,0)+(TZ_OFF-60)*60000;'))
          .assertLargerOrEqual(0);
      });

      it('pinsIntlPrototypeConstructorToPatchedDTF', 0, () => {
        // `new (Intl.DateTimeFormat.prototype.constructor)()` must resolve
        // the spoofed US timezone, not the device's real one (P1-APP-7).
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        expect(script.indexOf(
          'Object.defineProperty(PatchedDTF.prototype,"constructor",{value:PatchedDTF,writable:true,configurable:true})'))
          .assertLargerOrEqual(0);
      });

      it('wrapsDateConstructorForLocalComponentsAndParse', 0, () => {
        // `new Date(2025,0,1).getHours() === 0` and timezone-less
        // Date.parse must use the spoofed US zone, not the engine zone.
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        expect(script.indexOf('var OrigDate=Date;')).assertLargerOrEqual(0);
        expect(script.indexOf('function PatchedDate(){')).assertLargerOrEqual(0);
        expect(script.indexOf('var asUtc=OrigDate.UTC(y,mo,dd,hh,mi,ss,mms);'))
          .assertLargerOrEqual(0);
        expect(script.indexOf('PatchedDate.now=OrigDate.now;')).assertLargerOrEqual(0);
        expect(script.indexOf('PatchedDate.UTC=OrigDate.UTC;')).assertLargerOrEqual(0);
        expect(script.indexOf('PatchedDate.parse=function(str){')).assertLargerOrEqual(0);
        expect(script.indexOf('var ISO_LOCAL_RE=')).assertLargerOrEqual(0);
        // The native Date constructor must not be recoverable via
        // `Date.prototype.constructor`.
        expect(script.indexOf(
          'Object.defineProperty(OrigDate.prototype,"constructor",{value:PatchedDate,writable:true,configurable:true})'))
          .assertLargerOrEqual(0);
        expect(script.indexOf('def(window,"Date",PatchedDate);')).assertLargerOrEqual(0);
      });
    });

    describe('iframePropagation', () => {
      it('propagatesWebRtcShieldIntoChildWindows', 0, () => {
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        expect(script.indexOf('typeof patchWebRtcOnWindow==="function"')).assertLargerOrEqual(0);
        expect(script.indexOf('patchWebRtcOnWindow(win)')).assertLargerOrEqual(0);
        expect(script.indexOf('function applyPatchToWin(win)')).assertLargerOrEqual(0);
      });

      it('propagatesNavigatorScreenAndDevicePixelRatio', 0, () => {
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        expect(script.indexOf('def(nav,"userAgent",CFG.ua)')).assertLargerOrEqual(0);
        expect(script.indexOf('def(nav,"userAgentData",UAD)')).assertLargerOrEqual(0);
        expect(script.indexOf('def(scr,"width",CFG.screenWidth)')).assertLargerOrEqual(0);
        expect(script.indexOf('def(win,"devicePixelRatio",CFG.devicePixelRatio)')).assertLargerOrEqual(0);
      });

      it('propagatesDateAndIntlTimezoneVirtualization', 0, () => {
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        expect(script.indexOf('win.Date.prototype[dateNames[di]]=Date.prototype[dateNames[di]]'))
          .assertLargerOrEqual(0);
        expect(script.indexOf('win.Intl.DateTimeFormat=Intl.DateTimeFormat')).assertLargerOrEqual(0);
        expect(script.indexOf('getTimezoneOffset')).assertLargerOrEqual(0);
      });

      it('guardsContentWindowAndContentDocumentForCrossOrigin', 0, () => {
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        expect(script.indexOf('HTMLIFrameElement.prototype,"contentWindow"')).assertLargerOrEqual(0);
        expect(script.indexOf('HTMLIFrameElement.prototype,"contentDocument"')).assertLargerOrEqual(0);
        expect(script.indexOf('d.defaultView')).assertLargerOrEqual(0);
        // Every propagation step is locally try/caught so cross-origin
        // property access cannot turn into a new thrown exception.
        expect(script.indexOf('try{applyPatchToWin(w);}catch(_e){}')).assertLargerOrEqual(0);
        expect(script.indexOf('try{if(d&&d.defaultView){applyPatchToWin(d.defaultView);}}catch(_e){}'))
          .assertLargerOrEqual(0);
      });

      it('propagatesIntoWindowOpenChildWindows', 0, () => {
        // window.open() children never pass through the iframe getters.
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        expect(script.indexOf('var origOpen=window.open;')).assertLargerOrEqual(0);
        expect(script.indexOf('window.__museOpenPatched')).assertLargerOrEqual(0);
        expect(script.indexOf('var child=origOpen.apply(window,arguments);')).assertLargerOrEqual(0);
        expect(script.indexOf('try{applyPatchToWin(child);}catch(_e){}')).assertLargerOrEqual(0);
        expect(script.indexOf('def(window,"open",patchedOpen);')).assertLargerOrEqual(0);
      });
    });

    // ---------- Chinese locale + UTC+8 timezone (Iteration 31C) ----------

    describe('chineseLocaleAndTimezone', () => {
      it('embedsZhCnLocaleAndShanghaiConfigWithNegativeOffset', 0, () => {
        resetFingerprintScriptCache();
        const fp: MobileUsFingerprint = makeFingerprint(true);
        fp.locale = 'zh-CN';
        fp.languages = ['zh-CN', 'zh', 'en-US', 'en'];
        fp.acceptLanguage = 'zh-CN,zh;q=0.9,en-US;q=0.8,en;q=0.7';
        fp.timezone = 'Asia/Shanghai';
        fp.timezoneOffsetMinutes = -480;
        const script: string = buildFingerprintDocumentStartScript(fp);
        // UTC+8 must reach the script as a NEGATIVE getTimezoneOffset value,
        // with DST explicitly disabled for the Chinese zones.
        expect(script.indexOf('\\"locale\\":\\"zh-CN\\"')).assertLargerOrEqual(0);
        expect(script.indexOf('\\"timezone\\":\\"Asia/Shanghai\\"')).assertLargerOrEqual(0);
        expect(script.indexOf('\\"timezoneOffsetMinutes\\":-480')).assertLargerOrEqual(0);
        expect(script.indexOf('\\"observesDst\\":false')).assertLargerOrEqual(0);
        expect(script.indexOf('\\"zh-CN\\",\\"zh\\",\\"en-US\\",\\"en\\"'))
          .assertLargerOrEqual(0);
        resetFingerprintScriptCache();
      });

      it('emitsChineseTimezoneNamesAndConfigDrivenNavigatorLanguage', 0, () => {
        resetFingerprintScriptCache();
        const fp: MobileUsFingerprint = makeFingerprint(true);
        fp.locale = 'zh-TW';
        fp.languages = ['zh-TW', 'zh', 'en-US', 'en'];
        fp.acceptLanguage = 'zh-TW,zh;q=0.9,en-US;q=0.8,en;q=0.7';
        fp.timezone = 'Asia/Taipei';
        fp.timezoneOffsetMinutes = -480;
        const script: string = buildFingerprintDocumentStartScript(fp);
        // Main frame AND iframe navigator both read the profile config.
        expect(script.indexOf('def(NAV,"language",CFG.locale);')).assertLargerOrEqual(0);
        expect(script.indexOf('def(nav,"language",CFG.locale);')).assertLargerOrEqual(0);
        expect(script.indexOf('def(NAV,"languages",Object.freeze(CFG.languages));'))
          .assertLargerOrEqual(0);
        expect(script.indexOf('def(nav,"languages",Object.freeze(CFG.languages));'))
          .assertLargerOrEqual(0);
        // No hardcoded en-US navigator language may survive.
        expect(script.indexOf('def(NAV,"language","en-US")')).assertEqual(-1);
        expect(script.indexOf('def(nav,"language","en-US")')).assertEqual(-1);
        // Date.toString() names for the three Chinese zones.
        expect(script.indexOf('"Asia/Shanghai":["China Standard Time","China Standard Time"]'))
          .assertLargerOrEqual(0);
        expect(script.indexOf('"Asia/Hong_Kong":["Hong Kong Standard Time","Hong Kong Standard Time"]'))
          .assertLargerOrEqual(0);
        expect(script.indexOf('"Asia/Taipei":["Taipei Standard Time","Taipei Standard Time"]'))
          .assertLargerOrEqual(0);
        resetFingerprintScriptCache();
      });

      it('enUsNewYorkConfigStaysIntact', 0, () => {
        resetFingerprintScriptCache();
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        expect(script.indexOf('\\"locale\\":\\"en-US\\"')).assertLargerOrEqual(0);
        expect(script.indexOf('\\"timezone\\":\\"America/New_York\\"')).assertLargerOrEqual(0);
        expect(script.indexOf('\\"timezoneOffsetMinutes\\":300')).assertLargerOrEqual(0);
        expect(script.indexOf('\\"observesDst\\":true')).assertLargerOrEqual(0);
        expect(script.indexOf('"America/New_York":["Eastern Standard Time","Eastern Daylight Time"]'))
          .assertLargerOrEqual(0);
        resetFingerprintScriptCache();
      });
    });

    describe('toggles', () => {
      it('webrtcOffRemovesShieldButKeepsIframePropagation', 0, () => {
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(false));
        expect(script.indexOf('function patchWebRtcOnWindow')).assertEqual(-1);
        expect(script.indexOf('function guardPC')).assertEqual(-1);
        expect(script.indexOf('safe.iceServers=[]')).assertEqual(-1);
        // Iframe propagation is always emitted; its WebRTC call is a safe
        // typeof guard, so it stays dormant when the shield is disabled.
        expect(script.indexOf('function applyPatchToWin(win)')).assertLargerOrEqual(0);
        expect(script.indexOf('typeof patchWebRtcOnWindow==="function"')).assertLargerOrEqual(0);
      });

      it('escapingRemainsIntact', 0, () => {
        expect(escapeJsStringLiteral("it's")).assertEqual("it\\'s");
        expect(escapeJsStringLiteral('<x>')).assertEqual('\\u003Cx\\u003E');
      });
    });

    // ---------- JS string literal escaping (Iteration 21B) ----------

    describe('jsStringEscaping', () => {
      it('escapesLineAndParagraphSeparators', 0, () => {
        // U+2028/U+2029 are legal inside a JSON string but are line
        // terminators in pre-ES2019 JavaScript source: left raw, they would
        // terminate the single-quoted `JSON.parse('…')` literal the config is
        // embedded in. JSON.stringify never escapes them, so the builder must.
        const backslash: string = String.fromCharCode(0x5C);
        const lineSep: string = String.fromCharCode(0x2028);
        const paraSep: string = String.fromCharCode(0x2029);
        expect(escapeJsStringLiteral(lineSep)).assertEqual(backslash + 'u2028');
        expect(escapeJsStringLiteral(paraSep)).assertEqual(backslash + 'u2029');
        // Escaped in context without disturbing the surrounding text.
        expect(escapeJsStringLiteral('a' + lineSep + '中' + paraSep + 'z'))
          .assertEqual('a' + backslash + 'u2028中' + backslash + 'u2029z');
        // The raw separators must never survive the escape.
        expect(escapeJsStringLiteral(lineSep).indexOf(lineSep)).assertEqual(-1);
        expect(escapeJsStringLiteral(paraSep).indexOf(paraSep)).assertEqual(-1);
      });

      it('leavesNormalUnicodeCjkAndEmojiUntouched', 0, () => {
        // Only the two separators are special-cased: CJK, accented text and
        // astral-plane emoji (surrogate pairs) pass through byte-identical.
        const emoji: string = String.fromCodePoint(0x1F600);
        const normal: string = '中文 Café ' + emoji;
        expect(escapeJsStringLiteral(normal)).assertEqual(normal);
      });

      it('generatedConfigNeverEmbedsRawLineSeparators', 0, () => {
        // Fingerprint scalars reach the embedded config JSON verbatim: a raw
        // U+2028 inside any of them would terminate the injected literal.
        resetFingerprintScriptCache();
        const lineSep: string = String.fromCharCode(0x2028);
        const paraSep: string = String.fromCharCode(0x2029);
        const fp: MobileUsFingerprint = makeFingerprint(true);
        fp.deviceModel = 'Pixel' + lineSep + '8';
        fp.locale = 'en-US' + paraSep;
        const script: string = buildFingerprintDocumentStartScript(fp);
        expect(script.indexOf(lineSep)).assertEqual(-1);
        expect(script.indexOf(paraSep)).assertEqual(-1);
        resetFingerprintScriptCache();
      });
    });

    // ---------- AudioContext noise (Iteration 9H, raw=Infinity fix) ----------

    describe('audioNoise', () => {
      it('tablesAreSeededFiniteAndQuantizationSafe', 0, () => {
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        // Tables are built ONCE from the seeded PRNG (no per-call prng churn).
        expect(script.indexOf('var AUDIO_NOISE=new Float32Array(512);')).assertLargerOrEqual(0);
        expect(script.indexOf('AUDIO_NOISE[an]=(prng()-0.5)*2e-6;')).assertLargerOrEqual(0);
        expect(script.indexOf('var ANALYSER_NOISE=new Float32Array(256);')).assertLargerOrEqual(0);
        expect(script.indexOf('ANALYSER_NOISE[bn]=(prng()-0.5)*1e-5;')).assertLargerOrEqual(0);
        // Amplitudes stay inside the documented sub-audible 1e-7..1e-5 band.
        expect(script.indexOf('*2e-6')).assertLargerOrEqual(0);
        expect(script.indexOf('*1e-5')).assertLargerOrEqual(0);
      });

      it('silentAnalyserBinsAreFlooredBeforeDithering', 0, () => {
        // Root cause of `raw=Infinity`: a silent AnalyserNode reports
        // -Infinity dB per spec (20*log10(0)); `-Infinity + tiny` stays
        // -Infinity, so every page sum became Infinity and every profile
        // hashed identically. The wrapper MUST floor the bin first.
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        expect(script.indexOf('var ANALYSER_FLOOR=-100;')).assertLargerOrEqual(0);
        expect(script.indexOf(
          'arr[i]=(finiteNumber(db)?db:ANALYSER_FLOOR)+ANALYSER_NOISE[i];'))
          .assertLargerOrEqual(0);
        // The old non-finite-unsafe form must be gone.
        expect(script.indexOf('arr[i]=arr[i]+ANALYSER_NOISE[i];')).assertEqual(-1);
        expect(script.indexOf('function finiteNumber(v){return typeof v==="number"&&isFinite(v);}'))
          .assertLargerOrEqual(0);
      });

      it('channelDitherIsFiniteAndOneShotPerBufferChannel', 0, () => {
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        // NaN/±Infinity samples are replaced by pure dither, never propagated.
        expect(script.indexOf(
          'data[i]=finiteNumber(sample)?sample+AUDIO_NOISE[i]:AUDIO_NOISE[i];'))
          .assertLargerOrEqual(0);
        // getChannelData returns the LIVE backing array: re-dithering every
        // read would accumulate with the page's call count. A WeakMap bitmask
        // makes the perturbation one-shot per (buffer, channel).
        expect(script.indexOf(
          'var AUDIO_PATCHED=(typeof WeakMap!=="undefined")?new WeakMap():null;'))
          .assertLargerOrEqual(0);
        expect(script.indexOf('if(!AUDIO_PATCHED||(mask&bit)===0){')).assertLargerOrEqual(0);
        expect(script.indexOf('AUDIO_PATCHED.set(this,mask|bit)')).assertLargerOrEqual(0);
      });

      it('audioBlockAbsentWhenDisabled', 0, () => {
        resetFingerprintScriptCache();
        const fp: MobileUsFingerprint = makeFingerprint(true);
        fp.audioNoiseEnabled = false;
        const script: string = buildFingerprintDocumentStartScript(fp);
        expect(script.indexOf('AudioBuffer.prototype.getChannelData')).assertEqual(-1);
        expect(script.indexOf('AnalyserNode.prototype.getFloatFrequencyData')).assertEqual(-1);
        expect(script.indexOf('ANALYSER_FLOOR')).assertEqual(-1);
        resetFingerprintScriptCache();
      });
    });

    // ---------- ClientRects noise (Iteration 9H realism audit) ----------

    describe('clientRectsNoise', () => {
      it('jitterIsPureSubPixelTranslation', 0, () => {
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        // ±0.0001 px: far below a device pixel, so layout/scroll are untouched.
        expect(script.indexOf('var RECT_DX=noiseFor(SEED,1,0,1)*0.0001;')).assertLargerOrEqual(0);
        expect(script.indexOf('var RECT_DY=noiseFor(SEED,0,1,2)*0.0001;')).assertLargerOrEqual(0);
        // Every edge moves by the same offset and the box size is preserved,
        // so right-left === width / bottom-top === height still hold. The old
        // code added the offset to width/height too, reporting a rectangle
        // whose own fields disagreed by 1e-4 px (trivially detectable).
        expect(script.indexOf('this.width=w;this.height=h;')).assertLargerOrEqual(0);
        expect(script.indexOf('this.width=w+RECT_DX;')).assertEqual(-1);
        expect(script.indexOf('this.height=h+RECT_DY;')).assertEqual(-1);
        // Edges are derived from the translated origin, so right === left +
        // width and bottom === top + height hold exactly (native DOMRect
        // semantics) instead of adding the offset to both origin and edge.
        expect(script.indexOf('this.top=y;this.right=rect+w;this.bottom=y+h;this.left=rect;'))
          .assertLargerOrEqual(0);
        // Native DOMRect fast path (genuine DOMRect identity), JRect fallback.
        expect(script.indexOf(
          'new DOMRectCtor(rect.x+RECT_DX,rect.y+RECT_DY,rect.width,rect.height)'))
          .assertLargerOrEqual(0);
        expect(script.indexOf(
          'new JRect(rect.x+RECT_DX,rect.y+RECT_DY,rect.width,rect.height)'))
          .assertLargerOrEqual(0);
        // Read-only patch: no style/layout writes that could reflow muse.ai.
        expect(script.indexOf('style.left')).assertEqual(-1);
        expect(script.indexOf('style.top')).assertEqual(-1);
      });
    });

    // ---------- Zero-jank hot-path contract (Iteration 13B) ----------

    describe('hotPathMicroOptimizations', () => {
      it('rectHotPathBuildsOneNativeDomRectFromPrecomputedOffsets', 0, () => {
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        // DOMRect is probed ONCE at bootstrap; each call then allocates a
        // single rect from the precomputed ±0.0001 px translation.
        expect(script.indexOf('var DOMRectCtor=null;')).assertLargerOrEqual(0);
        expect(script.indexOf(
          'try{if(typeof DOMRect==="function"){var __probeRect=new DOMRect(0,0,0,0);'))
          .assertLargerOrEqual(0);
        // getBoundingClientRect: one monomorphic helper call, no hashing,
        // no per-call closure/descriptor work.
        expect(script.indexOf('return jitterRect(origGBCR.call(this));};'))
          .assertLargerOrEqual(0);
        expect(script.indexOf(
          'function jitterRect(rect){if(!rect){return rect;}return DOMRectCtor?new DOMRectCtor(rect.x+RECT_DX,rect.y+RECT_DY,rect.width,rect.height):new JRect(rect.x+RECT_DX,rect.y+RECT_DY,rect.width,rect.height);}'))
          .assertLargerOrEqual(0);
        // getClientRects: plain indexed loop, one rect per entry.
        expect(script.indexOf(
          'for(var i=0;i<n;i++){var r=list[i];out[i]=DOMRectCtor?new DOMRectCtor(r.x+RECT_DX,r.y+RECT_DY,r.width,r.height):new JRect(r.x+RECT_DX,r.y+RECT_DY,r.width,r.height);}'))
          .assertLargerOrEqual(0);
        // The fallback constructor takes numbers directly (no temp object).
        expect(script.indexOf('function JRect(rect){var y=arguments[1],w=arguments[2],h=arguments[3];'))
          .assertLargerOrEqual(0);
        expect(script.indexOf('RECT_DX=noiseFor(SEED,1,0,1)*0.0001')).assertLargerOrEqual(0);
      });

      it('dateHotPathIsAllocationFree', 0, () => {
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        // Internal calendar math uses captured NATIVE handles and pure
        // arithmetic: no Date allocation, no re-entry into the patched Date.
        expect(script.indexOf('var NativeDate=Date;')).assertLargerOrEqual(0);
        expect(script.indexOf('var NativeDateUTC=NativeDate.UTC;')).assertLargerOrEqual(0);
        expect(script.indexOf('NativeGetUTCFullYear.call(new NativeDate(utcMs))'))
          .assertLargerOrEqual(0);
        expect(script.indexOf(
          'var DP={y:0,mo:0,dd:0,h:0,mi:0,s:0,ms:0,wd:0,off:0};')).assertLargerOrEqual(0);
        expect(script.indexOf('function dateParts(t){')).assertLargerOrEqual(0);
        expect(script.indexOf('var days=mfloor(local/86400000);')).assertLargerOrEqual(0);
        // The emitted script never constructs the (patched) Date inside its
        // own hot paths; only OrigDate/NativeDate handles are used.
        expect(script.indexOf('new Date(')).assertEqual(-1);
        // No per-call arguments array in either patched constructor.
        expect(script.indexOf('Array.prototype.slice')).assertEqual(-1);
        expect(script.indexOf('function PatchedDate(){var n=arguments.length;'))
          .assertLargerOrEqual(0);
        expect(script.indexOf('function PatchedDTF(locales,options){'))
          .assertLargerOrEqual(0);
      });

      it('dstBoundsAreCachedPerYearAndZoneCorrect', 0, () => {
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        expect(script.indexOf(
          'var __dstWinStart=0,__dstWinEnd=0,__dstStart=0,__dstEnd=0,__dstReady=false;'))
          .assertLargerOrEqual(0);
        // O(1) hot path: numeric comparisons, no Date, no DST table walk.
        expect(script.indexOf(
          'if(!__dstReady||utcMs<__dstWinStart||utcMs>=__dstWinEnd){'))
          .assertLargerOrEqual(0);
        expect(script.indexOf(
          'return (utcMs>=__dstStart&&utcMs<__dstEnd)?TZ_OFF-60:TZ_OFF;'))
          .assertLargerOrEqual(0);
        expect(script.indexOf('__usDstOffsetMinutes')).assertEqual(-1);
        expect(script.indexOf('function tzName(utcMs)')).assertEqual(-1);
      });

      it('intlFormattersAreCachedInABoundedLru', 0, () => {
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        // Cap 32: memory never grows with browsing time.
        expect(script.indexOf('var FMT_KEYS=[],FMT_VALS=[],FMT_CAP=32;')).assertLargerOrEqual(0);
        expect(script.indexOf('var fmtFor=function(l,o){')).assertLargerOrEqual(0);
        // Fixed option-name key: no per-call for-in / array / sort churn.
        expect(script.indexOf(
          'var DTF_OPT_NAMES=["localeMatcher","calendar","numberingSystem","hour12","hourCycle","timeZone"'))
          .assertLargerOrEqual(0);
        expect(script.indexOf(
          'for(var i=0;i<DTF_OPT_NAMES.length;i++){var v=o[DTF_OPT_NAMES[i]];'))
          .assertLargerOrEqual(0);
        // The caller's options object is cloned, never mutated (null proto
        // so a page-defined setter on Object.prototype cannot run).
        expect(script.indexOf('var oc=Object.create(null);')).assertLargerOrEqual(0);
        // Date.toLocale* uses the cache and the cached bound format fn.
        expect(script.indexOf('return fmtFor(l,opt).fmt(this);')).assertLargerOrEqual(0);
        expect(script.indexOf('return fmtFor(l,o).fmt(this);')).assertEqual(-1);
        // toLocaleString applies the native date+time defaults when the
        // caller supplies no component options; a bare DateTimeFormat would
        // emit date-only and leak the spoof.
        expect(script.indexOf(
          'opt.year="numeric";opt.month="numeric";opt.day="numeric";opt.hour="numeric";opt.minute="numeric";opt.second="numeric";'))
          .assertLargerOrEqual(0);
        expect(script.indexOf('opt.dateStyle===undefined&&opt.timeStyle===undefined'))
          .assertLargerOrEqual(0);
        expect(script.indexOf('var entry={dtf:dtf,fmt:dtf.format};')).assertLargerOrEqual(0);
        // LRU touch + bounded eviction.
        expect(script.indexOf(
          'FMT_KEYS.splice(j,1);FMT_VALS.splice(j,1);FMT_KEYS.push(key);FMT_VALS.push(hit);'))
          .assertLargerOrEqual(0);
        expect(script.indexOf(
          'if(FMT_KEYS.length>=FMT_CAP){FMT_KEYS.shift();FMT_VALS.shift();}'))
          .assertLargerOrEqual(0);
        // resolvedOptions is a ONE-TIME prototype patch, not a per-instance
        // closure; construction no longer uses slice/concat/bind.apply.
        expect(script.indexOf(
          'Object.defineProperty(OrigDTF.prototype,"resolvedOptions"'))
          .assertLargerOrEqual(0);
        expect(script.indexOf('inst.resolvedOptions=function')).assertEqual(-1);
        expect(script.indexOf('Function.prototype.bind.apply')).assertEqual(-1);
        // The PUBLIC constructor stays identity-fresh (no cached instance).
        expect(script.indexOf('return OrigDTF(l,o);')).assertLargerOrEqual(0);
      });

      it('hotPathsStayObserverFreeAndPassive', 0, () => {
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        // No observers, no polling, no global input/scroll handlers: nothing
        // in the injected script can add per-frame work on muse.ai.
        expect(script.indexOf('MutationObserver')).assertEqual(-1);
        expect(script.indexOf('setInterval')).assertEqual(-1);
        expect(script.indexOf('setTimeout')).assertEqual(-1);
        expect(script.indexOf('requestAnimationFrame')).assertEqual(-1);
        expect(script.indexOf('window.addEventListener')).assertEqual(-1);
        expect(script.indexOf('document.addEventListener')).assertEqual(-1);
        expect(script.indexOf('"scroll"')).assertEqual(-1);
        expect(script.indexOf('"click"')).assertEqual(-1);
        expect(script.indexOf('"touchstart"')).assertEqual(-1);
        expect(script.indexOf('"touchmove"')).assertEqual(-1);
        expect(script.indexOf('"wheel"')).assertEqual(-1);
      });

      it('mathIntrinsicsAreCapturedForHotLoops', 0, () => {
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        expect(script.indexOf(
          'var mfloor=Math.floor,mimul=Math.imul,mmin=Math.min,mmax=Math.max,mabs=Math.abs;'))
          .assertLargerOrEqual(0);
        expect(script.indexOf('var h=mimul(x,374761393)')).assertLargerOrEqual(0);
        // Canvas / WebGL per-pixel loops also use the captured intrinsics.
        expect(script.indexOf('mmax(0,mmin(255,d[i+c]+n))')).assertLargerOrEqual(0);
      });

      // ---------- Iteration 17E: remaining hot-path micro-audit ----------

      it('nativeGetTimeCaptureKeepsEveryGetterOnTheInternalSlot', 0, () => {
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        // ONE native handle captured before any patch. Every virtualized
        // method reads the Date internal slot through it, so a page-patched
        // `getTime` (or a Date subclass override) can neither slow the getter
        // down nor change its result — native getHours()/toString() semantics.
        expect(script.indexOf('var NativeGetTime=NativeDate.prototype.getTime;'))
          .assertLargerOrEqual(0);
        expect(script.indexOf('var t=NativeGetTime.call(this);')).assertLargerOrEqual(0);
        expect(script.indexOf(
          'Date.prototype.getFullYear=function(){return dateParts(NativeGetTime.call(this)).y;};'))
          .assertLargerOrEqual(0);
        expect(script.indexOf(
          'Date.prototype.getMilliseconds=function(){return dateParts(NativeGetTime.call(this)).ms;};'))
          .assertLargerOrEqual(0);
        expect(script.indexOf(
          'Date.prototype.getTimezoneOffset=function(){var t=NativeGetTime.call(this);'))
          .assertLargerOrEqual(0);
        expect(script.indexOf(
          'Date.prototype.toString=function(){var t=NativeGetTime.call(this);'))
          .assertLargerOrEqual(0);
        // No virtualized method may fall back to a prototype-chain lookup.
        expect(script.indexOf('this.getTime()')).assertEqual(-1);
      });

      it('datePartsMemoizesTheExactEpochMsForSequentialGetters', 0, () => {
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        // React reads getFullYear/getMonth/getDate/getHours on the SAME Date
        // in sequence: the 2nd..nth getter is one identity check instead of
        // another full calendar decomposition.
        expect(script.indexOf('var DP_T=NaN;')).assertLargerOrEqual(0);
        expect(script.indexOf('if(t===DP_T){return DP;}')).assertLargerOrEqual(0);
        expect(script.indexOf('DP_T=t;')).assertLargerOrEqual(0);
        // Memo check precedes all arithmetic; the record is only published
        // after every field (including off) is written. NaN !== NaN, so
        // invalid dates recompute and keep returning NaN fields.
        expect(script.indexOf('if(t===DP_T){return DP;}')
          < script.indexOf('var off=tzOffsetFor(t);')).assertTrue();
        expect(script.indexOf('DP.off=off;') < script.indexOf('DP_T=t;')).assertTrue();
      });

      it('intlFormatterCacheScansNewestFirst', 0, () => {
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        // Cache hits move to the tail, so the reverse scan finds the hottest
        // option shape on the FIRST comparison instead of walking all 32.
        expect(script.indexOf('for(var j=FMT_KEYS.length-1;j>=0;j--){')).assertLargerOrEqual(0);
        expect(script.indexOf('for(var j=0;j<FMT_KEYS.length;j++){')).assertEqual(-1);
        // LRU touch / bounded eviction semantics are unchanged.
        expect(script.indexOf(
          'FMT_KEYS.splice(j,1);FMT_VALS.splice(j,1);FMT_KEYS.push(key);FMT_VALS.push(hit);'))
          .assertLargerOrEqual(0);
        expect(script.indexOf(
          'if(FMT_KEYS.length>=FMT_CAP){FMT_KEYS.shift();FMT_VALS.shift();}'))
          .assertLargerOrEqual(0);
      });

      it('navigatorScreenAndDprAreOneTimeDataProperties', 0, () => {
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        // Navigator / screen / DPR are installed ONCE as data properties, so
        // React-reconciliation reads cost a plain property load — no getter
        // closure, no per-access work.
        expect(script.indexOf('def(NAV,"userAgent",CFG.ua);')).assertLargerOrEqual(0);
        // Navigator language comes from the per-profile config (en-US /
        // zh-CN / zh-TW); no hardcoded tag may survive.
        expect(script.indexOf('def(NAV,"language",CFG.locale);')).assertLargerOrEqual(0);
        expect(script.indexOf('def(NAV,"languages",Object.freeze(CFG.languages));'))
          .assertLargerOrEqual(0);
        expect(script.indexOf('def(NAV,"maxTouchPoints",CFG.maxTouchPoints);'))
          .assertLargerOrEqual(0);
        expect(script.indexOf('def(NAV,"hardwareConcurrency",CFG.hardwareConcurrency);'))
          .assertLargerOrEqual(0);
        expect(script.indexOf('def(NAV,"deviceMemory",CFG.deviceMemory);')).assertLargerOrEqual(0);
        expect(script.indexOf('def(window,"devicePixelRatio",CFG.devicePixelRatio);'))
          .assertLargerOrEqual(0);
        // No accessor is installed for any of the hot identity fields.
        expect(script.indexOf('get:function(){return CFG')).assertEqual(-1);
      });

      it('rectHotPathAvoidsDoubleAllocationAndGlobalMath', 0, () => {
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        // DOMRect.fromRect would build an intermediate object per call; the
        // direct constructor gets ONE native rect from precomputed offsets.
        expect(script.indexOf('DOMRect.fromRect')).assertEqual(-1);
        expect(script.indexOf('jitterRect(origGBCR.call(this))')).assertLargerOrEqual(0);
        expect(script.indexOf('jitterList(origGCRs.call(this))')).assertLargerOrEqual(0);
        // Offsets stay hashed once at bootstrap, never per rect.
        expect(script.indexOf('var RECT_DX=noiseFor(SEED,1,0,1)*0.0001;')).assertLargerOrEqual(0);
        expect(script.indexOf('var RECT_DY=noiseFor(SEED,0,1,2)*0.0001;')).assertLargerOrEqual(0);
      });
    });

    // ---------- Iteration 49D: no-options toLocale fast path ----------

    describe('iter49dLocaleHotPath', () => {
      it('sharesOneDefaultOptionsShapePerLocaleMethod', 0, () => {
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        // Module-scope default shapes: the common no-options path allocates
        // no per-call options object instead of `{}` + 3–6 writes.
        expect(script.indexOf(
          'var LOCALE_DT_DEFAULTS={year:"numeric",month:"numeric",day:"numeric",hour:"numeric",minute:"numeric",second:"numeric"};'))
          .assertLargerOrEqual(0);
        expect(script.indexOf(
          'var LOCALE_DATE_DEFAULTS={year:"numeric",month:"numeric",day:"numeric"};'))
          .assertLargerOrEqual(0);
        expect(script.indexOf(
          'var LOCALE_TIME_DEFAULTS={hour:"numeric",minute:"numeric",second:"numeric"};'))
          .assertLargerOrEqual(0);
        expect(script.indexOf(
          'var opt=o&&typeof o==="object"?Object.assign({},o):LOCALE_DT_DEFAULTS;'))
          .assertLargerOrEqual(0);
        expect(script.indexOf(
          'var opt=o?Object.assign({},o):LOCALE_DATE_DEFAULTS;')).assertLargerOrEqual(0);
        expect(script.indexOf(
          'var opt=o?Object.assign({},o):LOCALE_TIME_DEFAULTS;')).assertLargerOrEqual(0);
        // Native component defaults are still applied for a caller object.
        expect(script.indexOf(
          'opt.year="numeric";opt.month="numeric";opt.day="numeric";opt.hour="numeric";opt.minute="numeric";opt.second="numeric";'))
          .assertLargerOrEqual(0);
        expect(script.indexOf('if(o){opt.year=opt.year||"numeric";')).assertLargerOrEqual(0);
        expect(script.indexOf('if(o){opt.hour=opt.hour||"numeric";')).assertLargerOrEqual(0);
        // No per-call empty-object literal survives on the locale hot path.
        expect(script.indexOf('?Object.assign({},o):{}')).assertEqual(-1);
        // Still routed through the bounded formatter LRU (parity untouched).
        expect(script.indexOf('return fmtFor(l,opt).fmt(this);')).assertLargerOrEqual(0);
      });
    });

    // ---------- DST + Intl parity (Iteration 34B: audit-2 P2-9/10/11) ----------

    describe('dstAndIntlParity', () => {
      it('p2_9ResolvesDstOffsetAtCandidateInstant', 0, () => {
        // P2-9: a single tzOffsetFor(asUtc) read the offset at the PRE-shift
        // UTC instant, producing the classic 1-hour (4-hour wall) error for
        // any wall clock after a DST transition. The fix re-derives ONCE at
        // the candidate instant.
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        expect(script.indexOf('function localToUtcMs(asUtc){')).assertLargerOrEqual(0);
        expect(script.indexOf('var off1=tzOffsetFor(asUtc);')).assertLargerOrEqual(0);
        expect(script.indexOf('var cand=asUtc+off1*60000;')).assertLargerOrEqual(0);
        expect(script.indexOf('var off2=tzOffsetFor(cand);')).assertLargerOrEqual(0);
        // Exactly ONE re-derivation keeps the non-existent spring-forward hour
        // on the pre-transition off1 (never oscillates).
        expect(script.indexOf('if(off2!==off1){cand=asUtc+off2*60000;}')).assertLargerOrEqual(0);
        expect(script.indexOf('return cand;')).assertLargerOrEqual(0);
        // Both the component constructor and ISO local parse route through it.
        expect(script.indexOf('return new OrigDate(localToUtcMs(asUtc));')).assertLargerOrEqual(0);
        expect(script.indexOf('return localToUtcMs(utc);')).assertLargerOrEqual(0);
        // The old single-pass forms must be gone.
        expect(script.indexOf('var off=tzOffsetFor(asUtc);')).assertEqual(-1);
        expect(script.indexOf('return utc+off*60000;')).assertEqual(-1);
      });

      it('p2_10PreservesExplicitIntlTimeZone', 0, () => {
        // P2-10: capture the host default zone once and only overwrite the
        // resolved zone when the caller did not request an explicit one, so
        // `new Intl.DateTimeFormat('en-US', { timeZone: 'America/Chicago' })`
        // keeps America/Chicago.
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        expect(script.indexOf('var __hostTz="";')).assertLargerOrEqual(0);
        expect(script.indexOf('__hostTz=(OrigDTF.prototype&&OrigDTF.prototype.resolvedOptions)'))
          .assertLargerOrEqual(0);
        expect(script.indexOf(
          'if(r.timeZone===undefined||r.timeZone===__hostTz||r.timeZone===TZ){r.timeZone=TZ;}'))
          .assertLargerOrEqual(0);
        // The unconditional overwrite must be gone.
        expect(script.indexOf('r.locale=locale;r.timeZone=TZ;')).assertEqual(-1);
      });

      it('p2_10InjectsDefaultLocaleIntoNumberRelativeAndCollator', 0, () => {
        // P2-10: a bare `new Intl.NumberFormat()` / RelativeTimeFormat /
        // Collator must resolve the profile locale, not the host default.
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        expect(script.indexOf('function patchIntlLocaleDefault(ctorName){'))
          .assertLargerOrEqual(0);
        expect(script.indexOf('patchIntlLocaleDefault("NumberFormat");')).assertLargerOrEqual(0);
        expect(script.indexOf('patchIntlLocaleDefault("RelativeTimeFormat");'))
          .assertLargerOrEqual(0);
        expect(script.indexOf('patchIntlLocaleDefault("Collator");')).assertLargerOrEqual(0);
        // The default only applies when the caller omits the locale.
        expect(script.indexOf(
          'if(arguments.length===0||l===undefined||l===null){l=locale;}'))
          .assertLargerOrEqual(0);
        expect(script.indexOf('return new Orig(l,options);')).assertLargerOrEqual(0);
        // Static supportedLocalesOf is preserved (pages feature-detect with it).
        expect(script.indexOf('Patched.supportedLocalesOf=Orig.supportedLocalesOf;'))
          .assertLargerOrEqual(0);
      });

      it('p2_11ToLocaleDateAndTimeUseNumericDefaults', 0, () => {
        // P2-11: native ECMA-402 defaults are month/day numeric and hour/
        // minute/second numeric — NOT 'long' / '2-digit' (which emit a padded
        // '09:05:07 AM' where V8 emits '9:05:07 AM').
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        expect(script.indexOf(
          'opt.year=opt.year||"numeric";opt.month=opt.month||"numeric";opt.day=opt.day||"numeric";'))
          .assertLargerOrEqual(0);
        expect(script.indexOf(
          'opt.hour=opt.hour||"numeric";opt.minute=opt.minute||"numeric";opt.second=opt.second||"numeric";'))
          .assertLargerOrEqual(0);
        // The old non-parity defaults must be gone.
        expect(script.indexOf('opt.month=opt.month||"long"')).assertEqual(-1);
        expect(script.indexOf('opt.hour=opt.hour||"2-digit"')).assertEqual(-1);
      });

      it('zhCnShanghaiStillEmitsNegativeOffsetAndParityConfig', 0, () => {
        // zh-CN + Asia/Shanghai (-480) must keep emitting the negative offset,
        // no-DST flag and Chinese zone names through the new DST path.
        resetFingerprintScriptCache();
        const fp: MobileUsFingerprint = makeFingerprint(true);
        fp.locale = 'zh-CN';
        fp.languages = ['zh-CN', 'zh', 'en-US', 'en'];
        fp.timezone = 'Asia/Shanghai';
        fp.timezoneOffsetMinutes = -480;
        const script: string = buildFingerprintDocumentStartScript(fp);
        expect(script.indexOf('\\"timezoneOffsetMinutes\\":-480')).assertLargerOrEqual(0);
        expect(script.indexOf('\\"observesDst\\":false')).assertLargerOrEqual(0);
        expect(script.indexOf('"Asia/Shanghai":["China Standard Time","China Standard Time"]'))
          .assertLargerOrEqual(0);
        // The DST resolver is emitted for every zone (no-DST zones short-circuit
        // to TZ_OFF inside tzOffsetFor).
        expect(script.indexOf('function localToUtcMs(asUtc){')).assertLargerOrEqual(0);
        resetFingerprintScriptCache();
      });
    });

    // ---------- Generated-script LRU cache (Iteration 8B) ----------

    describe('scriptCache', () => {
      it('cacheHitReturnsTheIdenticalScript', 0, () => {
        resetFingerprintScriptCache();
        const fp: MobileUsFingerprint = makeFingerprint(true);
        const first: string = buildFingerprintDocumentStartScript(fp);
        const second: string = buildFingerprintDocumentStartScript(fp);
        expect(first === second).assertTrue();
        const stats: FingerprintScriptCacheStats = getFingerprintScriptCacheStats();
        expect(stats.hits).assertEqual(1);
        expect(stats.misses).assertEqual(1);
        expect(stats.size).assertEqual(1);
        resetFingerprintScriptCache();
      });

      it('seedEditMissesAndRebuilds', 0, () => {
        resetFingerprintScriptCache();
        const fp: MobileUsFingerprint = makeFingerprint(true);
        const before: string = buildFingerprintDocumentStartScript(fp);
        // A regenerated fingerprint always changes seed + hash.
        fp.seed = 987654321;
        fp.fingerprintHash = 'cafebabe';
        const after: string = buildFingerprintDocumentStartScript(fp);
        expect(before === after).assertFalse();
        const stats: FingerprintScriptCacheStats = getFingerprintScriptCacheStats();
        expect(stats.hits).assertEqual(0);
        expect(stats.misses).assertEqual(2);
        expect(stats.size).assertEqual(2);
        resetFingerprintScriptCache();
      });

      it('hashChangeInvalidatesEvenWithIdenticalSpoofFields', 0, () => {
        resetFingerprintScriptCache();
        const fp: MobileUsFingerprint = makeFingerprint(true);
        buildFingerprintDocumentStartScript(fp);
        // The hash alone is part of the cache key: a profile save that only
        // re-hashes the same fields still regenerates the entry.
        fp.fingerprintHash = '01234567';
        buildFingerprintDocumentStartScript(fp);
        const stats: FingerprintScriptCacheStats = getFingerprintScriptCacheStats();
        expect(stats.misses).assertEqual(2);
        expect(stats.hits).assertEqual(0);
        resetFingerprintScriptCache();
      });

      it('toggleChangeInvalidatesTheEntry', 0, () => {
        resetFingerprintScriptCache();
        const fp: MobileUsFingerprint = makeFingerprint(true);
        const withShield: string = buildFingerprintDocumentStartScript(fp);
        fp.webrtcProtectionEnabled = false;
        const withoutShield: string = buildFingerprintDocumentStartScript(fp);
        expect(withShield === withoutShield).assertFalse();
        expect(withoutShield.indexOf('function patchWebRtcOnWindow')).assertEqual(-1);
        resetFingerprintScriptCache();
      });

      it('cacheIsBoundedAndEvictsTheColdestEntry', 0, () => {
        resetFingerprintScriptCache();
        const fp: MobileUsFingerprint = makeFingerprint(true);
        for (let i = 0; i < FINGERPRINT_SCRIPT_CACHE_CAPACITY; i++) {
          fp.seed = 1000 + i;
          fp.fingerprintHash = 'h' + i.toString();
          buildFingerprintDocumentStartScript(fp);
        }
        expect(getFingerprintScriptCacheStats().size).assertEqual(FINGERPRINT_SCRIPT_CACHE_CAPACITY);
        // One more distinct fingerprint evicts the oldest (h0).
        fp.seed = 9999;
        fp.fingerprintHash = 'h-last';
        buildFingerprintDocumentStartScript(fp);
        let stats: FingerprintScriptCacheStats = getFingerprintScriptCacheStats();
        expect(stats.size).assertEqual(FINGERPRINT_SCRIPT_CACHE_CAPACITY);
        expect(stats.misses).assertEqual(FINGERPRINT_SCRIPT_CACHE_CAPACITY + 1);
        // A still-cached entry is a hit (and becomes the most recent).
        fp.seed = 1001;
        fp.fingerprintHash = 'h1';
        buildFingerprintDocumentStartScript(fp);
        stats = getFingerprintScriptCacheStats();
        expect(stats.hits).assertEqual(1);
        // The evicted entry must rebuild instead of returning stale bytes.
        fp.seed = 1000;
        fp.fingerprintHash = 'h0';
        buildFingerprintDocumentStartScript(fp);
        stats = getFingerprintScriptCacheStats();
        expect(stats.misses).assertEqual(FINGERPRINT_SCRIPT_CACHE_CAPACITY + 2);
        resetFingerprintScriptCache();
      });

      it('cacheKeyCoversEverySpoofingField', 0, () => {
        const a: MobileUsFingerprint = makeFingerprint(true);
        const b: MobileUsFingerprint = makeFingerprint(true);
        // Independently constructed, equivalent fingerprints share a key.
        expect(buildFingerprintScriptCacheKey(a) === buildFingerprintScriptCacheKey(b)).assertTrue();
        b.timezoneOffsetMinutes = 240;
        expect(buildFingerprintScriptCacheKey(a) === buildFingerprintScriptCacheKey(b)).assertFalse();
        b.timezoneOffsetMinutes = a.timezoneOffsetMinutes;
        b.screenWidth = 1440;
        expect(buildFingerprintScriptCacheKey(a) === buildFingerprintScriptCacheKey(b)).assertFalse();
        b.screenWidth = a.screenWidth;
        b.canvasNoiseEnabled = false;
        expect(buildFingerprintScriptCacheKey(a) === buildFingerprintScriptCacheKey(b)).assertFalse();
      });
    });
  });
}
