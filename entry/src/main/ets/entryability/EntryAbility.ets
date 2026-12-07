/**
 * EntryAbility — Stage-model UI ability.
 *
 * Phase 0 keeps this minimal: load pages/Index. Phase 2 wires the full
 * web host, profile switching, and proxy controls onto it.
 */
import { AbilityConstant, Configuration, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';

const DOMAIN: number = 0x3200;
const TAG: string = 'ArkWebMuseAbility';

export default class EntryAbility extends UIAbility {
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    try {
      this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'setColorMode exception: %{public}s', JSON.stringify(err));
    }
    hilog.info(DOMAIN, TAG, 'ability onCreate');
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.loadContent('pages/Index', (err) => {
      if (err.code !== 0) {
        hilog.error(DOMAIN, TAG, 'loadContent failed: %{public}s', JSON.stringify(err));
      } else {
        hilog.info(DOMAIN, TAG, 'loadContent ok');
      }
    });
  }

  onConfigurationUpdate(newConfig: Configuration): void {
    hilog.debug(DOMAIN, TAG, 'configuration update: %{public}s', JSON.stringify(newConfig));
  }

  onDestroy(): void {
    hilog.info(DOMAIN, TAG, 'ability onDestroy');
  }
}
