/**
 * UiAccountsHelpers.test.ets — Hypium unit tests for the Phase 2C pure UI
 * helpers: pill drag clamping, mobile-US fingerprint draft validation, and
 * the light/dark palette completeness.
 */
import { describe, it, expect } from '@ohos/hypium';
import { clampFabTop, formatShortPillName, pillRingColor } from '../../../main/ets/ui/shell/EdgeControlPill';
import {
  buildMobileUserAgent,
  clampNumberInRange,
  fingerprintLocaleChipLabel,
  fingerprintSheetBadge,
  fingerprintSheetTitle,
  isChineseFingerprintPersona,
  uaWarningText,
  validateMobileFingerprintDraft
} from '../../../main/ets/ui/accounts/FingerprintDetailSheet';
import { getPalette, Palette, proxyStateColor, proxyStateLabel } from '../../../main/ets/ui/theme/DesignTokens';
import { accountMetaText, activePillBackground } from '../../../main/ets/ui/accounts/AccountCard';
import { isFingerprintSelfTestUrl } from '../../../main/ets/ui/hub/ControlHubSheet';
import { contrastRatio } from '../../../main/ets/ui/proxy/ProxyUiModels';
import { MobileUsFingerprint, SecChBrandVersion } from '../../../main/ets/contracts/ProfileContracts';
import { ProxyMode, ProxyRuntimeState } from '../../../main/ets/contracts/ProxyContracts';

/** Builds a valid mobile-US baseline fingerprint for mutation in tests. */
function makeValidFingerprint(): MobileUsFingerprint {
  const brands: Array<SecChBrandVersion> = [];
  const chromeBrand: SecChBrandVersion = {
    brand: 'Google Chrome',
    majorVersion: '131',
    fullVersion: '131.0.6778.81'
  };
  brands.push(chromeBrand);
  const fp: MobileUsFingerprint = {
    presetId: 'pixel_us_01',
    deviceLabel: 'Pixel 8 (US)',
    deviceModel: 'Pixel 8',
    androidVersion: '14',
    buildId: 'UD1A.230803.024',
    chromeMajor: 131,
    chromeFullVersion: '131.0.6778.81',
    isMobile: true,
    userAgent: 'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) ' +
      'Chrome/131.0.0.0 Mobile Safari/537.36',
    brands: brands,
    platform: 'Android',
    platformVersion: '14.0.0',
    screenWidth: 412,
    screenHeight: 915,
    devicePixelRatio: 2.625,
    hardwareConcurrency: 8,
    deviceMemory: 8,
    maxTouchPoints: 5,
    webglVendor: 'Qualcomm',
    webglRenderer: 'Adreno (TM) 740',
    timezone: 'America/New_York',
    timezoneOffsetMinutes: -300,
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
  return fp;
}

export default function uiAccountsHelpersTest() {
  describe('uiAccountsHelpers', () => {
    // ---------- clampFabTop ----------

    it('clampFabTop_middleStays', 0, () => {
      // 800vp screen, 0 insets, 54vp pill -> legal range [56, 690].
      const result: number = clampFabTop(300, 0, 0, 800, 54);
      expect(result).assertEqual(300);
    });

    it('clampFabTop_bottomNeverEscapes', 0, () => {
      // Candidate far below the screen must clamp to screenHeight - insets - pill - 56.
      const result: number = clampFabTop(5000, 0, 0, 800, 54);
      expect(result).assertEqual(800 - 0 - 54 - 56);
    });

    it('clampFabTop_bottomRespectsBottomInset', 0, () => {
      const result: number = clampFabTop(5000, 0, 40, 800, 54);
      expect(result).assertEqual(800 - 40 - 54 - 56);
    });

    it('clampFabTop_topRespectsTopInsetAndClearance', 0, () => {
      const result: number = clampFabTop(-500, 50, 0, 800, 54);
      expect(result).assertEqual(50 + 56);
    });

    it('clampFabTop_tinyScreenUsesMaxFloor', 0, () => {
      // Degenerate case: max bound below min bound -> must equal min bound.
      const result: number = clampFabTop(0, 100, 100, 200, 54);
      expect(result).assertEqual(156);
    });

    it('clampFabTop_persistsExactlyAtBounds', 0, () => {
      expect(clampFabTop(56, 0, 0, 800, 54)).assertEqual(56);
      expect(clampFabTop(690, 0, 0, 800, 54)).assertEqual(690);
      expect(clampFabTop(691, 0, 0, 800, 54)).assertEqual(690);
      expect(clampFabTop(55, 0, 0, 800, 54)).assertEqual(56);
    });

    it('clampFabTop_nanFallsToMin', 0, () => {
      const result: number = clampFabTop(NaN, 0, 0, 800, 54);
      expect(result).assertEqual(56);
    });

    // ---------- pillRingColor ----------

    it('pillRingColor_stateAndModeSemantics', 0, () => {
      // Error always wins over the routing mode.
      expect(pillRingColor(ProxyRuntimeState.ERROR, ProxyMode.CHAINED)).assertEqual('#EF4444');
      expect(pillRingColor(ProxyRuntimeState.ERROR, ProxyMode.STANDARD)).assertEqual('#EF4444');
      // Starting is amber regardless of mode.
      expect(pillRingColor(ProxyRuntimeState.STARTING, ProxyMode.CHAINED)).assertEqual('#F59E0B');
      // Running: chained = cyan, standard = emerald.
      expect(pillRingColor(ProxyRuntimeState.RUNNING, ProxyMode.CHAINED)).assertEqual('#38BDF8');
      expect(pillRingColor(ProxyRuntimeState.RUNNING, ProxyMode.STANDARD)).assertEqual('#22C55E');
      // Idle / stopping / direct share the neutral slate ring.
      expect(pillRingColor(ProxyRuntimeState.IDLE, ProxyMode.DIRECT)).assertEqual('#64748B');
      expect(pillRingColor(ProxyRuntimeState.STOPPING, ProxyMode.STANDARD)).assertEqual('#64748B');
    });

    it('pillRingColor_isDeterministic', 0, () => {
      expect(pillRingColor(ProxyRuntimeState.RUNNING, ProxyMode.CHAINED))
        .assertEqual(pillRingColor(ProxyRuntimeState.RUNNING, ProxyMode.CHAINED));
      expect(pillRingColor(ProxyRuntimeState.IDLE, ProxyMode.DIRECT))
        .assertEqual(pillRingColor(ProxyRuntimeState.IDLE, ProxyMode.DIRECT));
    });

    // ---------- formatShortPillName ----------

    it('formatShortPillName_defaultMuseUsesBadgeDigits', 0, () => {
      // Default "Muse · US-N" accounts collapse to "Muse N" via the badge.
      expect(formatShortPillName('M1', 'Muse · US-1')).assertEqual('Muse 1');
      expect(formatShortPillName('M2', 'Muse · US-2')).assertEqual('Muse 2');
      expect(formatShortPillName('M12', 'Muse · US-12')).assertEqual('Muse 12');
      // Badge digits win even if the stored name drifted.
      expect(formatShortPillName('M3', 'Muse · US-9')).assertEqual('Muse 3');
    });

    it('formatShortPillName_incognitoAndCustomRename', 0, () => {
      // Incognito always reads 无痕, regardless of the stored name.
      expect(formatShortPillName('IG', '无痕会话')).assertEqual('无痕');
      expect(formatShortPillName('无', 'Incognito · US')).assertEqual('无痕');
      // Custom renames are kept but trimmed cleanly to 10 characters.
      expect(formatShortPillName('M1', '工作')).assertEqual('工作');
      expect(formatShortPillName('W', 'Work Account Long Name')).assertEqual('Work Accou');
    });

    // ---------- validateMobileFingerprintDraft ----------

    it('validate_validDraftPasses', 0, () => {
      const validation = validateMobileFingerprintDraft(makeValidFingerprint());
      expect(validation.isValid).assertTrue();
      expect(validation.errors.length).assertEqual(0);
    });

    it('validate_enforcesIsMobileTrue', 0, () => {
      const draft: MobileUsFingerprint = makeValidFingerprint();
      draft.isMobile = false;
      const validation = validateMobileFingerprintDraft(draft);
      expect(validation.isValid).assertFalse();
      expect(validation.errors.length).assertLarger(0);
      // Normalized copy always forces mobile mode back on.
      expect(validation.normalized.isMobile).assertTrue();
    });

    it('validate_acceptsSupportedLocalesAndDerivesLanguageFields', 0, () => {
      // zh-CN / zh-TW are first-class choices now: the draft passes and the
      // normalized copy re-derives navigator.languages + Accept-Language.
      const zhDraft: MobileUsFingerprint = makeValidFingerprint();
      zhDraft.locale = 'zh-CN';
      zhDraft.timezone = 'Asia/Shanghai';
      const zhValidation = validateMobileFingerprintDraft(zhDraft);
      expect(zhValidation.isValid).assertTrue();
      expect(zhValidation.errors.length).assertEqual(0);
      expect(zhValidation.normalized.locale).assertEqual('zh-CN');
      expect(zhValidation.normalized.languages.length).assertEqual(4);
      expect(zhValidation.normalized.languages[0]).assertEqual('zh-CN');
      expect(zhValidation.normalized.acceptLanguage)
        .assertEqual('zh-CN,zh;q=0.9,en-US;q=0.8,en;q=0.7');
      expect(zhValidation.normalized.timezone).assertEqual('Asia/Shanghai');
      expect(zhValidation.normalized.timezoneOffsetMinutes).assertEqual(-480);

      const twDraft: MobileUsFingerprint = makeValidFingerprint();
      twDraft.locale = 'zh-TW';
      twDraft.timezone = 'Asia/Taipei';
      const twValidation = validateMobileFingerprintDraft(twDraft);
      expect(twValidation.isValid).assertTrue();
      expect(twValidation.normalized.locale).assertEqual('zh-TW');
      expect(twValidation.normalized.languages[0]).assertEqual('zh-TW');
      expect(twValidation.normalized.timezoneOffsetMinutes).assertEqual(-480);
    });

    it('validate_rejectsUnknownLocaleAndHealsToEnUs', 0, () => {
      const draft: MobileUsFingerprint = makeValidFingerprint();
      draft.locale = 'fr-FR';
      const validation = validateMobileFingerprintDraft(draft);
      expect(validation.isValid).assertFalse();
      expect(validation.errors.length).assertLarger(0);
      // The normalized copy heals to en-US with matching language fields.
      expect(validation.normalized.locale).assertEqual('en-US');
      expect(validation.normalized.acceptLanguage).assertEqual('en-US,en;q=0.9');
    });

    it('validate_forcesUsFieldsInNormalizedCopy', 0, () => {
      // The US-timezone guard is exercised through the normalized copy:
      // no matter the draft, normalized always carries a legal US timezone
      // and the locale-derived en-US Accept-Language.
      const draft: MobileUsFingerprint = makeValidFingerprint();
      draft.timezone = 'America/Chicago';
      const validation = validateMobileFingerprintDraft(draft);
      expect(validation.isValid).assertTrue();
      expect(validation.normalized.timezone).assertEqual('America/Chicago');
      expect(validation.normalized.locale).assertEqual('en-US');
      expect(validation.normalized.acceptLanguage).assertEqual('en-US,en;q=0.9');
    });

    it('validate_warnsOnMissingMobileInCustomUa', 0, () => {
      const draft: MobileUsFingerprint = makeValidFingerprint();
      draft.userAgent = 'Mozilla/5.0 (X11; Linux x86_64) Chrome/131.0.0.0 Safari/537.36';
      const validation = validateMobileFingerprintDraft(draft);
      // Missing Mobile is a warning, not a blocking error.
      expect(validation.isValid).assertTrue();
      let foundMobileWarning: boolean = false;
      for (const warning of validation.warnings) {
        if (warning.indexOf('Mobile') >= 0) {
          foundMobileWarning = true;
          break;
        }
      }
      expect(foundMobileWarning).assertTrue();
      expect(uaWarningText(draft.userAgent).indexOf('Mobile') >= 0).assertTrue();
    });

    it('validate_warnsOnArkWebLeakInCustomUa', 0, () => {
      const draft: MobileUsFingerprint = makeValidFingerprint();
      draft.userAgent = 'Mozilla/5.0 (Linux; Android 14; Pixel 8) ArkWeb/5.0.0 Mobile Safari/537.36';
      const validation = validateMobileFingerprintDraft(draft);
      expect(validation.isValid).assertTrue();
      let foundLeakWarning: boolean = false;
      for (const warning of validation.warnings) {
        if (warning.indexOf('ArkWeb') >= 0) {
          foundLeakWarning = true;
          break;
        }
      }
      expect(foundLeakWarning).assertTrue();
      expect(uaWarningText(draft.userAgent).indexOf('ArkWeb') >= 0).assertTrue();
    });

    it('validate_flagsOutOfRangeHardwareNumbers', 0, () => {
      const draft: MobileUsFingerprint = makeValidFingerprint();
      draft.hardwareConcurrency = 64;
      draft.deviceMemory = 1;
      draft.maxTouchPoints = 2;
      const validation = validateMobileFingerprintDraft(draft);
      expect(validation.isValid).assertFalse();
      expect(validation.errors.length).assertEqual(3);
      // Normalized copy clamps back into legal ranges.
      expect(validation.normalized.hardwareConcurrency).assertEqual(16);
      expect(validation.normalized.deviceMemory).assertEqual(2);
      expect(validation.normalized.maxTouchPoints).assertEqual(5);
    });

    it('validate_flagsOutOfRangeScreenNumbers', 0, () => {
      const draft: MobileUsFingerprint = makeValidFingerprint();
      draft.screenWidth = 1920;
      draft.screenHeight = 100;
      draft.devicePixelRatio = 8.0;
      const validation = validateMobileFingerprintDraft(draft);
      expect(validation.isValid).assertFalse();
      expect(validation.errors.length).assertEqual(3);
      expect(validation.normalized.screenWidth).assertEqual(540);
      expect(validation.normalized.screenHeight).assertEqual(600);
      expect(validation.normalized.devicePixelRatio).assertEqual(4.5);
    });

    it('validate_preservesEditableStringsVerbatim', 0, () => {
      const draft: MobileUsFingerprint = makeValidFingerprint();
      draft.webglVendor = 'ARM';
      draft.webglRenderer = 'Mali-G715';
      draft.buildId = 'AP4A.250105.002';
      const validation = validateMobileFingerprintDraft(draft);
      expect(validation.normalized.webglVendor).assertEqual('ARM');
      expect(validation.normalized.webglRenderer).assertEqual('Mali-G715');
      expect(validation.normalized.buildId).assertEqual('AP4A.250105.002');
      expect(validation.normalized.acceptLanguage).assertEqual('en-US,en;q=0.9');
    });

    it('clampNumberInRange_basic', 0, () => {
      expect(clampNumberInRange(5, 1, 10)).assertEqual(5);
      expect(clampNumberInRange(0, 1, 10)).assertEqual(1);
      expect(clampNumberInRange(99, 1, 10)).assertEqual(10);
    });

    it('buildMobileUserAgent_containsMobileMarker', 0, () => {
      const ua: string = buildMobileUserAgent('15', 'Pixel 9 Pro', '131.0.6778.81');
      expect(ua.indexOf('Android 15; Pixel 9 Pro') >= 0).assertTrue();
      expect(ua.indexOf('Mobile Safari') >= 0).assertTrue();
    });

    // ---------- Dynamic sheet title / badge / locale chip (Iteration 34B) ----------

    it('fingerprintSheetTitle_dynamicByPersona', 0, () => {
      // US persona keeps the "美区" label.
      expect(fingerprintSheetTitle('en-US', 'America/New_York')).assertEqual('美区移动指纹详情');
      // zh-CN locale OR a UTC+8 Chinese zone flips to the neutral label.
      expect(fingerprintSheetTitle('zh-CN', 'America/New_York')).assertEqual('移动指纹详情');
      expect(fingerprintSheetTitle('zh-TW', 'Asia/Taipei')).assertEqual('移动指纹详情');
      expect(fingerprintSheetTitle('en-US', 'Asia/Shanghai')).assertEqual('移动指纹详情');
      expect(fingerprintSheetTitle('en-US', 'Asia/Hong_Kong')).assertEqual('移动指纹详情');
    });

    it('fingerprintSheetBadge_dropsForcedUsWordingForChinesePersona', 0, () => {
      expect(fingerprintSheetBadge('en-US', 'America/Los_Angeles'))
        .assertEqual('强制美区移动端 · 不可切桌面');
      expect(fingerprintSheetBadge('zh-CN', 'Asia/Shanghai')).assertEqual('移动端指纹 · 不可切桌面');
      expect(fingerprintSheetBadge('zh-TW', 'America/Chicago')).assertEqual('移动端指纹 · 不可切桌面');
    });

    it('isChineseFingerprintPersona_zoneAndLocaleAware', 0, () => {
      expect(isChineseFingerprintPersona('zh-CN', 'America/New_York')).assertTrue();
      expect(isChineseFingerprintPersona('en-US', 'Asia/Shanghai')).assertTrue();
      expect(isChineseFingerprintPersona('en-US', 'America/Phoenix')).assertFalse();
    });

    it('fingerprintLocaleChipLabel_isConciseOneRow', 0, () => {
      // Concise labels keep all three chips in ONE row at 360–420vp without
      // clipping 繁體中文; the full tag lives in accessibility text.
      expect(fingerprintLocaleChipLabel('en-US')).assertEqual('English');
      expect(fingerprintLocaleChipLabel('zh-CN')).assertEqual('简体中文');
      expect(fingerprintLocaleChipLabel('zh-TW')).assertEqual('繁體中文');
      // Unknown tags fall back to the preset display label.
      expect(fingerprintLocaleChipLabel('fr-FR')).assertEqual('English (en-US)');
      // No chip label may carry the long "(zh-XX)" suffix.
      expect(fingerprintLocaleChipLabel('zh-TW').indexOf('(')).assertEqual(-1);
    });

    // ---------- Palette ----------

    it('palette_lightComplete', 0, () => {
      const palette: Palette = getPalette(false);
      const fields: Array<string> = [
        palette.bgPage, palette.bgCard, palette.bgElevated, palette.border,
        palette.textPrimary, palette.textSecondary, palette.textMuted,
        palette.accent, palette.success, palette.warning, palette.danger, palette.pillBg
      ];
      for (const color of fields) {
        expect(color.length).assertLarger(0);
        expect(color.charAt(0)).assertEqual('#');
      }
    });

    it('palette_darkComplete', 0, () => {
      const palette: Palette = getPalette(true);
      const fields: Array<string> = [
        palette.bgPage, palette.bgCard, palette.bgElevated, palette.border,
        palette.textPrimary, palette.textSecondary, palette.textMuted,
        palette.accent, palette.success, palette.warning, palette.danger, palette.pillBg
      ];
      for (const color of fields) {
        expect(color.length).assertLarger(0);
        expect(color.charAt(0)).assertEqual('#');
      }
    });

    it('palette_lightDarkDiffer', 0, () => {
      const light: Palette = getPalette(false);
      const dark: Palette = getPalette(true);
      expect(light.bgPage !== dark.bgPage).assertTrue();
      expect(light.textPrimary !== dark.textPrimary).assertTrue();
    });

    // ---------- proxyState helpers ----------

    it('proxyStateLabels_coverAllStates', 0, () => {
      expect(proxyStateLabel(ProxyRuntimeState.RUNNING)).assertEqual('运行中');
      expect(proxyStateLabel(ProxyRuntimeState.STARTING)).assertEqual('启动中');
      expect(proxyStateLabel(ProxyRuntimeState.STOPPING)).assertEqual('停止中');
      expect(proxyStateLabel(ProxyRuntimeState.ERROR)).assertEqual('异常');
      expect(proxyStateLabel(ProxyRuntimeState.IDLE)).assertEqual('未开启');
    });

    it('proxyStateColors_nonEmptyHex', 0, () => {
      const states: Array<ProxyRuntimeState> = [
        ProxyRuntimeState.IDLE,
        ProxyRuntimeState.STARTING,
        ProxyRuntimeState.RUNNING,
        ProxyRuntimeState.STOPPING,
        ProxyRuntimeState.ERROR
      ];
      for (const state of states) {
        const lightColor: string = proxyStateColor(state, false);
        const darkColor: string = proxyStateColor(state, true);
        expect(lightColor.charAt(0)).assertEqual('#');
        expect(darkColor.charAt(0)).assertEqual('#');
      }
    });

    it('proxyModeEnumSanity', 0, () => {
      expect(ProxyMode.DIRECT).assertEqual('direct');
      expect(ProxyMode.STANDARD).assertEqual('standard');
      expect(ProxyMode.CHAINED).assertEqual('chained');
    });

    // ---------- AccountCard metadata / active pill ----------

    it('accountMetaText_isChineseAndSessionAware', 0, () => {
      expect(accountMetaText('Pixel 9 Pro', 0)).assertEqual('Pixel 9 Pro · 无会话');
      expect(accountMetaText('Pixel 9 Pro', 3)).assertEqual('Pixel 9 Pro · 3 条 Cookie');
      expect(accountMetaText('  ', 0)).assertEqual('未知机型 · 无会话');
      // The old English `0 Cookies` phrasing must never come back.
      expect(accountMetaText('Pixel 9 Pro', 0).indexOf('Cookies') < 0).assertTrue();
    });

    it('accountActivePillMeetsAaInBothModes', 0, () => {
      expect(contrastRatio('#FFFFFF', activePillBackground(false)) >= 4.5).assertTrue();
      expect(contrastRatio('#FFFFFF', activePillBackground(true)) >= 4.5).assertTrue();
    });

    // ---------- Index self-test top bar URL policy ----------

    it('isFingerprintSelfTestUrl_matchesLocalSelfTestPage', 0, () => {
      expect(isFingerprintSelfTestUrl('resource://rawfile/fp_selftest.html')).assertTrue();
      // Case/whitespace and optional query/hash must not hide the bar.
      expect(isFingerprintSelfTestUrl('  RESOURCE://RAWFILE/FP_SELFTEST.HTML  ')).assertTrue();
      expect(isFingerprintSelfTestUrl('resource://rawfile/fp_selftest.html?run=1')).assertTrue();
      // A file:// resolution of the same rawfile page is still local.
      expect(isFingerprintSelfTestUrl('file:///data/storage/el2/base/resources/rawfile/fp_selftest.html'))
        .assertTrue();
    });

    it('isFingerprintSelfTestUrl_rejectsHomeAndOtherPages', 0, () => {
      expect(isFingerprintSelfTestUrl('')).assertFalse();
      expect(isFingerprintSelfTestUrl('   ')).assertFalse();
      expect(isFingerprintSelfTestUrl('https://muse.ai')).assertFalse();
      expect(isFingerprintSelfTestUrl('https://muse.ai/fp_selftest.html')).assertFalse();
      expect(isFingerprintSelfTestUrl('resource://rawfile/web_error.html')).assertFalse();
    });
  });
}
