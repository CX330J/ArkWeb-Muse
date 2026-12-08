/**
 * WebContextMenuProxy.test.ets — P0-1 image-save proxy routing policy.
 *
 * `resolveImageDownloadProxy` decides whether a long-press "save image"
 * request may open a socket and, if so, whether it must travel through the
 * app's local Mihomo mixed port (127.0.0.1:<mixedPort>). Getting a branch
 * wrong is a real-world IP leak (direct request) or a broken save, so all
 * three branches are pinned here.
 *
 * Mirrored pair: entry/src/test/WebContextMenuProxy.test.ets and
 * entry/src/ohosTest/ets/test/WebContextMenuProxy.test.ets — keep both in
 * sync; only the import paths differ.
 */
import { describe, it, expect } from '@ohos/hypium';
import {
  resolveImageDownloadProxy,
  ImageProxyDecision
} from '../../../main/ets/web/WebContextMenu';

export default function webContextMenuProxyTest() {
  describe('webContextMenuProxy', () => {
    it('runningProxyRoutesThroughLocalMixedPort', 0, () => {
      const decision: ImageProxyDecision = resolveImageDownloadProxy(false, 7890);
      expect(decision.allow).assertTrue();
      expect(decision.useLocalProxy).assertTrue();
      expect(decision.proxyPort).assertEqual(7890);
    });

    it('requiredWithoutRunningProxyFailsClosed', 0, () => {
      const decision: ImageProxyDecision = resolveImageDownloadProxy(true, 0);
      // No direct socket may ever be opened while the proxy is required.
      expect(decision.allow).assertFalse();
      expect(decision.useLocalProxy).assertFalse();
      expect(decision.proxyPort).assertEqual(0);
    });

    it('intentionalDirectAllowedWhenProxyNotRequired', 0, () => {
      const decision: ImageProxyDecision = resolveImageDownloadProxy(false, 0);
      expect(decision.allow).assertTrue();
      expect(decision.useLocalProxy).assertFalse();
      expect(decision.proxyPort).assertEqual(0);
    });

    it('runningProxyWinsEvenWhenRequired', 0, () => {
      const decision: ImageProxyDecision = resolveImageDownloadProxy(true, 7893);
      expect(decision.allow).assertTrue();
      expect(decision.useLocalProxy).assertTrue();
      expect(decision.proxyPort).assertEqual(7893);
    });
  });
}
