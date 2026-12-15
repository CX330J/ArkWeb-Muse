import { ProxyUiColors } from '../proxy/ProxyUiModels';
import {
  BUTTON_PRIMARY, BUTTON_PRIMARY_HEIGHT, BUTTON_PRIMARY_RADIUS, PRIMARY_INSETS,
  SPACE_MD, TITLE_SECTION, WEIGHT_MEDIUM, WEIGHT_SEMI, getPalette
} from '../theme/DesignTokens';

@Component
export struct StartupLoadingView {
  @Prop dark: boolean = false;
  @Prop connecting: boolean = false;
  @Prop topInset: number = 0;
  @Prop failed: boolean = false;
  onSettings?: () => void;
  onRetry?: () => void;

  build() {
    Column({ space: SPACE_MD }) {
      if (!this.failed) {
        LoadingProgress()
          .width(40).height(40)
          .color(ProxyUiColors.primary(this.dark))
          .accessibilityText(this.connecting ? '正在连接代理' : '正在加载网页')
      }
      Text(this.failed ? '网页加载失败' : (this.connecting ? '正在连接代理…' : '正在加载网页…'))
        .fontSize(TITLE_SECTION)
        .fontWeight(WEIGHT_SEMI)
        .fontColor(getPalette(this.dark).textPrimary)
        .textAlign(TextAlign.Center)
      if (this.failed) {
        Button('重新加载', { type: ButtonType.Normal })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .fontSize(BUTTON_PRIMARY)
          .fontWeight(WEIGHT_MEDIUM)
          .height(BUTTON_PRIMARY_HEIGHT)
          .borderRadius(BUTTON_PRIMARY_RADIUS)
          .padding(PRIMARY_INSETS)
          .fontColor('#FFFFFF')
          .backgroundColor(getPalette(this.dark).accentSolid)
          .onClick((): void => { this.onRetry?.(); })
      } else if (this.connecting && this.onSettings !== undefined) {
        Button('代理设置', { type: ButtonType.Normal })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .fontSize(BUTTON_PRIMARY)
          .fontWeight(WEIGHT_MEDIUM)
          .height(BUTTON_PRIMARY_HEIGHT)
          .borderRadius(BUTTON_PRIMARY_RADIUS)
          .padding(PRIMARY_INSETS)
          .fontColor(ProxyUiColors.primary(this.dark))
          .backgroundColor(ProxyUiColors.primarySoft(this.dark))
          .onClick((): void => { this.onSettings?.(); })
      }
    }
    .width('100%').height('100%')
    .padding({ top: this.topInset, left: 24, right: 24 })
    .justifyContent(FlexAlign.Center).alignItems(HorizontalAlign.Center)
    .backgroundColor(this.dark ? getPalette(this.dark).bgPage : getPalette(this.dark).bgCard)
  }
}
