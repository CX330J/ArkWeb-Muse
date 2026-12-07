import { describe, it, expect } from '@ohos/hypium';
import abilityTest from './Ability.test';
import multiSubSmartChainTest from './MultiSubSmartChainTest.test';
import stickyHealthControllerTest from './StickyHealthControllerTest.test';
import notificationPhaseATest from './NotificationPhaseATest.test';
import webPerformanceTest from './WebPerformanceTest.test';

export default function testsuite() {
  abilityTest();
  multiSubSmartChainTest();
  stickyHealthControllerTest();
  notificationPhaseATest();
  webPerformanceTest();
}
