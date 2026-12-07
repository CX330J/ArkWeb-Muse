/**
 * FingerprintDetailSheet.ets — directly editable Mobile US fingerprint UI
 * (Phase 2C CRITICAL piece).
 *
 * The sheet ALWAYS stays in Mobile US Browser mode (isMobile === true,
 * en-US locale, US timezone) while letting the user edit every fingerprint
 * parameter directly: device model, Android/Chrome versions, custom UA,
 * screen + hardware specs, GPU/WebGL strings, noise seed and protection
 * switches. Quick device presets populate the form but never lock it.
 */
import {
  MobileDevicePreset,
  MobileUsFingerprint,
  MuseAccountProfile,
  SecChBrandVersion,
  UsTimezoneId
} from '../../contracts/ProfileContracts';
import {
  Palette,
  SPACE_XS,
  SPACE_SM,
  SPACE_MD,
  SPACE_LG,
  RADIUS_SM,
  RADIUS_MD,
  RADIUS_LG,
  RADIUS_PILL,
  FONT_CAPTION,
  FONT_BODY_SM,
  FONT_BODY,
  WEIGHT_MEDIUM,
  WEIGHT_SEMI,
  WEIGHT_BOLD,
  TOUCH_TARGET,
  getPalette
} from '../theme/DesignTokens';

/** Result of validating a Mobile US fingerprint draft. */
export interface MobileDraftValidation {
  /** True when no blocking errors remain (warnings do not block). */
  isValid: boolean;
  /** Blocking problems that must be fixed before save. */
  errors: Array<string>;
  /** Non-blocking hints (e.g. suspicious custom User-Agent). */
  warnings: Array<string>;
  /** Draft copy with numbers clamped into legal ranges and US fields forced. */
  normalized: MobileUsFingerprint;
}

/** Clamp a numeric value into [minValue, maxValue]. */
export function clampNumberInRange(value: number, minValue: number, maxValue: number): number {
  let safeValue: number = value;
  if (!isFinite(safeValue)) {
    return minValue;
  }
  if (safeValue < minValue) {
    return minValue;
  }
  if (safeValue > maxValue) {
    return maxValue;
  }
  return safeValue;
}

const SCREEN_WIDTH_MIN: number = 320;
const SCREEN_WIDTH_MAX: number = 540;
const SCREEN_HEIGHT_MIN: number = 600;
const SCREEN_HEIGHT_MAX: number = 1200;
const DPR_MIN: number = 1.5;
const DPR_MAX: number = 4.5;
const CORES_MIN: number = 2;
const CORES_MAX: number = 16;
const MEMORY_MIN: number = 2;
const MEMORY_MAX: number = 16;
const TOUCH_MIN: number = 5;
const TOUCH_MAX: number = 10;

/** The closed set of US timezones offered by the chip selector. */
const US_TIMEZONE_OPTIONS: Array<UsTimezoneId> = [
  'America/New_York',
  'America/Los_Angeles',
  'America/Chicago',
  'America/Denver',
  'America/Phoenix',
  'America/Anchorage',
  'Pacific/Honolulu'
];

/**
 * Validates a mobile US fingerprint draft. Pure function: never mutates the
 * input. Enforces mobile-US invariants (isMobile true, en-US locale, US
 * timezone), range-checks screen/hardware numbers, and warns when a custom
 * User-Agent drops the Mobile marker or leaks ArkWeb/OpenHarmony markers.
 * `normalized` always carries clamped numbers and forced US fields.
 */
export function validateMobileFingerprintDraft(draft: MobileUsFingerprint): MobileDraftValidation {
  const errors: Array<string> = [];
  const warnings: Array<string> = [];

  // --- Hard mobile-US invariants ---
  if (draft.isMobile !== true) {
    errors.push('指纹必须保持移动端模式（isMobile = true）');
  }
  if (draft.locale !== 'en-US') {
    errors.push('locale 必须为 en-US（美区浏览器模式）');
  }
  let timezoneIsUs: boolean = false;
  for (const tz of US_TIMEZONE_OPTIONS) {
    if (draft.timezone === tz) {
      timezoneIsUs = true;
      break;
    }
  }
  if (!timezoneIsUs) {
    errors.push('时区必须为美区时区');
  }

  // --- Screen / hardware ranges ---
  if (draft.screenWidth < SCREEN_WIDTH_MIN || draft.screenWidth > SCREEN_WIDTH_MAX) {
    errors.push('屏幕宽度需在 ' + SCREEN_WIDTH_MIN.toString() + '-' + SCREEN_WIDTH_MAX.toString() + ' 之间');
  }
  if (draft.screenHeight < SCREEN_HEIGHT_MIN || draft.screenHeight > SCREEN_HEIGHT_MAX) {
    errors.push('屏幕高度需在 ' + SCREEN_HEIGHT_MIN.toString() + '-' + SCREEN_HEIGHT_MAX.toString() + ' 之间');
  }
  if (draft.devicePixelRatio < DPR_MIN || draft.devicePixelRatio > DPR_MAX) {
    errors.push('设备像素比需在 ' + DPR_MIN.toString() + '-' + DPR_MAX.toString() + ' 之间');
  }
  if (draft.hardwareConcurrency < CORES_MIN || draft.hardwareConcurrency > CORES_MAX) {
    errors.push('CPU 核心数需在 ' + CORES_MIN.toString() + '-' + CORES_MAX.toString() + ' 之间');
  }
  if (draft.deviceMemory < MEMORY_MIN || draft.deviceMemory > MEMORY_MAX) {
    errors.push('设备内存需在 ' + MEMORY_MIN.toString() + '-' + MEMORY_MAX.toString() + ' 之间');
  }
  if (draft.maxTouchPoints < TOUCH_MIN || draft.maxTouchPoints > TOUCH_MAX) {
    errors.push('最大触点数需在 ' + TOUCH_MIN.toString() + '-' + TOUCH_MAX.toString() + ' 之间');
  }
  if (draft.chromeMajor < 90 || draft.chromeMajor > 200) {
    errors.push('Chrome 主版本号异常');
  }
  if (draft.seed < 0 || !isFinite(draft.seed)) {
    errors.push('噪声种子需为非负整数');
  }
  if (draft.deviceModel.trim() === '') {
    errors.push('机型名称不能为空');
  }

  // --- User-Agent sanity warnings (non-blocking) ---
  if (draft.userAgent.indexOf('Mobile') < 0) {
    warnings.push('自定义 UA 缺少 Mobile 标识，可能被网站判定为桌面浏览器');
  }
  if (draft.userAgent.indexOf('ArkWeb') >= 0 || draft.userAgent.indexOf('OpenHarmony') >= 0) {
    warnings.push('UA 包含 ArkWeb/OpenHarmony 特征，可能暴露鸿蒙运行环境');
  }
  if (draft.userAgent.trim() === '') {
    warnings.push('UA 为空，将回退为按机型自动同步');
  }

  // --- Normalized copy: clamped numbers + forced US fields ---
  const brandsCopy: Array<SecChBrandVersion> = [];
  for (const brand of draft.brands) {
    const brandCopy: SecChBrandVersion = {
      brand: brand.brand,
      majorVersion: brand.majorVersion,
      fullVersion: brand.fullVersion
    };
    brandsCopy.push(brandCopy);
  }
  const normalized: MobileUsFingerprint = {
    presetId: draft.presetId,
    deviceLabel: draft.deviceLabel.trim() === '' ? draft.deviceModel.trim() + ' (US)' : draft.deviceLabel,
    deviceModel: draft.deviceModel,
    androidVersion: draft.androidVersion,
    buildId: draft.buildId,
    chromeMajor: Math.round(clampNumberInRange(draft.chromeMajor, 90, 200)),
    chromeFullVersion: draft.chromeFullVersion,
    isMobile: true,
    userAgent: draft.userAgent,
    brands: brandsCopy,
    platform: draft.platform,
    platformVersion: draft.platformVersion,
    screenWidth: Math.round(clampNumberInRange(draft.screenWidth, SCREEN_WIDTH_MIN, SCREEN_WIDTH_MAX)),
    screenHeight: Math.round(clampNumberInRange(draft.screenHeight, SCREEN_HEIGHT_MIN, SCREEN_HEIGHT_MAX)),
    devicePixelRatio: clampNumberInRange(draft.devicePixelRatio, DPR_MIN, DPR_MAX),
    hardwareConcurrency: Math.round(clampNumberInRange(draft.hardwareConcurrency, CORES_MIN, CORES_MAX)),
    deviceMemory: Math.round(clampNumberInRange(draft.deviceMemory, MEMORY_MIN, MEMORY_MAX)),
    maxTouchPoints: Math.round(clampNumberInRange(draft.maxTouchPoints, TOUCH_MIN, TOUCH_MAX)),
    webglVendor: draft.webglVendor,
    webglRenderer: draft.webglRenderer,
    timezone: draft.timezone,
    timezoneOffsetMinutes: draft.timezoneOffsetMinutes,
    locale: 'en-US',
    languages: ['en-US', 'en'],
    acceptLanguage: 'en-US,en;q=0.9',
    seed: Math.round(clampNumberInRange(draft.seed, 0, 2147483647)),
    fingerprintHash: draft.fingerprintHash,
    canvasNoiseEnabled: draft.canvasNoiseEnabled,
    webglNoiseEnabled: draft.webglNoiseEnabled,
    audioNoiseEnabled: draft.audioNoiseEnabled,
    clientRectsNoiseEnabled: draft.clientRectsNoiseEnabled,
    webrtcProtectionEnabled: draft.webrtcProtectionEnabled,
    hideWebViewArtifacts: draft.hideWebViewArtifacts
  };

  const validation: MobileDraftValidation = {
    isValid: errors.length === 0,
    errors: errors,
    warnings: warnings,
    normalized: normalized
  };
  return validation;
}

/** Builds the mobile Chrome UA string for the given device fields. */
export function buildMobileUserAgent(androidVersion: string, deviceModel: string,
  chromeFullVersion: string): string {
  return 'Mozilla/5.0 (Linux; Android ' + androidVersion + '; ' + deviceModel + ') ' +
    'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/' + chromeFullVersion + ' Mobile Safari/537.36';
}

/** Live UA sanity warning text ('' when clean). */
export function uaWarningText(userAgent: string): string {
  if (userAgent.indexOf('ArkWeb') >= 0 || userAgent.indexOf('OpenHarmony') >= 0) {
    return 'UA 包含 ArkWeb/OpenHarmony 特征，可能暴露鸿蒙运行环境';
  }
  if (userAgent.indexOf('Mobile') < 0) {
    return 'UA 缺少 Mobile 标识，可能被判定为桌面浏览器';
  }
  return '';
}

@Component
export struct FingerprintDetailSheet {
  /** The profile whose fingerprint is being edited. */
  @Prop profile: MuseAccountProfile = placeholderSheetProfile();
  /** Built-in US mobile device presets for the quick switcher. */
  @Prop presets: Array<MobileDevicePreset> = [];
  /** Current color mode. */
  @Prop isDark: boolean = false;

  /** Called with the validated + normalized fingerprint on save. */
  onSave: (updated: MobileUsFingerprint) => void = (updated: MobileUsFingerprint): void => {
  };
  /** Called for a fully random new US fingerprint. */
  onRandomize: () => void = (): void => {
  };
  /** Called to open the fingerprint self-test page. */
  onOpenSelfTest: () => void = (): void => {
  };
  /** Called to close without saving. */
  onCancel: () => void = (): void => {
  };

  // --- Draft fields (initialized from the profile in aboutToAppear) ---
  @State private draftPresetId: string = '';
  @State private draftDeviceLabel: string = '';
  @State private draftDeviceModel: string = '';
  @State private draftAndroidVersion: string = '';
  @State private draftBuildId: string = '';
  @State private draftChromeMajor: number = 131;
  @State private draftChromeFullVersion: string = '';
  @State private draftUserAgent: string = '';
  @State private draftPlatformVersion: string = '';
  @State private draftScreenWidthText: string = '';
  @State private draftScreenHeightText: string = '';
  @State private draftDprText: string = '';
  @State private draftHardwareConcurrency: number = 8;
  @State private draftDeviceMemory: number = 8;
  @State private draftMaxTouchPoints: number = 5;
  @State private draftWebglVendor: string = '';
  @State private draftWebglRenderer: string = '';
  @State private draftTimezone: UsTimezoneId = 'America/New_York';
  @State private draftSeedText: string = '';
  @State private draftCanvasNoise: boolean = true;
  @State private draftWebglNoise: boolean = true;
  @State private draftAudioNoise: boolean = true;
  @State private draftClientRectsNoise: boolean = true;
  @State private draftWebrtcProtection: boolean = true;
  @State private draftHideWebView: boolean = true;
  @State private autoSyncUa: boolean = true;

  @State private saveErrors: Array<string> = [];

  private palette(): Palette {
    return getPalette(this.isDark);
  }

  aboutToAppear(): void {
    const fp: MobileUsFingerprint = this.profile.fingerprint;
    this.draftPresetId = fp.presetId;
    this.draftDeviceLabel = fp.deviceLabel;
    this.draftDeviceModel = fp.deviceModel;
    this.draftAndroidVersion = fp.androidVersion;
    this.draftBuildId = fp.buildId;
    this.draftChromeMajor = fp.chromeMajor;
    this.draftChromeFullVersion = fp.chromeFullVersion;
    this.draftUserAgent = fp.userAgent;
    this.draftPlatformVersion = fp.platformVersion;
    this.draftScreenWidthText = fp.screenWidth.toString();
    this.draftScreenHeightText = fp.screenHeight.toString();
    this.draftDprText = fp.devicePixelRatio.toString();
    this.draftHardwareConcurrency = fp.hardwareConcurrency;
    this.draftDeviceMemory = fp.deviceMemory;
    this.draftMaxTouchPoints = fp.maxTouchPoints;
    this.draftWebglVendor = fp.webglVendor;
    this.draftWebglRenderer = fp.webglRenderer;
    this.draftTimezone = fp.timezone;
    this.draftSeedText = fp.seed.toString();
    this.draftCanvasNoise = fp.canvasNoiseEnabled;
    this.draftWebglNoise = fp.webglNoiseEnabled;
    this.draftAudioNoise = fp.audioNoiseEnabled;
    this.draftClientRectsNoise = fp.clientRectsNoiseEnabled;
    this.draftWebrtcProtection = fp.webrtcProtectionEnabled;
    this.draftHideWebView = fp.hideWebViewArtifacts;
    this.autoSyncUa = true;
    this.saveErrors = [];
  }

  private currentUaWarning(): string {
    return uaWarningText(this.draftUserAgent);
  }

  private applyPreset(preset: MobileDevicePreset): void {
    this.draftPresetId = preset.id;
    this.draftDeviceLabel = preset.displayName + ' (US)';
    this.draftDeviceModel = preset.deviceModel;
    this.draftAndroidVersion = preset.androidVersion;
    this.draftBuildId = preset.buildId;
    this.draftChromeMajor = preset.chromeMajor;
    this.draftChromeFullVersion = preset.chromeFullVersion;
    this.draftPlatformVersion = preset.androidVersion + '.0.0';
    this.draftScreenWidthText = preset.screenWidth.toString();
    this.draftScreenHeightText = preset.screenHeight.toString();
    this.draftDprText = preset.devicePixelRatio.toString();
    this.draftHardwareConcurrency = preset.hardwareConcurrency;
    this.draftDeviceMemory = preset.deviceMemory;
    this.draftMaxTouchPoints = preset.maxTouchPoints;
    this.draftWebglVendor = preset.webglVendor;
    this.draftWebglRenderer = preset.webglRenderer;
    if (this.autoSyncUa) {
      this.draftUserAgent = buildMobileUserAgent(preset.androidVersion, preset.deviceModel,
        preset.chromeFullVersion);
    }
  }

  private syncUaFromDeviceFields(): void {
    if (this.autoSyncUa) {
      this.draftUserAgent = buildMobileUserAgent(this.draftAndroidVersion, this.draftDeviceModel,
        this.draftChromeFullVersion);
    }
  }

  private parsePositiveInt(text: string, fallback: number): number {
    const parsed: number = Math.round(Number(text));
    if (!isFinite(parsed) || parsed < 0) {
      return fallback;
    }
    return parsed;
  }

  private parsePositiveFloat(text: string, fallback: number): number {
    const parsed: number = Number(text);
    if (!isFinite(parsed) || parsed < 0) {
      return fallback;
    }
    return parsed;
  }

  private buildDraft(): MobileUsFingerprint {
    const brands: Array<SecChBrandVersion> = [];
    const chromeBrand: SecChBrandVersion = {
      brand: 'Google Chrome',
      majorVersion: this.draftChromeMajor.toString(),
      fullVersion: this.draftChromeFullVersion
    };
    brands.push(chromeBrand);
    const chromiumBrand: SecChBrandVersion = {
      brand: 'Chromium',
      majorVersion: this.draftChromeMajor.toString(),
      fullVersion: this.draftChromeFullVersion
    };
    brands.push(chromiumBrand);

    const draft: MobileUsFingerprint = {
      presetId: this.draftPresetId,
      deviceLabel: this.draftDeviceLabel,
      deviceModel: this.draftDeviceModel,
      androidVersion: this.draftAndroidVersion,
      buildId: this.draftBuildId,
      chromeMajor: this.draftChromeMajor,
      chromeFullVersion: this.draftChromeFullVersion,
      isMobile: true,
      userAgent: this.autoSyncUa
        ? buildMobileUserAgent(this.draftAndroidVersion, this.draftDeviceModel, this.draftChromeFullVersion)
        : this.draftUserAgent,
      brands: brands,
      platform: 'Android',
      platformVersion: this.draftPlatformVersion,
      screenWidth: this.parsePositiveInt(this.draftScreenWidthText, SCREEN_WIDTH_MIN),
      screenHeight: this.parsePositiveInt(this.draftScreenHeightText, SCREEN_HEIGHT_MIN),
      devicePixelRatio: this.parsePositiveFloat(this.draftDprText, DPR_MIN),
      hardwareConcurrency: this.draftHardwareConcurrency,
      deviceMemory: this.draftDeviceMemory,
      maxTouchPoints: this.draftMaxTouchPoints,
      webglVendor: this.draftWebglVendor,
      webglRenderer: this.draftWebglRenderer,
      timezone: this.draftTimezone,
      timezoneOffsetMinutes: this.profile.fingerprint.timezoneOffsetMinutes,
      locale: 'en-US',
      languages: ['en-US', 'en'],
      acceptLanguage: 'en-US,en;q=0.9',
      seed: this.parsePositiveInt(this.draftSeedText, 1),
      fingerprintHash: this.profile.fingerprint.fingerprintHash,
      canvasNoiseEnabled: this.draftCanvasNoise,
      webglNoiseEnabled: this.draftWebglNoise,
      audioNoiseEnabled: this.draftAudioNoise,
      clientRectsNoiseEnabled: this.draftClientRectsNoise,
      webrtcProtectionEnabled: this.draftWebrtcProtection,
      hideWebViewArtifacts: this.draftHideWebView
    };
    return draft;
  }

  private trySave(): void {
    const draft: MobileUsFingerprint = this.buildDraft();
    const validation: MobileDraftValidation = validateMobileFingerprintDraft(draft);
    this.saveErrors = validation.errors;
    if (!validation.isValid) {
      return;
    }
    this.onSave(validation.normalized);
  }

  private randomizeSeed(): void {
    const nextSeed: number = Math.floor(Math.random() * 2147483000) + 1;
    this.draftSeedText = nextSeed.toString();
  }

  // ---------- Builders ----------

  @Builder
  private sectionTitle(titleText: string) {
    Text(titleText)
      .fontSize(FONT_BODY_SM)
      .fontWeight(WEIGHT_SEMI)
      .fontColor(this.palette().textPrimary)
      .margin({ top: SPACE_LG, bottom: SPACE_SM })
  }

  @Builder
  private chip(labelText: string, isSelected: boolean, onTap: () => void) {
    Text(labelText)
      .fontSize(FONT_CAPTION)
      .fontWeight(isSelected ? WEIGHT_SEMI : WEIGHT_MEDIUM)
      .fontColor(isSelected ? '#FFFFFF' : this.palette().textSecondary)
      .padding({ left: SPACE_MD, right: SPACE_MD, top: 6, bottom: 6 })
      .borderRadius(RADIUS_PILL)
      .backgroundColor(isSelected ? this.palette().accent : this.palette().bgElevated)
      .border({
        width: 0.5,
        color: isSelected ? this.palette().accent : this.palette().border
      })
      .onClick(() => {
        onTap();
      })
  }

  @Builder
  private timezoneChips() {
    Row() {
      ForEach(US_TIMEZONE_OPTIONS, (tz: UsTimezoneId) => {
        Row() {
          this.chip(tz.replace('America/', '').replace('Pacific/', ''), this.draftTimezone === tz,
            (): void => {
              this.draftTimezone = tz;
            })
        }
        .margin({ right: SPACE_XS, bottom: SPACE_XS })
      }, (tz: UsTimezoneId) => {
        return tz;
      })
    }
    .width('100%')
  }

  @Builder
  private presetChips() {
    Scroll() {
      Row() {
        ForEach(this.presets, (preset: MobileDevicePreset) => {
          Row() {
            this.chip(preset.displayName, this.draftPresetId === preset.id, (): void => {
              this.applyPreset(preset);
            })
          }
        }, (preset: MobileDevicePreset) => {
          return preset.id;
        })
      }
    }
    .scrollable(ScrollDirection.Horizontal)
    .scrollBar(BarState.Off)
    .width('100%')
  }

  @Builder
  private valueChipRow(labelText: string, options: Array<number>, selectedValue: number,
    onPick: (value: number) => void) {
    Row() {
      Text(labelText)
        .fontSize(FONT_CAPTION)
        .fontColor(this.palette().textSecondary)
        .width(120)
      ForEach(options, (option: number) => {
        Row() {
          this.chip(option.toString(), selectedValue === option, (): void => {
            onPick(option);
          })
        }
        .margin({ left: SPACE_XS })
      }, (option: number) => {
        return option.toString();
      })
    }
    .width('100%')
    .margin({ top: SPACE_SM })
  }

  @Builder
  private textFieldRow(labelText: string, placeholderText: string, valueText: string,
    isNumeric: boolean, isDecimal: boolean, onChanged: (value: string) => void) {
    Column() {
      Text(labelText)
        .fontSize(FONT_CAPTION)
        .fontColor(this.palette().textSecondary)
      TextInput({ text: valueText, placeholder: placeholderText })
        .fontSize(FONT_BODY_SM)
        .fontColor(this.palette().textPrimary)
        .placeholderColor(this.palette().textMuted)
        .backgroundColor(this.palette().bgElevated)
        .borderRadius(RADIUS_SM)
        .height(40)
        .margin({ top: SPACE_XS })
        .type(isNumeric ? (isDecimal ? InputType.NUMBER_DECIMAL : InputType.Number) : InputType.Normal)
        .onChange((value: string) => {
          onChanged(value);
        })
        .accessibilityText(labelText)
    }
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  private toggleRow(labelText: string, isOn: boolean, onToggle: (value: boolean) => void) {
    Row() {
      Text(labelText)
        .fontSize(FONT_BODY_SM)
        .fontColor(this.palette().textPrimary)
        .layoutWeight(1)

      Toggle({ type: ToggleType.Switch, isOn: isOn })
        .selectedColor(this.palette().accent)
        .onChange((value: boolean) => {
          onToggle(value);
        })
        .accessibilityText(labelText)
    }
    .width('100%')
    .height(44)
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  private warningBanner(warningText: string) {
    Row() {
      Text('⚠️')
        .fontSize(FONT_CAPTION)
      Text(warningText)
        .fontSize(FONT_CAPTION)
        .fontColor(this.palette().warning)
        .layoutWeight(1)
        .margin({ left: SPACE_SM })
    }
    .width('100%')
    .padding(SPACE_SM)
    .borderRadius(RADIUS_SM)
    .backgroundColor(this.palette().bgElevated)
    .margin({ top: SPACE_SM })
  }

  @Builder
  private errorList() {
    Column() {
      ForEach(this.saveErrors, (errorText: string) => {
        Row() {
          Text('✕')
            .fontSize(FONT_CAPTION)
            .fontWeight(WEIGHT_BOLD)
            .fontColor(this.palette().danger)
          Text(errorText)
            .fontSize(FONT_CAPTION)
            .fontColor(this.palette().danger)
            .layoutWeight(1)
            .margin({ left: SPACE_SM })
        }
        .margin({ top: SPACE_XS })
      }, (errorText: string) => {
        return errorText;
      })
    }
    .width('100%')
    .padding(SPACE_SM)
    .borderRadius(RADIUS_SM)
    .backgroundColor(this.palette().bgElevated)
  }

  build() {
    Column() {
      Scroll() {
        Column() {
          // --- Top info badges ---
          Column() {
            Text('强制移动端美区浏览器模式（手机端绝不误切桌面网页）')
              .fontSize(FONT_CAPTION)
              .fontWeight(WEIGHT_SEMI)
              .fontColor('#FFFFFF')
              .padding({ left: SPACE_MD, right: SPACE_MD, top: SPACE_XS, bottom: SPACE_XS })
              .borderRadius(RADIUS_PILL)
              .backgroundColor(this.palette().accent)
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          Column() {
            Text('FP #' + this.profile.fingerprint.fingerprintHash.slice(0, 8) + ' · ' +
              this.profile.fingerprint.deviceLabel)
              .fontSize(FONT_CAPTION)
              .fontColor(this.palette().textSecondary)
              .padding({ left: SPACE_MD, right: SPACE_MD, top: SPACE_XS, bottom: SPACE_XS })
              .borderRadius(RADIUS_PILL)
              .backgroundColor(this.palette().bgElevated)
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
          .margin({ top: SPACE_SM })

          // --- 0. Quick mobile preset switcher ---
          this.sectionTitle('快速机型预设（点按填充表单，仍可继续手动修改）')
          this.presetChips()

          // --- 1. US region & timezone ---
          this.sectionTitle('美区地域与时区')
          this.timezoneChips()
          Row() {
            Text('语言：en-US（锁定）')
              .fontSize(FONT_CAPTION)
              .fontColor(this.palette().textMuted)
            Text('Accept-Language: en-US,en;q=0.9')
              .fontSize(FONT_CAPTION)
              .fontColor(this.palette().textMuted)
              .margin({ left: SPACE_MD })
          }
          .margin({ top: SPACE_SM })

          // --- 2. Device model & browser version ---
          this.sectionTitle('移动机型与浏览器版本')
          this.textFieldRow('机型名称 deviceModel', '例如 Pixel 9 Pro', this.draftDeviceModel, false, false,
            (value: string): void => {
              this.draftDeviceModel = value;
              this.syncUaFromDeviceFields();
            })
          this.textFieldRow('Android 版本', '例如 15', this.draftAndroidVersion, false, false,
            (value: string): void => {
              this.draftAndroidVersion = value;
              this.draftPlatformVersion = value + '.0.0';
              this.syncUaFromDeviceFields();
            })
          this.textFieldRow('Build ID', '例如 AP4A.250105.002', this.draftBuildId, false, false,
            (value: string): void => {
              this.draftBuildId = value;
            })
          this.textFieldRow('Chrome 完整版本', '例如 131.0.6778.81', this.draftChromeFullVersion, false, false,
            (value: string): void => {
              this.draftChromeFullVersion = value;
              const majorParsed: number = Math.round(Number(value.split('.')[0]));
              if (isFinite(majorParsed) && majorParsed > 0) {
                this.draftChromeMajor = majorParsed;
              }
              this.syncUaFromDeviceFields();
            })

          Row() {
            Text('自动按机型同步 UA')
              .fontSize(FONT_BODY_SM)
              .fontColor(this.palette().textPrimary)
              .layoutWeight(1)
            Toggle({ type: ToggleType.Switch, isOn: this.autoSyncUa })
              .selectedColor(this.palette().accent)
              .onChange((value: boolean): void => {
                this.autoSyncUa = value;
                this.syncUaFromDeviceFields();
              })
              .accessibilityText('自动按机型同步 UA')
          }
          .width('100%')
          .height(44)
          .margin({ top: SPACE_SM })
          .alignItems(VerticalAlign.Center)

          if (!this.autoSyncUa) {
            Column() {
              Text('自定义 User-Agent')
                .fontSize(FONT_CAPTION)
                .fontColor(this.palette().textSecondary)
              TextArea({ text: this.draftUserAgent, placeholder: '输入完整移动端 User-Agent' })
                .fontSize(FONT_CAPTION)
                .fontColor(this.palette().textPrimary)
                .placeholderColor(this.palette().textMuted)
                .backgroundColor(this.palette().bgElevated)
                .borderRadius(RADIUS_SM)
                .height(88)
                .margin({ top: SPACE_XS })
                .onChange((value: string): void => {
                  this.draftUserAgent = value;
                })
                .accessibilityText('自定义 User-Agent 输入框')
              if (this.currentUaWarning() !== '') {
                this.warningBanner(this.currentUaWarning())
              }
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
            .margin({ top: SPACE_SM })
          }

          // --- 3. Screen & hardware specs ---
          this.sectionTitle('屏幕与硬件规格')
          this.textFieldRow('屏幕宽度 px（320-540）', '例如 412', this.draftScreenWidthText, true, false,
            (value: string): void => {
              this.draftScreenWidthText = value;
            })
          this.textFieldRow('屏幕高度 px（600-1200）', '例如 915', this.draftScreenHeightText, true, false,
            (value: string): void => {
              this.draftScreenHeightText = value;
            })
          this.textFieldRow('设备像素比（1.5-4.5）', '例如 2.625', this.draftDprText, true, true,
            (value: string): void => {
              this.draftDprText = value;
            })
          this.valueChipRow('CPU 核心数', [4, 6, 8], this.draftHardwareConcurrency,
            (value: number): void => {
              this.draftHardwareConcurrency = value;
            })
          this.valueChipRow('设备内存 GB', [4, 6, 8], this.draftDeviceMemory,
            (value: number): void => {
              this.draftDeviceMemory = value;
            })
          this.valueChipRow('最大触点数', [5, 10], this.draftMaxTouchPoints,
            (value: number): void => {
              this.draftMaxTouchPoints = value;
            })

          // --- 4. GPU / WebGL disguise ---
          this.sectionTitle('GPU / WebGL 伪装')
          this.textFieldRow('WebGL Vendor', '例如 Qualcomm', this.draftWebglVendor, false, false,
            (value: string): void => {
              this.draftWebglVendor = value;
            })
          this.textFieldRow('WebGL Renderer', '例如 Adreno (TM) 740', this.draftWebglRenderer, false, false,
            (value: string): void => {
              this.draftWebglRenderer = value;
            })

          // --- 5. Noise seed & protection switches ---
          this.sectionTitle('噪声种子与防护开关')
          Row() {
            Column() {
              Text('噪声种子 seed')
                .fontSize(FONT_CAPTION)
                .fontColor(this.palette().textSecondary)
              TextInput({ text: this.draftSeedText, placeholder: '例如 123456789' })
                .fontSize(FONT_BODY_SM)
                .fontColor(this.palette().textPrimary)
                .placeholderColor(this.palette().textMuted)
                .backgroundColor(this.palette().bgElevated)
                .borderRadius(RADIUS_SM)
                .height(40)
                .type(InputType.Number)
                .margin({ top: SPACE_XS })
                .onChange((value: string): void => {
                  this.draftSeedText = value;
                })
                .accessibilityText('噪声种子输入框')
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)

            Button('随机种子')
              .fontSize(FONT_CAPTION)
              .fontColor(this.palette().textPrimary)
              .backgroundColor(this.palette().bgElevated)
              .height(40)
              .margin({ left: SPACE_SM })
              .onClick((): void => {
                this.randomizeSeed();
              })
              .accessibilityText('随机生成噪声种子')
          }
          .width('100%')
          .margin({ top: SPACE_SM })
          .alignItems(VerticalAlign.Bottom)

          Column() {
            this.toggleRow('Canvas 2D 噪声', this.draftCanvasNoise, (value: boolean): void => {
              this.draftCanvasNoise = value;
            })
            this.toggleRow('WebGL 噪声', this.draftWebglNoise, (value: boolean): void => {
              this.draftWebglNoise = value;
            })
            this.toggleRow('AudioContext 噪声', this.draftAudioNoise, (value: boolean): void => {
              this.draftAudioNoise = value;
            })
            this.toggleRow('ClientRects 微扰', this.draftClientRectsNoise, (value: boolean): void => {
              this.draftClientRectsNoise = value;
            })
            this.toggleRow('WebRTC 防真实 IP 泄漏', this.draftWebrtcProtection, (value: boolean): void => {
              this.draftWebrtcProtection = value;
            })
            this.toggleRow('隐藏 WebView/鸿蒙特征', this.draftHideWebView, (value: boolean): void => {
              this.draftHideWebView = value;
            })
          }
          .width('100%')
          .margin({ top: SPACE_SM })

          if (this.saveErrors.length > 0) {
            Column() {
              this.errorList()
            }
            .margin({ top: SPACE_MD })
          }

          Blank()
            .height(SPACE_LG)
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .padding(SPACE_LG)
      }
      .scrollable(ScrollDirection.Vertical)
      .scrollBar(BarState.Off)
      .width('100%')
      .layoutWeight(1)
      .align(Alignment.TopStart)

      // --- Bottom sticky action row ---
      Row() {
        Button('随机全新美区指纹')
          .fontSize(FONT_CAPTION)
          .fontColor(this.palette().textPrimary)
          .backgroundColor(this.palette().bgElevated)
          .height(TOUCH_TARGET)
          .borderRadius(RADIUS_MD)
          .layoutWeight(1)
          .onClick((): void => {
            this.onRandomize();
          })
          .accessibilityText('随机全新美区指纹')

        Button('取消')
          .fontSize(FONT_CAPTION)
          .fontColor(this.palette().textSecondary)
          .backgroundColor(this.palette().bgElevated)
          .height(TOUCH_TARGET)
          .borderRadius(RADIUS_MD)
          .layoutWeight(1)
          .margin({ left: SPACE_SM })
          .onClick((): void => {
            this.onCancel();
          })
          .accessibilityText('取消编辑指纹')

        Button('保存并应用')
          .fontSize(FONT_CAPTION)
          .fontWeight(WEIGHT_SEMI)
          .fontColor('#FFFFFF')
          .backgroundColor(this.palette().accent)
          .height(TOUCH_TARGET)
          .borderRadius(RADIUS_MD)
          .layoutWeight(1)
          .margin({ left: SPACE_SM })
          .onClick((): void => {
            this.trySave();
          })
          .accessibilityText('保存并应用指纹')
      }
      .width('100%')
      .padding({ left: SPACE_LG, right: SPACE_LG, top: SPACE_SM, bottom: SPACE_LG })
      .backgroundColor(this.palette().bgCard)
      .border({ width: { top: 0.5 }, color: this.palette().border })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.palette().bgPage)
  }
}

/** Fallback profile used only when the host supplies none. */
function placeholderSheetProfile(): MuseAccountProfile {
  const brands: Array<SecChBrandVersion> = [];
  const fp: MobileUsFingerprint = {
    presetId: 'placeholder',
    deviceLabel: 'Muse Device (US)',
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
    fingerprintHash: '00000000',
    canvasNoiseEnabled: true,
    webglNoiseEnabled: true,
    audioNoiseEnabled: true,
    clientRectsNoiseEnabled: true,
    webrtcProtectionEnabled: true,
    hideWebViewArtifacts: true
  };
  const profile: MuseAccountProfile = {
    id: 'placeholder',
    name: 'Muse 账号',
    badgeText: 'M1',
    accentColor: '#0A59F7',
    createdAt: 0,
    lastUsedAt: 0,
    cookieCount: 0,
    lastUrl: '',
    fingerprint: fp,
    isIncognito: false
  };
  return profile;
}
