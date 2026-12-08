/**
 * AccountCard.ets — one multi-account card in the account list (Phase 2C).
 *
 * Compact elevated card (~60vp, unified CARD_RADIUS / CARD_BORDER): fixed-
 * height colored accent bar when active, 32vp avatar badge, 15sp semibold
 * name + 当前/无痕 pill, ONE 12sp metadata line (device model · Cookie count)
 * and a compact quick-menu button with a 44vp hit target. The accent bar
 * deliberately uses a fixed height — a percentage height stretched every card
 * to the full list viewport.
 */
import { MobileUsFingerprint, MuseAccountProfile, SecChBrandVersion } from '../../contracts/ProfileContracts';
import {
  Palette,
  SPACE_SM,
  CARD_RADIUS,
  CARD_BORDER,
  FONT_CAPTION,
  WEIGHT_SEMI,
  WEIGHT_BOLD,
  getPalette
} from '../theme/DesignTokens';

/**
 * One concise Chinese metadata line: `Pixel 9 Pro · 3 条 Cookie` or
 * `Pixel 9 Pro · 无会话`. Never leaks the old English `0 Cookies` phrasing.
 */
export function accountMetaText(deviceModel: string, cookieCount: number): string {
  const model: string = deviceModel.trim().length > 0 ? deviceModel.trim() : '未知机型';
  if (cookieCount > 0) {
    return model + ' · ' + cookieCount.toString() + ' 条 Cookie';
  }
  return model + ' · 无会话';
}

/**
 * 当前 pill fill. The dark-mode accent `#3B82F6` only reaches ~3.7:1 against
 * white 11sp text; the deeper `#2563EB` keeps the pill >= 4.5:1 (WCAG AA)
 * while staying visually on the same blue accent ramp.
 */
export function activePillBackground(isDark: boolean): string {
  return isDark ? '#2563EB' : '#0A59F7';
}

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
   * Both status markers are explicit text badges (never color-only):
   *   - incognito profile → `无痕`
   *   - active profile    → `当前`
   * An active incognito card carries both.
   */

  build() {
    Row() {
      // Clickable card body: accent bar + avatar + name/status. The quick
      // menu is a SIBLING of this row (not a child), so opening it can never
      // bubble into the switch-account tap — the card's onClick is simply
      // not on its ancestor path.
      Row() {
        // Fixed-height accent bar (only on the active card). NEVER '100%':
        // percentage height resolved against the list viewport and stretched
        // every card to the full screen height.
        Column()
          .width(3)
          .height(28)
          .borderRadius(2)
          .backgroundColor(this.isActive ? this.profile.accentColor : Color.Transparent)

        // Compact 32vp avatar badge circle.
        Text(this.profile.badgeText)
          .fontSize(12)
          .fontWeight(WEIGHT_BOLD)
          .fontColor('#FFFFFF')
          .textAlign(TextAlign.Center)
          .width(32)
          .height(32)
          .borderRadius(16)
          .backgroundColor(this.profile.accentColor)
          .margin({ left: SPACE_SM })
          .accessibilityText('账号徽标 ' + this.profile.badgeText)

        // Name + status pill, one concise metadata line underneath.
        Column() {
          Row() {
            Text(this.profile.name)
              .fontSize(15)
              .fontWeight(WEIGHT_SEMI)
              .fontColor(this.palette().textPrimary)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)

            if (this.profile.isIncognito) {
              Text('无痕')
                .fontSize(FONT_CAPTION)
                .fontWeight(WEIGHT_SEMI)
                .fontColor(this.palette().textSecondary)
                .padding({ left: 6, right: 6, top: 1, bottom: 1 })
                .borderRadius(8)
                .backgroundColor(this.isActive ? this.palette().bgCard : this.palette().bgElevated)
                .margin({ left: SPACE_SM })
                .accessibilityText('无痕账号')
            }

            if (this.isActive) {
              Text('当前')
                .fontSize(FONT_CAPTION)
                .fontWeight(WEIGHT_SEMI)
                .fontColor('#FFFFFF')
                .padding({ left: 6, right: 6, top: 1, bottom: 1 })
                .borderRadius(8)
                .backgroundColor(activePillBackground(this.isDark))
                .margin({ left: SPACE_SM })
                .accessibilityText('当前使用中的账号')
            }
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)

          // One concise metadata line — fingerprint hash & timezone live in
          // the Fingerprint Detail sheet, not on the list card.
          Text(accountMetaText(this.profile.fingerprint.deviceModel, this.profile.cookieCount))
            .fontSize(12)
            .fontColor(this.palette().textSecondary)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .margin({ top: 2 })
        }
        .alignItems(HorizontalAlign.Start)
        .margin({ left: SPACE_SM })
        .layoutWeight(1)
      }
      .layoutWeight(1)
      .alignItems(VerticalAlign.Center)
      .onClick(() => {
        this.onCardTapped();
      })
      .accessibilityText('账号 ' + this.profile.name + (this.isActive ? '，当前使用中' : '') +
        '，点击切换到该账号')

      // Compact 32vp quick-menu button (sibling of the clickable body).
      // The visual stays compact; the effective hit target is 44vp.
      Text('⋯')
        .fontSize(16)
        .fontWeight(WEIGHT_BOLD)
        .fontColor(this.palette().textSecondary)
        .textAlign(TextAlign.Center)
        .width(32)
        .height(32)
        .borderRadius(8)
        .backgroundColor(this.isActive ? this.palette().bgCard : this.palette().bgElevated)
        .margin({ left: SPACE_SM })
        .responseRegion({ x: -6, y: -6, width: 44, height: 44 })
        .onClick(() => {
          this.onActionTapped();
        })
        .accessibilityText('账号操作菜单 ' + this.profile.name)
    }
    .width('100%')
    .constraintSize({ minHeight: 60 })
    .padding({ top: 8, bottom: 8, left: 8, right: 8 })
    .borderRadius(CARD_RADIUS)
    .backgroundColor(this.isActive ? this.palette().bgElevated : this.palette().bgCard)
    .border({
      width: CARD_BORDER,
      color: this.isActive ? this.profile.accentColor : this.palette().border
    })
    .clip(true)
    .alignItems(VerticalAlign.Center)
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
    timezoneOffsetMinutes: 300,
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
