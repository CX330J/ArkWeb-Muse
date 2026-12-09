/**
 * ProxyAsyncCoreLoad.test.ets — Iter 38B native async core load + boot
 * telemetry contract.
 *
 * Pins:
 *  - MihomoCore.loadAsync() single-flight deduplication: concurrent callers
 *    share ONE in-flight Promise and ONE resolved result, and the slot is
 *    released once that exact attempt settles so a failed load stays
 *    retryable;
 *  - loadAsync() never rejects in-band failures (local test stubs / legacy
 *    binaries fall back to the synchronous loadCore call and report
 *    ok === false with a readable error);
 *  - the synchronous load()/isAvailable() surface is unchanged;
 *  - the `boot timing:` line carries the new numeric-only sub-phases
 *    (cfgInputs / cfgChain / cfgYaml / cfgWrite / applyTotal / applyJoin /
 *    fastGateOpen) and nothing that could leak a URL, node name or secret.
 *
 * No fixture here uses a real subscription URL or credential.
 */

import { describe, it, expect } from '@ohos/hypium';
import { CoreLoadResult } from 'libmihomo.so';
import { MihomoCore } from '../../../main/ets/proxy/core/MihomoCore';
import {
  BootTimingSample,
  ConfigBuildTiming,
  emptyConfigBuildTiming,
  formatBootTiming
} from '../../../main/ets/proxy/core/ProxyManager';

/** Full-populated numeric sample used by the formatter tests. */
function sampleBootTiming(): BootTimingSample {
  const sample: BootTimingSample = {
    configMs: 101,
    kernelMs: 202,
    readyMs: 15,
    applyJoinMs: 5,
    applyTotalMs: 55,
    verifyMs: 30,
    probeWallMs: 2100,
    fastGate: true,
    totalMs: 999,
    slot0: true,
    cfgInputsMs: 61,
    cfgChainMs: 22,
    cfgYamlMs: 8,
    cfgWriteMs: 3,
    fastGateOpenMs: 123
  };
  return sample;
}

export default function proxyAsyncCoreLoadTest() {
  describe('proxyAsyncCoreLoad', () => {

    it('loadAsyncIsSingleFlightAndRetryableAfterSettle', 0, async () => {
      // Both calls are issued before either can settle: they MUST join the
      // same native load (same Promise object), not queue a second dlopen.
      const first: Promise<CoreLoadResult> = MihomoCore.loadAsync('bundle-dir', 'safe-dir');
      const second: Promise<CoreLoadResult> = MihomoCore.loadAsync('bundle-dir', 'safe-dir');
      expect(first === second).assertTrue();

      const firstResult: CoreLoadResult = await first;
      const secondResult: CoreLoadResult = await second;
      // One shared result object; the promise never rejects.
      expect(firstResult === secondResult).assertTrue();
      expect(typeof firstResult.ok).assertEqual('boolean');
      // In-band failure shape: a non-ok result always carries a readable
      // error, never a thrown exception.
      if (!firstResult.ok) {
        expect(firstResult.error !== undefined).assertTrue();
      }

      // The settled attempt released the single-flight slot: a later call is
      // a NEW attempt (a failed local-stub load must be retryable).
      const third: Promise<CoreLoadResult> = MihomoCore.loadAsync('bundle-dir', 'safe-dir');
      expect(third === first).assertFalse();
      const thirdResult: CoreLoadResult = await third;
      expect(typeof thirdResult.ok).assertEqual('boolean');
    });

    it('syncLoadSurfaceRemainsIntact', 0, () => {
      // The pre-iter38b synchronous API must keep working unchanged.
      const syncResult: CoreLoadResult = MihomoCore.load('bundle-dir', 'safe-dir');
      expect(typeof syncResult.ok).assertEqual('boolean');
      expect(typeof MihomoCore.isAvailable()).assertEqual('boolean');
    });

    it('bootTimingLineCarriesNumericSubPhasesOnly', 0, () => {
      const line: string = formatBootTiming(sampleBootTiming());
      expect(line.indexOf('boot timing: ') === 0).assertTrue();
      // Every phase / sub-phase is present as a plain numeric field.
      expect(line.indexOf('config=101ms') >= 0).assertTrue();
      expect(line.indexOf('kernel=202ms') >= 0).assertTrue();
      expect(line.indexOf('ready=15ms') >= 0).assertTrue();
      expect(line.indexOf('applyTotal=55ms') >= 0).assertTrue();
      expect(line.indexOf('applyJoin=5ms') >= 0).assertTrue();
      expect(line.indexOf('verify=30ms') >= 0).assertTrue();
      expect(line.indexOf('probeWall=2100ms') >= 0).assertTrue();
      expect(line.indexOf('cfgInputs=61ms') >= 0).assertTrue();
      expect(line.indexOf('cfgChain=22ms') >= 0).assertTrue();
      expect(line.indexOf('cfgYaml=8ms') >= 0).assertTrue();
      expect(line.indexOf('cfgWrite=3ms') >= 0).assertTrue();
      expect(line.indexOf('fastGateOpen=123ms') >= 0).assertTrue();
      expect(line.indexOf('fastGate=1') >= 0).assertTrue();
      expect(line.indexOf('slot0=1') >= 0).assertTrue();
      expect(line.indexOf('total=999ms') >= 0).assertTrue();
      // Secret-safe: numeric fields and fixed ASCII keys only.
      expect(line.indexOf('://') >= 0).assertFalse();
      expect(line.indexOf('@') >= 0).assertFalse();
      expect(line.indexOf('http') >= 0).assertFalse();
    });

    it('bootTimingRendersUnopenedGateAsMinusOne', 0, () => {
      const sample: BootTimingSample = sampleBootTiming();
      sample.fastGate = false;
      sample.slot0 = false;
      sample.fastGateOpenMs = -1;
      sample.applyTotalMs = -1;
      const line: string = formatBootTiming(sample);
      expect(line.indexOf('fastGateOpen=-1ms') >= 0).assertTrue();
      expect(line.indexOf('applyTotal=-1ms') >= 0).assertTrue();
      expect(line.indexOf('fastGate=0') >= 0).assertTrue();
      expect(line.indexOf('slot0=0') >= 0).assertTrue();
    });

    it('emptyConfigBuildTimingIsAllZero', 0, () => {
      const timing: ConfigBuildTiming = emptyConfigBuildTiming();
      expect(timing.inputsMs).assertEqual(0);
      expect(timing.chainMs).assertEqual(0);
      expect(timing.yamlMs).assertEqual(0);
      expect(timing.writeMs).assertEqual(0);
    });
  });
}
