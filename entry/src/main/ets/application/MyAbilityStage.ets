/**
 * MyAbilityStage — application-level lifecycle entry.
 *
 * Initializes the ArkWeb engine as early as possible (process-global, once)
 * so the first <Web> attach in Phase 2 does not pay engine startup on the
 * critical path. All warmup calls are guarded: a failure here must never
 * prevent app launch.
 */
import { AbilityStage } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { webview } from '@kit.ArkWeb';

const DOMAIN: number = 0x3200;
const TAG: string = 'ArkWebMuseStage';

export default class MyAbilityStage extends AbilityStage {
  onCreate(): void {
    try {
      webview.WebviewController.initializeWebEngine();
      hilog.info(DOMAIN, TAG, 'web engine initialized');
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'web engine init exception: %{public}s', JSON.stringify(err));
    }
  }
}
