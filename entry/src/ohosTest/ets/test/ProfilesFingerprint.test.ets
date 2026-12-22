/**
 * ProfilesFingerprint.test.ets — Phase 1B local unit tests.
 *
 * Covers: persona presets consistency, unique fingerprint generation across
 * accounts, normalize/validate invariants (isMobile strictly true), the
 * document-start script emission, cookie restore formatting, and storage
 * capture/restore escaping.
 */
import { describe, it, expect } from '@ohos/hypium';
import {
  CookieRecord,
  MobileUsFingerprint,
  StorageSnapshot,
  UsTimezoneId
} from '../../../main/ets/contracts/ProfileContracts';
import {
  FINGERPRINT_LOCALE_PRESETS,
  PRIMARY_US_TIMEZONES,
  PROFILE_ACCENT_PALETTE,
  US_MOBILE_DEVICE_PRESETS,
  US_TIMEZONE_OFFSETS,
  getFingerprintLocaleInfo,
  isFingerprintLocaleId
} from '../../../main/ets/fingerprint/UsPersonaPresets';
import {
  buildArkWebUserAgentMetadata,
  backfillMobileUsFingerprint,
  buildChromeBrands,
  buildMobileChromeUserAgent,
  computeFingerprintHash,
  generateUniqueMobileFingerprint,
  normalizeAndValidateFingerprint
} from '../../../main/ets/fingerprint/FingerprintGenerator';
import {
  buildFingerprintDocumentStartScript,
  escapeJsStringLiteral
} from '../../../main/ets/fingerprint/FingerprintScriptBuilder';
import {
  buildCorruptIndexBackupPath,
  planProfileIndexLoad,
  ProfileIndexLoadAction,
  ProfileIndexLoadPlan,
  sanitizePersistedLastUrl
} from '../../../main/ets/profiles/ProfileRepository';
import {
  buildIndexedDbAndCachePurgeScript,
  buildStorageCaptureJs,
  buildStorageRestoreGuardKey,
  buildStorageRestoreScript,
  formatCookieForRestore,
  FormattedCookie,
  isPurgeOriginCovered,
  parsePurgeReport,
  parseStorageCaptureJson,
  PurgeReport
} from '../../../main/ets/profiles/SessionIsolator';

/** Builds a complete fingerprint from a preset + overrides. */
function makeFingerprint(presetIndex: number, seed: number,
  timezone: UsTimezoneId): MobileUsFingerprint {
  const preset = US_MOBILE_DEVICE_PRESETS[presetIndex];
  const ua: string = buildMobileChromeUserAgent(
    preset.androidVersion, preset.deviceModel, preset.chromeFullVersion);
  const fp: MobileUsFingerprint = {
    presetId: preset.id,
    deviceLabel: preset.displayName,
    deviceModel: preset.deviceModel,
    androidVersion: preset.androidVersion,
    buildId: preset.buildId,
    chromeMajor: preset.chromeMajor,
    chromeFullVersion: preset.chromeFullVersion,
    isMobile: true,
    userAgent: ua,
    brands: buildChromeBrands(preset.chromeMajor, preset.chromeFullVersion),
    platform: 'Android',
    platformVersion: preset.androidVersion + '.0.0',
    screenWidth: preset.screenWidth,
    screenHeight: preset.screenHeight,
    devicePixelRatio: preset.devicePixelRatio,
    hardwareConcurrency: preset.hardwareConcurrency,
    deviceMemory: preset.deviceMemory,
    maxTouchPoints: preset.maxTouchPoints,
    webglVendor: preset.webglVendor,
    webglRenderer: preset.webglRenderer,
    timezone: timezone,
    timezoneOffsetMinutes: 300,
    locale: 'en-US',
    languages: ['en-US', 'en'],
    acceptLanguage: 'en-US,en;q=0.9',
    seed: seed,
    fingerprintHash: '',
    canvasNoiseEnabled: true,
    webglNoiseEnabled: true,
    audioNoiseEnabled: true,
    clientRectsNoiseEnabled: true,
    webrtcProtectionEnabled: true,
    hideWebViewArtifacts: true
  };
  fp.fingerprintHash = computeFingerprintHash(fp);
  return fp;
}

export default function profilesFingerprintTest() {
  describe('profilesFingerprint', () => {
    // ---------- presets ----------
    it('presets_haveTenDistinctPersonas', 0, () => {
      expect(US_MOBILE_DEVICE_PRESETS.length).assertEqual(10);
      const ids: Array<string> = [];
      for (let i = 0; i < US_MOBILE_DEVICE_PRESETS.length; i++) {
        ids.push(US_MOBILE_DEVICE_PRESETS[i].id);
      }
      for (let i = 0; i < ids.length; i++) {
        for (let j = i + 1; j < ids.length; j++) {
          expect(ids[i] === ids[j]).assertFalse();
        }
      }
    });

    it('presets_emitMobileAndroidUa_noWvNoArkWeb', 0, () => {
      for (let i = 0; i < US_MOBILE_DEVICE_PRESETS.length; i++) {
        const p = US_MOBILE_DEVICE_PRESETS[i];
        const ua: string = buildMobileChromeUserAgent(
          p.androidVersion, p.deviceModel, p.chromeFullVersion);
        expect(ua.indexOf('Android')).assertLarger(0);
        expect(ua.indexOf('Mobile Safari/537.36')).assertLarger(0);
        expect(ua.indexOf('wv')).assertEqual(-1);
        expect(ua.indexOf('ArkWeb')).assertEqual(-1);
        expect(ua.indexOf('OpenHarmony')).assertEqual(-1);
        expect(ua.indexOf('; wv')).assertEqual(-1);
      }
    });

    it('presets_realisticScreenDprTouch', 0, () => {
      for (let i = 0; i < US_MOBILE_DEVICE_PRESETS.length; i++) {
        const p = US_MOBILE_DEVICE_PRESETS[i];
        expect(p.screenWidth >= 300 && p.screenWidth <= 500).assertTrue();
        expect(p.screenHeight >= 600 && p.screenHeight <= 1000).assertTrue();
        expect(p.devicePixelRatio >= 2.0 && p.devicePixelRatio <= 4.0).assertTrue();
        expect(p.maxTouchPoints >= 5).assertTrue();
        expect(p.hardwareConcurrency >= 4).assertTrue();
        expect(p.deviceMemory >= 2).assertTrue();
        expect(p.webglRenderer.indexOf('ANGLE')).assertEqual(0);
        expect(p.webglVendor.indexOf('Google Inc.')).assertEqual(0);
      }
    });

    it('timezoneTable_coversAllTenZonesIncludingUtcPlus8', 0, () => {
      expect(US_TIMEZONE_OFFSETS.length).assertEqual(10);
      // The auto-rotation set intentionally stays US-only.
      expect(PRIMARY_US_TIMEZONES.length).assertEqual(5);
      expect(US_TIMEZONE_OFFSETS[0].standardOffsetMinutes).assertEqual(300);
      expect(US_TIMEZONE_OFFSETS[1].standardOffsetMinutes).assertEqual(360);
      expect(US_TIMEZONE_OFFSETS[4].standardOffsetMinutes).assertEqual(480);
      expect(US_TIMEZONE_OFFSETS[6].standardOffsetMinutes).assertEqual(600);
      // UTC+8 zones use getTimezoneOffset semantics: NEGATIVE minutes, no DST.
      expect(US_TIMEZONE_OFFSETS[7].id).assertEqual('Asia/Shanghai');
      expect(US_TIMEZONE_OFFSETS[7].standardOffsetMinutes).assertEqual(-480);
      expect(US_TIMEZONE_OFFSETS[7].stdName).assertEqual('China Standard Time');
      expect(US_TIMEZONE_OFFSETS[7].observesDst).assertFalse();
      expect(US_TIMEZONE_OFFSETS[8].id).assertEqual('Asia/Hong_Kong');
      expect(US_TIMEZONE_OFFSETS[8].standardOffsetMinutes).assertEqual(-480);
      expect(US_TIMEZONE_OFFSETS[8].stdName).assertEqual('Hong Kong Standard Time');
      expect(US_TIMEZONE_OFFSETS[9].id).assertEqual('Asia/Taipei');
      expect(US_TIMEZONE_OFFSETS[9].standardOffsetMinutes).assertEqual(-480);
      expect(US_TIMEZONE_OFFSETS[9].stdName).assertEqual('Taipei Standard Time');
      expect(PROFILE_ACCENT_PALETTE.length).assertEqual(8);
    });

    it('localePresets_coverEnUsZhCnZhTw', 0, () => {
      // Newly generated profiles stay en-US; zh-CN / zh-TW are opt-in.
      expect(FINGERPRINT_LOCALE_PRESETS.length).assertEqual(3);
      const en = getFingerprintLocaleInfo('en-US');
      expect(en.languages.length).assertEqual(2);
      expect(en.languages[0]).assertEqual('en-US');
      expect(en.acceptLanguage).assertEqual('en-US,en;q=0.9');
      const zhCn = getFingerprintLocaleInfo('zh-CN');
      expect(zhCn.languages.length).assertEqual(4);
      expect(zhCn.languages[0]).assertEqual('zh-CN');
      expect(zhCn.acceptLanguage).assertEqual('zh-CN,zh;q=0.9,en-US;q=0.8,en;q=0.7');
      const zhTw = getFingerprintLocaleInfo('zh-TW');
      expect(zhTw.languages[0]).assertEqual('zh-TW');
      expect(zhTw.acceptLanguage).assertEqual('zh-TW,zh;q=0.9,en-US;q=0.8,en;q=0.7');
      // Unknown tags fall back to en-US instead of breaking generation.
      expect(getFingerprintLocaleInfo('fr-FR').id).assertEqual('en-US');
      expect(isFingerprintLocaleId('zh-CN')).assertTrue();
      expect(isFingerprintLocaleId('ja-JP')).assertFalse();
    });

    it('brands_greaseRotationAndChromeOrder', 0, () => {
      const brands = buildChromeBrands(134, '134.0.6998.135');
      expect(brands.length).assertEqual(3);
      expect(brands[1].brand).assertEqual('Chromium');
      expect(brands[2].brand).assertEqual('Google Chrome');
      expect(brands[2].fullVersion).assertEqual('134.0.6998.135');
      const brandsB = buildChromeBrands(135, '135.0.7049.79');
      expect(brandsB[0].brand === brands[0].brand).assertFalse();
    });

    // ---------- uniqueness across accounts ----------
    it('generateUnique_fiveAccountsDistinctEverything', 0, () => {
      const existing: Array<MobileUsFingerprint> = [];
      const presetIds: Array<string> = [];
      const seeds: Array<number> = [];
      const hashes: Array<string> = [];
      const zones: Array<string> = [];
      for (let i = 0; i < 5; i++) {
        const fp = generateUniqueMobileFingerprint(existing);
        existing.push(fp);
        presetIds.push(fp.presetId);
        seeds.push(fp.seed);
        hashes.push(fp.fingerprintHash);
        zones.push(fp.timezone);
      }
      for (let i = 0; i < 5; i++) {
        for (let j = i + 1; j < 5; j++) {
          expect(presetIds[i] === presetIds[j]).assertFalse();
          expect(seeds[i] === seeds[j]).assertFalse();
          expect(hashes[i] === hashes[j]).assertFalse();
          expect(zones[i] === zones[j]).assertFalse();
        }
        expect(existing[i].isMobile).assertTrue();
        expect(existing[i].locale).assertEqual('en-US');
        expect(existing[i].acceptLanguage).assertEqual('en-US,en;q=0.9');
        expect(existing[i].languages.length).assertEqual(2);
        expect(existing[i].seed > 0).assertTrue();
        expect(existing[i].fingerprintHash.length).assertEqual(8);
      }
      // All five zones must be from the primary US rotation.
      for (let i = 0; i < 5; i++) {
        let found: boolean = false;
        for (let j = 0; j < PRIMARY_US_TIMEZONES.length; j++) {
          if (PRIMARY_US_TIMEZONES[j] === zones[i]) {
            found = true;
            break;
          }
        }
        expect(found).assertTrue();
      }
    });

    it('generateUnique_preferredPresetAndTimezoneHonored', 0, () => {
      const fp = generateUniqueMobileFingerprint([], 'galaxy_s25_ultra', 'America/Phoenix');
      expect(fp.presetId).assertEqual('galaxy_s25_ultra');
      expect(fp.timezone).assertEqual('America/Phoenix');
      expect(fp.timezoneOffsetMinutes).assertEqual(420);
    });

    it('generateUnique_preferredChineseTimezoneHonored', 0, () => {
      const fp = generateUniqueMobileFingerprint([], 'pixel_9', 'Asia/Shanghai');
      expect(fp.timezone).assertEqual('Asia/Shanghai');
      // getTimezoneOffset semantics: UTC+8 is -480, never +480.
      expect(fp.timezoneOffsetMinutes).assertEqual(-480);
      // Auto-generated profiles still default to en-US.
      expect(fp.locale).assertEqual('en-US');
      expect(fp.languages.length).assertEqual(2);
      expect(fp.acceptLanguage).assertEqual('en-US,en;q=0.9');
    });

    it('generateUnique_afterDeletingNewYorkUsesFreeZone', 0, () => {
      // P2-APP-14: deleting the NY profile must free New_York for the next
      // account instead of unconditionally rotating onto an already-used
      // zone (the old `if (zone === PRIMARY[0])` branch did exactly that).
      const existing: Array<MobileUsFingerprint> = [];
      for (let i = 0; i < 5; i++) {
        existing.push(generateUniqueMobileFingerprint(existing));
      }
      const remaining: Array<MobileUsFingerprint> = [];
      for (let i = 1; i < existing.length; i++) {
        remaining.push(existing[i]);
      }
      const next: MobileUsFingerprint = generateUniqueMobileFingerprint(remaining);
      expect(next.timezone).assertEqual('America/New_York');
      for (let i = 0; i < remaining.length; i++) {
        expect(next.timezone === remaining[i].timezone).assertFalse();
      }
    });

    it('fingerprintHash_deterministicAndDistinct', 0, () => {
      const a = makeFingerprint(0, 12345, 'America/New_York');
      const b = makeFingerprint(0, 12345, 'America/New_York');
      expect(a.fingerprintHash).assertEqual(b.fingerprintHash);
      const c = makeFingerprint(0, 54321, 'America/New_York');
      expect(a.fingerprintHash === c.fingerprintHash).assertFalse();
      const d = makeFingerprint(1, 12345, 'America/New_York');
      expect(a.fingerprintHash === d.fingerprintHash).assertFalse();
    });

    // ---------- normalize & validate ----------
    it('normalize_forcesMobileTrue_andRecomputesHash', 0, () => {
      const fp = makeFingerprint(2, 777, 'America/Chicago');
      const desktopAttempt = fp;
      desktopAttempt.isMobile = false;
      const out = normalizeAndValidateFingerprint(desktopAttempt, false);
      expect(out.isMobile).assertTrue();
      expect(out.userAgent.indexOf('Mobile Safari')).assertLarger(0);
      expect(out.timezone).assertEqual('America/Chicago');
      expect(out.timezoneOffsetMinutes).assertEqual(360);
    });

    it('normalize_rebuildsUaOnModelEdit', 0, () => {
      const fp = makeFingerprint(3, 888, 'America/Los_Angeles');
      const edited = fp;
      edited.deviceModel = 'Pixel 9 Pro';
      edited.androidVersion = '15';
      edited.chromeFullVersion = '135.0.7049.79';
      const out = normalizeAndValidateFingerprint(edited, true);
      expect(out.userAgent.indexOf('Pixel 9 Pro')).assertLarger(0);
      expect(out.userAgent.indexOf('Android 15')).assertLarger(0);
      expect(out.userAgent.indexOf('Chrome/135.0.7049.79')).assertLarger(0);
      expect(out.fingerprintHash === fp.fingerprintHash).assertFalse();
      expect(out.brands.length).assertEqual(3);
    });

    it('normalize_clampsRanges_andDerivesChromeMajor', 0, () => {
      const fp = makeFingerprint(4, 999, 'America/Denver');
      const edited = fp;
      edited.hardwareConcurrency = 64;
      edited.deviceMemory = 0;
      edited.maxTouchPoints = 2;
      edited.chromeMajor = 1;
      edited.chromeFullVersion = '137.0.7151.55';
      const out = normalizeAndValidateFingerprint(edited, false);
      expect(out.hardwareConcurrency).assertEqual(16);
      expect(out.deviceMemory).assertEqual(2);
      expect(out.maxTouchPoints >= 5).assertTrue();
      expect(out.chromeMajor).assertEqual(137);
      expect(out.chromeFullVersion).assertEqual('137.0.7151.55');
    });

    it('normalize_preservesChineseLocaleAndDerivesLanguageFields', 0, () => {
      const fp = makeFingerprint(0, 424242, 'Asia/Shanghai');
      fp.locale = 'zh-CN';
      // Stale language fields must be overwritten from the locale preset.
      fp.languages = ['en-US', 'en'];
      fp.acceptLanguage = 'en-US,en;q=0.9';
      const out = normalizeAndValidateFingerprint(fp, false);
      expect(out.locale).assertEqual('zh-CN');
      expect(out.languages.length).assertEqual(4);
      expect(out.languages[0]).assertEqual('zh-CN');
      expect(out.acceptLanguage).assertEqual('zh-CN,zh;q=0.9,en-US;q=0.8,en;q=0.7');
      expect(out.timezone).assertEqual('Asia/Shanghai');
      expect(out.timezoneOffsetMinutes).assertEqual(-480);
      expect(out.fingerprintHash.length).assertEqual(8);
    });

    it('normalize_healsUnknownLocaleToEnUs', 0, () => {
      const fp = makeFingerprint(1, 424243, 'America/New_York');
      fp.locale = 'fr-FR';
      fp.languages = ['fr-FR', 'fr'];
      fp.acceptLanguage = 'fr-FR,fr;q=0.9';
      const out = normalizeAndValidateFingerprint(fp, false);
      expect(out.locale).assertEqual('en-US');
      expect(out.languages.length).assertEqual(2);
      expect(out.languages[0]).assertEqual('en-US');
      expect(out.acceptLanguage).assertEqual('en-US,en;q=0.9');
      expect(out.timezoneOffsetMinutes).assertEqual(300);
    });

    it('uaMetadata_carriesMobileAndroidModel', 0, () => {
      const fp = makeFingerprint(1, 4242, 'America/New_York');
      // The local unit-test runtime mocks UserAgentMetadata as a no-op
      // object (setters store nothing, getters return defaults), so this
      // test asserts construction succeeds and the API surface exists;
      // value fidelity is verified on device (Phase 2 wiring).
      const meta = buildArkWebUserAgentMetadata(fp);
      expect(typeof meta).assertEqual('object');
      expect(meta.setMobile !== undefined).assertTrue();
      expect(meta.setModel !== undefined).assertTrue();
      expect(meta.setPlatform !== undefined).assertTrue();
      expect(meta.setBrandVersionList !== undefined).assertTrue();
      expect(meta.setFormFactors !== undefined).assertTrue();
      expect(fp.isMobile).assertTrue();
      expect(fp.deviceModel === 'SM-S938U').assertTrue();
    });

    // ---------- document-start script ----------
    it('docStartScript_containsConfigAndHooks', 0, () => {
      const fp = makeFingerprint(0, 314159, 'America/New_York');
      const script: string = buildFingerprintDocumentStartScript(fp);
      expect(script.length > 1000).assertTrue();
      expect(script.indexOf('mulberry32')).assertLarger(0);
      expect(script.indexOf('__museFpApplied')).assertLarger(0);
      expect(script.indexOf('America/New_York')).assertLarger(0);
      expect(script.indexOf('ANGLE (ARM, Mali-G715, OpenGL ES 3.2)')).assertLarger(0);
      expect(script.indexOf('contentWindow')).assertLarger(0);
      expect(script.indexOf('getHighEntropyValues')).assertLarger(0);
      expect(script.indexOf('getTimezoneOffset')).assertLarger(0);
      expect(script.indexOf('RTCPeerConnection')).assertLarger(0);
      expect(script.indexOf('[native code]')).assertLarger(0);
      expect(script.indexOf('en-US')).assertLarger(0);
    });

    it('docStartScript_respectsToggles', 0, () => {
      const fp = makeFingerprint(5, 2718, 'Pacific/Honolulu');
      fp.canvasNoiseEnabled = false;
      fp.audioNoiseEnabled = false;
      const script: string = buildFingerprintDocumentStartScript(fp);
      expect(script.indexOf('toDataURL')).assertEqual(-1);
      expect(script.indexOf('getChannelData')).assertEqual(-1);
      expect(script.indexOf('Pacific/Honolulu')).assertLarger(0);
      const fp2 = makeFingerprint(5, 2718, 'Pacific/Honolulu');
      const script2: string = buildFingerprintDocumentStartScript(fp2);
      expect(script2.indexOf('toDataURL')).assertLarger(0);
      expect(script2.indexOf('getChannelData')).assertLarger(0);
    });

    // ---------- hot-path (zero-jank) invariants ----------
    it('docStartScript_clientRectsPrecomputesOffsetsOnce', 0, () => {
      const fp = makeFingerprint(0, 314159, 'America/New_York');
      const script: string = buildFingerprintDocumentStartScript(fp);
      expect(script.indexOf('var RECT_DX=noiseFor(SEED,1,0,1)*0.0001;')).assertLargerOrEqual(0);
      expect(script.indexOf('var RECT_DY=noiseFor(SEED,0,1,2)*0.0001;')).assertLargerOrEqual(0);
      expect(script.indexOf('function JRect(rect)')).assertLargerOrEqual(0);
      // The old per-call hash + defineProperty churn is gone.
      expect(script.indexOf('Math.round(rect.left*100)')).assertEqual(-1);
      expect(script.indexOf('Object.defineProperty(t,')).assertEqual(-1);
      // Offsets are computed before the rect wrappers are installed.
      expect(script.indexOf('var RECT_DX=') < script.indexOf('patchRectProto(Element.prototype)'))
        .assertTrue();
    });

    it('docStartScript_rectWrappersHaveNoPerCallHashing', 0, () => {
      const fp = makeFingerprint(1, 314159, 'America/New_York');
      const script: string = buildFingerprintDocumentStartScript(fp);
      const start: number = script.indexOf('function patchRectProto(proto)');
      expect(start).assertLarger(0);
      const tail: string = script.substring(start);
      const end: number = tail.indexOf('if(typeof Element!==');
      expect(end).assertLarger(0);
      const body: string = tail.substring(0, end);
      expect(body.indexOf('noiseFor')).assertEqual(-1);
      expect(body.indexOf('Object.defineProperty')).assertEqual(-1);
      expect(body.indexOf('jitterRect')).assertLargerOrEqual(0);
      expect(body.indexOf('jitterList')).assertLargerOrEqual(0);
      // Allocation happens only in the two jitter helpers, not in the hook.
      expect(body.indexOf('new JRect')).assertEqual(-1);
    });

    it('docStartScript_patchesElementAndRangeRects', 0, () => {
      const fp = makeFingerprint(2, 314159, 'America/New_York');
      const script: string = buildFingerprintDocumentStartScript(fp);
      expect(script.indexOf('patchRectProto(Element.prototype)')).assertLargerOrEqual(0);
      expect(script.indexOf('patchRectProto(Range.prototype)')).assertLargerOrEqual(0);
      // Non-enumerable toJSON keeps Object.keys(rect) at the 8 geometry fields.
      expect(script.indexOf('JRect.prototype,"toJSON"')).assertLargerOrEqual(0);
    });

    it('docStartScript_hoistsSharedNoiseForWhenCanvasOff', 0, () => {
      const fp = makeFingerprint(5, 2718, 'Pacific/Honolulu');
      fp.canvasNoiseEnabled = false;
      fp.webglNoiseEnabled = false;
      fp.audioNoiseEnabled = false;
      const script: string = buildFingerprintDocumentStartScript(fp);
      // Client-rect noise must still work without the canvas block.
      expect(script.indexOf('function noiseFor(seed,x,y,idx)')).assertLargerOrEqual(0);
      expect(script.indexOf('var RECT_DX=noiseFor(')).assertLargerOrEqual(0);
      fp.clientRectsNoiseEnabled = false;
      const bare: string = buildFingerprintDocumentStartScript(fp);
      expect(bare.indexOf('function noiseFor')).assertEqual(-1);
      expect(bare.indexOf('RECT_DX')).assertEqual(-1);
    });

    it('docStartScript_canvasProbeWorkIsBounded', 0, () => {
      const fp = makeFingerprint(4, 314159, 'America/New_York');
      const script: string = buildFingerprintDocumentStartScript(fp);
      const start: number = script.indexOf('CanvasRenderingContext2D.prototype.getImageData=function');
      expect(start).assertLarger(0);
      const tail: string = script.substring(start);
      const end: number = tail.indexOf('markNative(CanvasRenderingContext2D.prototype.getImageData)');
      expect(end).assertLarger(0);
      const body: string = tail.substring(0, end);
      // getImageData noise must never scale with the canvas size.
      expect(body.indexOf('var w=Math.min(img.width,64);var h=Math.min(img.height,64);'))
        .assertLargerOrEqual(0);
      expect(body.indexOf('for(var y=0;y<img.height;y++)')).assertEqual(-1);
      expect(body.indexOf('for(var x=0;x<img.width;x++)')).assertEqual(-1);
    });

    it('docStartScript_audioNoiseUsesPrecomputedTables', 0, () => {
      const fp = makeFingerprint(3, 314159, 'America/New_York');
      const script: string = buildFingerprintDocumentStartScript(fp);
      expect(script.indexOf('AUDIO_NOISE=new Float32Array(512)')).assertLargerOrEqual(0);
      expect(script.indexOf('ANALYSER_NOISE=new Float32Array(256)')).assertLargerOrEqual(0);
      const start: number = script.indexOf('AudioBuffer.prototype.getChannelData=function');
      expect(start).assertLarger(0);
      const tail: string = script.substring(start);
      const end: number = tail.indexOf('markNative(AudioBuffer.prototype.getChannelData)');
      expect(end).assertLarger(0);
      const body: string = tail.substring(0, end);
      expect(body.indexOf('prng(')).assertEqual(-1);
      expect(body.indexOf('AUDIO_NOISE[i]')).assertLargerOrEqual(0);
    });

    it('docStartScript_escapesHostileStrings', 0, () => {
      const fp = makeFingerprint(6, 1618, 'America/New_York');
      fp.deviceModel = "Pixel'); alert(1); ('";
      fp.webglRenderer = 'ANGLE</script><script>evil()</script>';
      const script: string = buildFingerprintDocumentStartScript(fp);
      // Hostile payloads must appear ONLY inside the escaped JSON config
      // string (inert there), never as executable script outside it:
      //  - the raw single-quote break-out sequence must not survive
      //  - literal </script> tags must be escaped to \\u003C/script
      //  - the whole config must sit inside a JSON.parse('...') literal.
      expect(script.indexOf("JSON.parse('") === -1).assertFalse();
      expect(script.indexOf("Pixel\\'); alert")).assertLarger(0);
      expect(script.indexOf('</script>')).assertEqual(-1);
      expect(script.indexOf('\\u003C')).assertLarger(0);
      // The executable spoofing body must never contain the raw payload.
      const bodyStart: number = script.indexOf('function markNative');
      const hostile: string = script.substring(bodyStart);
      expect(hostile.indexOf('alert(1)')).assertEqual(-1);
      expect(hostile.indexOf('evil()')).assertEqual(-1);
    });

    it('escapeJsStringLiteral_basicCases', 0, () => {
      expect(escapeJsStringLiteral('plain')).assertEqual('plain');
      expect(escapeJsStringLiteral("it's")).assertEqual("it\\'s");
      expect(escapeJsStringLiteral('a"b')).assertEqual('a\\"b');
      expect(escapeJsStringLiteral('a\nb')).assertEqual('a\\nb');
      expect(escapeJsStringLiteral('a\\b')).assertEqual('a\\\\b');
      expect(escapeJsStringLiteral('<x>')).assertEqual('\\u003Cx\\u003E');
    });

    // ---------- cookie restore ----------
    it('formatCookie_fullAttributeRoundtrip', 0, () => {
      const c: CookieRecord = {
        name: 'session',
        value: 'abc==',
        domain: '.example.com',
        path: '/app',
        expiresDate: 'Wed, 21 Oct 2026 07:28:00 GMT',
        isSessionCookie: false,
        isHttpOnly: true,
        isSecure: true,
        samesitePolicy: 1
      };
      const f: FormattedCookie = formatCookieForRestore(c);
      expect(f.url).assertEqual('https://example.com/app');
      expect(f.header.indexOf('session=abc==')).assertEqual(0);
      expect(f.header.indexOf('Domain=.example.com')).assertLarger(0);
      expect(f.header.indexOf('Path=/app')).assertLarger(0);
      expect(f.header.indexOf('Expires=Wed, 21 Oct 2026 07:28:00 GMT')).assertLarger(0);
      expect(f.header.indexOf('HttpOnly')).assertLarger(0);
      expect(f.header.indexOf('Secure')).assertLarger(0);
      expect(f.header.indexOf('SameSite=Lax')).assertLarger(0);
    });

    it('formatCookie_leadingDotDomain_strippedInUrlKeptInHeader', 0, () => {
      const c: CookieRecord = {
        name: 'sid',
        value: 'xyz',
        domain: '.muse.ai',
        path: '/',
        expiresDate: '',
        isSessionCookie: true,
        isHttpOnly: false,
        isSecure: true,
        samesitePolicy: 1
      };
      const f: FormattedCookie = formatCookieForRestore(c);
      // The URL must be a valid host URL (configCookieSync rejects
      // 'https://.muse.ai/' with 17100002) while the Domain attribute
      // keeps the leading dot so the cookie stays a domain cookie.
      expect(f.url).assertEqual('https://muse.ai/');
      expect(f.url.indexOf('.muse.ai')).assertEqual(-1);
      expect(f.header.indexOf('Domain=.muse.ai')).assertLarger(0);
    });

    it('formatCookie_hostPrefixed_neverEmitsDomain', 0, () => {
      const c: CookieRecord = {
        name: '__Host-session',
        value: 'tok',
        domain: 'muse.ai',
        path: '/',
        expiresDate: '',
        isSessionCookie: false,
        isHttpOnly: true,
        isSecure: true,
        samesitePolicy: 2
      };
      const f: FormattedCookie = formatCookieForRestore(c);
      expect(f.url).assertEqual('https://muse.ai/');
      // RFC 6265bis: __Host- cookies MUST NOT carry a Domain attribute.
      expect(f.header.indexOf('Domain=')).assertEqual(-1);
      expect(f.header.indexOf('Secure')).assertLarger(0);
      expect(f.header.indexOf('HttpOnly')).assertLarger(0);
    });

    it('formatCookie_samesiteNone_forcesSecure', 0, () => {
      const c: CookieRecord = {
        name: 'x',
        value: '1',
        domain: 'a.com',
        path: '/',
        expiresDate: '',
        isSessionCookie: true,
        isHttpOnly: false,
        isSecure: false,
        samesitePolicy: 0
      };
      const f: FormattedCookie = formatCookieForRestore(c);
      expect(f.header.indexOf('SameSite=None')).assertLarger(0);
      expect(f.header.indexOf('Secure')).assertLarger(0);
    });

    it('formatCookie_samesiteVariants_andDefaults', 0, () => {
      const none: CookieRecord = {
        name: 'n', value: 'v', domain: 'a.com', path: '/',
        expiresDate: '', isSessionCookie: true, isHttpOnly: false,
        isSecure: true, samesitePolicy: 0
      };
      expect(formatCookieForRestore(none).header.indexOf('SameSite=None')).assertLarger(0);
      const strict: CookieRecord = {
        name: 'n', value: 'v', domain: 'a.com', path: '/',
        expiresDate: '', isSessionCookie: true, isHttpOnly: false,
        isSecure: false, samesitePolicy: 2
      };
      const fs: FormattedCookie = formatCookieForRestore(strict);
      expect(fs.header.indexOf('SameSite=Strict')).assertLarger(0);
      expect(fs.header.indexOf('HttpOnly')).assertEqual(-1);
      expect(fs.header.indexOf('Expires=')).assertEqual(-1);
      const lax: CookieRecord = {
        name: 'n', value: 'v', domain: 'a.com', path: '',
        expiresDate: '', isSessionCookie: true, isHttpOnly: false,
        isSecure: false, samesitePolicy: 1
      };
      const fl: FormattedCookie = formatCookieForRestore(lax);
      expect(fl.header.indexOf('SameSite=Lax')).assertLarger(0);
      expect(fl.url).assertEqual('https://a.com/');
    });

    // ---------- storage capture & restore ----------
    it('storageCaptureJs_isQuotedJsonProducer', 0, () => {
      const js: string = buildStorageCaptureJs();
      expect(js.indexOf('localStorage')).assertLarger(0);
      expect(js.indexOf('sessionStorage')).assertLarger(0);
      expect(js.indexOf('JSON.stringify')).assertLarger(0);
    });

    it('parseStorageCapture_happyPath', 0, () => {
      const raw: string =
        '{"origin":"https://muse.ai","localStorage":[{"key":"k","value":"v"}],' +
        '"sessionStorage":[{"key":"s","value":"1"}],"capturedAt":123}';
      const snap: StorageSnapshot = parseStorageCaptureJson(raw);
      expect(snap.origin).assertEqual('https://muse.ai');
      expect(snap.localStorage.length).assertEqual(1);
      expect(snap.localStorage[0].key).assertEqual('k');
      expect(snap.sessionStorage.length).assertEqual(1);
      expect(snap.sessionStorage[0].value).assertEqual('1');
    });

    it('parseStorageCapture_quotedWrapper_andGarbage', 0, () => {
      const inner: string =
        '{"origin":"","localStorage":[],"sessionStorage":[],"capturedAt":9}';
      const wrapped: string = '"' + inner.replace(/"/g, '\\"') + '"';
      const snap: StorageSnapshot = parseStorageCaptureJson(wrapped);
      expect(snap.origin).assertEqual('');
      expect(snap.localStorage.length).assertEqual(0);
      const garbage: StorageSnapshot = parseStorageCaptureJson('not json at all {{{');
      expect(garbage.origin).assertEqual('');
      expect(garbage.localStorage.length).assertEqual(0);
      const empty: StorageSnapshot = parseStorageCaptureJson('');
      expect(empty.origin).assertEqual('');
    });

    it('storageRestoreScript_replaysAndGuardsOrigin', 0, () => {
      const snap: StorageSnapshot = {
        origin: 'https://muse.ai',
        localStorage: [{ key: 'tok', value: 'abc"def' }],
        sessionStorage: [{ key: 'tmp', value: "x'y\nz" }],
        capturedAt: 1
      };
      const js: string = buildStorageRestoreScript(snap);
      expect(js.indexOf('https://muse.ai')).assertLarger(0);
      expect(js.indexOf('setItem')).assertLarger(0);
      // hostile value must be escaped, never break the JS string
      expect(js.indexOf('abc\\"def')).assertLarger(0);
      expect(js.indexOf("x\\'y\\nz")).assertLarger(0);
      const emptySnap: StorageSnapshot = {
        origin: '', localStorage: [], sessionStorage: [], capturedAt: 0
      };
      const js2: string = buildStorageRestoreScript(emptySnap);
      expect(js2.indexOf('ORIGIN!==""')).assertLarger(0);
    });

    it('storageRestoreScript_isOneShotPerMount', 0, () => {
      const snap: StorageSnapshot = {
        origin: 'https://muse.ai',
        localStorage: [{ key: 'tok', value: 'abc' }],
        sessionStorage: [],
        capturedAt: 777
      };
      const js: string = buildStorageRestoreScript(snap);
      const guardKey: string = buildStorageRestoreGuardKey(snap);
      expect(guardKey.indexOf('__muse_storage_restored_')).assertEqual(0);
      expect(js.indexOf(guardKey)).assertLargerOrEqual(0);
      // A reload must return BEFORE replaying the stale switch-time snapshot.
      const guardCheck: number = js.indexOf('sessionStorage.getItem(GUARD)==="1"');
      const replay: number = js.indexOf('replay(window.localStorage,L)');
      expect(guardCheck).assertLargerOrEqual(0);
      expect(replay).assertLargerOrEqual(0);
      expect(guardCheck < replay).assertTrue();
      // The sentinel is written only after the hydration replay.
      const setGuard: number = js.indexOf('sessionStorage.setItem(GUARD,"1")');
      expect(setGuard > replay).assertTrue();
      // A different snapshot (new mount) uses a different sentinel.
      const snapB: StorageSnapshot = {
        origin: 'https://muse.ai',
        localStorage: [{ key: 'tok', value: 'xyz' }],
        sessionStorage: [],
        capturedAt: 778
      };
      expect(buildStorageRestoreGuardKey(snapB) === guardKey).assertFalse();
    });

    // ---------- P1-4: origin-aware IndexedDB / CacheStorage purge report ----------

    it('purgeScriptReportsOrigin', 0, () => {
      const js: string = buildIndexedDbAndCachePurgeScript('tok-1');
      // The script captures location.origin and includes it in the report.
      expect(js.indexOf('location.origin')).assertLargerOrEqual(0);
      expect(js.indexOf('origin:ORIGIN')).assertLargerOrEqual(0);
      // The watchdog/error fallbacks also carry an origin field (never throws).
      expect(js.indexOf('origin:""')).assertLargerOrEqual(0);
    });

    it('parsePurgeReport_parsesOriginAndCounts', 0, () => {
      const report: PurgeReport = parsePurgeReport(
        '{"caches":3,"dbs":2,"localStorage":true,"sessionStorage":true,'
          + '"origin":"https://muse.ai"}');
      expect(report.origin).assertEqual('https://muse.ai');
      expect(report.caches).assertEqual(3);
      expect(report.dbs).assertEqual(2);
      // runJavaScript may wrap the JSON string in quotes.
      const quoted: PurgeReport = parsePurgeReport(
        '"{\\"caches\\":1,\\"dbs\\":0,\\"origin\\":\\"https://app.muse.ai\\"}"');
      expect(quoted.origin).assertEqual('https://app.muse.ai');
      expect(quoted.caches).assertEqual(1);
      // Malformed / empty input degrades to a safe empty report.
      expect(parsePurgeReport('{}').origin).assertEqual('');
      expect(parsePurgeReport('not json').origin).assertEqual('');
      expect(parsePurgeReport('').origin).assertEqual('');
    });

    it('purgeOriginCoverage_acceptsOnlyMuseOrigins', 0, () => {
      expect(isPurgeOriginCovered('https://muse.ai')).assertTrue();
      expect(isPurgeOriginCovered('https://app.muse.ai')).assertTrue();
      // P1-1: opaque/blank pages and a torn-down renderer use a different
      // storage partition, so a purge there proves nothing (fail closed).
      expect(isPurgeOriginCovered('null')).assertFalse();
      expect(isPurgeOriginCovered('about:blank')).assertFalse();
      expect(isPurgeOriginCovered('')).assertFalse();
      expect(isPurgeOriginCovered('https://muse.ai/')).assertFalse();
      // A real third-party origin means the page purge may have missed the
      // account's IndexedDB/CacheStorage.
      expect(isPurgeOriginCovered('https://evil.example')).assertFalse();
      expect(isPurgeOriginCovered('https://muse.ai.evil.example')).assertFalse();
      expect(isPurgeOriginCovered('http://muse.ai')).assertFalse();
    });

    // ---------- legacy fingerprint backfill ----------
    it('backfill_restoresMissingProtectionTogglesAndFields', 0, () => {
      // Legacy JSON may miss every field; the typed fixture mimics one.
      const legacyRaw: string = '{"timezone":"America/Chicago","seed":42}';
      const partial: MobileUsFingerprint = JSON.parse(legacyRaw) as MobileUsFingerprint;
      const filled: MobileUsFingerprint = backfillMobileUsFingerprint(partial);
      expect(filled.isMobile).assertTrue();
      expect(filled.webrtcProtectionEnabled).assertTrue();
      expect(filled.canvasNoiseEnabled).assertTrue();
      expect(filled.webglNoiseEnabled).assertTrue();
      expect(filled.audioNoiseEnabled).assertTrue();
      expect(filled.clientRectsNoiseEnabled).assertTrue();
      expect(filled.hideWebViewArtifacts).assertTrue();
      expect(filled.deviceModel.length > 0).assertTrue();
      const normalized: MobileUsFingerprint =
        normalizeAndValidateFingerprint(filled, false);
      // The normalizer rebuilds an empty/legacy UA from the device fields.
      expect(normalized.userAgent.indexOf('Mobile Safari')).assertLarger(0);
      expect(normalized.isMobile).assertTrue();
      expect(normalized.timezone).assertEqual('America/Chicago');
      expect(normalized.timezoneOffsetMinutes).assertEqual(360);
      expect(normalized.fingerprintHash.length).assertEqual(8);
    });

    it('backfill_preservesChineseLocaleAndTimezone', 0, () => {
      // A persisted zh-TW / Asia/Hong_Kong profile must survive a restart:
      // the legacy backfill reads the stored locale instead of forcing en-US
      // and derives the matching UTC+8 offset from the zone id.
      const raw: string = '{"timezone":"Asia/Hong_Kong","locale":"zh-TW","seed":42}';
      const partial: MobileUsFingerprint = JSON.parse(raw) as MobileUsFingerprint;
      const filled: MobileUsFingerprint = backfillMobileUsFingerprint(partial);
      expect(filled.locale).assertEqual('zh-TW');
      expect(filled.languages[0]).assertEqual('zh-TW');
      expect(filled.acceptLanguage).assertEqual('zh-TW,zh;q=0.9,en-US;q=0.8,en;q=0.7');
      expect(filled.timezone).assertEqual('Asia/Hong_Kong');
      expect(filled.timezoneOffsetMinutes).assertEqual(-480);
    });

    // ---------- persisted lastUrl sanitization (P2-APP-8) ----------
    it('sanitizePersistedLastUrl_stripsQueryFragmentAndRejectsNonHttps', 0, () => {
      expect(sanitizePersistedLastUrl('https://auth.muse.ai/callback?code=abc#frag'))
        .assertEqual('https://auth.muse.ai/callback');
      expect(sanitizePersistedLastUrl('https://muse.ai/chats?x=1'))
        .assertEqual('https://muse.ai/chats');
      expect(sanitizePersistedLastUrl('http://muse.ai/x')).assertEqual('https://muse.ai/');
      expect(sanitizePersistedLastUrl('resource://rawfile/web_error.html'))
        .assertEqual('https://muse.ai/');
      expect(sanitizePersistedLastUrl('about:blank')).assertEqual('https://muse.ai/');
      expect(sanitizePersistedLastUrl('data:text/html,hello')).assertEqual('https://muse.ai/');
      expect(sanitizePersistedLastUrl('')).assertEqual('');
    });

    // ---------- corrupt index backup planning (P1-APP-8) ----------
    it('planProfileIndexLoad_backsUpCorruptAndEmptyReads', 0, () => {
      // Corrupt JSON → backup before recreation (never silently overwrite).
      expect(planProfileIndexLoad('not json {{{', true).action)
        .assertEqual(ProfileIndexLoadAction.BACKUP_AND_RECREATE);
      // Empty read of an existing file (truncated / IO failure) → backup.
      expect(planProfileIndexLoad('', true).action)
        .assertEqual(ProfileIndexLoadAction.BACKUP_AND_RECREATE);
      // Missing file → clean recreation without a backup.
      expect(planProfileIndexLoad('', false).action)
        .assertEqual(ProfileIndexLoadAction.RECREATE);
      // Valid JSON with an empty profile list → recreate profile 1 cleanly.
      expect(planProfileIndexLoad('{"profiles":[]}', true).action)
        .assertEqual(ProfileIndexLoadAction.RECREATE);
      // Wrong top-level shape → backup.
      expect(planProfileIndexLoad('{"profiles":{}}', true).action)
        .assertEqual(ProfileIndexLoadAction.BACKUP_AND_RECREATE);
      expect(buildCorruptIndexBackupPath('/data/index.json', 123))
        .assertEqual('/data/index.json.corrupt-123');
    });

    it('planProfileIndexLoad_normalizesLegacyEntries', 0, () => {
      const raw: string = '{"version":1,"activeProfileId":"p1","nextBadgeNumber":2,'
        + '"profiles":[{"id":"p1","name":"Muse · US-1","badgeText":"M1",'
        + '"accentColor":"#123456","createdAt":1,"lastUsedAt":2,"cookieCount":3,'
        + '"lastUrl":"https://auth.muse.ai/callback?code=secret#frag",'
        + '"fingerprint":{"timezone":"America/Chicago","seed":42},"isIncognito":false}]}';
      const plan: ProfileIndexLoadPlan = planProfileIndexLoad(raw, true);
      expect(plan.action).assertEqual(ProfileIndexLoadAction.USE_PARSED);
      const index = plan.index!;
      expect(index.profiles.length).assertEqual(1);
      expect(index.activeProfileId).assertEqual('p1');
      // Query/fragment (OAuth code) stripped from the plaintext index.
      expect(index.profiles[0].lastUrl).assertEqual('https://auth.muse.ai/callback');
      // Legacy fingerprint backfilled: shields ON, mobile forced true.
      expect(index.profiles[0].fingerprint.webrtcProtectionEnabled).assertTrue();
      expect(index.profiles[0].fingerprint.canvasNoiseEnabled).assertTrue();
      expect(index.profiles[0].fingerprint.isMobile).assertTrue();
      expect(index.profiles[0].fingerprint.timezone).assertEqual('America/Chicago');
    });
  });
}
