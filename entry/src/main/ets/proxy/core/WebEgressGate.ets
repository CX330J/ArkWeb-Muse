/**
 * Process-owned transport barrier. All ArkWeb HTTP(S), including DIRECT,
 * enters this loopback proxy. Native socket shutdown preserves the DOM while
 * closing existing CONNECT/WebSocket/SSE traffic during a network handoff.
 */
import { webview } from '@kit.ArkWeb';
import { BusinessError } from '@kit.BasicServicesKit';
import mihomoNative from 'libmihomo.so';
import { appLogger } from '../../core/logging/SafeLogger';

export class WebEgressGate {
  private static port: number = 0;
  private static ingressApplied: boolean = false;
  private static initializing: Promise<void> | null = null;
  private static lastOpenedPort: number = -1;
  private static waiting: boolean = false;
  private static cutDirect: boolean = false;
  private static epoch: number = 0;
  private static routeKey: string = '';
  private static pausedKey: string = '';

  static generation(): number {
    return WebEgressGate.epoch;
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
    if (WebEgressGate.isOpen() || WebEgressGate.waiting) {
      WebEgressGate.epoch++;
    }
    WebEgressGate.routeKey = '';
    WebEgressGate.pausedKey = '';
    WebEgressGate.cutDirect = false;
    WebEgressGate.waiting = false;
    if (WebEgressGate.port > 0) {
      mihomoNative.webEgressBlock();
      if (WebEgressGate.lastOpenedPort >= 0) {
        appLogger.info('WebEgressGate', 'transport blocked');
        WebEgressGate.lastOpenedPort = -1;
      }
    }
  }

  static beginHandoff(): void {
    // A second raw network event can arrive while the same handoff is already
    // paused. Keep the original paused route/streams; a repeated native block
    // can otherwise turn the pause into a destructive close.
    if (WebEgressGate.waiting) {
      return;
    }
    WebEgressGate.epoch++;
    WebEgressGate.pausedKey = WebEgressGate.routeKey;
    WebEgressGate.cutDirect = WebEgressGate.lastOpenedPort === 0;
    WebEgressGate.waiting = WebEgressGate.ingressApplied;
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
    const port: number = proxyRequired ? mixedPort : 0;
    if (!proxyRequired && (!Number.isInteger(directNetworkId) || directNetworkId <= 0)) {
      WebEgressGate.block();
      return false;
    }
    if (proxyRequired && (!Number.isInteger(port) || port <= 0 || port > 65535)) {
      WebEgressGate.block();
      return false;
    }
    // A DIRECT cut already shut down every old socket. Only new, unsent
    // requests are waiting. A paused proxy, in contrast, can retain live
    // tunnels and may resume them only for the identical verified route.
    const canResume: boolean = proxyRequired && key.length > 0 &&
      (WebEgressGate.cutDirect || key === WebEgressGate.pausedKey);
    if (WebEgressGate.waiting && !canResume) {
      mihomoNative.webEgressBlock();
    }
    WebEgressGate.pausedKey = '';
    WebEgressGate.cutDirect = false;
    WebEgressGate.routeKey = proxyRequired ? key : '';
    const opened: boolean = mihomoNative.webEgressRoute(port, directNetworkId);
    WebEgressGate.waiting = false;
    if (!opened) {
      WebEgressGate.block();
      return false;
    }
    if (opened && WebEgressGate.lastOpenedPort !== port) {
      WebEgressGate.lastOpenedPort = port;
      appLogger.info('WebEgressGate', 'route opened mode=' + (port === 0 ? 'direct' : 'proxy')
        + ' epoch=' + WebEgressGate.epoch.toString());
    }
    return opened;
  }
}
