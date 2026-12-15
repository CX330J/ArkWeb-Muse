import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { CoreServices } from '../../core/CoreServices';
import {
  authorizeHuaweiAccount, hasHuaweiAuthorizationHistory, supportsHuaweiAccount
} from '../../core/notifications/HuaweiAccountService';
import { ProxyUiColors } from '../proxy/ProxyUiModels';
import {
  BUTTON_COMPACT, BUTTON_COMPACT_HEIGHT, BUTTON_COMPACT_RADIUS, CARD_BORDER, CARD_PADDING,
  CARD_RADIUS, COMPACT_INSETS, FONT_ICON, Palette, SPACE_SM, TITLE_ROW, WEIGHT_MEDIUM, getPalette
} from '../theme/DesignTokens';

@Component
export struct HuaweiAccountRow {
  @Prop isDark: boolean = false;
  @State private supported: boolean = supportsHuaweiAccount();
  @State private authorized: boolean = false;
  @State private busy: boolean = false;
  private visible: boolean = false;

  aboutToAppear(): void {
    this.visible = true;
    this.authorized = this.supported && hasHuaweiAuthorizationHistory();
  }

  aboutToDisappear(): void {
    this.visible = false;
  }

  private palette(): Palette {
    return getPalette(this.isDark);
  }

  private actionLabel(): string {
    if (!this.supported) {
      return '在真机登录';
    }
    if (this.busy) {
      return '正在验证';
    }
    return this.authorized ? '已授权' : '授权登录';
  }

  private authorizationErrorMessage(code: number): string {
    switch (code) {
      case 1001500001:
        return '华为帐号服务未认可当前安装包签名';
      case 1001502003:
        return '华为帐号服务拒绝授权请求（1001502003）';
      case 1001502005:
        return '华为帐号服务连接失败，请检查网络后重试';
      default:
        return '华为帐号授权未完成，请重试';
    }
  }

  private async authorize(): Promise<void> {
    const context: common.Context | undefined = this.getUIContext().getHostContext();
    if (!context || !this.supported || this.authorized || this.busy) {
      return;
    }
    this.busy = true;
    try {
      this.authorized = await authorizeHuaweiAccount(context);
      if (this.visible) {
        this.getUIContext().getPromptAction().showToast({
          message: this.authorized ? '华为帐号已授权' : '未能确认华为帐号授权，请重试'
        });
      }
    } catch (err) {
      const error: BusinessError = err;
      const code: number = error?.code ?? 0;
      this.authorized = false;
      CoreServices.logger.info('HuaweiAccount', 'authorization result code=' + code.toString());
      if (this.visible && code !== 1001502012) {
        try {
          this.getUIContext().getPromptAction().showToast({ message: this.authorizationErrorMessage(code) });
        } catch (toastError) {
          CoreServices.logger.warn('HuaweiAccount', 'authorization error toast failed');
        }
      }
    } finally {
      this.busy = false;
    }
  }

  build() {
    Button({ type: ButtonType.Normal, stateEffect: true }) {
      Row({ space: SPACE_SM }) {
        Text('华为帐号')
          .fontSize(TITLE_ROW)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(this.palette().textPrimary)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
        Text(this.actionLabel())
          .fontSize(BUTTON_COMPACT)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(this.supported && !this.authorized ? ProxyUiColors.primary(this.isDark) : this.palette().textSecondary)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .height(BUTTON_COMPACT_HEIGHT)
          .borderRadius(BUTTON_COMPACT_RADIUS)
          .padding(COMPACT_INSETS)
          .textAlign(TextAlign.Center)
        if (!this.authorized) {
          SymbolGlyph($r('sys.symbol.chevron_right'))
            .fontSize(FONT_ICON)
            .fontColor([this.palette().textTertiary])
        }
      }
      .width('100%')
    }
    .width('100%')
    .height(52)
    .padding({ left: CARD_PADDING, right: CARD_PADDING })
    .backgroundColor(this.palette().bgCard)
    .border({ width: CARD_BORDER, color: this.palette().border })
    .borderRadius(CARD_RADIUS)
    .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.98 })
    .enabled(this.supported && !this.busy)
    .accessibilityText('华为帐号 ' + this.actionLabel())
    .onClick(() => { this.authorize(); })
  }
}
