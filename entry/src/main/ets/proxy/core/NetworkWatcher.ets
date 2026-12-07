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
 * Event flow: raw system events -> queryCurrentEnvironment() -> 300ms
 * debounce timer -> notify listeners ONLY when networkKey or online actually
 * changed. Forced refresh (refreshNow) bypasses the debounce.
 *
 * Synchronization note: system event callbacks run on the same JS thread as
 * the timer callback, so scheduleFire dedupes naturally by clearing the
 * previous timer id before setting a new one.
 */

import { connection } from '@kit.NetworkKit';
import { wifiManager } from '@kit.ConnectivityKit';
import {
  NetworkEnvironmentSnapshot,
  NetworkTransportType
} from '../../contracts/NetworkAutomationContracts';
import { buildNetworkKey, UNKNOWN_SSID_PLACEHOLDER } from './NetworkAutoRuleEngine';

/** Callback fired on a confirmed environment change (or forced refresh). */
export type NetworkEnvironmentListener = (env: NetworkEnvironmentSnapshot) => void;

/** Debounce window for rapid Wi-Fi <-> cellular flapping. */
const DEBOUNCE_MS: number = 300;

interface BearerProbe {
  transport: NetworkTransportType;
  ssid: string;
  online: boolean;
  probeError: string;
}

export class NetworkWatcher {
  private static netConnection: connection.NetConnection | null = null;
  private static wifiRegistered: boolean = false;
  private static listener: NetworkEnvironmentListener | null = null;
  private static debounceTimer: number = 0;
  /** Last environment handed to listeners; used for change detection. */
  private static lastEnv: NetworkEnvironmentSnapshot | null = null;
  /** Serialized monotonic counter so late timers cannot fire stale snapshots. */
  private static pendingGeneration: number = 0;

  /** Start listening; idempotent, re-invocations only swap the listener. */
  static start(listener: NetworkEnvironmentListener): void {
    NetworkWatcher.listener = listener;
    if (NetworkWatcher.netConnection !== null) {
      return;
    }
    NetworkWatcher.lastEnv = NetworkWatcher.queryCurrentEnvironment();
    try {
      const net: connection.NetConnection = connection.createNetConnection();
      // Register the reference before register(): the callback is async, and
      // this reference blocks a second start() from double-registering.
      NetworkWatcher.netConnection = net;
      net.on('netAvailable', (handle: connection.NetHandle) => {
        NetworkWatcher.handleSystemEvent();
      });
      net.on('netCapabilitiesChange', (info: connection.NetCapabilityInfo) => {
        NetworkWatcher.handleSystemEvent();
      });
      net.on('netLost', (handle: connection.NetHandle) => {
        NetworkWatcher.handleSystemEvent();
      });
      net.on('netUnavailable', () => {
        NetworkWatcher.handleSystemEvent();
      });
      net.register((err: Object) => {
        if (!err) {
          return;
        }
        console.warn('NetworkWatcher: netConnection register failed ' + JSON.stringify(err));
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
      console.warn('NetworkWatcher: netConnection init failed ' + JSON.stringify(err));
      NetworkWatcher.netConnection = null;
    }
    NetworkWatcher.registerWifiChannel();
  }

  /** Swap the change listener without touching system registrations. */
  static setListener(listener: NetworkEnvironmentListener): void {
    NetworkWatcher.listener = listener;
  }

  /** Stop all listeners and release system registrations. */
  static stop(): void {
    NetworkWatcher.listener = null;
    NetworkWatcher.lastEnv = null;
    if (NetworkWatcher.debounceTimer !== 0) {
      clearTimeout(NetworkWatcher.debounceTimer);
      NetworkWatcher.debounceTimer = 0;
    }
    NetworkWatcher.pendingGeneration++;
    const net: connection.NetConnection | null = NetworkWatcher.netConnection;
    NetworkWatcher.netConnection = null;
    if (net !== null) {
      try {
        net.unregister((err: Object) => {
          if (err) {
            console.warn('NetworkWatcher: netConnection unregister failed ' + JSON.stringify(err));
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
    NetworkWatcher.evaluateAndNotify(true);
  }

  // --------------------------------------------------------------------------
  // internals
  // --------------------------------------------------------------------------

  private static handleSystemEvent(): void {
    NetworkWatcher.scheduleFire();
  }

  /**
   * Debounced evaluation: rapid flaps coalesce into one snapshot query one
   * debounce window after the LAST raw event.
   */
  private static scheduleFire(): void {
    if (NetworkWatcher.debounceTimer !== 0) {
      clearTimeout(NetworkWatcher.debounceTimer);
    }
    NetworkWatcher.pendingGeneration++;
    const generation: number = NetworkWatcher.pendingGeneration;
    NetworkWatcher.debounceTimer = setTimeout(() => {
      NetworkWatcher.debounceTimer = 0;
      if (generation !== NetworkWatcher.pendingGeneration) {
        // A newer schedule replaced this one; nothing to do.
        return;
      }
      NetworkWatcher.evaluateAndNotify(false);
    }, DEBOUNCE_MS);
  }

  private static evaluateAndNotify(forced: boolean): void {
    const env: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
    const prev: NetworkEnvironmentSnapshot | null = NetworkWatcher.lastEnv;
    if (!forced && prev !== null &&
      prev.networkKey === env.networkKey && prev.online === env.online) {
      // Nothing actually changed; keep lastEnv.detectedAt fresh but stay quiet.
      NetworkWatcher.lastEnv = env;
      return;
    }
    NetworkWatcher.lastEnv = env;
    const listener: NetworkEnvironmentListener | null = NetworkWatcher.listener;
    if (listener === null) {
      return;
    }
    try {
      listener(env);
    } catch (err) {
      // A throwing listener must not break the watcher loop.
      console.error('NetworkWatcher: listener exception ' + JSON.stringify(err));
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
   * back to `wifi:<unknown>`.
   * Some builds return the SSID wrapped in double quotes; strip them.
   */
  private static readSsid(): string {
    try {
      const info: wifiManager.WifiLinkedInfo = wifiManager.getLinkedInfoSync();
      if (info === undefined || info === null) {
        return '';
      }
      let ssid: string = info.ssid;
      if (ssid === undefined || ssid === null) {
        return '';
      }
      ssid = ssid.trim();
      if (ssid.length >= 2 && ssid.startsWith('"') && ssid.endsWith('"')) {
        ssid = ssid.substring(1, ssid.length - 1);
      }
      return ssid.trim();
    } catch (err) {
      // STA disabled / permission denied / capability unsupported: not fatal.
      return '';
    }
  }

  private static registerWifiChannel(): void {
    if (NetworkWatcher.wifiRegistered) {
      return;
    }
    try {
      wifiManager.on('wifiConnectionChange', (status: number) => {
        // 0 = disconnected, 1 = connected; both can flip the SSID.
        NetworkWatcher.handleSystemEvent();
      });
      NetworkWatcher.wifiRegistered = true;
    } catch (err) {
      // Devices without Wi-Fi STA or missing GET_WIFI_INFO: channel absent.
      console.warn('NetworkWatcher: wifi channel unavailable ' + JSON.stringify(err));
      NetworkWatcher.wifiRegistered = false;
    }
  }

  private static unregisterWifiChannel(): void {
    if (!NetworkWatcher.wifiRegistered) {
      return;
    }
    try {
      wifiManager.off('wifiConnectionChange');
      NetworkWatcher.wifiRegistered = false;
    } catch (err) {
      console.warn('NetworkWatcher: wifi channel off failed ' + JSON.stringify(err));
    }
  }
}
