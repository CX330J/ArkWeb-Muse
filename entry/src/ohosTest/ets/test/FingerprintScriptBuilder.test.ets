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
        expect(script.indexOf(
          'Date.prototype.getFullYear=function(){var t=this.getTime();return isNaN(t)?NaN:dateParts(this).y;};'))
          .assertLargerOrEqual(0);
        expect(script.indexOf(
          'Date.prototype.getYear=function(){var t=this.getTime();return isNaN(t)?NaN:dateParts(this).y-1900;};'))
          .assertLargerOrEqual(0);
        expect(script.indexOf(
          'Date.prototype.getHours=function(){var t=this.getTime();return isNaN(t)?NaN:dateParts(this).h;};'))
          .assertLargerOrEqual(0);
      });

      it('invalidDatesReturnNaNAndInvalidDateString', 0, () => {
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        expect(script.indexOf('return isNaN(t)?NaN:tzOffsetFor(t);')).assertLargerOrEqual(0);
        expect(script.indexOf(
          'Date.prototype.toDateString=function(){var t=this.getTime();return isNaN(t)?"Invalid Date":toStrPrefix(this).trim();};'))
          .assertLargerOrEqual(0);
        // toTimeString/toString and the locale family are invalid-safe too.
        expect(script.indexOf(
          'Date.prototype.toTimeString=function(){var t=this.getTime();return isNaN(t)?"Invalid Date":usTimeString(this);};'))
          .assertLargerOrEqual(0);
        expect(script.indexOf(
          'Date.prototype.toString=function(){var t=this.getTime();return isNaN(t)?"Invalid Date":toStrPrefix(this)+usTimeString(this);};'))
          .assertLargerOrEqual(0);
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
        // (getDay is patched above); UTC arithmetic is timezone-independent.
        const script: string = buildFingerprintDocumentStartScript(makeFingerprint(true));
        expect(script.indexOf('new Date(Date.UTC(year,2,1))).getUTCDay()')).assertLargerOrEqual(0);
        expect(script.indexOf('new Date(Date.UTC(year,10,1))).getUTCDay()')).assertLargerOrEqual(0);
        expect(script.indexOf('14-((new Date(year,2,1)).getDay())')).assertEqual(-1);
        expect(script.indexOf('7-((new Date(year,10,1)).getDay())')).assertEqual(-1);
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
        expect(script.indexOf('this.width=rect.width;this.height=rect.height;'))
          .assertLargerOrEqual(0);
        expect(script.indexOf('this.width=rect.width+RECT_DX;')).assertEqual(-1);
        expect(script.indexOf('this.height=rect.height+RECT_DY;')).assertEqual(-1);
        expect(script.indexOf('this.left=rect.left+RECT_DX;')).assertLargerOrEqual(0);
        expect(script.indexOf('this.top=rect.top+RECT_DY;')).assertLargerOrEqual(0);
        // Read-only patch: no style/layout writes that could reflow muse.ai.
        expect(script.indexOf('style.left')).assertEqual(-1);
        expect(script.indexOf('style.top')).assertEqual(-1);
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
