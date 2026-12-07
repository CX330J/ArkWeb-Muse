import { describe, it, expect } from '@ohos/hypium';
import abilityTest from './Ability.test';
import proxyBaseAutomationTest from './ProxyBaseAutomation.test';
import multiSubSmartChainTest from './MultiSubSmartChainTest.test';
import stickyHealthControllerTest from './StickyHealthControllerTest.test';
import notificationPhaseATest from './NotificationPhaseATest.test';
import webPerformanceTest from './WebPerformanceTest.test';

export default function testsuite() {
  abilityTest();
  proxyBaseAutomationTest();
  multiSubSmartChainTest();
  stickyHealthControllerTest();
  notificationPhaseATest();
  webPerformanceTest();
}
