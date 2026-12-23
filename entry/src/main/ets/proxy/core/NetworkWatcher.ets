/**
 * NetworkWatcher.ets — dual-channel network environment listener.
 *
 * Why a second watcher (on top of the reference ArkWeb-ChatGPT one):
 * the automation engine needs to know WHICH network the device is on
 * (Wi-Fi SSID vs cellular vs ethernet), not just that "a network came back".
 *
 * Channels:
 *  1. NetConnection (connection.createNetConnection): netAvailable /
 *     netCapabilitiesChange / netLost / netUnavailable — authoritative for
 *     "is there a default network and which bearer".
 *  2. wifiManager.on('wifiConnectionChange') — catches SSID switches between
 *     two remembered Wi-Fi networks that may not flip the default-net handle.
 *     Wrapped in try/catch: devices without Wi-Fi STA (or missing
 *     GET_WIFI_INFO permission) must not break the watcher.
 *
 * Event flow: raw system events -> queryCurrentEnvironment() -> asymmetric
 * debounce timer -> notify listeners ONLY when networkKey or online actually
 * changed. Forced refresh (refreshNow) bypasses the debounce.
 *
 * Asymmetric debounce (why): during a Wi-Fi <-> 5G handoff HarmonyOS often
 * emits `netLost` (no default net) 500-1000ms before `netAvailable(CELLULAR)`
 * arrives. A single short window would publish a spurious OFFLINE snapshot
 * mid-handoff, so transitions that END online are confirmed fast
 * (ONLINE_DEBOUNCE_MS) while transitions that END offline wait out a longer
 * grace window (OFFLINE_DEBOUNCE_MS). The choice is delegated to the pure
 * `classifyTransitionDebounceMs` in NetworkAutoRuleEngine.
 *
 * Delayed SSID stabilization: `netAvailable` for Wi-Fi can fire 200-500ms
 * before `getLinkedInfoSync()` reports the real SSID or stops returning the
 * previous one. Reused handles and unresolved identities use a stepped,
 * bounded confirmation; a new readable Wi-Fi identity uses the fast debounce.
 *
 * Debounce and the unknown-SSID retry share one timer. An independent,
 * one-shot read also catches an old but apparently valid SSID after a link
 * event, without extending either pending deadline.
 */

import { connection } from '@kit.NetworkKit';
import { wifiManager } from '@kit.ConnectivityKit';
import { appLogger } from '../../core/logging/SafeLogger';
import {
  NetworkEnvironmentSnapshot,
  NetworkTransportType
} from '../../contracts/NetworkAutomationContracts';
import {
  buildNetworkKey,
  classifyTransitionDebounceMs,
  isUnknownWifiSsid,
  normalizeSsid
} from './NetworkAutoRuleEngine';

/** Callback fired on a confirmed environment change (or forced refresh). */
export type NetworkEnvironmentListener = (env: NetworkEnvironmentSnapshot) => void;
export type NetworkTransitionListener = (reason?: string) => void;

/**
 * Debounce window for transitions that END online (incl. bearer switches).
 * Tightened 120 -> 50 ms: a Wi-Fi -> cellular handoff already pauses the
 * native ingress on the RAW event, so this window only delays publishing the
 * settled snapshot that starts the fast proxy boot.
 */
const ONLINE_DEBOUNCE_MS: number = 50;

/**
 * Grace window for transitions that END offline. Long enough to swallow the
 * 500-1000ms `netLost` gap HarmonyOS emits during a Wi-Fi <-> 5G handoff, so
 * the gap coalesces into `wifi:out world -> cellular` with no OFFLINE blip.
 */
const OFFLINE_DEBOUNCE_MS: number = 1200;

/** Delay before retrying an unreadable Wi-Fi SSID (once per transition). */
const SSID_RETRY_MS: number = 600;

/** Default upper bound for waiting on NET_CAPABILITY_VALIDATED (never infinite). */
const VALIDATION_WAIT_TIMEOUT_MS: number = 1000;
/** Caller overrides remain effective but cannot create an unbounded wait. */
const VALIDATION_WAIT_MAX_OVERRIDE_MS: number = 10000;
/** Brief stability window before accepting a freshly validated default network. */
const VALIDATION_SETTLE_MS: number = 50;
/** Poll cadence while a validation wait is active (events also wake it early). */
const VALIDATION_POLL_MS: number = 50;

/** Hard cap for bounded Wi-Fi identity confirmation (ms). */
const WIFI_SETTLE_RECHECK_MS: number = 300;
/** Elapsed offsets for re-polling a reused or unresolved Wi-Fi identity. */
const WIFI_CONFIRM_STEPS_MS: Array<number> = [80, 160, 280, 400, 500];

interface BearerProbe {
  transport: NetworkTransportType;
  ssid: string;
  online: boolean;
  probeError: string;
}

export class NetworkWatcher {
  private static netConnection: connection.NetConnection | null = null;
  private static wifiLink: ((status: number) => void) | null = null;
  private static wifiPower: ((status: number) => void) | null = null;
  private static wifiClosing: boolean = false;
  private static wifiPowerTimer: number = -1;
  private static listener: NetworkEnvironmentListener | null = null;
  private static lastWifiKey: string = '';
  private static pendingTimer: number = -1;
  private static pendingOfflineGrace: boolean = false;
  private static confirmingWifiId: number = 0;
  /** A full anonymous retry on this same handle already paid the settling delay. */
  private static settledAnonymousId: number = 0;
  /** The last name is suspect even if the OS retained its default handle. */
  private static recheckingWifiId: number = 0;
  private static hasDirectApproval: (() => boolean) | null = null;
  private static wifiSettleTimer: number = -1;
  private static wifiDisablingListener: NetworkTransitionListener | null = null;
  /** Last environment handed to listeners; used for change detection. */
  private static lastEnv: NetworkEnvironmentSnapshot | null = null;
  /** Serialized monotonic counter so late timers cannot fire stale snapshots. */
  private static pendingGeneration: number = 0;
  private static retryPending: boolean = false;
  private static evaluating: boolean = false;
  private static started: boolean = false;
  private static transitionListener: (() => void) | null = null;
  private static transitionPending: boolean = false;
  private static lastNetId: number = 0;
  private static observedId: number = 0;
  private static observedKey: string = '';
  private static observation: number = 0;
  private static readonly validatedByNetId: Map<number, boolean> = new Map<number, boolean>();
  private static validatedUpgradeNetId: number = 0;
  /** Waiters woken by netAvailable / netCapabilitiesChange / properties events. */
  private static readinessWaiters: Set<() => void> = new Set<() => void>();
  /** Net id + timestamp of the current uninterrupted validated observation. */
  private static validatedNetId: number = 0;
  private static validatedSinceAt: number = 0;
  private static registration: number = 0;
  private static burstAt: number = 0;
  private static wifiConfirmElapsedMs: number = 0;
  private static wifiConfirmStep: number = 0;
  private static wifiConfirmCandidateKey: string = '';
  private static wifiConfirmMatchingReads: number = 0;

  /** Start listening; idempotent, re-invocations only swap the listener. */
  static start(listener: NetworkEnvironmentListener, onTransition?: () => void,
    hasDirectApproval?: () => boolean, onWifiDisabling?: NetworkTransitionListener): void {
    NetworkWatcher.hasDirectApproval = hasDirectApproval ?? null;
    NetworkWatcher.listener = listener;
    NetworkWatcher.transitionListener = onTransition !== undefined ? onTransition : null;
    NetworkWatcher.wifiDisablingListener = onWifiDisabling ?? null;
    if (NetworkWatcher.started) {
      return;
    }
    NetworkWatcher.started = true;
    const registration: number = ++NetworkWatcher.registration;
    NetworkWatcher.lastEnv = NetworkWatcher.queryCurrentEnvironment();
    NetworkWatcher.lastWifiKey = NetworkWatcher.lastEnv.transport === NetworkTransportType.WIFI
      ? NetworkWatcher.lastEnv.networkKey : '';
    NetworkWatcher.lastNetId = NetworkWatcher.currentNetId();
    try {
      const net: connection.NetConnection = connection.createNetConnection();
      // Register the reference before register(): the callback is async, and
      // this reference blocks a second start() from double-registering.
      NetworkWatcher.netConnection = net;
      net.on('netAvailable', (handle: connection.NetHandle) => {
        if (registration !== NetworkWatcher.registration || NetworkWatcher.netConnection !== net) { return; }
        NetworkWatcher.isDefaultNetworkValidated();
        NetworkWatcher.handleSystemEvent();
        NetworkWatcher.notifyReadinessWaiters();
      });
      net.on('netCapabilitiesChange', (info: connection.NetCapabilityInfo) => {
        if (registration !== NetworkWatcher.registration || NetworkWatcher.netConnection !== net) { return; }
        if (info !== undefined && info !== null && info.netHandle !== undefined &&
          info.netHandle !== null && info.netCap !== undefined && info.netCap !== null) {
          NetworkWatcher.noteValidatedCapabilities(info.netHandle.netId, info.netCap);
        }
        NetworkWatcher.isDefaultNetworkValidated();
        NetworkWatcher.handleSystemEvent();
        NetworkWatcher.notifyReadinessWaiters();
      });
      // Safe subscription: some API levels / test doubles lack this event.
      try {
        net.on('netConnectionPropertiesChange', (info: connection.NetConnectionPropertyInfo) => {
          if (registration !== NetworkWatcher.registration || NetworkWatcher.netConnection !== net) { return; }
          NetworkWatcher.isDefaultNetworkValidated();
          NetworkWatcher.handleSystemEvent();
          NetworkWatcher.notifyReadinessWaiters();
        });
      } catch (propertiesError) {
        appLogger.warn('NetworkWatcher', 'netConnectionPropertiesChange unavailable ' +
          JSON.stringify(propertiesError));
      }
      net.on('netLost', (handle: connection.NetHandle) => {
        if (registration !== NetworkWatcher.registration || NetworkWatcher.netConnection !== net) { return; }
        const id: number = NetworkWatcher.currentNetId();
        if (handle && handle.netId > 0 && id > 0 && handle.netId !== id && id === NetworkWatcher.lastNetId &&
          !NetworkWatcher.transitionPending && NetworkWatcher.lastEnv !== null &&
          NetworkWatcher.queryCurrentEnvironment().networkKey === NetworkWatcher.lastEnv.networkKey) { return; }
        NetworkWatcher.handleSystemEvent(true);
      });
      net.on('netUnavailable', () => {
        if (registration !== NetworkWatcher.registration || NetworkWatcher.netConnection !== net) { return; }
        NetworkWatcher.handleSystemEvent(true);
      });
      net.register((err: Object) => {
        if (!err) {
          return;
        }
        if (registration !== NetworkWatcher.registration) {
          try {
            net.unregister(() => {});
          } catch (staleUnregisterError) {
            appLogger.warn('NetworkWatcher', 'stale netConnection unregister failed ' +
              JSON.stringify(staleUnregisterError));
          }
          return;
        }
        appLogger.warn('NetworkWatcher',
          'netConnection register failed ' + JSON.stringify(err));
        if (NetworkWatcher.netConnection === net) {
          NetworkWatcher.netConnection = null;
        }
        try {
          net.unregister(() => {});
        } catch (unregisterError) {
          // Never registered; nothing to undo.
        }
      });
    } catch (err) {
      // Missing GET_NETWORK_INFO permission or missing capability: degrade to
      // "wifi events only" instead of failing the whole watcher.
      appLogger.warn('NetworkWatcher',
        'netConnection init failed ' + JSON.stringify(err));
      NetworkWatcher.netConnection = null;
    }
    if (registration === NetworkWatcher.registration) { NetworkWatcher.registerWifiChannel(); }
  }

  /** Swap the change listener without touching system registrations. */
  static setListener(listener: NetworkEnvironmentListener): void {
    NetworkWatcher.listener = listener;
  }

  /** Stop all listeners and release system registrations. */
  static stop(): void {
    NetworkWatcher.registration++;
    NetworkWatcher.notifyReadinessWaiters();
    NetworkWatcher.started = false;
    NetworkWatcher.evaluating = false;
    NetworkWatcher.cancelPending();
    NetworkWatcher.cancelWifiSettleRecheck();
    NetworkWatcher.listener = null;
    NetworkWatcher.hasDirectApproval = null;
    NetworkWatcher.recheckingWifiId = 0;
    NetworkWatcher.transitionListener = null;
    NetworkWatcher.wifiDisablingListener = null;
    NetworkWatcher.transitionPending = false;
    NetworkWatcher.lastNetId = 0;
    NetworkWatcher.observedId = 0;
    NetworkWatcher.settledAnonymousId = 0;
    NetworkWatcher.observedKey = '';
    NetworkWatcher.validatedByNetId.clear();
    NetworkWatcher.validatedUpgradeNetId = 0;
    NetworkWatcher.validatedNetId = 0;
    NetworkWatcher.validatedSinceAt = 0;
    NetworkWatcher.observation++;
    NetworkWatcher.lastEnv = null;
    NetworkWatcher.lastWifiKey = '';
    const net: connection.NetConnection | null = NetworkWatcher.netConnection;
    NetworkWatcher.netConnection = null;
    if (net !== null) {
      try {
        net.unregister((err: Object) => {
          if (err) {
            appLogger.warn('NetworkWatcher',
              'netConnection unregister failed ' + JSON.stringify(err));
          }
        });
      } catch (err) {
        // Already unregistered or capability missing: nothing to undo.
      }
    }
    NetworkWatcher.unregisterWifiChannel();
  }

  /**
   * Query the environment synchronously from the system.
   * Never throws: failures degrade to OFFLINE/UNKNOWN with the error captured.
   */
  static queryCurrentEnvironment(): NetworkEnvironmentSnapshot {
    const probe: BearerProbe = NetworkWatcher.probeBearer();
    const now: number = Date.now();
    if (!probe.online) {
      return {
        transport: NetworkTransportType.OFFLINE,
        ssid: '',
        networkKey: buildNetworkKey(NetworkTransportType.OFFLINE, ''),
        online: false,
        detectedAt: now
      };
    }
    const key: string = buildNetworkKey(probe.transport, probe.ssid);
    return {
      transport: probe.transport,
      ssid: probe.ssid,
      networkKey: key,
      online: true,
      detectedAt: now
    };
  }

  /**
   * Force a re-query and notify subscribers even if nothing changed.
   * Used right after start() and by applyAutomationNow().
   */
  static refreshNow(): void {
    if (!NetworkWatcher.started || NetworkWatcher.evaluating) { return; }
    const env: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
    if (NetworkWatcher.wifiPowerTimer >= 0 && !env.online) { return; }
    if (NetworkWatcher.deferReusedWifi(env)) { return; }
    NetworkWatcher.cancelPending();
    NetworkWatcher.evaluateAndNotify(true, false);
  }

  // --------------------------------------------------------------------------
  // internals
  // --------------------------------------------------------------------------

  static currentNetId(): number {
    try {
      return connection.getDefaultNetSync().netId;
    } catch (err) {
      return 0;
    }
  }

  static currentDefaultValidated(): boolean {
    const id: number = NetworkWatcher.currentNetId();
    return id > 0 && NetworkWatcher.validatedByNetId.get(id) === true;
  }

  /**
   * Live check of NET_CAPABILITY_VALIDATED on the current default network.
   * Falls back to the last observed map entry when a platform/test double does
   * not expose capability details. Tracks how long validation stayed true so
   * waiters can require a brief settle instead of trusting a single frame.
   */
  static isDefaultNetworkValidated(): boolean {
    try {
      const handle: connection.NetHandle = connection.getDefaultNetSync();
      if (handle === undefined || handle === null || handle.netId === undefined || handle.netId <= 0) {
        return false;
      }
      const caps: connection.NetCapabilities = connection.getNetCapabilitiesSync(handle);
      const state: boolean | undefined = NetworkWatcher.validatedCapabilityState(caps);
      if (state === undefined) {
        return NetworkWatcher.validatedByNetId.get(handle.netId) === true;
      }
      const previous: boolean | undefined = NetworkWatcher.validatedByNetId.get(handle.netId);
      if (previous === false && state) {
        NetworkWatcher.validatedUpgradeNetId = handle.netId;
      }
      NetworkWatcher.validatedByNetId.set(handle.netId, state);
      if (state) {
        NetworkWatcher.markValidatedSince(handle.netId);
      } else {
        NetworkWatcher.clearValidatedSince(handle.netId);
      }
      return state;
    } catch (err) {
      return NetworkWatcher.currentDefaultValidated();
    }
  }

  /**
   * Wait (bounded, default 1000 ms) until the current default network reports
   * NET_CAPABILITY_VALIDATED and stays validated for a brief settle window.
   * Wakes early on netAvailable / netCapabilitiesChange /
   * netConnectionPropertiesChange events, returns false on timeout, abort or
   * watcher stop, and never waits indefinitely.
   */
  static waitForDefaultNetworkValidation(timeoutMs?: number,
    shouldAbort?: () => boolean): Promise<boolean> {
    const requested: number = timeoutMs === undefined || !Number.isFinite(timeoutMs)
      ? VALIDATION_WAIT_TIMEOUT_MS
      : Math.min(VALIDATION_WAIT_MAX_OVERRIDE_MS, Math.max(0, Math.floor(timeoutMs)));
    const registration: number = NetworkWatcher.registration;
    const deadline: number = Date.now() + requested;
    const prevalidated: boolean = NetworkWatcher.currentDefaultValidated();
    return new Promise<boolean>((resolve: (ready: boolean) => void): void => {
      let timer: number = -1;
      let finished: boolean = false;
      let timedOut: boolean = false;
      let settleFired: boolean = false;
      let wake: () => void = (): void => {};
      const finish = (ready: boolean): void => {
        if (finished) { return; }
        finished = true;
        NetworkWatcher.readinessWaiters.delete(wake);
        if (timer >= 0) { clearTimeout(timer); timer = -1; }
        resolve(ready);
      };
      const aborted = (): boolean => {
        if (registration !== NetworkWatcher.registration) { return true; }
        if (shouldAbort === undefined) { return false; }
        try {
          return shouldAbort();
        } catch (err) {
          return true;
        }
      };
      const schedule = (delay: number, settleTimer: boolean = false): void => {
        if (finished) { return; }
        if (timer >= 0) { clearTimeout(timer); timer = -1; }
        const wait: number = Math.max(1, Math.floor(delay));
        const firesAtDeadline: boolean = Date.now() + wait >= deadline;
        timer = setTimeout((): void => {
          timer = -1;
          if (finished) { return; }
          if (firesAtDeadline) { timedOut = true; }
          if (settleTimer) { settleFired = true; }
          check();
        }, wait);
      };
      const check = (): void => {
        if (finished) { return; }
        if (aborted()) { finish(false); return; }
        const now: number = Date.now();
        const expired: boolean = timedOut || now >= deadline;
        if (NetworkWatcher.isDefaultNetworkValidated()) {
          const currentId: number = NetworkWatcher.currentNetId();
          if (NetworkWatcher.validatedNetId !== currentId || NetworkWatcher.validatedSinceAt <= 0) {
            NetworkWatcher.markValidatedSince(currentId);
          }
          const sinceAt: number = NetworkWatcher.validatedSinceAt > 0
            ? NetworkWatcher.validatedSinceAt : now;
          const stableFor: number = now - sinceAt;
          if (prevalidated || stableFor >= VALIDATION_SETTLE_MS || settleFired) {
            finish(true);
            return;
          }
          if (expired) {
            // Still validated at the end of the wait window: accept it.
            finish(true);
            return;
          }
          const settleRemaining: number = Math.max(1, VALIDATION_SETTLE_MS - stableFor);
          const remaining: number = Math.max(1, deadline - now);
          schedule(Math.min(settleRemaining, remaining), settleRemaining <= remaining);
          return;
        }
        if (expired) { finish(false); return; }
        const remaining: number = Math.max(1, deadline - now);
        schedule(Math.min(VALIDATION_POLL_MS, remaining));
      };
      wake = (): void => {
        if (finished) { return; }
        if (timer >= 0) { clearTimeout(timer); timer = -1; }
        check();
      };
      NetworkWatcher.readinessWaiters.add(wake);
      check();
    });
  }

  private static notifyReadinessWaiters(): void {
    const waiters: Array<() => void> = [];
    NetworkWatcher.readinessWaiters.forEach((waiter: () => void): void => { waiters.push(waiter); });
    waiters.forEach((waiter: () => void): void => { waiter(); });
  }

  /** Evaluate NET_CAPABILITY_VALIDATED (and not still checking connectivity). */
  private static validatedCapabilityState(caps: connection.NetCapabilities | undefined): boolean | undefined {
    if (caps === undefined || caps === null) { return undefined; }
    const networkCaps: Array<connection.NetCap> | undefined = caps.networkCap;
    if (networkCaps === undefined) { return undefined; }
    // Documented SDK enum values; overridden by connection.NetCap when present.
    let validatedCap: number = 16;
    let checkingCap: number = 31;
    try {
      const configuredValidated: number | undefined =
        connection.NetCap.NET_CAPABILITY_VALIDATED as number | undefined;
      if (typeof configuredValidated === 'number') { validatedCap = configuredValidated; }
      const configuredChecking: number | undefined =
        connection.NetCap.NET_CAPABILITY_CHECKING_CONNECTIVITY as number | undefined;
      if (configuredChecking !== undefined) { checkingCap = configuredChecking; }
    } catch (err) {
      // Older SDKs / test doubles may omit the enum object.
    }
    let validated: boolean = false;
    let checking: boolean = false;
    for (let i = 0; i < networkCaps.length; i++) {
      const cap: number = networkCaps[i] as number;
      if (cap === validatedCap) { validated = true; }
      if (cap === checkingCap) { checking = true; }
    }
    return validated && !checking;
  }

  private static noteValidatedCapabilities(handleId: number,
    caps: connection.NetCapabilities | undefined): void {
    if (handleId <= 0) { return; }
    const state: boolean | undefined = NetworkWatcher.validatedCapabilityState(caps);
    if (state === undefined) { return; }
    const previous: boolean | undefined = NetworkWatcher.validatedByNetId.get(handleId);
    if (previous === false && state) {
      NetworkWatcher.validatedUpgradeNetId = handleId;
    }
    NetworkWatcher.validatedByNetId.set(handleId, state);
    if (state) {
      NetworkWatcher.markValidatedSince(handleId);
    } else {
      NetworkWatcher.clearValidatedSince(handleId);
    }
  }

  private static markValidatedSince(netId: number): void {
    if (netId <= 0) { return; }
    if (NetworkWatcher.validatedNetId !== netId) {
      NetworkWatcher.validatedNetId = netId;
      NetworkWatcher.validatedSinceAt = Date.now();
    } else if (NetworkWatcher.validatedSinceAt <= 0) {
      NetworkWatcher.validatedSinceAt = Date.now();
    }
  }

  private static clearValidatedSince(netId: number): void {
    if (NetworkWatcher.validatedNetId === netId) {
      NetworkWatcher.validatedNetId = 0;
      NetworkWatcher.validatedSinceAt = 0;
    }
  }

  /** A -> B -> A can collapse to one notification, but a manual exception
   * must expire on B even when the handle of A is immediately reused. */
  static observeIdentity(id: number, key: string): number {
    if (id !== NetworkWatcher.observedId || key !== NetworkWatcher.observedKey) {
      if (id !== NetworkWatcher.observedId) {
        NetworkWatcher.settledAnonymousId = 0;
        // A rapid A-B-A can already have armed a fresh check for the returning A.
        if (NetworkWatcher.recheckingWifiId !== id) { NetworkWatcher.recheckingWifiId = 0; }
      }
      NetworkWatcher.observedId = id;
      NetworkWatcher.observedKey = key;
      NetworkWatcher.observation++;
    }
    return NetworkWatcher.observation;
  }

  private static suspendIfChanged(env: NetworkEnvironmentSnapshot, forceBarrier: boolean): boolean {
    const id: number = NetworkWatcher.currentNetId();
    NetworkWatcher.observeIdentity(id, env.networkKey);
    const previous: NetworkEnvironmentSnapshot | null = NetworkWatcher.lastEnv;
    const changed: boolean = forceBarrier || previous === null ||
      env.networkKey !== previous.networkKey || env.online !== previous.online ||
      id !== NetworkWatcher.lastNetId;
    if (changed && !NetworkWatcher.transitionPending) {
      NetworkWatcher.transitionPending = true;
      // A delayed SSID read can be the first evidence of a new route.
      const suspend: (() => void) | null = NetworkWatcher.transitionListener;
      if (suspend !== null) {
        suspend();
      }
    }
    return changed;
  }

  /**
   * The default handle and Wi-Fi metadata come from different system services.
   * A resume or an explicit policy command can see the new handle before any
   * network callback. Use the same bounded confirmation for all three paths.
   */
  static deferReusedWifi(env: NetworkEnvironmentSnapshot, confirmedId: number = 0,
    recheckAssociation: boolean = false): boolean {
    if (!NetworkWatcher.started || env.transport !== NetworkTransportType.WIFI) { return false; }
    const id: number = NetworkWatcher.currentNetId();
    if (id <= 0 || id === confirmedId) { return false; }
    const confirming: boolean = id === NetworkWatcher.confirmingWifiId && NetworkWatcher.pendingTimer >= 0;
    if (confirming) {
      if (env.networkKey !== NetworkWatcher.wifiConfirmCandidateKey) {
        NetworkWatcher.wifiConfirmCandidateKey = env.networkKey;
        NetworkWatcher.wifiConfirmMatchingReads = 0;
      }
      return true;
    }
    const confirmedNewWifi: boolean = env.online && !isUnknownWifiSsid(env.ssid) &&
      env.networkKey !== NetworkWatcher.lastWifiKey && id !== NetworkWatcher.lastNetId;
    if (!recheckAssociation && confirmedNewWifi) { return false; }
    if (!recheckAssociation && !isUnknownWifiSsid(env.ssid) && env.networkKey === NetworkWatcher.lastWifiKey &&
      id === NetworkWatcher.lastNetId && NetworkWatcher.recheckingWifiId !== id &&
      NetworkWatcher.lastEnv?.networkKey === env.networkKey) { return false; }
    if (!recheckAssociation && isUnknownWifiSsid(env.ssid) && NetworkWatcher.lastEnv !== null &&
      isUnknownWifiSsid(NetworkWatcher.lastEnv.ssid) && env.networkKey === NetworkWatcher.lastEnv.networkKey &&
      id === NetworkWatcher.lastNetId && NetworkWatcher.recheckingWifiId !== id) { return false; }
    const registration: number = NetworkWatcher.registration;
    const generation: number = NetworkWatcher.pendingGeneration;
    NetworkWatcher.suspendIfChanged(env, true);
    if (registration !== NetworkWatcher.registration || generation !== NetworkWatcher.pendingGeneration ||
      !NetworkWatcher.started) { return true; }
    NetworkWatcher.cancelPending();
    NetworkWatcher.confirmingWifiId = id;
    NetworkWatcher.burstAt = Date.now();
    NetworkWatcher.wifiConfirmElapsedMs = 0;
    NetworkWatcher.wifiConfirmStep = 0;
    NetworkWatcher.wifiConfirmCandidateKey = env.networkKey;
    NetworkWatcher.wifiConfirmMatchingReads = 0;
    NetworkWatcher.armWifiConfirmationTimer();
    return true;
  }

  /** A confirmed bearer switch preempts a stale Wi-Fi timer, even without a callback. */
  static reconcileWifi(env: NetworkEnvironmentSnapshot): boolean {
    if (NetworkWatcher.deferReusedWifi(env)) { return true; }
    if (NetworkWatcher.confirmingWifiId <= 0) { return false; }
    NetworkWatcher.refreshNow();
    return true;
  }

  private static handleSystemEvent(forceBarrier: boolean = false, wifiEvent: boolean = false,
    recheck: boolean = false): void {
    const generation: number = NetworkWatcher.pendingGeneration;
    const env: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
    const id: number = NetworkWatcher.currentNetId();
    const previous: NetworkEnvironmentSnapshot | null = NetworkWatcher.lastEnv;
    // A connection signal can precede the SSID update. Hold an approved
    // direct route, but leave an unchanged verified proxy stream alone.
    const direct: (() => boolean) | null = NetworkWatcher.hasDirectApproval;
    const sameHandle: boolean = id > 0 && id === NetworkWatcher.lastNetId &&
      env.transport === NetworkTransportType.WIFI && previous !== null &&
      previous.transport === NetworkTransportType.WIFI && !isUnknownWifiSsid(previous.ssid);
    const returning: boolean = NetworkWatcher.transitionPending && id !== NetworkWatcher.observedId;
    const suspect: boolean = sameHandle && (returning || env.networkKey !== previous?.networkKey ||
      (wifiEvent && direct !== null && direct()));
    const firstCheck: boolean = suspect && NetworkWatcher.recheckingWifiId !== id;
    if (firstCheck) { NetworkWatcher.recheckingWifiId = id; }
    const changed: boolean = NetworkWatcher.suspendIfChanged(env, forceBarrier || suspect);
    // The synchronous barrier can stop, restart or force-refresh the watcher.
    if (!NetworkWatcher.started || generation !== NetworkWatcher.pendingGeneration) { return; }
    if (NetworkWatcher.pendingOfflineGrace && NetworkWatcher.isFreshOnlineBearerSwap(env, id, previous)) {
      // The barrier above is deliberately first: fail-closed ingress suspension
      // must be visible before a stale OFFLINE grace timer is discarded. The
      // capability-confirmed replacement is usable now, so publishing it on
      // this path avoids carrying the old 1200 ms timer through the handoff.
      NetworkWatcher.cancelPending();
      NetworkWatcher.cancelWifiSettleRecheck();
      NetworkWatcher.evaluateAndNotify(false, false);
      return;
    }
    if (!firstCheck && NetworkWatcher.deferReusedWifi(env, 0, wifiEvent && sameHandle)) { return; }
    if (NetworkWatcher.confirmingWifiId > 0) {
      NetworkWatcher.cancelPending();
    }
    if (recheck) {
      // An outstanding debounce/retry already reads the live environment.
      if (changed && NetworkWatcher.pendingTimer < 0) {
        NetworkWatcher.scheduleFire(env.online, NetworkWatcher.isResolvedWifiFastPath(env),
          NetworkWatcher.isUnresolvedWifiSettlePath(env));
      }
      return;
    }
    if (!NetworkWatcher.retryPending || env.transport !== NetworkTransportType.WIFI ||
      !isUnknownWifiSsid(env.ssid)) {
      NetworkWatcher.scheduleFire(env.online, NetworkWatcher.isResolvedWifiFastPath(env),
        NetworkWatcher.isUnresolvedWifiSettlePath(env));
    }
    if (env.transport === NetworkTransportType.WIFI &&
      (NetworkWatcher.transitionPending || isUnknownWifiSsid(env.ssid))) {
      NetworkWatcher.scheduleWifiSettleRecheck();
    }
  }

  /**
   * Recognize only a fresh, capability-confirmed Wi-Fi <-> cellular swap.
   * Unknown Wi-Fi identities stay on the normal settle path so direct mode
   * cannot be approved before the SSID has stabilized.
   */
  private static isFreshOnlineBearerSwap(env: NetworkEnvironmentSnapshot, id: number,
    previous: NetworkEnvironmentSnapshot | null): boolean {
    if (!env.online || id <= 0 || previous === null || !previous.online || id === NetworkWatcher.lastNetId) {
      return false;
    }
    const wifiToCellular: boolean = previous.transport === NetworkTransportType.WIFI &&
      env.transport === NetworkTransportType.CELLULAR;
    const cellularToWifi: boolean = previous.transport === NetworkTransportType.CELLULAR &&
      env.transport === NetworkTransportType.WIFI && !isUnknownWifiSsid(env.ssid);
    return wifiToCellular || cellularToWifi;
  }

  /**
   * Debounced evaluation: rapid flaps coalesce into one snapshot query after
   * the LAST raw event. The window length is asymmetric — see
   * classifyTransitionDebounceMs — so a handoff's offline gap is absorbed
   * while genuine online arrivals are confirmed fast.
   */
  private static isResolvedWifiFastPath(env: NetworkEnvironmentSnapshot): boolean {
    return env.online && env.transport === NetworkTransportType.WIFI &&
      !isUnknownWifiSsid(env.ssid) && env.networkKey !== NetworkWatcher.lastWifiKey &&
      NetworkWatcher.currentNetId() !== NetworkWatcher.lastNetId;
  }

  private static isUnresolvedWifiSettlePath(env: NetworkEnvironmentSnapshot): boolean {
    return env.online && env.transport === NetworkTransportType.WIFI &&
      !NetworkWatcher.isResolvedWifiFastPath(env) &&
      (NetworkWatcher.transitionPending || isUnknownWifiSsid(env.ssid));
  }

  private static scheduleFire(nextOnline: boolean, resolvedWifiFastPath: boolean = false,
    unresolvedWifiSettlePath: boolean = false): void {
    const now: number = Date.now();
    if (NetworkWatcher.burstAt === 0) { NetworkWatcher.burstAt = now; }
    const prevOnline: boolean = NetworkWatcher.lastEnv !== null
      ? NetworkWatcher.lastEnv.online : true;
    const delay: number = resolvedWifiFastPath ? ONLINE_DEBOUNCE_MS : unresolvedWifiSettlePath
      ? WIFI_SETTLE_RECHECK_MS
      : classifyTransitionDebounceMs(prevOnline, nextOnline, ONLINE_DEBOUNCE_MS, OFFLINE_DEBOUNCE_MS);
    const remaining: number = OFFLINE_DEBOUNCE_MS - (now - NetworkWatcher.burstAt);
    NetworkWatcher.armTimer(Math.min(delay, Math.max(0, remaining)), false, !nextOnline);
  }

  private static evaluateAndNotify(forced: boolean, retried: boolean, confirmedId: number = 0): void {
    if (!NetworkWatcher.started || NetworkWatcher.evaluating) { return; }
    const registration: number = NetworkWatcher.registration;
    NetworkWatcher.evaluating = true;
    try {
      const env: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
      NetworkWatcher.suspendIfChanged(env, false);
      if (registration !== NetworkWatcher.registration || !NetworkWatcher.started) { return; }
      // The former SSID can first appear at the 80 ms read, even when the
      // raw event was anonymous. Only the matching 500 ms read confirms it.
      if (NetworkWatcher.deferReusedWifi(env, confirmedId,
        env.transport === NetworkTransportType.WIFI && isUnknownWifiSsid(env.ssid))) { return; }
      if (retried && env.transport === NetworkTransportType.WIFI && isUnknownWifiSsid(env.ssid)) {
        NetworkWatcher.settledAnonymousId = NetworkWatcher.currentNetId();
      }
      NetworkWatcher.publish(env, forced);
    } finally {
      if (registration === NetworkWatcher.registration) { NetworkWatcher.evaluating = false; }
    }
  }

  private static armTimer(delay: number, retry: boolean, offlineGrace: boolean = false): void {
    const generation: number = ++NetworkWatcher.pendingGeneration;
    if (NetworkWatcher.pendingTimer >= 0) { clearTimeout(NetworkWatcher.pendingTimer); }
    NetworkWatcher.retryPending = retry;
    NetworkWatcher.pendingOfflineGrace = offlineGrace;
    NetworkWatcher.pendingTimer = setTimeout(() => {
      if (generation !== NetworkWatcher.pendingGeneration || !NetworkWatcher.started) { return; }
      NetworkWatcher.pendingGeneration++;
      NetworkWatcher.pendingTimer = -1;
      NetworkWatcher.retryPending = false;
      NetworkWatcher.pendingOfflineGrace = false;
      NetworkWatcher.burstAt = 0;
      const confirming: number = NetworkWatcher.confirmingWifiId;
      NetworkWatcher.confirmingWifiId = 0;
      if (confirming > 0 && confirming !== NetworkWatcher.currentNetId()) {
        NetworkWatcher.handleSystemEvent();
        return;
      }
      NetworkWatcher.evaluateAndNotify(false, retry, confirming);
    }, delay);
  }

  /** Re-poll a reused Wi-Fi association at bounded elapsed offsets. */
  private static armWifiConfirmationTimer(): void {
    const step: number = NetworkWatcher.wifiConfirmStep;
    const target: number = WIFI_CONFIRM_STEPS_MS[Math.min(step, WIFI_CONFIRM_STEPS_MS.length - 1)];
    const elapsed: number = NetworkWatcher.wifiConfirmElapsedMs;
    const delay: number = Math.max(0, target - elapsed);
    const generation: number = ++NetworkWatcher.pendingGeneration;
    if (NetworkWatcher.pendingTimer >= 0) { clearTimeout(NetworkWatcher.pendingTimer); }
    NetworkWatcher.retryPending = true;
    NetworkWatcher.pendingOfflineGrace = false;
    NetworkWatcher.pendingTimer = setTimeout((): void => {
      if (generation !== NetworkWatcher.pendingGeneration || !NetworkWatcher.started) { return; }
      NetworkWatcher.pendingGeneration++;
      NetworkWatcher.pendingTimer = -1;
      NetworkWatcher.retryPending = false;
      const confirming: number = NetworkWatcher.confirmingWifiId;
      if (confirming <= 0) { return; }
      NetworkWatcher.wifiConfirmElapsedMs += delay;
      const env: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
      const currentId: number = NetworkWatcher.currentNetId();
      if (currentId !== confirming) {
        NetworkWatcher.cancelWifiSettleRecheck();
        NetworkWatcher.resetWifiConfirmation();
        NetworkWatcher.handleSystemEvent();
        return;
      }
      const candidateChanged: boolean = env.networkKey !== NetworkWatcher.wifiConfirmCandidateKey;
      if (candidateChanged) {
        NetworkWatcher.wifiConfirmCandidateKey = env.networkKey;
        NetworkWatcher.wifiConfirmMatchingReads = 0;
        if (env.online && !isUnknownWifiSsid(env.ssid) &&
          env.networkKey !== NetworkWatcher.lastWifiKey && currentId !== NetworkWatcher.lastNetId) {
          NetworkWatcher.cancelWifiSettleRecheck();
          NetworkWatcher.resetWifiConfirmation();
          NetworkWatcher.evaluateAndNotify(false, false, confirming);
          return;
        }
      }
      if (NetworkWatcher.wifiConfirmElapsedMs > 0 && !isUnknownWifiSsid(env.ssid) &&
        !candidateChanged) {
        NetworkWatcher.wifiConfirmMatchingReads++;
      } else if (isUnknownWifiSsid(env.ssid)) {
        NetworkWatcher.wifiConfirmMatchingReads = 0;
      }
      if (NetworkWatcher.wifiConfirmMatchingReads >= 2) {
        NetworkWatcher.cancelWifiSettleRecheck();
        NetworkWatcher.resetWifiConfirmation();
        NetworkWatcher.evaluateAndNotify(false, false, confirming);
        return;
      }
      if (NetworkWatcher.wifiConfirmStep >= WIFI_CONFIRM_STEPS_MS.length - 1) {
        NetworkWatcher.resetWifiConfirmation();
        const unresolved: NetworkEnvironmentSnapshot = {
          transport: NetworkTransportType.WIFI,
          ssid: '',
          networkKey: buildNetworkKey(NetworkTransportType.WIFI, ''),
          online: true,
          detectedAt: Date.now()
        };
        NetworkWatcher.publish(unresolved, false);
        return;
      }
      NetworkWatcher.wifiConfirmStep++;
      NetworkWatcher.armWifiConfirmationTimer();
    }, delay);
  }

  private static resetWifiConfirmation(): void {
    NetworkWatcher.confirmingWifiId = 0;
    NetworkWatcher.wifiConfirmElapsedMs = 0;
    NetworkWatcher.wifiConfirmStep = 0;
    NetworkWatcher.wifiConfirmCandidateKey = '';
    NetworkWatcher.wifiConfirmMatchingReads = 0;
  }

  private static cancelPending(): void {
    NetworkWatcher.resetWifiConfirmation();
    NetworkWatcher.pendingGeneration++;
    if (NetworkWatcher.pendingTimer >= 0) { clearTimeout(NetworkWatcher.pendingTimer); }
    NetworkWatcher.pendingTimer = -1;
    NetworkWatcher.retryPending = false;
    NetworkWatcher.pendingOfflineGrace = false;
    NetworkWatcher.burstAt = 0;
  }

  /** Re-read once after Wi-Fi callbacks, including when the first read is stale. */
  private static scheduleWifiSettleRecheck(): void {
    const registration: number = NetworkWatcher.registration;
    if (NetworkWatcher.wifiSettleTimer >= 0) { clearTimeout(NetworkWatcher.wifiSettleTimer); }
    const timer: number = setTimeout((): void => {
      if (registration !== NetworkWatcher.registration || !NetworkWatcher.started ||
        timer !== NetworkWatcher.wifiSettleTimer) { return; }
      NetworkWatcher.wifiSettleTimer = -1;
      NetworkWatcher.handleSystemEvent(false, false, true);
    }, WIFI_SETTLE_RECHECK_MS);
    NetworkWatcher.wifiSettleTimer = timer;
  }

  private static cancelWifiSettleRecheck(): void {
    if (NetworkWatcher.wifiSettleTimer >= 0) { clearTimeout(NetworkWatcher.wifiSettleTimer); }
    NetworkWatcher.wifiSettleTimer = -1;
  }

  /** Emit the snapshot to the listener when it represents a real change. */
  private static publish(env: NetworkEnvironmentSnapshot, forced: boolean): void {
    NetworkWatcher.recheckingWifiId = 0;
    const prev: NetworkEnvironmentSnapshot | null = NetworkWatcher.lastEnv;
    const currentId: number = NetworkWatcher.currentNetId();
    const validationUpgrade: boolean = env.online && NetworkWatcher.validatedUpgradeNetId === currentId;
    if (NetworkWatcher.validatedUpgradeNetId > 0 && !validationUpgrade) {
      NetworkWatcher.validatedUpgradeNetId = 0;
    }
    if (!forced && !NetworkWatcher.transitionPending && prev !== null &&
      prev.networkKey === env.networkKey && prev.online === env.online &&
        currentId === NetworkWatcher.lastNetId && !validationUpgrade) {
      // Nothing actually changed; keep lastEnv.detectedAt fresh but stay quiet.
      NetworkWatcher.lastEnv = env;
      return;
    }
    NetworkWatcher.lastEnv = env;
    if (env.transport === NetworkTransportType.WIFI && !isUnknownWifiSsid(env.ssid)) {
      NetworkWatcher.lastWifiKey = env.networkKey;
      NetworkWatcher.settledAnonymousId = 0;
    }
    NetworkWatcher.lastNetId = currentId;
    NetworkWatcher.transitionPending = false;
    if (validationUpgrade) { NetworkWatcher.validatedUpgradeNetId = 0; }
    const listener: NetworkEnvironmentListener | null = NetworkWatcher.listener;
    if (listener === null) {
      return;
    }
    try {
      listener(env);
    } catch (err) {
      // A throwing listener must not break the watcher loop.
      appLogger.error('NetworkWatcher', 'listener exception ' + JSON.stringify(err));
    }
  }

  /**
   * Inspect the default network's bearer types and (for Wi-Fi) the SSID.
   * All queries are sync APIs with fallbacks — see SDK docs for
   * getDefaultNetSync / getNetCapabilitiesSync / getLinkedInfoSync.
   */
  private static probeBearer(): BearerProbe {
    const offline: BearerProbe = {
      transport: NetworkTransportType.OFFLINE,
      ssid: '',
      online: false,
      probeError: ''
    };
    let handle: connection.NetHandle;
    try {
      handle = connection.getDefaultNetSync();
    } catch (err) {
      const fail: BearerProbe = offline;
      fail.probeError = 'getDefaultNetSync failed: ' + JSON.stringify(err);
      return fail;
    }
    if (handle === undefined || handle === null || handle.netId === 0) {
      return offline;
    }
    let caps: connection.NetCapabilities;
    try {
      caps = connection.getNetCapabilitiesSync(handle);
    } catch (err) {
      const fail: BearerProbe = offline;
      fail.probeError = 'getNetCapabilitiesSync failed: ' + JSON.stringify(err);
      return fail;
    }
    if (caps === undefined || caps === null) {
      return offline;
    }
    const validatedState: boolean | undefined = NetworkWatcher.validatedCapabilityState(caps);
    const validated: boolean = validatedState === true;
    const previousValidation: boolean | undefined = NetworkWatcher.validatedByNetId.get(handle.netId);
    if (previousValidation === false && validated) {
      NetworkWatcher.validatedUpgradeNetId = handle.netId;
    }
    if (validatedState !== undefined) {
      NetworkWatcher.validatedByNetId.set(handle.netId, validated);
    }
    if (validated) {
      NetworkWatcher.markValidatedSince(handle.netId);
    } else {
      NetworkWatcher.clearValidatedSince(handle.netId);
    }
    const bearers: Array<connection.NetBearType> = caps.bearerTypes;
    if (bearers === undefined || bearers.length === 0) {
      const unknown: BearerProbe = {
        transport: NetworkTransportType.UNKNOWN,
        ssid: '',
        online: true,
        probeError: 'empty bearerTypes'
      };
      return unknown;
    }
    // Bearer priority: Wi-Fi SSID is the automation-critical case, then
    // ethernet, then cellular. Multiple bearers on one handle are possible.
    let sawWifi: boolean = false;
    let sawEthernet: boolean = false;
    let sawCellular: boolean = false;
    for (let i = 0; i < bearers.length; i++) {
      const bearer: connection.NetBearType = bearers[i];
      if (bearer === connection.NetBearType.BEARER_WIFI) {
        sawWifi = true;
      } else if (bearer === connection.NetBearType.BEARER_ETHERNET) {
        sawEthernet = true;
      } else if (bearer === connection.NetBearType.BEARER_CELLULAR) {
        sawCellular = true;
      }
    }
    if (sawWifi) {
      // The old handle and SSID can outlive the radio. A new cellular
      // default never goes through this check or waits for the power timer.
      if (NetworkWatcher.wifiClosing) {
        if (NetworkWatcher.wifiPowerTimer >= 0) { return offline; }
        try {
          if (!wifiManager.isWifiActive() || !wifiManager.isConnected()) { return offline; }
        } catch (err) { return offline; }
        NetworkWatcher.wifiClosing = false;
      }
      const wifi: BearerProbe = {
        transport: NetworkTransportType.WIFI,
        ssid: NetworkWatcher.readSsid(),
        online: true,
        probeError: ''
      };
      return wifi;
    }
    if (sawEthernet) {
      const ethernet: BearerProbe = {
        transport: NetworkTransportType.ETHERNET,
        ssid: '',
        online: true,
        probeError: ''
      };
      return ethernet;
    }
    if (sawCellular) {
      const cellular: BearerProbe = {
        transport: NetworkTransportType.CELLULAR,
        ssid: '',
        online: true,
        probeError: ''
      };
      return cellular;
    }
    const unknown: BearerProbe = {
      transport: NetworkTransportType.UNKNOWN,
      ssid: '',
      online: true,
      probeError: 'unrecognized bearerTypes'
    };
    return unknown;
  }

  /**
   * Read the linked Wi-Fi SSID. getLinkedInfoSync requires
   * ohos.permission.GET_WIFI_INFO (declared in module.json5) and throws
   * BusinessError when STA is disabled — degrade to '' and let the key fall
   * back to `wifi:<unknown>`. Surrounding quotes are stripped by
   * normalizeSsid, matching the rule engine's comparison path.
   */
  private static readSsid(): string {
    try {
      const info: wifiManager.WifiLinkedInfo = wifiManager.getLinkedInfoSync();
      if (info === undefined || info === null) {
        return '';
      }
      const ssid: string = info.ssid;
      if (ssid === undefined || ssid === null) {
        return '';
      }
      return normalizeSsid(ssid);
    } catch (err) {
      // STA disabled / permission denied / capability unsupported: not fatal.
      return '';
    }
  }

  /** Stop accepting the old Wi-Fi identity as soon as the radio starts
   * shutting down. A canceled shutdown may lack a follow-up power event. */
  private static onWifiPower(status: number): void {
    const closing: boolean = status === 3 || status === 0;
    if (closing) {
      if (status === 3 && !NetworkWatcher.wifiClosing &&
        NetworkWatcher.lastEnv?.transport === NetworkTransportType.WIFI) {
        const listener: NetworkTransitionListener | null = NetworkWatcher.wifiDisablingListener;
        if (listener !== null) {
          try {
            listener('wifi_disabling');
          } catch (err) {
            appLogger.warn('NetworkWatcher', 'Wi-Fi DISABLING listener failed ' + JSON.stringify(err));
          }
        }
      }
      if (NetworkWatcher.wifiClosing || NetworkWatcher.lastEnv?.transport !== NetworkTransportType.WIFI) { return; }
      NetworkWatcher.wifiClosing = true;
      NetworkWatcher.cancelPending();
    } else if (status !== 1 || !NetworkWatcher.wifiClosing) { return; }
    const registration: number = NetworkWatcher.registration;
    if (NetworkWatcher.wifiPowerTimer >= 0) { clearTimeout(NetworkWatcher.wifiPowerTimer); }
    const timer: number = setTimeout((): void => {
      if (registration !== NetworkWatcher.registration || timer !== NetworkWatcher.wifiPowerTimer) { return; }
      NetworkWatcher.wifiPowerTimer = -1;
      // Do not restart a settled cellular proof. If the default stayed on
      // Wi-Fi, a live radio and association are required before reading it.
      const env: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
      if (env.transport === NetworkTransportType.WIFI || NetworkWatcher.transitionPending) {
        NetworkWatcher.handleSystemEvent();
      }
    }, closing ? OFFLINE_DEBOUNCE_MS : WIFI_SETTLE_RECHECK_MS);
    NetworkWatcher.wifiPowerTimer = timer;
    if (closing) { NetworkWatcher.handleSystemEvent(true); }
  }

  private static registerWifiChannel(): void {
    const registration: number = NetworkWatcher.registration;
    const power = (status: number): void => {
      if (registration === NetworkWatcher.registration) { NetworkWatcher.onWifiPower(status); }
    };
    try {
      wifiManager.on('wifiStateChange', power);
      NetworkWatcher.wifiPower = power;
    } catch (err) {
      appLogger.warn('NetworkWatcher', 'Wi-Fi power events unavailable');
    }
    const link = (status: number): void => {
      // 0 = disconnected, 1 = connected; both can flip the SSID.
      if (registration !== NetworkWatcher.registration) { return; }
      const previous: NetworkEnvironmentSnapshot | null = NetworkWatcher.lastEnv;
      const forceBarrier: boolean = status === 0 &&
        (previous === null || previous.transport === NetworkTransportType.WIFI);
      NetworkWatcher.handleSystemEvent(forceBarrier, true);
    };
    try {
      wifiManager.on('wifiConnectionChange', link);
      NetworkWatcher.wifiLink = link;
    } catch (err) {
      appLogger.warn('NetworkWatcher', 'Wi-Fi connection events unavailable');
    }
  }

  private static unregisterWifiChannel(): void {
    const power: ((status: number) => void) | null = NetworkWatcher.wifiPower;
    const link: ((status: number) => void) | null = NetworkWatcher.wifiLink;
    NetworkWatcher.wifiPower = null;
    NetworkWatcher.wifiLink = null;
    NetworkWatcher.wifiClosing = false;
    if (NetworkWatcher.wifiPowerTimer >= 0) { clearTimeout(NetworkWatcher.wifiPowerTimer); }
    NetworkWatcher.wifiPowerTimer = -1;
    if (power !== null) {
      try { wifiManager.off('wifiStateChange', power); } catch (err) {
        appLogger.warn('NetworkWatcher', 'Wi-Fi power events cleanup failed');
      }
    }
    if (link !== null) {
      try { wifiManager.off('wifiConnectionChange', link); } catch (err) {
        appLogger.warn('NetworkWatcher', 'Wi-Fi connection events cleanup failed');
      }
    }
  }
}
