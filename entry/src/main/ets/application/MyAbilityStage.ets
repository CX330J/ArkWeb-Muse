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
import { AbilityConstant, AbilityStage } from '@kit.AbilityKit';
import { webview } from '@kit.ArkWeb';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { CoreServices } from '../core/CoreServices';
import { AppCoordinator } from '../app/AppCoordinator';
import { appLogger } from '../core/logging/SafeLogger';
import { MUSE_HOME_URL, WEB_CONNECTION_TIMEOUT_S, WEB_SOCKET_IDLE_TIMEOUT_S } from '../core/constants/AppConfig';
import { LAST_PROXY_MODE, LAST_PROXY_NETWORK_KEY, STAGE_STARTED_AT_MS } from '../core/constants/StorageKeys';
import { LastProxyMode, parseLastProxyMode } from '../app/LastExitMemory';
import { NetworkEnvironmentSnapshot, NetworkTransportType } from '../contracts/NetworkAutomationContracts';
import { MihomoCore } from '../proxy/core/MihomoCore';
import { NetworkWatcher } from '../proxy/core/NetworkWatcher';
import { isUnknownWifiSsid } from '../proxy/core/NetworkAutoRuleEngine';
import {
  ProxySettingsSnapshot,
  ProxySettingsStore,
  shouldPreloadProxyCore
} from '../proxy/core/ProxySettings';
import { CoreLoadResult } from 'libmihomo.so';

const TAG: string = 'ArkWebMuseStage';

/**
 * AppStorage key reporting whether the engine-level non-proxy UDP block
 * (`enableAdvancedSecurityMode({ disableNonProxyUDP: true })`) is active.
 * Callers can read it to verify that WebRTC UDP traffic cannot bypass the
 * proxy tunnel even if the JS shield were bypassed (P0-APP-4).
 */
export const ADVANCED_SECURITY_UDP_DISABLED_KEY: string = 'muse_advanced_security_udp_disabled';

/**
 * BFCache feature flags applied once at engine warm-up (Iter 16E).
 *
 * `nativeEmbed` stays OFF: muse.ai renders ZERO same-layer native embeds
 * (`enableNativeEmbedMode` is off in MuseWebHost), so letting the engine
 * retain native-embed surfaces in the back/forward cache would pin extra
 * renderer memory for a capability the app never uses. `mediaTakeOver`
 * stays ON so pages with active video/audio still restore instantly on
 * back/forward.
 */
export interface BfCacheFeatureConfig {
  nativeEmbed: boolean;
  mediaTakeOver: boolean;
}

/**
 * Pure, unit-testable resolver for the BFCache feature flags. Keeping the
 * decision in one exported function lets the Hypium suites pin the memory
 * contract (native embed off, media takeover on) without booting ArkWeb.
 */
export function resolveBfCacheFeatureConfig(): BfCacheFeatureConfig {
  const config: BfCacheFeatureConfig = {
    nativeEmbed: false,
    mediaTakeOver: true
  };
  return config;
}

/**
 * Select the renderer process topology from the device form factor.
 *
 * HarmonyOS uses a shared renderer on phones to keep memory bounded, while
 * 2in1 devices default to isolated renderers for desktop-style stability.
 * Muse has one long-lived primary Web component and only creates additional
 * Web components for explicit sheets, so forcing MULTIPLE on phones keeps
 * renderer heaps alive without improving the normal single-Web path.
 *
 * Site isolation remains STRICT below; this selector only controls whether
 * independent Web components are allowed to share their renderer process.
 */
export function resolveRenderProcessMode(deviceType: string): webview.RenderProcessMode {
  return deviceType === '2in1'
    ? webview.RenderProcessMode.MULTIPLE
    : webview.RenderProcessMode.SINGLE;
}

export function shouldPreconnectForRememberedDirectWifi(modeToken: string, rememberedNetworkKey: string,
  environment: NetworkEnvironmentSnapshot): boolean {
  if (parseLastProxyMode(modeToken) !== LastProxyMode.DIRECT || !environment.online ||
    environment.transport !== NetworkTransportType.WIFI || isUnknownWifiSsid(environment.ssid)) {
    return false;
  }
  const rememberedKey: string = rememberedNetworkKey.trim().toLowerCase();
  const currentKey: string = environment.networkKey.trim().toLowerCase();
  return rememberedKey.startsWith('wifi:') && currentKey.startsWith('wifi:') && rememberedKey === currentKey;
}

/**
 * Process-global guard. `initializeWebEngine` is documented to take effect
 * globally and to be needed only once per application lifecycle; the guard
 * also makes a defensive re-entry (multi-AbilityStage test harness, hot
 * reload) a no-op instead of a second engine boot.
 */
let webEngineInitialized: boolean = false;
/** Process-wide preload decision and failure latch; a bad dlopen is not retried by another stage. */
let proxyPreloadDecisionStarted: boolean = false;
let proxyPreloadAttempted: boolean = false;

export default class MyAbilityStage extends AbilityStage {
  onMemoryLevel(level: AbilityConstant.MemoryLevel): void {
    // EntryAbility is not the only lifecycle owner that can receive this
    // callback. Forward every level so the coordinator's policy can also
    // release bounded UI caches at MODERATE pressure; duplicate delivery is
    // safely coalesced by MemoryPressurePolicy's cooldown.
    AppCoordinator.dispatchMemoryLevel(level);
    if (level !== AbilityConstant.MemoryLevel.MEMORY_LEVEL_LOW &&
      level !== AbilityConstant.MemoryLevel.MEMORY_LEVEL_CRITICAL &&
      level !== AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_LOW &&
      level !== AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_CRITICAL) { return; }
    const key: string = 'muse_continuity_snapshot_evict_tick';
    const tick: number | undefined = AppStorage.get<number>(key);
    AppStorage.setOrCreate(key, (tick === undefined ? 0 : tick) + 1);
  }

  onCreate(): void {
    // Iter 39: publish the real AbilityStage entry timestamp (AppStorage) so
    // AppCoordinator's monotonic startup timeline measures from this point.
    try {
      AppStorage.setOrCreate(STAGE_STARTED_AT_MS, Date.now());
    } catch (err) {
      // Non-UI harnesses have no AppStorage; the coordinator falls back.
    }
    // The preference store opens synchronously inside CoreServices.init().
    // Start a cheap settings read in parallel with the HUKS work, then preload
    // only if a persisted proxy route can use the native kernel.
    this.initializeCoreServices();
    this.disableAutomaticPreconnect();
    this.warmUpWebEngine();
    this.prepareHomePageForRememberedDirectWifi();
    this.applyWebEngineOptimizations();
  }

  private prepareHomePageForRememberedDirectWifi(): void {
    if (!webEngineInitialized) {
      return;
    }
    Promise.resolve().then((): void => {
      try {
        if (!CoreServices.prefs.isReady()) {
          return;
        }
        const modeToken: string = CoreServices.prefs.getString(LAST_PROXY_MODE, '');
        const rememberedNetworkKey: string = CoreServices.prefs.getString(LAST_PROXY_NETWORK_KEY, '');
        const environment: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
        if (!shouldPreconnectForRememberedDirectWifi(modeToken, rememberedNetworkKey, environment)) {
          return;
        }
        webview.WebviewController.prepareForPageLoad(MUSE_HOME_URL, true, 2);
        appLogger.info(TAG, 'remembered Wi-Fi direct startup preconnect started');
      } catch (err) {
        appLogger.errorObject(TAG, 'remembered Wi-Fi direct startup preconnect failed', err as Object);
      }
    });
  }

  /** Engine startup can preconnect, so close this path before initialization. */
  private disableAutomaticPreconnect(): void {
    try {
      webview.WebviewController.setAutoPreconnect(false);
      appLogger.info(TAG, 'auto preconnect disabled before engine initialization');
    } catch (err) {
      appLogger.errorObject(TAG, 'setAutoPreconnect exception', err);
    }
  }

  /** Starts core services (prefs + HUKS vault); failures are non-fatal. */
  private initializeCoreServices(): void {
    try {
      const initialization: Promise<void> = CoreServices.init(this.context);
      this.tryPreloadConfiguredProxyCore();
      initialization.then((): void => {
        // Retry the settings check only if Preferences was not ready on the
        // first pass. The decision itself is process-local and one-shot.
        this.tryPreloadConfiguredProxyCore();
      }).catch((err: BusinessError) => {
        appLogger.errorObject(TAG, 'CoreServices.init failed: ' + err.message, err);
      });
    } catch (err) {
      appLogger.errorObject(TAG, 'CoreServices.init exception', err as Object);
    }
  }

  private tryPreloadConfiguredProxyCore(): void {
    if (proxyPreloadDecisionStarted || !CoreServices.prefs.isReady()) { return; }
    proxyPreloadDecisionStarted = true;
    const settings: ProxySettingsStore = new ProxySettingsStore(CoreServices.prefs, CoreServices.logger);
    settings.loadAll().then((snapshot: ProxySettingsSnapshot): void => {
      if (shouldPreloadProxyCore(snapshot, false)) {
        this.preloadProxyCore();
      } else {
        appLogger.info(TAG, 'corePreload skipped: no saved proxy route');
      }
    }).catch((err: Object): void => {
      appLogger.errorObject(TAG, 'corePreload settings check failed', err);
    });
  }

  /**
   * Iter 39 cold-start overlap: dlopen the 68 MB `libmihomo_core.so` on a
   * native libuv worker thread while EntryAbility.onCreate + loadContent are
   * still running. `MihomoCore.loadAsync()` is single-flight, so the
   * coordinator / ProxyManager.startCore() join the exact same in-flight
   * Promise instead of blocking the ArkUI main JS thread with a second
   * synchronous dlopen.
   *
   * Fire-and-forget and fully non-fatal: a missing/broken kernel is reported
   * in-band (`ok=0`) and simply leaves the proxy unavailable exactly as
   * before. Only numeric timing is logged — no paths, no secrets.
   */
  private preloadProxyCore(): void {
    if (proxyPreloadAttempted || MihomoCore.isAvailable()) {
      return;
    }
    proxyPreloadAttempted = true;
    try {
      const startMs: number = Date.now();
      MihomoCore.loadAsync(this.context.bundleCodeDir, this.context.filesDir)
        .then((result: CoreLoadResult): void => {
          appLogger.info(TAG, 'corePreload ok=' + (result.ok ? '1' : '0')
            + ' in ' + (Date.now() - startMs).toString() + 'ms');
        })
        .catch((err: Object): void => {
          // loadAsync maps native failures in-band; this only guards an
          // unexpected harness rejection. Never break launch.
          appLogger.errorObject(TAG, 'corePreload ok=0 exception', err);
        });
    } catch (err) {
      // A failed pre-load must never break launch: ProxyManager.startCore()
      // retries through the same single-flight path and the gate stays closed.
      appLogger.errorObject(TAG, 'corePreload ok=0 exception', err as Object);
    }
  }

  /**
   * Boots the web engine on the main thread, once, and enables
   * BackForwardCache with the lean flag set: media takeover ON (instant
   * media-page restore) and native embed OFF (the app renders no same-layer
   * native embeds, so retaining their BFCache surfaces would only pin
   * renderer memory).
   *
   * `initializeWebEngine` loads libarkweb.so ahead of the first <Web>
   * attach. Auto-preconnect is explicitly OFF (see applyWebEngineOptimizations)
   * so engine startup never opens a direct connection before the proxy gate
   * is confirmed. AbilityStage.onCreate is a main-thread callback, as
   * required by the API; the module guard keeps the call idempotent.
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
      // BackForwardCacheSupportedFeatures), not a pair of booleans. The
      // feature set is resolved by the pure helper so the memory contract
      // (native embed off, media takeover on) is unit-tested.
      const config: BfCacheFeatureConfig = resolveBfCacheFeatureConfig();
      const features: webview.BackForwardCacheSupportedFeatures =
        new webview.BackForwardCacheSupportedFeatures();
      features.nativeEmbed = config.nativeEmbed;
      features.mediaTakeOver = config.mediaTakeOver;
      webview.WebviewController.enableBackForwardCache(features);
      appLogger.info(TAG, 'back-forward cache enabled (mediaTakeOver only; nativeEmbed off)');
    } catch (err) {
      appLogger.errorObject(TAG, 'enableBackForwardCache exception', err as Object);
    }
  }

  /**
   * API 26 performance / isolation / security defaults. Each call degrades
   * safely: unsupported emulator or device builds log and continue.
   */
  private applyWebEngineOptimizations(): void {
    // Phones share one renderer between Web components to bound memory. 2in1
    // keeps isolated renderers for desktop-style stability. Strict site
    // isolation is applied only when that MULTIPLE topology is selected.
    const renderProcessMode: webview.RenderProcessMode = resolveRenderProcessMode(deviceInfo.deviceType);
    try {
      webview.WebviewController.setRenderProcessMode(renderProcessMode);
      appLogger.info(TAG, 'render process mode = ' +
        (renderProcessMode === webview.RenderProcessMode.MULTIPLE ? 'MULTIPLE' : 'SINGLE'));
    } catch (err) {
      appLogger.errorObject(TAG, 'setRenderProcessMode exception', err as Object);
    }

    // Site isolation is supported only with MULTIPLE renderers. Calling this
    // API in SINGLE mode throws 17100001 on current phone emulator builds.
    if (renderProcessMode === webview.RenderProcessMode.MULTIPLE) {
      try {
        webview.WebviewController.setSiteIsolationMode(webview.SiteIsolationMode.STRICT);
        appLogger.info(TAG, 'site isolation mode = STRICT');
      } catch (err) {
        appLogger.errorObject(TAG, 'setSiteIsolationMode exception', err as Object);
      }
    } else {
      appLogger.info(TAG, 'site isolation mode skipped for SINGLE render process mode');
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

    // Auto-preconnect MUST stay disabled. The only startup preconnect is the
    // explicit, persisted same-Wi-Fi DIRECT route checked after engine init;
    // proxy-required and cellular routes never enter that path.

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
    let udpDisabled: boolean = false;
    try {
      const securityParams: webview.SecurityParams = {
        disableNonProxyUDP: true,
        disableServiceWorker: true
      };
      webview.WebviewController.enableAdvancedSecurityMode(securityParams);
      udpDisabled = true;
      appLogger.info(TAG, 'advanced security mode enabled (disableNonProxyUDP, disableServiceWorker)');
    } catch (err) {
      appLogger.errorObject(TAG, 'enableAdvancedSecurityMode exception', err as Object);
    }
    // Publish the engine-level UDP-block status so callers can verify the
    // hard backstop behind the JS WebRTC shield. Best-effort: AppStorage is
    // unavailable only in non-UI test harnesses.
    try {
      AppStorage.setOrCreate(ADVANCED_SECURITY_UDP_DISABLED_KEY, udpDisabled);
    } catch (err) {
      appLogger.errorObject(TAG, 'AppStorage UDP status publish exception', err as Object);
    }

    // NOTE: `prewarmMuseOrigins()` is deliberately NOT called here. DNS/TCP/
    // TLS preconnect must only run after the proxy gate is confirmed ready
    // (MuseWebHost owns that trigger), otherwise startup would open a direct
    // connection to muse.ai and expose the real IP before the proxy applies.

    // HTTP cache policy: the engine disk/memory cache is kept warm by the
    // per-<Web> `cacheMode(CacheMode.Default)` in MuseWebHost (static JS
    // bundles, avatars, images). It is intentionally NOT cleared here:
    // per-account Cookie/localStorage isolation is owned by SessionIsolator
    // and does not depend on wiping the shared HTTP cache.
  }
}
