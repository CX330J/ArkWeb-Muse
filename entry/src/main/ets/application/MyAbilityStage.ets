/**
 * MyAbilityStage — application-level lifecycle entry.
 *
 * Initializes the ArkWeb engine as early as possible (process-global, once)
 * so the first <Web> attach in Phase 2 does not pay engine startup on the
 * critical path. Also applies HarmonyOS 7 / API 26 web acceleration,
 * isolation and security defaults.
 *
 * Every warm-up call is individually wrapped in try/catch: a failure or
 * missing API on an emulator/older device build must never prevent app
 * launch — the engine simply runs with its defaults.
 */
import { AbilityStage } from '@kit.AbilityKit';
import { webview } from '@kit.ArkWeb';
import { BusinessError } from '@kit.BasicServicesKit';
import { CoreServices } from '../core/CoreServices';
import { appLogger } from '../core/logging/SafeLogger';
import { WEB_CONNECTION_TIMEOUT_S, WEB_SOCKET_IDLE_TIMEOUT_S } from '../core/constants/AppConfig';
import { prewarmMuseOrigins } from '../web/WebLifecycle';

const TAG: string = 'ArkWebMuseStage';

/**
 * Process-global guard. `initializeWebEngine` is documented to take effect
 * globally and to be needed only once per application lifecycle; the guard
 * also makes a defensive re-entry (multi-AbilityStage test harness, hot
 * reload) a no-op instead of a second engine boot.
 */
let webEngineInitialized: boolean = false;

export default class MyAbilityStage extends AbilityStage {
  onCreate(): void {
    this.initializeCoreServices();
    this.warmUpWebEngine();
    this.applyWebEngineOptimizations();
  }

  /** Starts core services (prefs + HUKS vault); failures are non-fatal. */
  private initializeCoreServices(): void {
    try {
      CoreServices.init(this.context).catch((err: BusinessError) => {
        appLogger.errorObject(TAG, 'CoreServices.init failed: ' + err.message, err);
      });
    } catch (err) {
      appLogger.errorObject(TAG, 'CoreServices.init exception', err as Object);
    }
  }

  /**
   * Boots the web engine on the main thread, once, and enables
   * BackForwardCache for native-embed and media-take-over pages.
   *
   * `initializeWebEngine` loads libarkweb.so ahead of the first <Web>
   * attach and lets ArkWeb auto-preconnect frequently visited origins.
   * AbilityStage.onCreate is a main-thread callback, as required by the
   * API; the module guard keeps the call idempotent.
   */
  private warmUpWebEngine(): void {
    if (!webEngineInitialized) {
      try {
        webview.WebviewController.initializeWebEngine();
        webEngineInitialized = true;
        appLogger.info(TAG, 'web engine initialized');
      } catch (err) {
        appLogger.errorObject(TAG, 'web engine init exception', err as Object);
      }
    }
    try {
      // API 26 signature is enableBackForwardCache(features:
      // BackForwardCacheSupportedFeatures), not a pair of booleans; both
      // flags are enabled here.
      const features: webview.BackForwardCacheSupportedFeatures =
        new webview.BackForwardCacheSupportedFeatures();
      features.nativeEmbed = true;
      features.mediaTakeOver = true;
      webview.WebviewController.enableBackForwardCache(features);
      appLogger.info(TAG, 'back-forward cache enabled (nativeEmbed, mediaTakeOver)');
    } catch (err) {
      appLogger.errorObject(TAG, 'enableBackForwardCache exception', err as Object);
    }
  }

  /**
   * API 26 performance / isolation / security defaults. Each call degrades
   * safely: unsupported emulator or device builds log and continue.
   */
  private applyWebEngineOptimizations(): void {
    // Multi-render-process mode: each <Web> component gets its own renderer
    // subprocess (prerequisite for strict site isolation).
    try {
      webview.WebviewController.setRenderProcessMode(webview.RenderProcessMode.MULTIPLE);
      appLogger.info(TAG, 'render process mode = MULTIPLE');
    } catch (err) {
      appLogger.errorObject(TAG, 'setRenderProcessMode exception', err as Object);
    }

    // Strict site isolation: cross-site iframes run in separate processes.
    try {
      webview.WebviewController.setSiteIsolationMode(webview.SiteIsolationMode.STRICT);
      appLogger.info(TAG, 'site isolation mode = STRICT');
    } catch (err) {
      appLogger.errorObject(TAG, 'setSiteIsolationMode exception', err as Object);
    }

    // User-Agent Client Hints for modern UA negotiation.
    try {
      webview.WebviewController.setUserAgentClientHintsEnabled(true);
      appLogger.info(TAG, 'user-agent client hints enabled');
    } catch (err) {
      appLogger.errorObject(TAG, 'setUserAgentClientHintsEnabled exception', err as Object);
    }

    // Web debugging is disabled by default; set it explicitly so a debug
    // system property or a leftover debug build can never leave the DevTools
    // socket reachable in production (security + avoided engine bookkeeping).
    try {
      webview.WebviewController.setWebDebuggingAccess(false);
      appLogger.info(TAG, 'web debugging access disabled');
    } catch (err) {
      appLogger.errorObject(TAG, 'setWebDebuggingAccess exception', err as Object);
    }

    // Automatic preconnection to high-frequency URLs from the previous
    // application lifecycle.
    try {
      webview.WebviewController.setAutoPreconnect(true);
      appLogger.info(TAG, 'auto preconnect enabled');
    } catch (err) {
      appLogger.errorObject(TAG, 'setAutoPreconnect exception', err as Object);
    }

    // Socket connection timeout (seconds).
    try {
      webview.WebviewController.setConnectionTimeout(WEB_CONNECTION_TIMEOUT_S);
      appLogger.info(TAG, 'connection timeout = ' + WEB_CONNECTION_TIMEOUT_S.toString() + 's');
    } catch (err) {
      appLogger.errorObject(TAG, 'setConnectionTimeout exception', err as Object);
    }

    // Socket idle timeout (seconds; engine clamps to [30, 300]).
    try {
      webview.WebviewController.setSocketIdleTimeout(WEB_SOCKET_IDLE_TIMEOUT_S);
      appLogger.info(TAG, 'socket idle timeout = ' + WEB_SOCKET_IDLE_TIMEOUT_S.toString() + 's');
    } catch (err) {
      appLogger.errorObject(TAG, 'setSocketIdleTimeout exception', err as Object);
    }

    // Advanced security mode (API 26): force WebRTC through the proxy
    // tunnel (no direct UDP — prevents real-IP leakage) and disable
    // persistent Service Workers (blocks MITM-via-SW attacks).
    try {
      const securityParams: webview.SecurityParams = {
        disableNonProxyUDP: true,
        disableServiceWorker: true
      };
      webview.WebviewController.enableAdvancedSecurityMode(securityParams);
      appLogger.info(TAG, 'advanced security mode enabled (disableNonProxyUDP, disableServiceWorker)');
    } catch (err) {
      appLogger.errorObject(TAG, 'enableAdvancedSecurityMode exception', err as Object);
    }

    // DNS + TCP + TLS preconnect for both Muse origins before the first
    // <Web> even mounts (muse.ai × 4 sockets, auth.muse.ai × 2). The helper
    // debounces re-warms from tab switches and page ends, so this startup
    // pass is not repeated needlessly.
    try {
      const prewarmed: boolean = prewarmMuseOrigins();
      appLogger.info(TAG, prewarmed
        ? 'preconnect prepared for muse.ai + auth.muse.ai'
        : 'preconnect debounced (already warm)');
    } catch (err) {
      appLogger.errorObject(TAG, 'prewarmMuseOrigins exception', err as Object);
    }

    // HTTP cache policy: the engine disk/memory cache is kept warm by the
    // per-<Web> `cacheMode(CacheMode.Default)` in MuseWebHost (static JS
    // bundles, avatars, images). It is intentionally NOT cleared here:
    // per-account Cookie/localStorage isolation is owned by SessionIsolator
    // and does not depend on wiping the shared HTTP cache.
  }
}
