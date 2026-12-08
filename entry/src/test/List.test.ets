import { describe, it, expect } from '@ohos/hypium';
import contractsSmokeTest from './ContractsSmoke.test';
import coreSecurityTest from './CoreSecurity.test';
import profilesFingerprintTest from './ProfilesFingerprint.test';
import proxyBaseAutomationTest from './ProxyBaseAutomation.test';
import proxyOpenWrtTest from './ProxyOpenWrt.test';
import webHostLogicTest from './WebHostLogic.test';
import webNativeBridgesTest from './WebNativeBridges.test';
import uiAccountsHelpersTest from './UiAccountsHelpers.test';
import uiProxyAdvancedHelpersTest from './UiProxyAdvancedHelpers.test';
import multiSubSmartChainTest from './MultiSubSmartChainTest.test';
import stickyHealthControllerTest from './StickyHealthControllerTest.test';
import notificationPhaseATest from './NotificationPhaseATest.test';
import webPerformanceTest from './WebPerformanceTest.test';
import webLifecycleTest from './WebLifecycle.test';
import fingerprintScriptBuilderTest from './FingerprintScriptBuilder.test';
import proxyGatePolicyTest from './ProxyGatePolicy.test';
import privacyIsolationTest from './PrivacyIsolation.test';

export default function testsuite() {
  contractsSmokeTest();
  coreSecurityTest();
  profilesFingerprintTest();
  proxyBaseAutomationTest();
  proxyOpenWrtTest();
  webHostLogicTest();
  webNativeBridgesTest();
  uiAccountsHelpersTest();
  uiProxyAdvancedHelpersTest();
  multiSubSmartChainTest();
  stickyHealthControllerTest();
  notificationPhaseATest();
  webPerformanceTest();
  webLifecycleTest();
  fingerprintScriptBuilderTest();
  proxyGatePolicyTest();
  privacyIsolationTest();
}
