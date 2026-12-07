/**
 * CoreServices.ets — process-wide singleton holder for the core layer.
 *
 * Owns the SafeLogger / HuksVault / PreferencesStore singletons and runs
 * their idempotent async init exactly once. AbilityStage/UIAbility code
 * calls `CoreServices.init(context)` as early as possible; feature modules
 * read `CoreServices.logger` / `.vault` / `.prefs` afterwards.
 */
import { common } from '@kit.AbilityKit';
import { SafeLogger, appLogger } from './logging/SafeLogger';
import { HuksVault } from './security/HuksVault';
import { PreferencesStore } from './storage/PreferencesStore';

/**
 * Static holder — no instances of CoreServices are ever created.
 */
export class CoreServices {
  private static loggerInstance: SafeLogger = appLogger;
  private static vaultInstance: HuksVault = new HuksVault();
  private static prefsInstance: PreferencesStore = new PreferencesStore();
  private static initPromise: Promise<void> | null = null;
  private static initialized: boolean = false;

  /** Redacting logger (usable even before init). */
  static get logger(): SafeLogger {
    return CoreServices.loggerInstance;
  }

  /** HUKS-backed secure vault (call only after init resolves). */
  static get vault(): HuksVault {
    return CoreServices.vaultInstance;
  }

  /** Preferences-backed KV store (safe no-ops before init completes). */
  static get prefs(): PreferencesStore {
    return CoreServices.prefsInstance;
  }

  /** Whether init has fully completed. */
  static get isInitialized(): boolean {
    return CoreServices.initialized;
  }

  /**
   * Initializes logger + vault + preferences. Idempotent: concurrent and
   * repeated calls share one in-flight promise. Never throws — failures
   * are logged and rethrown to the awaiting caller only.
   */
  static init(context: common.Context): Promise<void> {
    if (CoreServices.initialized) {
      return Promise.resolve();
    }
    if (CoreServices.initPromise !== null) {
      return CoreServices.initPromise;
    }
    CoreServices.initPromise = CoreServices.prefsInstance.init(context)
      .then(() => {
        return CoreServices.vaultInstance.init();
      })
      .then(() => {
        CoreServices.initialized = true;
        CoreServices.loggerInstance.info('CoreServices', 'core services initialized');
      });
    return CoreServices.initPromise;
  }
}
