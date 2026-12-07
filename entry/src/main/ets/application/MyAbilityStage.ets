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
import {
  MUSE_HOME_URL,
  WEB_CONNECTION_TIMEOUT_S,
  WEB_SOCKET_IDLE_TIMEOUT_S
} from '../core/constants/AppConfig';

const TAG: string = 'ArkWebMuseStage';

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
   */
  private warmUpWebEngine(): void {
    try {
      webview.WebviewController.initializeWebEngine();
      appLogger.info(TAG, 'web engine initialized');
    } catch (err) {
      appLogger.errorObject(TAG, 'web engine init exception', err as Object);
    }
    try {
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

    // Preconnect sockets to the muse.ai home page ahead of first load.
    try {
      webview.WebviewController.prepareForPageLoad(MUSE_HOME_URL, true, 4);
      appLogger.info(TAG, 'preconnect prepared for ' + MUSE_HOME_URL);
    } catch (err) {
      appLogger.errorObject(TAG, 'prepareForPageLoad exception', err as Object);
    }
  }
}
