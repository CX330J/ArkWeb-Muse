/**
 * Index — Phase 0 baseline placeholder page.
 *
 * Proves the app shell compiles and launches. Phase 2 replaces this with
 * the full web host (profile switcher, proxy panel, fingerprint detail UI).
 */
@Entry
@Component
struct Index {
  @State message: string = 'ArkWeb-Muse Baseline Ready';

  build() {
    Column() {
      Blank().height(48)
      Text($r('app.string.app_name'))
        .fontSize(22)
        .fontWeight(FontWeight.Bold)
      Blank().height(16)
      Text(this.message)
        .fontSize(16)
        .opacity(0.8)
      Blank().height(12)
      Text('API 26.0.0 · Stage Model · arm64-v8a · mihomo core bundled')
        .fontSize(12)
        .opacity(0.5)
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
  }
}
