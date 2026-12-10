/**
 * ProxyLifecycleQueue.test.ets — rapid proxy switch lifecycle contract.
 *
 * Pins the production rules behind the user-reported
 * `内核未重启 / 代理启动失败 / stuck ERROR` race:
 *  - rapid bursts of 5+ transitions coalesce latest-wins with ZERO overlap
 *    (at most one executor in flight, only the newest same-lane intent runs);
 *  - a superseded transition is observable through `isSuperseded(seq)` so the
 *    coordinator can suppress stale failure toasts;
 *  - the queue cooperatively waits for a briefly busy kernel and retries a
 *    BUSY refusal exactly once instead of failing immediately;
 *  - ERROR / IDLE recovery policy for config saves and explicit enables;
 *  - MihomoCore rapid stop/start hardening policy (port-conflict retry,
 *    stop/start grace, structured non-throwing stop).
 *
 * Pure logic only: no device, no network, no real kernel boot.
 */

import { describe, it, expect } from '@ohos/hypium';
import { CoreOpResult, CoreStatusResult } from 'libmihomo.so';
import { ProxyRuntimeState } from '../main/ets/contracts/ProxyContracts';
import {
  defaultProxyLifecycleQueueOptions,
  PROXY_LANE_FILTER,
  PROXY_LANE_TOGGLE,
  ProxyLifecycleQueue,
  ProxyLifecycleQueueOptions,
  ProxyTransitionCompletion,
  ProxyTransitionOutcome,
  ProxyTransitionResult,
  proxyTransitionBusy,
  proxyTransitionDone
} from '../main/ets/app/ProxyLifecycleQueue';
import {
  ConfigApplyAction,
  isPortConflictError,
  KERNEL_START_RETRY_DELAY_MS,
  KERNEL_STOP_START_GRACE_MS,
  resolveConfigApplyAction,
  shouldRecoverRuntimeOnDemand,
  shouldRetryEnableAfterFailure,
  shouldRetryKernelStart
} from '../main/ets/proxy/core/ProxyRecoveryPolicy';
import { MihomoCore } from '../main/ets/proxy/core/MihomoCore';

/** Millisecond-scale timing so the suite stays fast and deterministic. */
function fastOptions(): ProxyLifecycleQueueOptions {
  const options: ProxyLifecycleQueueOptions = {
    idlePollMs: 1,
    idleBudgetMs: 120,
    busyRetryDelayMs: 1,
    maxBusyRetries: 1
  };
  return options;
}

/** A promise the test opens explicitly (blocked executor). */
class TestGate {
  private readonly promise: Promise<void>;
  private resolveFn: () => void = (): void => {
  };

  constructor() {
    this.promise = new Promise<void>((resolve: () => void): void => {
      this.resolveFn = resolve;
    });
  }

  wait(): Promise<void> {
    return this.promise;
  }

  open(): void {
    this.resolveFn();
  }
}

/** Records execution order + the maximum number of concurrent executors. */
class ExecutionProbe {
  readonly seqs: Array<number> = [];
  active: number = 0;
  maxActive: number = 0;

  enter(seq: number): void {
    this.active++;
    if (this.active > this.maxActive) {
      this.maxActive = this.active;
    }
    this.seqs.push(seq);
  }

  leave(): void {
    this.active--;
  }
}

export default function proxyLifecycleQueueTest() {
  describe('proxyLifecycleQueue', () => {

    it('coalescesSynchronousBurstToLatestWithoutOverlap', 0, async () => {
      const queue: ProxyLifecycleQueue =
        new ProxyLifecycleQueue((): boolean => false, fastOptions());
      const probe: ExecutionProbe = new ExecutionProbe();
      const executor = async (seq: number): Promise<ProxyTransitionResult> => {
        probe.enter(seq);
        // Yield once so a second executor would overlap if serialization broke.
        await Promise.resolve();
        probe.leave();
        return proxyTransitionDone();
      };
      const completions: Array<Promise<ProxyTransitionCompletion>> = [];
      for (let i = 0; i < 6; i++) {
        completions.push(queue.enqueue(PROXY_LANE_TOGGLE, 'burst-' + i.toString(), executor));
      }
      const settled: Array<ProxyTransitionCompletion> = await Promise.all(completions);
      // The first intent was dequeued before the burst finished, but it is
      // superseded by a pending same-lane successor and must not execute.
      expect(probe.seqs.length).assertEqual(1);
      expect(probe.seqs[0]).assertEqual(6);
      expect(probe.maxActive).assertEqual(1);
      for (let i = 0; i < 5; i++) {
        expect(settled[i].result.outcome).assertEqual(ProxyTransitionOutcome.SUPERSEDED);
      }
      expect(settled[5].result.outcome).assertEqual(ProxyTransitionOutcome.COMPLETED);
      expect(queue.isIdle()).assertTrue();
    });

    it('runningTransitionPlusBurstRunsOnlyFirstAndLatest', 0, async () => {
      const queue: ProxyLifecycleQueue =
        new ProxyLifecycleQueue((): boolean => false, fastOptions());
      const probe: ExecutionProbe = new ExecutionProbe();
      const started: TestGate = new TestGate();
      const release: TestGate = new TestGate();
      const first: Promise<ProxyTransitionCompletion> = queue.enqueue(
        PROXY_LANE_TOGGLE, 'first',
        async (seq: number): Promise<ProxyTransitionResult> => {
          probe.enter(seq);
          started.open();
          await release.wait();
          probe.leave();
          return proxyTransitionDone();
        });
      await started.wait();
      const rest: Array<Promise<ProxyTransitionCompletion>> = [];
      for (let i = 0; i < 5; i++) {
        rest.push(queue.enqueue(PROXY_LANE_TOGGLE, 'burst-' + i.toString(),
          async (seq: number): Promise<ProxyTransitionResult> => {
            probe.enter(seq);
            await Promise.resolve();
            probe.leave();
            return proxyTransitionDone();
          }));
      }
      release.open();
      const settled: Array<ProxyTransitionCompletion> =
        await Promise.all([first].concat(rest));
      // First (already running) + the latest pending intent only.
      expect(probe.seqs.length).assertEqual(2);
      expect(probe.seqs[0]).assertEqual(1);
      expect(probe.seqs[1]).assertEqual(6);
      expect(probe.maxActive).assertEqual(1);
      expect(settled[0].result.outcome).assertEqual(ProxyTransitionOutcome.COMPLETED);
      expect(settled[5].result.outcome).assertEqual(ProxyTransitionOutcome.COMPLETED);
    });

    it('laneSupersessionIgnoresUnrelatedBackgroundLanes', 0, async () => {
      const queue: ProxyLifecycleQueue =
        new ProxyLifecycleQueue((): boolean => false, fastOptions());
      const toggle: ProxyTransitionCompletion = await queue.enqueue(
        PROXY_LANE_TOGGLE, 'toggle',
        async (seq: number): Promise<ProxyTransitionResult> => proxyTransitionDone());
      // A background pool reload / heal in ANOTHER lane must not mark the
      // completed user toggle stale (its failure toast must still be honest).
      await queue.enqueue('pool-reload', 'pool',
        async (seq: number): Promise<ProxyTransitionResult> => proxyTransitionDone());
      expect(queue.isSuperseded(toggle.seq)).assertTrue();
      expect(queue.isSupersededInLane(PROXY_LANE_TOGGLE, toggle.seq)).assertFalse();
      const newerToggle: ProxyTransitionCompletion = await queue.enqueue(
        PROXY_LANE_TOGGLE, 'toggle-2',
        async (seq: number): Promise<ProxyTransitionResult> => proxyTransitionDone());
      expect(queue.isSupersededInLane(PROXY_LANE_TOGGLE, toggle.seq)).assertTrue();
      expect(queue.isSupersededInLane(PROXY_LANE_TOGGLE, newerToggle.seq)).assertFalse();
    });

    it('differentLanesAllExecuteSeriallyInOrder', 0, async () => {
      const queue: ProxyLifecycleQueue =
        new ProxyLifecycleQueue((): boolean => false, fastOptions());
      const probe: ExecutionProbe = new ExecutionProbe();
      const executor = async (seq: number): Promise<ProxyTransitionResult> => {
        probe.enter(seq);
        await Promise.resolve();
        probe.leave();
        return proxyTransitionDone();
      };
      const lanes: Array<string> = [PROXY_LANE_TOGGLE, PROXY_LANE_FILTER, 'chain-config'];
      const completions: Array<Promise<ProxyTransitionCompletion>> = [];
      for (let i = 0; i < lanes.length; i++) {
        completions.push(queue.enqueue(lanes[i], 'lane-' + i.toString(), executor));
      }
      await Promise.all(completions);
      // Distinct lanes are all preserved (never coalesced away) and run one
      // at a time in enqueue order.
      expect(probe.seqs.length).assertEqual(3);
      expect(probe.seqs[0]).assertEqual(1);
      expect(probe.seqs[1]).assertEqual(2);
      expect(probe.seqs[2]).assertEqual(3);
      expect(probe.maxActive).assertEqual(1);
    });

    it('supersededTransitionSuppressesStaleFailureToast', 0, async () => {
      const queue: ProxyLifecycleQueue =
        new ProxyLifecycleQueue((): boolean => false, fastOptions());
      const started: TestGate = new TestGate();
      const release: TestGate = new TestGate();
      let firstWouldToast: boolean = true;
      let secondWouldToast: boolean = false;
      const first: Promise<ProxyTransitionCompletion> = queue.enqueue(
        PROXY_LANE_TOGGLE, 'first',
        async (seq: number): Promise<ProxyTransitionResult> => {
          started.open();
          await release.wait();
          firstWouldToast = !queue.isSuperseded(seq);
          return proxyTransitionDone();
        });
      await started.wait();
      const second: Promise<ProxyTransitionCompletion> = queue.enqueue(
        PROXY_LANE_TOGGLE, 'second',
        async (seq: number): Promise<ProxyTransitionResult> => {
          secondWouldToast = !queue.isSuperseded(seq);
          return proxyTransitionDone();
        });
      release.open();
      await Promise.all([first, second]);
      // The older transition must stay silent; the newest intent reports.
      expect(firstWouldToast).assertFalse();
      expect(secondWouldToast).assertTrue();
    });

    it('cooperativelyWaitsForBusyManagerThenRuns', 0, async () => {
      let busy: boolean = true;
      let busyProbes: number = 0;
      const queue: ProxyLifecycleQueue = new ProxyLifecycleQueue((): boolean => {
        busyProbes++;
        return busy;
      }, fastOptions());
      let attempts: number = 0;
      const timer: number = setTimeout((): void => {
        busy = false;
      }, 20);
      const completion: ProxyTransitionCompletion = await queue.enqueue(
        PROXY_LANE_FILTER, 'wait-for-idle',
        async (seq: number): Promise<ProxyTransitionResult> => {
          attempts++;
          return proxyTransitionDone();
        });
      clearTimeout(timer);
      expect(attempts).assertEqual(1);
      expect(busyProbes > 1).assertTrue();
      expect(completion.result.outcome).assertEqual(ProxyTransitionOutcome.COMPLETED);
    });

    it('busyRefusalIsRetriedExactlyOnce', 0, async () => {
      const queue: ProxyLifecycleQueue =
        new ProxyLifecycleQueue((): boolean => false, fastOptions());
      let attempts: number = 0;
      const completion: ProxyTransitionCompletion = await queue.enqueue(
        PROXY_LANE_TOGGLE, 'busy-retry',
        async (seq: number): Promise<ProxyTransitionResult> => {
          attempts++;
          return attempts === 1 ? proxyTransitionBusy() : proxyTransitionDone();
        });
      expect(attempts).assertEqual(2);
      expect(completion.result.outcome).assertEqual(ProxyTransitionOutcome.COMPLETED);
    });

    it('permanentBusySurfacesAfterSingleRetry', 0, async () => {
      const queue: ProxyLifecycleQueue =
        new ProxyLifecycleQueue((): boolean => false, fastOptions());
      let attempts: number = 0;
      const completion: ProxyTransitionCompletion = await queue.enqueue(
        PROXY_LANE_TOGGLE, 'always-busy',
        async (seq: number): Promise<ProxyTransitionResult> => {
          attempts++;
          return proxyTransitionBusy();
        });
      // Initial attempt + exactly one retry, then an honest BUSY settlement.
      expect(attempts).assertEqual(2);
      expect(completion.result.outcome).assertEqual(ProxyTransitionOutcome.BUSY);
    });

    it('disposeRejectsPendingIntents', 0, async () => {
      const queue: ProxyLifecycleQueue =
        new ProxyLifecycleQueue((): boolean => false, fastOptions());
      const started: TestGate = new TestGate();
      const release: TestGate = new TestGate();
      const running: Promise<ProxyTransitionCompletion> = queue.enqueue(
        PROXY_LANE_TOGGLE, 'running',
        async (seq: number): Promise<ProxyTransitionResult> => {
          started.open();
          await release.wait();
          return proxyTransitionDone();
        });
      await started.wait();
      const pending: Promise<ProxyTransitionCompletion> = queue.enqueue(
        PROXY_LANE_FILTER, 'pending',
        async (seq: number): Promise<ProxyTransitionResult> => proxyTransitionDone());
      queue.dispose();
      const pendingSettled: ProxyTransitionCompletion = await pending;
      expect(pendingSettled.result.outcome).assertEqual(ProxyTransitionOutcome.SUPERSEDED);
      const afterDispose: ProxyTransitionCompletion = await queue.enqueue(
        PROXY_LANE_TOGGLE, 'after-dispose',
        async (seq: number): Promise<ProxyTransitionResult> => proxyTransitionDone());
      expect(afterDispose.result.outcome).assertEqual(ProxyTransitionOutcome.SUPERSEDED);
      release.open();
      const runningSettled: ProxyTransitionCompletion = await running;
      expect(runningSettled.result.outcome).assertEqual(ProxyTransitionOutcome.COMPLETED);
      expect(queue.isDisposed()).assertTrue();
    });

    it('transitionSequenceIsMonotonic', 0, async () => {
      const queue: ProxyLifecycleQueue =
        new ProxyLifecycleQueue((): boolean => false, fastOptions());
      const first: ProxyTransitionCompletion = await queue.enqueue(
        PROXY_LANE_TOGGLE, 'one',
        async (seq: number): Promise<ProxyTransitionResult> => proxyTransitionDone());
      const second: ProxyTransitionCompletion = await queue.enqueue(
        PROXY_LANE_FILTER, 'two',
        async (seq: number): Promise<ProxyTransitionResult> => proxyTransitionDone());
      expect(first.seq).assertEqual(1);
      expect(second.seq).assertEqual(2);
      expect(queue.latestTransitionSeq()).assertEqual(2);
      expect(queue.isSuperseded(first.seq)).assertTrue();
      expect(queue.isSuperseded(second.seq)).assertFalse();
    });

    it('defaultOptionsKeepOneBusyRetryAndBoundedIdleWait', 0, () => {
      const options: ProxyLifecycleQueueOptions = defaultProxyLifecycleQueueOptions();
      expect(options.maxBusyRetries).assertEqual(1);
      expect(options.idlePollMs > 0).assertTrue();
      expect(options.idleBudgetMs >= options.idlePollMs).assertTrue();
      expect(options.busyRetryDelayMs > 0).assertTrue();
    });
  });

  describe('proxyRecoveryPolicy', () => {

    it('configApplyRecoversErrorAndIdleButNotIntentionalDirect', 0, () => {
      // RUNNING: reload the kernel so the persisted config takes effect.
      expect(resolveConfigApplyAction(ProxyRuntimeState.RUNNING, true, false))
        .assertEqual(ConfigApplyAction.RESTART);
      // ERROR + proxy still required: actively boot (the stuck-ERROR fix).
      expect(resolveConfigApplyAction(ProxyRuntimeState.ERROR, true, false))
        .assertEqual(ConfigApplyAction.ENABLE);
      // IDLE + proxy still required: boot too (failed/absent acquisition).
      expect(resolveConfigApplyAction(ProxyRuntimeState.IDLE, true, false))
        .assertEqual(ConfigApplyAction.ENABLE);
      // Intentional DIRECT / policy-off: never override the user.
      expect(resolveConfigApplyAction(ProxyRuntimeState.ERROR, true, true))
        .assertEqual(ConfigApplyAction.NONE);
      expect(resolveConfigApplyAction(ProxyRuntimeState.ERROR, false, false))
        .assertEqual(ConfigApplyAction.NONE);
      expect(resolveConfigApplyAction(ProxyRuntimeState.IDLE, false, false))
        .assertEqual(ConfigApplyAction.NONE);
      // Transitional states belong to the running lifecycle op.
      expect(resolveConfigApplyAction(ProxyRuntimeState.STARTING, true, false))
        .assertEqual(ConfigApplyAction.NONE);
      expect(resolveConfigApplyAction(ProxyRuntimeState.STOPPING, true, false))
        .assertEqual(ConfigApplyAction.NONE);
    });

    it('recoverRuntimeOnlyWhenProxyIsStillRequired', 0, () => {
      expect(shouldRecoverRuntimeOnDemand(ProxyRuntimeState.ERROR, true, false)).assertTrue();
      expect(shouldRecoverRuntimeOnDemand(ProxyRuntimeState.IDLE, true, false)).assertTrue();
      expect(shouldRecoverRuntimeOnDemand(ProxyRuntimeState.RUNNING, true, false)).assertFalse();
      expect(shouldRecoverRuntimeOnDemand(ProxyRuntimeState.ERROR, false, false)).assertFalse();
      expect(shouldRecoverRuntimeOnDemand(ProxyRuntimeState.ERROR, true, true)).assertFalse();
    });

    it('enableRetryOnlyAfterErrorState', 0, () => {
      expect(shouldRetryEnableAfterFailure(ProxyRuntimeState.ERROR)).assertTrue();
      expect(shouldRetryEnableAfterFailure(ProxyRuntimeState.IDLE)).assertFalse();
      expect(shouldRetryEnableAfterFailure(ProxyRuntimeState.RUNNING)).assertFalse();
      expect(shouldRetryEnableAfterFailure(ProxyRuntimeState.STARTING)).assertFalse();
      expect(shouldRetryEnableAfterFailure(ProxyRuntimeState.STOPPING)).assertFalse();
    });

    it('portConflictStartGetsExactlyOneCleanRetry', 0, () => {
      expect(isPortConflictError('listen tcp 127.0.0.1:7890: bind: address already in use'))
        .assertTrue();
      expect(isPortConflictError('EADDRINUSE')).assertTrue();
      expect(isPortConflictError('Port In Use')).assertTrue();
      expect(isPortConflictError('kernel start failed: invalid config')).assertFalse();
      expect(isPortConflictError('')).assertFalse();
      expect(shouldRetryKernelStart('address already in use', 0)).assertTrue();
      expect(shouldRetryKernelStart('address already in use', 1)).assertFalse();
      expect(shouldRetryKernelStart('invalid config', 0)).assertFalse();
      expect(KERNEL_START_RETRY_DELAY_MS > 0).assertTrue();
      expect(KERNEL_STOP_START_GRACE_MS > 0).assertTrue();
    });

    it('rapidStopStartSurfaceStaysStructuredAndIdempotent', 0, () => {
      // stop() must never throw across the NAPI boundary and stays callable
      // repeatedly (the rapid-switch teardown path relies on this).
      const first: CoreOpResult = MihomoCore.stop();
      const second: CoreOpResult = MihomoCore.stop();
      expect(typeof first.ok).assertEqual('boolean');
      expect(typeof second.ok).assertEqual('boolean');
      const status: CoreStatusResult = MihomoCore.status();
      expect(typeof status.ok).assertEqual('boolean');
      expect(typeof MihomoCore.isAvailable()).assertEqual('boolean');
    });
  });
}
