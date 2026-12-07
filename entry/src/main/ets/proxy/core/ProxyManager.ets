/**
 * ProxyManager.ets — IProxyManager implementation: the single facade over the
 * mihomo kernel, controller API, ArkWeb proxy override, network automation,
 * and settings persistence.
 *
 * Dependency injection: init() receives ILogger / ISecureVault /
 * IPreferencesStore via CoreContracts, so this branch compiles with ZERO
 * dependency on core/* or proxy/chain/* implementations. Phase 2 wires real
 * implementations in; Phase 1D attaches a chainInjectionBuilder callback
 * (transit/landing YAML + bypass domains) without any circular imports.
 *
 * Proven async-resilience behavior (carried over from ArkWeb-ChatGPT):
 *  - per-process random controller secret (two UUIDs concatenated)
 *  - non-blocking kernel start + bounded /version readiness probe
 *    (20 x 150ms, 12s overall cap)
 *  - applyProxyOverride/removeProxyOverride with 8s timeout
 *  - every controller call sets usingProxy:false and a Bearer secret header
 *  - busy-flag serialization of lifecycle ops; listeners isolated per call
 *
 * Network automation integration:
 *  - manual enable()/disable()/setMode() record manualOverrideNetworkKey =
 *    current network key; the override is cleared automatically when the
 *    watcher reports a DIFFERENT network key (leaving that network).
 *  - on watcher changes: evaluateNetworkPolicy decides; the manager applies
 *    DISABLE_PROXY / ENABLE_STANDARD / ENABLE_CHAINED seamlessly.
 */

import { webview } from '@kit.ArkWeb';
import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { http } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import {
  ILogger,
  IPreferencesStore,
  ISecureVault
} from '../../contracts/CoreContracts';
import {
  IProxyManager,
  HopAttributionStatus,
  ProxyGroup,
  ProxyMode,
  ProxyNode,
  ProxyRuntimeState,
  ProxySnapshot,
  ProxyTraffic
} from '../../contracts/ProxyContracts';
import {
  AutomationDecision,
  NetworkAutoAction,
  NetworkAutomationConfig,
  NetworkEnvironmentSnapshot
} from '../../contracts/NetworkAutomationContracts';
import { MihomoCore } from './MihomoCore';
import {
  DEFAULT_CONTROLLER_PORT,
  DEFAULT_MIXED_PORT,
  PRIMARY_PROBE_URL,
  PROBE_TIMEOUT_MS
} from './ProxyConstants';
import {
  ProxySettingsStore,
  ProxySettingsSnapshot
} from './ProxySettings';
import { NetworkWatcher } from './NetworkWatcher';
import {
  evaluateNetworkPolicy
} from './NetworkAutoRuleEngine';
import { Subscriptions } from '../subscription/Subscriptions';
import { ChainConfigInjection } from '../config/ConfigBuilder';
import { ConfigBuilder, BuildConfigInput } from '../config/ConfigBuilder';

interface DelayResponse {
  delay: number;
}

interface SelectionBody {
  name: string;
}

interface ConnectionsBody {
  downloadTotal: number;
  uploadTotal: number;
  connections: Array<Object> | null;
}

interface ControlResult {
  ok: boolean;
  body: string;
  error?: string;
}

interface EnableResult {
  ok: boolean;
  error?: string;
}

/** Optional chain-injection provider wired by Phase 1D/Phase 2 (no import cycle). */
export type ChainInjectionBuilder = () => Promise<ChainConfigInjection | null>;

const TAG: string = 'ProxyManager';
/** Readiness probe cadence (ms) and overall cap (ms). */
const READY_PROBE_INTERVAL_MS: number = 150;
const READY_PROBE_MAX_TRIES: number = 20;
const READY_PROBE_CAP_MS: number = 12000;
/** ArkWeb proxy override IPC timeout (ms). */
const WEB_PROXY_TIMEOUT_MS: number = 8000;

export class ProxyManagerImpl implements IProxyManager {
  // ---- injected dependencies ----
  private logger: ILogger | null = null;
  private settings: ProxySettingsStore | null = null;
  private subs: Subscriptions | null = null;
  private filesDir: string = '';
  private bundleCodeDir: string = '';
  private chainInjectionBuilder: ChainInjectionBuilder | null = null;

  // ---- runtime state ----
  private state: ProxyRuntimeState = ProxyRuntimeState.IDLE;
  private lastError: string = '';
  private busy: boolean = false;
  private listeners: Array<(snap: ProxySnapshot) => void> = [];
  private secret: string = util.generateRandomUUID(true) + util.generateRandomUUID(true);
  private mode: ProxyMode = ProxyMode.DIRECT;
  private snapshot: ProxySnapshot = ProxyManagerImpl.emptySnapshot();
  /** Generation counter invalidating in-flight lifecycle ops after shutdown. */
  private lifecycleGeneration: number = 0;
  /** Network automation: last decision + manual override protection. */
  private lastDecision: AutomationDecision | null = null;
  private manualOverrideNetworkKey: string = '';
  private watcherStarted: boolean = false;

  constructor(logger: ILogger | null) {
    this.logger = logger;
  }

  // --------------------------------------------------------------------------
  // init / wiring
  // --------------------------------------------------------------------------

  async init(context: Object, filesDir: string, bundleCodeDir: string): Promise<void> {
    this.filesDir = filesDir;
    this.bundleCodeDir = bundleCodeDir;
    // Phase 2 passes concrete implementations; this branch compiles against
    // the contracts only. Casts through Object are the documented DI seam.
    this.settings = null;
    this.subs = null;
    this.logInfo('init: filesDir=' + filesDir + ' bundleCodeDir=' + bundleCodeDir);
  }

  /**
   * Wire dependencies (Phase 2). Kept separate from init() so this branch's
   * compile stays contract-only while remaining runtime-complete.
   */
  wireDependencies(prefs: IPreferencesStore, vault: ISecureVault, logger: ILogger | null): void {
    this.logger = logger;
    this.settings = new ProxySettingsStore(prefs, vault, logger);
    this.subs = new Subscriptions(prefs, this.filesDir, logger);
  }

  /** Attach the Phase 1D chain provider (transit/landing YAML builder). */
  setChainInjectionBuilder(builder: ChainInjectionBuilder | null): void {
    this.chainInjectionBuilder = builder;
  }

  /** Start the network watcher with automation handling (Phase 2 calls this). */
  startNetworkWatcher(): void {
    if (this.watcherStarted) {
      return;
    }
    this.watcherStarted = true;
    NetworkWatcher.start((env: NetworkEnvironmentSnapshot) => {
      this.handleNetworkChange(env).catch((err: Object) => {
        this.logWarn('network change handling failed: ' + JSON.stringify(err));
      });
    });
    // Manual override protection keys off the CURRENT network; seed it.
    NetworkWatcher.refreshNow();
  }

  stopNetworkWatcher(): void {
    if (!this.watcherStarted) {
      return;
    }
    this.watcherStarted = false;
    NetworkWatcher.stop();
  }

  // --------------------------------------------------------------------------
  // IProxyManager surface
  // --------------------------------------------------------------------------

  getSnapshot(): ProxySnapshot {
    return this.snapshot;
  }

  async enable(): Promise<boolean> {
    if (this.busy) {
      this.logWarn('enable rejected: busy');
      return false;
    }
    if (this.state === ProxyRuntimeState.RUNNING) {
      return true;
    }
    if (this.settings === null || this.subs === null) {
      return this.failBool('proxy runtime not wired (wireDependencies missing)');
    }
    this.busy = true;
    this.lastError = '';
    this.publish(ProxyRuntimeState.STARTING);
    const generation: number = this.lifecycleGeneration;
    try {
      await this.settings.loadAll();
      await this.settings.saveEnabled(true);
      // Manual action on this network: protect it from automation.
      this.recordManualOverride();
      const result: EnableResult = await this.startCore(generation);
      if (result.ok) {
        this.publish(ProxyRuntimeState.RUNNING, true);
        return true;
      }
      return false;
    } catch (err) {
      this.cleanupAfterFailure();
      return this.failBool(this.errText(err));
    } finally {
      this.busy = false;
    }
  }

  async disable(): Promise<void> {
    if (this.busy) {
      this.logWarn('disable rejected: busy');
      return;
    }
    this.busy = true;
    this.publish(ProxyRuntimeState.STOPPING);
    try {
      if (this.settings !== null) {
        await this.settings.saveEnabled(false);
      }
      this.recordManualOverride();
      await this.removeWebProxy();
      const stopped = MihomoCore.stop();
      if (!stopped.ok) {
        // The kernel may still be running; restore the enabled flag so the
        // next launch reattaches instead of assuming a clean stop.
        if (this.settings !== null) {
          await this.settings.saveEnabled(true);
        }
        this.fail('kernel stop failed');
        return;
      }
      this.mode = ProxyMode.DIRECT;
      if (this.settings !== null) {
        await this.settings.saveMode(ProxyMode.DIRECT);
      }
      this.publish(ProxyRuntimeState.IDLE, true);
    } catch (err) {
      // Mid-stop exceptions can leave the kernel alive: stop again so the
      // "stopped" report is trustworthy.
      MihomoCore.stop();
      this.fail(this.errText(err));
    } finally {
      this.busy = false;
    }
  }

  async restartIfRunning(): Promise<boolean> {
    if (this.busy) {
      return false;
    }
    if (this.state !== ProxyRuntimeState.RUNNING) {
      return true;
    }
    this.busy = true;
    this.publish(ProxyRuntimeState.STARTING);
    const generation: number = this.lifecycleGeneration;
    let ok: boolean = false;
    try {
      await this.removeWebProxy();
      const stopped = MihomoCore.stop();
      if (!stopped.ok) {
        this.fail('cannot stop previous kernel instance');
        return false;
      }
      const result: EnableResult = await this.startCore(generation);
      ok = result.ok;
      if (result.ok) {
        this.publish(ProxyRuntimeState.RUNNING, true);
      }
      return ok;
    } catch (err) {
      this.cleanupAfterFailure();
      this.fail(this.errText(err));
      return false;
    } finally {
      this.busy = false;
    }
  }

  async selectNode(group: string, node: string): Promise<boolean> {
    if (this.busy) {
      return false;
    }
    this.busy = true;
    try {
      if (this.state === ProxyRuntimeState.RUNNING) {
        const target: string = group.length > 0 ? group : node;
        const put = await this.putSelection(group.length > 0 ? group : target, node);
        if (!put.ok) {
          return false;
        }
      }
      if (this.settings !== null) {
        await this.settings.saveGroupSelection(group, node);
      }
      if (this.state === ProxyRuntimeState.RUNNING) {
        await this.control('/connections', http.RequestMethod.DELETE);
        this.publish(ProxyRuntimeState.RUNNING, true);
      }
      return true;
    } finally {
      this.busy = false;
    }
  }

  async runAutoSelect(): Promise<boolean> {
    if (this.state !== ProxyRuntimeState.RUNNING) {
      return false;
    }
    // Probe the exit group's members and pick the lowest-delay node.
    const nodes: Array<ProxyNode> = this.getLoadedNodes();
    if (nodes.length === 0) {
      return false;
    }
    let bestName: string = '';
    let bestDelay: number = Number.MAX_SAFE_INTEGER;
    for (let i = 0; i < nodes.length; i++) {
      const delay: number = await this.probeDelay(nodes[i].name);
      if (delay > 0 && delay < bestDelay) {
        bestDelay = delay;
        bestName = nodes[i].name;
      }
    }
    if (bestName.length === 0) {
      return false;
    }
    return this.selectNode(this.snapshot.activeGroup, bestName);
  }

  async pingNode(name: string): Promise<number> {
    return this.probeDelay(name);
  }

  async setMode(mode: ProxyMode): Promise<void> {
    if (this.mode === mode) {
      return;
    }
    this.mode = mode;
    if (this.settings !== null) {
      await this.settings.saveMode(mode);
    }
    // Manual mode switch on this network: protect from automation.
    this.recordManualOverride();
    if (this.state === ProxyRuntimeState.RUNNING) {
      await this.restartIfRunning();
    }
  }

  subscribe(listener: (snap: ProxySnapshot) => void): () => void {
    this.listeners.push(listener);
    const list: Array<(snap: ProxySnapshot) => void> = this.listeners;
    return (): void => {
      const idx: number = list.indexOf(listener);
      if (idx >= 0) {
        list.splice(idx, 1);
      }
    };
  }

  // --------------------------------------------------------------------------
  // network automation surface
  // --------------------------------------------------------------------------

  getCurrentNetwork(): NetworkEnvironmentSnapshot {
    return NetworkWatcher.queryCurrentEnvironment();
  }

  getLastAutomationDecision(): AutomationDecision | null {
    return this.lastDecision;
  }

  async getAutomationConfig(): Promise<NetworkAutomationConfig> {
    if (this.settings === null) {
      return this.defaultAutomation();
    }
    const snap: ProxySettingsSnapshot = await this.settings.loadAll();
    return snap.automation;
  }

  async saveAutomationConfig(cfg: NetworkAutomationConfig): Promise<void> {
    if (this.settings === null) {
      return;
    }
    await this.settings.saveAutomation(cfg);
  }

  /** Force a policy evaluation against the CURRENT environment. */
  async applyAutomationNow(): Promise<AutomationDecision> {
    const env: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
    NetworkWatcher.refreshNow();
    return this.evaluateAndApply(env);
  }

  // --------------------------------------------------------------------------
  // data surface
  // --------------------------------------------------------------------------

  async probeDelay(nodeName: string, url?: string, timeoutMs?: number): Promise<number> {
    if (this.state !== ProxyRuntimeState.RUNNING) {
      return -1;
    }
    const probeUrl: string = url !== undefined && url.length > 0
      ? url : PRIMARY_PROBE_URL;
    const timeout: number = timeoutMs !== undefined && timeoutMs > 0
      ? timeoutMs : PROBE_TIMEOUT_MS;
    const result: ControlResult = await this.control(
      '/proxies/' + encodeURIComponent(nodeName) +
      '/delay?timeout=' + timeout.toString() + '&url=' + encodeURIComponent(probeUrl),
      http.RequestMethod.GET);
    if (!result.ok) {
      return -1;
    }
    try {
      const parsed: DelayResponse = JSON.parse(result.body) as DelayResponse;
      if (typeof parsed.delay === 'number' && parsed.delay > 0) {
        return parsed.delay;
      }
    } catch (err) {
      // Non-JSON body: treat as probe failure.
    }
    return -1;
  }

  async refreshTraffic(): Promise<ProxyTraffic> {
    const empty: ProxyTraffic = {
      uploadBytes: 0,
      downloadBytes: 0,
      activeConnections: 0
    };
    if (this.state !== ProxyRuntimeState.RUNNING) {
      return empty;
    }
    const result: ControlResult = await this.control('/connections', http.RequestMethod.GET);
    if (!result.ok || result.body.length === 0) {
      return empty;
    }
    try {
      const body: ConnectionsBody = JSON.parse(result.body) as ConnectionsBody;
      const conns: Array<Object> = body.connections !== undefined &&
        body.connections !== null && Array.isArray(body.connections)
        ? body.connections : [];
      const traffic: ProxyTraffic = {
        uploadBytes: typeof body.uploadTotal === 'number' ? body.uploadTotal : 0,
        downloadBytes: typeof body.downloadTotal === 'number' ? body.downloadTotal : 0,
        activeConnections: conns.length
      };
      this.snapshot.traffic = traffic;
      return traffic;
    } catch (err) {
      return empty;
    }
  }

  getLoadedNodes(): Array<ProxyNode> {
    if (this.subs !== null) {
      return this.subs.getLoadedNodes();
    }
    return [];
  }

  getLoadedGroups(): Array<ProxyGroup> {
    if (this.subs !== null) {
      return this.subs.getLoadedGroups();
    }
    return [];
  }

  /**
   * Subscription registry accessor (Phase 3 wiring): the shell shares the
   * manager's single Subscriptions instance so add/refresh/activate calls and
   * startCore() always see the same records and node cache.
   */
  getSubscriptions(): Subscriptions | null {
    return this.subs;
  }

  /**
   * Ensure libmihomo.so is dlopen'd before ANY NAPI call that needs it
   * (normalizeSubscription during subscription import, start during enable).
   * Idempotent: cheap after the first successful load.
   */
  ensureCoreLoaded(): boolean {
    if (MihomoCore.isAvailable()) {
      return true;
    }
    if (this.bundleCodeDir.length === 0 || this.filesDir.length === 0) {
      return false;
    }
    return MihomoCore.load(this.bundleCodeDir, this.filesDir).ok;
  }

  // --------------------------------------------------------------------------
  // core lifecycle internals
  // --------------------------------------------------------------------------

  private async startCore(generation: number): Promise<EnableResult> {
    if (this.settings === null || this.subs === null) {
      return { ok: false, error: 'runtime not wired' };
    }
    const snap: ProxySettingsSnapshot = await this.settings.loadAll();
    this.mode = snap.mode;
    // Local-only read (never network here; explicit refresh paths own that).
    const data = await this.subs.getActiveData();
    if (data === null || data.proxies.length === 0) {
      return this.failEnable('no local nodes; refresh a subscription first');
    }
    if (generation !== this.lifecycleGeneration) {
      return { ok: false, error: 'start canceled' };
    }
    const load = MihomoCore.load(this.bundleCodeDir, this.filesDir);
    if (!load.ok) {
      return this.failEnable('kernel load failed: ' + (load.error !== undefined ? load.error : 'unknown'));
    }
    // Phase 1D chain injection (optional): resolve transit/landing YAML.
    let chain: ChainConfigInjection | null = null;
    if (this.chainInjectionBuilder !== null && this.mode === ProxyMode.CHAINED) {
      try {
        chain = await this.chainInjectionBuilder();
      } catch (err) {
        this.logWarn('chain builder failed: ' + JSON.stringify(err));
        chain = null;
      }
    }
    // Persisted selections -> Map for the builder.
    const selections: Map<string, string> = new Map();
    for (let i = 0; i < snap.groupSelections.length; i++) {
      selections.set(snap.groupSelections[i].group, snap.groupSelections[i].node);
    }
    const input: BuildConfigInput = {
      mixedPort: snap.mixedPort,
      controllerPort: snap.controllerPort,
      controllerSecret: this.secret,
      filesDir: this.filesDir,
      parsed: data,
      groupSelections: selections,
      mode: this.mode,
      chainInjection: chain !== undefined && chain !== null ? chain : undefined,
      preferUsOrder: true
    };
    const yaml: string = ConfigBuilder.buildMihomoConfig(input);
    const configPath: string = this.filesDir + '/mihomo_active.yaml';
    try {
      const f = fileIo.openSync(configPath,
        fileIo.OpenMode.CREATE | fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.TRUNC);
      try {
        fileIo.writeSync(f.fd, yaml);
      } finally {
        fileIo.closeSync(f);
      }
    } catch (err) {
      return this.failEnable('config write failed: ' + this.errText(err));
    }
    const exitGroup: string = chain !== null ? chain.primaryExitGroupName : 'Muse · 出口';
    this.snapshot.state = ProxyRuntimeState.STARTING;
    this.snapshot.mode = this.mode;
    this.snapshot.activeGroup = exitGroup;
    this.snapshot.mixedPort = snap.mixedPort;
    this.snapshot.controllerPort = snap.controllerPort;
    const started = await MihomoCore.start(configPath);
    if (generation !== this.lifecycleGeneration) {
      return { ok: false, error: 'start canceled' };
    }
    if (!started.ok) {
      MihomoCore.stop();
      return this.failEnable('kernel start failed: ' +
        (started.lastError !== undefined ? started.lastError
          : (started.error !== undefined ? started.error : 'unknown')));
    }
    // Bounded readiness probe: count + total-time double bound.
    let ready: boolean = false;
    const deadline: number = Date.now() + READY_PROBE_CAP_MS;
    for (let i = 0; i < READY_PROBE_MAX_TRIES; i++) {
      if (Date.now() >= deadline) {
        break;
      }
      const probe = await this.control('/version', http.RequestMethod.GET, '', true);
      if (generation !== this.lifecycleGeneration) {
        return { ok: false, error: 'start canceled' };
      }
      if (probe.ok) {
        ready = true;
        break;
      }
      await ProxyManagerImpl.sleep(READY_PROBE_INTERVAL_MS);
    }
    if (!ready) {
      MihomoCore.stop();
      return this.failEnable('controller not ready; retry');
    }
    try {
      await this.applyWebProxy(snap.mixedPort);
    } catch (err) {
      MihomoCore.stop();
      return this.failEnable('apply web proxy failed: ' + this.errText(err));
    }
    if (generation !== this.lifecycleGeneration) {
      await this.removeWebProxy();
      return { ok: false, error: 'start canceled' };
    }
    this.snapshot.state = ProxyRuntimeState.RUNNING;
    this.snapshot.lastError = '';
    return { ok: true };
  }

  private cleanupAfterFailure(): void {
    try {
      this.removeWebProxy().catch(() => {});
    } catch (err) {
      // Best effort.
    }
    MihomoCore.stop();
  }

  // --------------------------------------------------------------------------
  // network automation internals
  // --------------------------------------------------------------------------

  private async handleNetworkChange(env: NetworkEnvironmentSnapshot): Promise<void> {
    // Leaving the old network clears any manual override held on it.
    if (this.manualOverrideNetworkKey.length > 0 &&
      this.manualOverrideNetworkKey !== env.networkKey) {
      this.manualOverrideNetworkKey = '';
    }
    await this.evaluateAndApply(env);
  }

  private async evaluateAndApply(env: NetworkEnvironmentSnapshot): Promise<AutomationDecision> {
    const config: NetworkAutomationConfig = await this.getAutomationConfig();
    const decision: AutomationDecision =
      evaluateNetworkPolicy(config, env, this.manualOverrideNetworkKey);
    this.lastDecision = decision;
    this.logInfo('automation decision: ' + decision.action + ' matched=' +
      decision.matched.toString() + ' suppressed=' +
      decision.suppressedByManualOverride.toString() + ' key=' + decision.networkKey);
    if (decision.suppressedByManualOverride) {
      return decision;
    }
    if (decision.action === NetworkAutoAction.DISABLE_PROXY) {
      if (this.state === ProxyRuntimeState.RUNNING) {
        await this.disable();
      }
    } else if (decision.action === NetworkAutoAction.ENABLE_STANDARD) {
      if (this.state !== ProxyRuntimeState.RUNNING || this.mode !== ProxyMode.STANDARD) {
        await this.setMode(ProxyMode.STANDARD);
        if (this.state !== ProxyRuntimeState.RUNNING) {
          await this.enable();
        }
      }
    } else if (decision.action === NetworkAutoAction.ENABLE_CHAINED) {
      if (this.state !== ProxyRuntimeState.RUNNING || this.mode !== ProxyMode.CHAINED) {
        await this.setMode(ProxyMode.CHAINED);
        if (this.state !== ProxyRuntimeState.RUNNING) {
          await this.enable();
        }
      }
    }
    // KEEP: nothing to do.
    return decision;
  }

  /** Record the current network key as holding a manual user decision. */
  private recordManualOverride(): void {
    try {
      const env: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
      this.manualOverrideNetworkKey = env.networkKey;
    } catch (err) {
      this.manualOverrideNetworkKey = '';
    }
  }

  private defaultAutomation(): NetworkAutomationConfig {
    return {
      enabled: false,
      respectManualOverrideUntilNetworkChanges: true,
      cellularAction: NetworkAutoAction.ENABLE_STANDARD,
      defaultWifiAction: NetworkAutoAction.KEEP,
      ethernetAction: NetworkAutoAction.KEEP,
      offlineAction: NetworkAutoAction.KEEP,
      ssidRules: []
    };
  }

  // --------------------------------------------------------------------------
  // controller HTTP + webview proxy
  // --------------------------------------------------------------------------

  /**
   * Local controller request. ALWAYS usingProxy:false (must never route
   * through the proxy it manages) and ALWAYS Bearer-authenticated.
   */
  private async control(path: string, method: http.RequestMethod = http.RequestMethod.GET,
    body: string = '', probe: boolean = false): Promise<ControlResult> {
    const request = http.createHttp();
    try {
      const port: number = this.snapshot.controllerPort > 0
        ? this.snapshot.controllerPort : DEFAULT_CONTROLLER_PORT;
      const response = await request.request(
        'http://127.0.0.1:' + port.toString() + path, {
        method: method,
        header: {
          'Authorization': 'Bearer ' + this.secret,
          'Content-Type': 'application/json'
        },
        extraData: body,
        connectTimeout: 700,
        readTimeout: probe ? 2000 : 10000,
        expectDataType: http.HttpDataType.STRING,
        usingCache: false,
        usingProxy: false
      });
      const text: string = typeof response.result === 'string' ? response.result : '';
      const ok: boolean = response.responseCode >= 200 && response.responseCode < 300;
      return {
        ok: ok,
        body: text,
        error: ok ? undefined : 'controller request failed (' +
          response.responseCode.toString() + ')'
      };
    } catch (err) {
      return { ok: false, body: '', error: 'cannot reach proxy controller' };
    } finally {
      request.destroy();
    }
  }

  private async putSelection(group: string, name: string): Promise<ControlResult> {
    const payload: SelectionBody = { name: name };
    return this.control('/proxies/' + encodeURIComponent(group),
      http.RequestMethod.PUT, JSON.stringify(payload));
  }

  private applyWebProxy(mixedPort: number): Promise<void> {
    return new Promise<void>((resolve, reject) => {
      const timer: number = setTimeout(() => reject(new Error('apply web proxy timeout')),
        WEB_PROXY_TIMEOUT_MS);
      try {
        const cfg = new webview.ProxyConfig();
        cfg.clearImplicitRules();
        cfg.insertProxyRule('http://127.0.0.1:' + mixedPort.toString());
        cfg.insertProxyRule('socks://127.0.0.1:' + mixedPort.toString());
        webview.ProxyController.applyProxyOverride(cfg, () => {
          clearTimeout(timer);
          resolve();
        });
      } catch (err) {
        clearTimeout(timer);
        reject(new Error(this.errText(err)));
      }
    });
  }

  private removeWebProxy(): Promise<void> {
    return new Promise<void>((resolve, reject) => {
      const timer: number = setTimeout(() => reject(new Error('remove web proxy timeout')),
        WEB_PROXY_TIMEOUT_MS);
      try {
        webview.ProxyController.removeProxyOverride(() => {
          clearTimeout(timer);
          resolve();
        });
      } catch (err) {
        clearTimeout(timer);
        reject(new Error(this.errText(err)));
      }
    });
  }

  // --------------------------------------------------------------------------
  // state publishing / errors
  // --------------------------------------------------------------------------

  private publish(state: ProxyRuntimeState, changed: boolean = false): void {
    this.state = state;
    this.snapshot.state = state;
    this.snapshot.mode = this.mode;
    // Isolate listener failures: one throwing listener must not break the
    // caller's try/finally (busy would otherwise stay latched).
    for (let i = 0; i < this.listeners.length; i++) {
      try {
        this.listeners[i](this.snapshot);
      } catch (err) {
        this.logError('snapshot listener exception: ' + JSON.stringify(err));
      }
    }
    if (changed) {
      // reserved for route-change semantics in later phases
    }
  }

  private fail(message: string): void {
    this.lastError = message;
    this.snapshot.lastError = message;
    this.publish(ProxyRuntimeState.ERROR);
    this.logError(message);
  }

  private failBool(message: string): boolean {
    this.fail(message);
    return false;
  }

  private failEnable(message: string): EnableResult {
    this.fail(message);
    return { ok: false, error: message };
  }

  private logInfo(msg: string): void {
    if (this.logger !== null) {
      this.logger.info(TAG, msg);
    } else {
      console.info(TAG + ': ' + msg);
    }
  }

  private logWarn(msg: string): void {
    if (this.logger !== null) {
      this.logger.warn(TAG, msg);
    } else {
      console.warn(TAG + ': ' + msg);
    }
  }

  private logError(msg: string): void {
    if (this.logger !== null) {
      this.logger.error(TAG, msg);
    } else {
      console.error(TAG + ': ' + msg);
    }
  }

  private errText(err: Object | null | undefined): string {
    return err instanceof Error ? err.message : JSON.stringify(err);
  }

  private static emptySnapshot(): ProxySnapshot {
    return {
      state: ProxyRuntimeState.IDLE,
      mode: ProxyMode.DIRECT,
      activeSubscriptionId: '',
      activeGroup: '',
      activeNode: '',
      activeDelayMs: 0,
      mixedPort: DEFAULT_MIXED_PORT,
      controllerPort: DEFAULT_CONTROLLER_PORT,
      traffic: {
        uploadBytes: 0,
        downloadBytes: 0,
        activeConnections: 0
      },
      attribution: {
        status: HopAttributionStatus.UNKNOWN,
        chainDelayMs: 0,
        frontDelayMs: 0,
        overheadMs: 0,
        activeChainName: '',
        activeFrontName: '',
        checkedAt: 0
      },
      lastError: ''
    };
  }

  private static sleep(ms: number): Promise<void> {
    return new Promise<void>((resolve) => {
      setTimeout(resolve, ms);
    });
  }
}
