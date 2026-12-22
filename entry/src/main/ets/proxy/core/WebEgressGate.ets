/**
 * Process-owned transport barrier. All ArkWeb HTTP(S), including DIRECT,
 * enters this loopback proxy. Native socket shutdown preserves the DOM while
 * closing existing CONNECT/WebSocket/SSE traffic during a network handoff.
 */
import { webview } from '@kit.ArkWeb';
import { BusinessError } from '@kit.BasicServicesKit';
import mihomoNative from 'libmihomo.so';
import { appLogger } from '../../core/logging/SafeLogger';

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
  private static lastOpenedPort: number = -1;
  private static openedRouteKey: string = '';
  private static pausedRouteKey: string = '';
  private static pausedPort: number = -1;
  private static waiting: boolean = false;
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
    return WebEgressGate.waiting;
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
      WebEgressGate.initializing = null;
    };
    attempt.then(release, release);
    return attempt;
  }

  private static applyIngress(): Promise<void> {
    return new Promise<void>((resolve, reject) => {
      WebEgressGate.ingressApplied = false;
      try {
        const port: number = mihomoNative.webEgressPort();
        if (!Number.isInteger(port) || port <= 0 || port > 65535) {
          reject(new Error('本地网络保护入口启动失败'));
          return;
        }
        WebEgressGate.port = port;
        WebEgressGate.block();
        const config: webview.ProxyConfig = new webview.ProxyConfig();
        config.clearImplicitRules();
        // One HTTP proxy also tunnels HTTPS with CONNECT. Never install
        // DIRECT fallback or bypass rules, including localhost defaults.
        config.insertProxyRule('http://127.0.0.1:' + port.toString());
        let settled: boolean = false;
        const fail = (message: string): void => {
          if (settled) { return; }
          settled = true;
          WebEgressGate.ingressApplied = false;
          reject(new Error(message));
          try {
            WebEgressGate.block();
          } catch (err) {
            appLogger.error('WebEgressGate', 'native block failed');
          }
        };
        const timer: number = setTimeout((): void => {
          fail('本地网络保护入口配置超时');
        }, 5000);
        try {
          // The SDK also supports a no-argument success notification.
          webview.ProxyController.applyProxyOverride(config, (error?: BusinessError): void => {
            if (settled) { return; }
            clearTimeout(timer);
            if (error !== undefined && error !== null) {
              fail('本地网络保护入口配置失败');
              return;
            }
            settled = true;
            WebEgressGate.ingressApplied = true;
            appLogger.info('WebEgressGate', 'ingress ready=1');
            resolve();
          });
        } catch (err) {
          clearTimeout(timer);
          fail('本地网络保护入口配置失败');
        }
      } catch (err) {
        reject(new Error('本地网络保护模块不可用'));
      }
    });
  }

  /** Native and synchronous: invalidates socket workers before returning. */
  static block(): void {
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
    // can otherwise turn the pause into a destructive close.
    if (WebEgressGate.waiting) {
      return;
    }
    WebEgressGate.epoch++;
    WebEgressGate.notifyEpochChange();
    WebEgressGate.waiting = WebEgressGate.ingressApplied;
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
    const canResume: boolean = proxyRequired && key.length > 0 &&
      (WebEgressGate.pausedPort <= 0 ||
        (key === WebEgressGate.pausedRouteKey && port === WebEgressGate.pausedPort));
    const routeChanged: boolean = WebEgressGate.lastOpenedPort > 0 &&
      WebEgressGate.openedRouteKey !== key;
    if ((WebEgressGate.waiting && !canResume) || routeChanged) {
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
    if (opened && WebEgressGate.lastOpenedPort !== port) {
      WebEgressGate.lastOpenedPort = port;
      appLogger.info('WebEgressGate', 'route opened mode=' + (port === 0 ? 'direct' : 'proxy')
        + ' epoch=' + WebEgressGate.epoch.toString());
    }
    return opened;
  }
}
