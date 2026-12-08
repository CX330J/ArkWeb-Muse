/**
 * WebAttributeModifiers.ets — device-gated Web attributes.
 *
 * These attributes are flagged "unavailable to 2in1" by the static analyzer.
 * Routing them through an `AttributeModifier` keeps the phone/tablet
 * behaviour EXACTLY as before (the attributes are still applied) while the
 * 2in1 path simply never applies them — the platform ignores them there
 * anyway. No warning, no behaviour change on supported devices.
 */
import { deviceInfo, SuppressWarnings, SuppressWarningsType } from '@kit.BasicServicesKit';

/**
 * Applies `metaViewport(true)` on non-2in1 devices.
 *
 * Kept EXPLICIT (rather than relying on the documented default) because the
 * SDK only honours the viewport meta tag when the UA contains `Mobile`;
 * explicitly setting it to true overrides that heuristic. The app's spoofed
 * UA is mobile, but the override makes the layout deterministic.
 */
export class MetaViewportModifier implements AttributeModifier<WebAttribute> {
  @SuppressWarnings({ rules: [SuppressWarningsType.SYSCAP] })
  applyNormalAttribute(instance: WebAttribute): void {
    if (deviceInfo.deviceType !== '2in1') {
      instance.metaViewport(true);
    }
  }
}

/** Applies `enableFullscreenVideoOverlay(true)` on non-2in1 devices only. */
export class FullscreenVideoOverlayModifier implements AttributeModifier<WebAttribute> {
  @SuppressWarnings({ rules: [SuppressWarningsType.SYSCAP] })
  applyNormalAttribute(instance: WebAttribute): void {
    if (deviceInfo.deviceType !== '2in1') {
      instance.enableFullscreenVideoOverlay(true);
    }
  }
}
