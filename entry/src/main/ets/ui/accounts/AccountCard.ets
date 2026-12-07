/**
 * AccountCard.ets — one multi-account card in the account list (Phase 2C).
 *
 * Clean elevated card: colored left accent strip when active, 36vp avatar
 * badge, name + 当前/无痕 pill, compact 2-line fingerprint metadata, and a
 * right action button opening the fingerprint quick menu.
 */
import { MobileUsFingerprint, MuseAccountProfile, SecChBrandVersion } from '../../contracts/ProfileContracts';
import {
  Palette,
  SPACE_XS,
  SPACE_SM,
  SPACE_MD,
  SPACE_LG,
  RADIUS_MD,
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

@Component
export struct AccountCard {
  /** The account this card renders. */
  @Prop profile: MuseAccountProfile = incognitolessProfile();
  /** Whether this profile is the currently active account. */
  @Prop isActive: boolean = false;
  /** Current color mode. */
  @Prop isDark: boolean = false;

  /** Tapping the card body switches to this account. */
  onCardTapped: () => void = (): void => {
  };
  /** Tapping the action button opens the fingerprint quick menu. */
  onActionTapped: () => void = (): void => {
  };

  private palette(): Palette {
    return getPalette(this.isDark);
  }

  private statusPillText(): string {
    if (this.profile.isIncognito) {
      return '无痕';
    }
    if (this.isActive) {
      return '当前';
    }
    return '';
  }

  build() {
    Row() {
      // Colored left accent strip (only on the active card).
      Column()
        .width(3)
        .height('100%')
        .backgroundColor(this.isActive ? this.profile.accentColor : Color.Transparent)

      // Avatar badge circle.
      Text(this.profile.badgeText)
        .fontSize(FONT_BODY_SM)
        .fontWeight(WEIGHT_BOLD)
        .fontColor('#FFFFFF')
        .textAlign(TextAlign.Center)
        .width(36)
        .height(36)
        .borderRadius(18)
        .backgroundColor(this.profile.accentColor)
        .margin({ left: SPACE_MD })
        .accessibilityText('账号徽标 ' + this.profile.badgeText)

      // Name + status pill + compact 2-line metadata.
      Column() {
        Row() {
          Text(this.profile.name)
            .fontSize(FONT_BODY)
            .fontWeight(WEIGHT_SEMI)
            .fontColor(this.palette().textPrimary)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })

          if (this.statusPillText() !== '') {
            Text(this.statusPillText())
              .fontSize(FONT_CAPTION)
              .fontWeight(WEIGHT_SEMI)
              .fontColor(this.profile.isIncognito ? this.palette().textSecondary : '#FFFFFF')
              .padding({ left: SPACE_SM, right: SPACE_SM, top: 1, bottom: 1 })
              .borderRadius(RADIUS_PILL)
              .backgroundColor(this.profile.isIncognito ? this.palette().bgElevated : this.palette().accent)
              .margin({ left: SPACE_SM })
          }
        }
        .alignItems(VerticalAlign.Center)

        Text('🇺🇸 ' + this.profile.fingerprint.deviceLabel + ' · ' + this.profile.fingerprint.timezone)
          .fontSize(FONT_CAPTION)
          .fontColor(this.palette().textSecondary)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .margin({ top: 2 })

        Text('FP #' + this.profile.fingerprint.fingerprintHash.slice(0, 8) + ' · ' +
          this.profile.cookieCount.toString() + ' Cookies')
          .fontSize(FONT_CAPTION)
          .fontColor(this.palette().textMuted)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .margin({ top: 1 })
      }
      .alignItems(HorizontalAlign.Start)
      .margin({ left: SPACE_MD })
      .layoutWeight(1)

      // Right action button opening the quick menu.
      Text('⋯')
        .fontSize(FONT_TITLE_CARD)
        .fontWeight(WEIGHT_BOLD)
        .fontColor(this.palette().textSecondary)
        .textAlign(TextAlign.Center)
        .width(TOUCH_TARGET)
        .height(TOUCH_TARGET)
        .margin({ right: SPACE_SM })
        .onClick(() => {
          this.onActionTapped();
        })
        .accessibilityText('账号操作菜单 ' + this.profile.name)
    }
    .width('100%')
    .padding({ top: SPACE_MD, bottom: SPACE_MD })
    .borderRadius(RADIUS_MD)
    .backgroundColor(this.isActive ? this.palette().bgElevated : this.palette().bgCard)
    .border({
      width: 0.5,
      color: this.isActive ? this.profile.accentColor : this.palette().border
    })
    .clip(true)
    .alignItems(VerticalAlign.Center)
    .onClick(() => {
      this.onCardTapped();
    })
    .accessibilityText('账号 ' + this.profile.name + (this.isActive ? '，当前使用中' : '') +
      '，点击切换到该账号')
  }
}

/** Fallback profile used only when the host supplies none. */
function incognitolessProfile(): MuseAccountProfile {
  const profile: MuseAccountProfile = {
    id: 'placeholder',
    name: 'Muse 账号',
    badgeText: 'M1',
    accentColor: '#0A59F7',
    createdAt: 0,
    lastUsedAt: 0,
    cookieCount: 0,
    lastUrl: '',
    fingerprint: placeholderCardFingerprint(),
    isIncognito: false
  };
  return profile;
}

/** Typed placeholder fingerprint for the fallback profile. */
function placeholderCardFingerprint(): MobileUsFingerprint {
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
    screenWidth: 1080,
    screenHeight: 2400,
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
  return fp;
}

const FONT_TITLE_CARD: number = 20;
