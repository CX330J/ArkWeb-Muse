/**
 * MihomoCore.ets — ArkTS wrapper over the mihomo NAPI bridge (libmihomo.so).
 *
 * The kernel is our own cross-compiled stock mihomo exposed as a Go c-shared
 * library, dlopen'd by the NAPI layer at runtime. Goal: proxy ONLY this app's
 * Web component (local mixed inbound + ArkWeb applyProxyOverride) — no VPN
 * permission, no TUN, no global traffic takeover.
 *
 * Loading contract (verified against the NAPI bridge):
 * - `load(bundleCodeDir, safeDir)` must be called BEFORE any start: safeDir is
 *   forwarded to the kernel's SAFE_PATHS during Go package init, which runs at
 *   dlopen time; setting it afterwards has no effect.
 * - `start(configPath)` parses config on a worker pool and resolves back on
 *   the JS thread; it is safe to await it from lifecycle code.
 * - `stop()` may be called while a start is still pending (the bridge requests
 *   cancellation) — enable/disable flows rely on this.
 * - Every result is a structured object with in-band error strings; nothing
 *   throws across the NAPI boundary.
 *
 * Result types are imported from the native module's own declaration file
 * (entry/src/main/cpp/types/libmihomo/index.d.ts, wired through oh-package),
 * so no structural re-declaration is needed.
 */

import mihomoNative, {
  CoreLoadResult,
  CoreOpResult,
  CoreStatusResult
} from 'libmihomo.so';

/** Proxy kernel singleton facade. */
export class MihomoCore {
  private static loaded: boolean = false;
  private static loadResult: CoreLoadResult | null = null;

  /** Normalize a subscription payload (YAML / Base64 / URI list) into mihomo YAML. */
  static normalizeSubscription(input: string): string {
    return mihomoNative.normalizeSubscription(input);
  }

  /**
   * Idempotently dlopen the kernel and bind symbols.
   *
   * safeDir MUST be set before dlopen (see module header). Repeated calls
   * return the first result without re-loading.
   */
  static load(bundleCodeDir: string, safeDir: string): CoreLoadResult {
    if (MihomoCore.loaded && MihomoCore.loadResult !== null) {
      return MihomoCore.loadResult;
    }
    let result: CoreLoadResult;
    try {
      result = mihomoNative.loadCore(bundleCodeDir, safeDir);
    } catch (err) {
      const failResult: CoreLoadResult = {
        ok: false,
        path: '',
        version: '',
        error: 'NAPI exception: ' + MihomoCore.errText(err)
      };
      result = failResult;
    }
    MihomoCore.loaded = result.ok;
    MihomoCore.loadResult = result;
    return result;
  }

  /** Parse config and start listening; resolves once the kernel accepted it. */
  static async start(configPath: string): Promise<CoreOpResult> {
    try {
      return await mihomoNative.coreStart(configPath);
    } catch (err) {
      const failResult: CoreOpResult = {
        ok: false,
        error: 'NAPI exception: ' + MihomoCore.errText(err)
      };
      return failResult;
    }
  }

  /** Stop listening. Safe to call repeatedly or while a start is pending. */
  static stop(): CoreOpResult {
    try {
      return mihomoNative.coreStop();
    } catch (err) {
      const failResult: CoreOpResult = {
        ok: false,
        error: 'NAPI exception: ' + MihomoCore.errText(err)
      };
      return failResult;
    }
  }

  /** Query runtime status (running flag, version, last kernel error). */
  static status(): CoreStatusResult {
    try {
      return mihomoNative.coreStatus();
    } catch (err) {
      const failResult: CoreStatusResult = {
        ok: false,
        error: 'NAPI exception: ' + MihomoCore.errText(err)
      };
      return failResult;
    }
  }

  /** True once a successful load() completed in this process. */
  static isAvailable(): boolean {
    return MihomoCore.loaded;
  }

  private static errText(err: Object | null | undefined): string {
    if (err instanceof Error) {
      return err.message;
    }
    return JSON.stringify(err);
  }
}
