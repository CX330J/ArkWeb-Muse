import { describe, it, expect } from '@ohos/hypium';
import abilityTest from './Ability.test';
import proxyBaseAutomationTest from './ProxyBaseAutomation.test';
import multiSubSmartChainTest from './MultiSubSmartChainTest.test';
import stickyHealthControllerTest from './StickyHealthControllerTest.test';
import notificationPhaseATest from './NotificationPhaseATest.test';
import webPerformanceTest from './WebPerformanceTest.test';
import webLifecycleTest from './WebLifecycle.test';
import fingerprintScriptBuilderTest from './FingerprintScriptBuilder.test';
import proxyGatePolicyTest from './ProxyGatePolicy.test';
import privacyIsolationTest from './PrivacyIsolation.test';
import webContextMenuProxyTest from './WebContextMenuProxy.test';
import auditWave1ProxyTest from './AuditWave1Proxy.test';
import auditWave2WiringTest from './AuditWave2Wiring.test';
import iteration3PerfUxTest from './Iteration3PerfUx.test';
import dualModeAndMultiPoolE2ETest from './DualModeAndMultiPoolE2E.test';
import iteration9UpgradeTest from './Iteration9Upgrade.test';
import subscriptionModePoolTest from './SubscriptionModePool.test';

export default function testsuite() {
  abilityTest();
  proxyBaseAutomationTest();
  multiSubSmartChainTest();
  stickyHealthControllerTest();
  notificationPhaseATest();
  webPerformanceTest();
  webLifecycleTest();
  fingerprintScriptBuilderTest();
  proxyGatePolicyTest();
  privacyIsolationTest();
  webContextMenuProxyTest();
  auditWave1ProxyTest();
  auditWave2WiringTest();
  iteration3PerfUxTest();
  dualModeAndMultiPoolE2ETest();
  iteration9UpgradeTest();
  subscriptionModePoolTest();
}
