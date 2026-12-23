/**
 * Process-owned transport barrier. All ArkWeb HTTP(S), including DIRECT,
 * enters this loopback proxy. Native socket shutdown preserves the DOM while
 * closing existing CONNECT/WebSocket/SSE traffic during a network handoff.
 */
import { webview } from '@kit.ArkWeb';
import { BusinessError } from '@kit.BasicServicesKit';
import mihomoNative from 'libmihomo.so';
import { appLogger } from '../../core/logging/SafeLogger';

/** Mirrors native HANDOFF_WAIT_MS (web_egress_gate.cpp): the paused handoff
 * window after which the native watchdog hard-blocks the paused route. */
export const HANDOFF_WAIT_MS: number = 15000;

/** Leaf identity is deliberately absent: selector changes preserve established tunnels. */
export function stableProxyIngressKey(mixedPort: number, networkEpoch: number,
  lifecycleGeneration: number, verified: boolean): string {
  if (!verified || !Number.isInteger(mixedPort) || mixedPort <= 0 || mixedPort > 65535 ||
    !Number.isInteger(networkEpoch) || networkEpoch < 0) { return ''; }
  return JSON.stringify(['proxy-required', lifecycleGeneration.toString(), '127.0.0.1',
    mixedPort.toString(), networkEpoch.toString(), 'verified']);
}

export class WebEgressGate {
  private static readonly ADVANCED_SECURITY_READY_KEY: string = 'muse_advanced_security_udp_disabled';
  private static port: number = 0;
  private static ingressApplied: boolean = false;
  private static initializing: Promise<void> | null = null;
  private static cancelIngress: (() => void) | null = null;
  private static ingressAttempt: number = 0;
  private static lastOpenedPort: number = -1;
  private static openedRouteKey: string = '';
  private static pausedRouteKey: string = '';
  private static pausedPort: number = -1;
  private static waiting: boolean = false;
  /** Absolute ms deadline of the current native pause window; 0 = none. */
  static handoffWaitDeadlineAt: number = 0;
  /**
   * Epoch at which the current handoff already exhausted its one bounded pause
   * window. A repeated beginHandoff() for that same epoch must stay hard-blocked
   * instead of re-arming a fresh 15 s wait. A successful open() clears it; any
   * real epoch advance (block() while a route/pause is live) makes it stale.
   */
  private static handoffExpiredEpoch: number = -1;
  private static epoch: number = 0;
  private static openedOnce: boolean = false;
  private static coldAttempted: boolean = false;
  private static coldPort: number = -1;
  private static coldKey: string = '';
  private static coldApproved: boolean = false;
  private static cancelCold: (() => void) | null = null;
  /**
   * Process-wide egress epoch listeners. Long-lived HTTP work (subscription
   * downloads, provider fetches) registers here so a handoff/block destroys
   * its client immediately instead of waiting out a 20 s read timeout.
   */
  private static epochListeners: Set<(epoch: number) => void> = new Set<(epoch: number) => void>();

  /** Overlap the first document with independent native HTTPS verification.
   * All HTTP(S) uses the selected proxy. Readiness remains false. */
  static beginColdNavigation(port: number, key: string, cancel: () => void): boolean {
    if (!WebEgressGate.ingressApplied || WebEgressGate.openedOnce || WebEgressGate.coldAttempted ||
      WebEgressGate.isOpen() || WebEgressGate.pausedPort > 0 || key.length === 0 ||
      !Number.isInteger(port) || port <= 0 || port > 65535 || port === WebEgressGate.port) { return false; }
    WebEgressGate.coldAttempted = true;
    try {
      if (!mihomoNative.webEgressRoute(port, 0)) { WebEgressGate.block(); return false; }
    } catch (_) { WebEgressGate.block(); return false; }
    WebEgressGate.coldPort = port;
    WebEgressGate.coldKey = key;
    WebEgressGate.coldApproved = false;
    WebEgressGate.cancelCold = cancel;
    WebEgressGate.waiting = true;
    WebEgressGate.handoffWaitDeadlineAt = 0;
    appLogger.info('WebEgressGate', 'cold navigation warmup transport=proxy ready=0');
    return true;
  }

  static isColdNavigation(): boolean { return WebEgressGate.coldPort > 0; }

  static approveColdNavigation(key: string): boolean {
    if (WebEgressGate.coldPort <= 0 || key !== WebEgressGate.coldKey) { return false; }
    WebEgressGate.coldApproved = true;
    return true;
  }

  static generation(): number {
    return WebEgressGate.epoch;
  }

  /**
   * Subscribe to egress epoch changes. Returns an idempotent detach handle.
   * Listeners run synchronously inside block()/beginHandoff() so cancellation
   * happens before the handoff barrier yields to policy I/O.
   */
  static onEpochChange(listener: (epoch: number) => void): () => void {
    WebEgressGate.epochListeners.add(listener);
    return (): void => {
      WebEgressGate.epochListeners.delete(listener);
    };
  }

  private static notifyEpochChange(): void {
    if (WebEgressGate.epochListeners.size === 0) { return; }
    const listeners: Array<(epoch: number) => void> = [];
    WebEgressGate.epochListeners.forEach((listener: (epoch: number) => void): void => {
      listeners.push(listener);
    });
    for (let i = 0; i < listeners.length; i++) {
      try {
        listeners[i](WebEgressGate.epoch);
      } catch (err) {
        // Cancellation is best-effort; transport teardown must never abort.
      }
    }
  }

  static isOpen(): boolean {
    return WebEgressGate.lastOpenedPort >= 0;
  }

  static isWaitingForRoute(): boolean {
    if (!WebEgressGate.waiting) { return false; }
    // The native PauseWatchdog hard-blocks once HANDOFF_WAIT_MS elapses. Do
    // not keep reporting a paused route after that window has passed.
    if (WebEgressGate.handoffWaitDeadlineAt > 0 &&
      Date.now() >= WebEgressGate.handoffWaitDeadlineAt) {
      // Remember this epoch: the one allowed pause window is spent. Later
      // beginHandoff() calls for the same epoch must hard-block, never re-arm.
      WebEgressGate.handoffExpiredEpoch = WebEgressGate.epoch;
      WebEgressGate.waiting = false;
      WebEgressGate.pausedRouteKey = '';
      WebEgressGate.pausedPort = -1;
      WebEgressGate.handoffWaitDeadlineAt = 0;
      return false;
    }
    return true;
  }

  static isProtected(): boolean {
    return WebEgressGate.ingressApplied;
  }

  private static advancedSecurityReady(): boolean {
    try {
      return AppStorage.get<boolean>(WebEgressGate.ADVANCED_SECURITY_READY_KEY) === true;
    } catch (err) {
      return false;
    }
  }

  static initialize(): Promise<void> {
    if (WebEgressGate.ingressApplied) {
      return Promise.resolve();
    }
    if (WebEgressGate.initializing !== null) {
      return WebEgressGate.initializing;
    }
    const attempt: Promise<void> = WebEgressGate.applyIngress();
    WebEgressGate.initializing = attempt;
    const release = (): void => {
      if (WebEgressGate.initializing === attempt) {
        WebEgressGate.initializing = null;
      }
    };
    attempt.then(release, release);
    return attempt;
  }

  /** A browser reset invalidates the last acknowledgement and any pending IPC.
   * Re-reads native webEgressPort() and reapplies the loopback override. */
  static reapplyProxyOverride(): Promise<void> {
    WebEgressGate.block(true);
    return WebEgressGate.initialize();
  }

  private static applyIngress(): Promise<void> {
    return new Promise<void>((resolve, reject) => {
      const attempt: number = ++WebEgressGate.ingressAttempt;
      WebEgressGate.ingressApplied = false;
      let settled: boolean = false;
      let timer: number = -1;
      const finish = (failure?: Error): void => {
        if (settled) { return; }
        settled = true;
        if (timer >= 0) { clearTimeout(timer); timer = -1; }
        if (WebEgressGate.ingressAttempt === attempt) {
          WebEgressGate.cancelIngress = null;
        }
        if (WebEgressGate.ingressAttempt !== attempt) {
          reject(new Error('本地网络保护入口已重置'));
          return;
        }
        if (failure !== undefined) {
          if (WebEgressGate.ingressAttempt === attempt) {
            // applyProxyOverride failure/timeout is a fail-closed event: tear
            // down any native route and keep the transport barrier armed until
            // a later initialize() succeeds.
            WebEgressGate.block();
          }
          reject(failure);
          return;
        }
        WebEgressGate.ingressApplied = true;
        resolve();
        appLogger.info('WebEgressGate', 'ingress ready=1');
      };
      try {
        const port: number = mihomoNative.webEgressPort();
        if (!Number.isInteger(port) || port <= 0 || port > 65535) {
          finish(new Error('本地网络保护入口启动失败'));
          return;
        }
        WebEgressGate.port = port;
        WebEgressGate.block();
        const config: webview.ProxyConfig = new webview.ProxyConfig();
        config.clearImplicitRules();
        // One HTTP proxy also tunnels HTTPS with CONNECT. Never install
        // DIRECT fallback or bypass rules, including localhost defaults.
        config.insertProxyRule('http://127.0.0.1:' + port.toString());
        WebEgressGate.cancelIngress = (): void => {
          finish(new Error('本地网络保护入口已重置'));
        };
        timer = setTimeout((): void => {
          finish(new Error('本地网络保护入口配置超时'));
        }, 5000);
        try {
          // The SDK also supports a no-argument success notification.
          webview.ProxyController.applyProxyOverride(config, (error?: BusinessError): void => {
            if (WebEgressGate.ingressAttempt !== attempt) {
              finish(new Error('本地网络保护入口已重置'));
              return;
            }
            if (error !== undefined && error !== null) {
              finish(new Error('本地网络保护入口配置失败'));
              return;
            }
            finish();
          });
        } catch (err) {
          finish(new Error('本地网络保护入口配置失败'));
        }
      } catch (err) {
        finish(new Error('本地网络保护模块不可用'));
      }
    });
  }

  /** Native and synchronous: invalidates socket workers before returning.
   * `browserReset` also invalidates the ArkWeb override acknowledgement and
   * any pending applyProxyOverride IPC so reapplyProxyOverride() starts fresh. */
  static block(browserReset: boolean = false): void {
    if (browserReset) {
      WebEgressGate.ingressAttempt++;
      WebEgressGate.ingressApplied = false;
      WebEgressGate.initializing = null;
      const cancelIngress: (() => void) | null = WebEgressGate.cancelIngress;
      WebEgressGate.cancelIngress = null;
      if (cancelIngress !== null) {
        cancelIngress();
      }
    }
    let epochChanged: boolean = false;
    if (WebEgressGate.isOpen() || WebEgressGate.waiting || WebEgressGate.coldPort > 0) {
      WebEgressGate.epoch++;
      epochChanged = true;
    }
    const cancel: (() => void) | null = WebEgressGate.cancelCold;
    WebEgressGate.cancelCold = null;
    WebEgressGate.coldPort = -1;
    WebEgressGate.coldKey = '';
    WebEgressGate.coldApproved = false;
    WebEgressGate.waiting = false;
    WebEgressGate.handoffWaitDeadlineAt = 0;
    // Native may already own sockets even if ArkTS has not learned its port.
    // Always close it; clear the local projection even when native throws.
    const wasOpen: boolean = WebEgressGate.lastOpenedPort >= 0;
    WebEgressGate.lastOpenedPort = -1;
    WebEgressGate.openedRouteKey = '';
    WebEgressGate.pausedRouteKey = '';
    WebEgressGate.pausedPort = -1;
    try { mihomoNative.webEgressBlock(); }
    finally {
      if (cancel !== null) { cancel(); }
      if (epochChanged) { WebEgressGate.notifyEpochChange(); }
    }
    if (wasOpen) {
      appLogger.info('WebEgressGate', 'transport blocked');
    }
  }

  static beginHandoff(): void {
    // Every raw bearer event revokes a speculative document immediately.
    if (WebEgressGate.coldPort > 0) { WebEgressGate.block(); }
    // A second raw network event can arrive while the same handoff is already
    // paused. Keep the original paused route/streams; a repeated native block
    // can otherwise turn the pause into a destructive close. An expired native
    // wait window is not a live pause, so it may be re-armed.
    if (WebEgressGate.isWaitingForRoute()) {
      return;
    }
    // The 15 s handoff window is one-shot. If this same transition already hit
    // its native hard-stop deadline, AppCoordinator/managers may keep calling
    // beginHandoff() until a verified route opens. Re-arming would extend the
    // paused old-route window indefinitely, so stay hard-blocked instead.
    if (WebEgressGate.handoffExpiredEpoch >= 0 &&
      WebEgressGate.handoffExpiredEpoch === WebEgressGate.epoch) {
      WebEgressGate.block();
      appLogger.info('WebEgressGate', 'handoff window already expired; staying blocked');
      return;
    }
    WebEgressGate.epoch++;
    WebEgressGate.notifyEpochChange();
    WebEgressGate.waiting = WebEgressGate.ingressApplied;
    WebEgressGate.handoffWaitDeadlineAt = WebEgressGate.waiting
      ? Date.now() + HANDOFF_WAIT_MS : 0;
    WebEgressGate.pausedRouteKey = WebEgressGate.openedRouteKey;
    WebEgressGate.pausedPort = WebEgressGate.lastOpenedPort;
    WebEgressGate.openedRouteKey = '';
    WebEgressGate.lastOpenedPort = -1;
    if (WebEgressGate.port > 0) {
      mihomoNative.webEgressBlock(WebEgressGate.waiting);
    }
    appLogger.info('WebEgressGate', 'cut epoch=' + WebEgressGate.epoch.toString());
  }

  /**
   * Called only by the coordinator's authoritative gate projection.
   * Repeating an allowed route does not disconnect existing streams.
   */
  static open(proxyRequired: boolean, mixedPort: number, directNetworkId: number, key: string = ''): boolean {
    if (!WebEgressGate.ingressApplied) {
      return false;
    }
    // The loopback listener is process-owned and may restart on a different
    // ephemeral port (renderer/account reset). ArkWeb's applied override still
    // points at the dead port, so routing here would fail open. Detect the
    // drift, re-arm the barrier and reapply the override asynchronously.
    let livePort: number = 0;
    try {
      livePort = mihomoNative.webEgressPort();
    } catch (err) {
      livePort = 0;
    }
    if (!Number.isInteger(livePort) || livePort <= 0 || livePort > 65535) {
      WebEgressGate.block();
      return false;
    }
    if (livePort !== WebEgressGate.port) {
      WebEgressGate.port = livePort;
      WebEgressGate.block();
      WebEgressGate.reapplyProxyOverride().catch((err: Object): void => {
        appLogger.error('WebEgressGate', 'proxy override reapply after ingress restart failed');
      });
      appLogger.warn('WebEgressGate', 'native ingress restarted; reapplying proxy override');
      return false;
    }
    if (proxyRequired && !WebEgressGate.advancedSecurityReady()) {
      WebEgressGate.block();
      appLogger.error('WebEgressGate', 'proxy route denied: ArkWeb security hardening unavailable');
      return false;
    }
    const port: number = proxyRequired ? mixedPort : 0;
    if (!proxyRequired && (!Number.isInteger(directNetworkId) || directNetworkId <= 0)) {
      WebEgressGate.block();
      return false;
    }
    if (proxyRequired && (!Number.isInteger(port) || port <= 0 || port > 65535)) {
      WebEgressGate.block();
      return false;
    }
    if (proxyRequired && key.length === 0) {
      // A proxy route without a verified stable ingress key must fail closed.
      WebEgressGate.block();
      return false;
    }
    if (WebEgressGate.coldPort > 0) {
      if (!proxyRequired || port !== WebEgressGate.coldPort || key !== WebEgressGate.coldKey ||
        !WebEgressGate.coldApproved) { WebEgressGate.block(); return false; }
      // Independent native HTTPS proof and both readbacks certify this route.
      // Preserve the concurrent document connection across promotion. Keep
      // cancellation ownership until the native route call also succeeds.
    }
    // Native checks paused port/deadline; ArkTS matches the verified stable
    // ingress policy and network epoch. A leaf selector change is hitless;
    // a different ingress or network must retain the strict hard-cut policy.
    // With no paused proxy route, only unsent queued requests can survive;
    // let their first verified proxy route release them without a second cut.
    const waiting: boolean = WebEgressGate.isWaitingForRoute();
    const canResume: boolean = proxyRequired && key.length > 0 &&
      (WebEgressGate.pausedPort <= 0 ||
        (key === WebEgressGate.pausedRouteKey && port === WebEgressGate.pausedPort));
    const routeChanged: boolean = WebEgressGate.lastOpenedPort > 0 &&
      WebEgressGate.openedRouteKey !== key;
    if ((waiting && !canResume) || routeChanged) {
      WebEgressGate.block();
    }
    let opened: boolean = false;
    try {
      opened = mihomoNative.webEgressRoute(port, directNetworkId);
    } catch (err) {
      WebEgressGate.block();
      appLogger.error('WebEgressGate', 'native route unavailable');
      return false;
    }
    WebEgressGate.waiting = false;
    WebEgressGate.pausedRouteKey = '';
    WebEgressGate.pausedPort = -1;
    WebEgressGate.handoffWaitDeadlineAt = 0;
    if (!opened) {
      WebEgressGate.block();
      return false;
    }
    if (WebEgressGate.coldPort > 0) {
      WebEgressGate.coldPort = -1;
      WebEgressGate.coldKey = '';
      WebEgressGate.coldApproved = false;
      WebEgressGate.cancelCold = null;
    }
    WebEgressGate.openedRouteKey = proxyRequired ? key : '';
    WebEgressGate.openedOnce = true;
    // A verified route has opened: the spent handoff window no longer latches.
    WebEgressGate.handoffExpiredEpoch = -1;
    if (opened && WebEgressGate.lastOpenedPort !== port) {
      WebEgressGate.lastOpenedPort = port;
      appLogger.info('WebEgressGate', 'route opened mode=' + (port === 0 ? 'direct' : 'proxy')
        + ' epoch=' + WebEgressGate.epoch.toString());
    }
    return opened;
  }
}
