import { abilityDelegatorRegistry, TestRunner } from '@kit.TestKit';
import { Hypium } from '@ohos/hypium';
import nativeCoreLifecycleTest from '../test/NativeCoreLifecycle.test';

export default class NativeLifecycleRunner implements TestRunner {
  onPrepare(): void {}

  onRun(): void {
    Hypium.hypiumTest(
      abilityDelegatorRegistry.getAbilityDelegator(),
      abilityDelegatorRegistry.getArguments(),
      nativeCoreLifecycleTest
    );
  }
}
