import { promptAction, uiMaterial } from '@kit.ArkUI';

/** Let ArkUI own the toast window, placement, contrast and accessibility. */
export function systemToastOptions(message: string, duration?: number): promptAction.ShowToastOptions {
  const options: promptAction.ShowToastOptions = { message: message, bottom: 168 };
  if (duration !== undefined) { options.duration = duration; }
  try {
    if (uiMaterial.isImmersiveMaterialSupported()) {
      // Use the official toast material. The device applies its own intensity.
      options.systemMaterial = new uiMaterial.ImmersiveMaterial({ style: uiMaterial.ImmersiveStyle.THICK });
    }
  } catch (_err) {
    // A material failure must not suppress the underlying system prompt.
  }
  return options;
}
