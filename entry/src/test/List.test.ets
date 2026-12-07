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
}
