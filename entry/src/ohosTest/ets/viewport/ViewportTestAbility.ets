import { UIAbility } from '@kit.AbilityKit';
import { KeyboardAvoidMode, window } from '@kit.ArkUI';
import { BusinessError } from '@kit.BasicServicesKit';

// Only shipped in the test HAP. No network requests and no account or chat data.
export default class ViewportTestAbility extends UIAbility {
  private win: window.Window | null = null;
  private heightChanged: (px: number) => void = (px: number): void => {
    AppStorage.setOrCreate('qaImePx', px);
  };
  private hidden: (info: window.KeyboardInfo) => void = (_info: window.KeyboardInfo): void => {
    AppStorage.setOrCreate('qaHideCount', (AppStorage.get<number>('qaHideCount') ?? 0) + 1);
  };

  onForeground(): void {
    AppStorage.setOrCreate('qaActive', true);
  }

  onBackground(): void {
    AppStorage.setOrCreate('qaActive', false);
  }

  onWindowStageCreate(stage: window.WindowStage): void {
    try {
      const win: window.Window = stage.getMainWindowSync();
      this.win = win;
      win.on('keyboardHeightChange', this.heightChanged);
      win.on('keyboardDidHide', this.hidden);
      stage.loadContent('pages/ViewportTest', (err: BusinessError): void => {
        if ((!err || err.code === 0) && this.win === win) {
          try {
            win.getUIContext().setKeyboardAvoidMode(KeyboardAvoidMode.NONE);
          } catch (_error) {
            this.heightChanged(-1);
          }
        }
      });
    } catch (_error) {
      this.heightChanged(-1);
    }
  }

  onWindowStageDestroy(): void {
    const win: window.Window | null = this.win;
    this.win = null;
    if (win !== null) {
      try { win.off('keyboardHeightChange', this.heightChanged); } catch (_error) {}
      try { win.off('keyboardDidHide', this.hidden); } catch (_error) {}
    }
  }
}
