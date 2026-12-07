/**
 * AccountCard.ets — one multi-account card in the account list (Phase 2C).
 *
 * Compact elevated card (~60vp): fixed-height colored accent bar when active,
 * 32vp avatar badge, name + 当前/无痕 pill, ONE concise metadata line
 * (device model · cookie count) and a 36vp quick-menu button. The accent bar
 * deliberately uses a fixed height — a percentage height stretched every card
 * to the full list viewport.
 */
import { MobileUsFingerprint, MuseAccountProfile, SecChBrandVersion } from '../../contracts/ProfileContracts';
import {
  Palette,
  SPACE_SM,
  RADIUS_SM,
  FONT_CAPTION,
  WEIGHT_SEMI,
  WEIGHT_BOLD,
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

  /**
   * Only incognito profiles carry a text badge. The active account is already
   * unmistakable from the accent left bar + accent hairline border, so the old
   * `当前` pill was removed to keep the card clean.
   */
  private statusPillText(): string {
    if (this.profile.isIncognito) {
      return '无痕';
    }
    return '';
  }

  build() {
    Row() {
      // Fixed-height accent bar (only on the active card). NEVER '100%':
      // percentage height resolved against the list viewport and stretched
      // every card to the full screen height.
      Column()
        .width(3)
        .height(28)
        .borderRadius(2)
        .backgroundColor(this.isActive ? this.profile.accentColor : Color.Transparent)

      // Compact 30vp avatar badge circle.
      Text(this.profile.badgeText)
        .fontSize(12)
        .fontWeight(WEIGHT_BOLD)
        .fontColor('#FFFFFF')
        .textAlign(TextAlign.Center)
        .width(30)
        .height(30)
        .borderRadius(15)
        .backgroundColor(this.profile.accentColor)
        .margin({ left: SPACE_SM })
        .accessibilityText('账号徽标 ' + this.profile.badgeText)

      // Name + status pill, one concise metadata line underneath.
      Column() {
        Row() {
          Text(this.profile.name)
            .fontSize(14)
            .fontWeight(WEIGHT_SEMI)
            .fontColor(this.palette().textPrimary)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)

          if (this.statusPillText() !== '') {
            Text(this.statusPillText())
              .fontSize(FONT_CAPTION)
              .fontWeight(WEIGHT_SEMI)
              .fontColor(this.profile.isIncognito ? this.palette().textSecondary : '#FFFFFF')
              .padding({ left: 6, right: 6, top: 1, bottom: 1 })
              .borderRadius(8)
              .backgroundColor(this.profile.isIncognito
                ? (this.isActive ? this.palette().bgCard : this.palette().bgElevated)
                : this.palette().accent)
              .margin({ left: SPACE_SM })
          }
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        // One concise metadata line — fingerprint hash & timezone live in
        // the Fingerprint Detail sheet, not on the list card.
        Text('🇺🇸 ' + this.profile.fingerprint.deviceModel + ' · ' +
          this.profile.cookieCount.toString() + ' Cookies')
          .fontSize(11)
          .fontColor(this.palette().textSecondary)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .margin({ top: 1 })
      }
      .alignItems(HorizontalAlign.Start)
      .margin({ left: SPACE_SM })
      .layoutWeight(1)

      // Compact 32vp quick-menu button.
      Text('⋯')
        .fontSize(16)
        .fontWeight(WEIGHT_BOLD)
        .fontColor(this.palette().textSecondary)
        .textAlign(TextAlign.Center)
        .width(32)
        .height(32)
        .borderRadius(RADIUS_SM)
        .backgroundColor(this.isActive ? this.palette().bgCard : this.palette().bgElevated)
        .margin({ left: SPACE_SM })
        .onClick(() => {
          this.onActionTapped();
        })
        .accessibilityText('账号操作菜单 ' + this.profile.name)
    }
    .width('100%')
    .constraintSize({ minHeight: 56 })
    .padding({ top: 8, bottom: 8, left: 8, right: 6 })
    .borderRadius(10)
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
