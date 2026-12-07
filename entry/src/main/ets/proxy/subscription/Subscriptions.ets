/**
 * Subscriptions.ets — multi-subscription registry with strict local-only
 * read semantics.
 *
 * Data model:
 *   - Registry metadata (records) persisted via IPreferencesStore as JSON.
 *   - Raw normalized YAML cached per subscription at
 *     <filesDir>/subscriptions/<id>.yaml (written ONLY after a successful
 *     fetch; parsed on demand, never through the network).
 *
 * THE LOCAL-ONLY READ CONTRACT (hard requirement):
 *   getActiveData() NEVER touches the network. It reads memory cache ->
 *   disk YAML. Network fetches happen ONLY through explicit
 *   refreshSubscription(id) / addSubscriptionFromUrl(...) calls, so opening
 *   a settings page can never silently re-download nodes.
 */

import { fileIo } from '@kit.CoreFileKit';
import { ILogger, IPreferencesStore } from '../../contracts/CoreContracts';
import { ProxyGroup, ProxyNode, SubscriptionRecord } from '../../contracts/ProxyContracts';
import {
  ParsedSubscriptionData,
  SubscriptionLoader,
  SubscriptionParseResult
} from './SubscriptionLoader';

const TAG: string = 'Subscriptions';

const KEY_REGISTRY: string = 'subs.registry';
const KEY_ACTIVE_ID: string = 'subs.active_id';
const SUB_DIR: string = 'subscriptions';

/** Registry JSON model (IPreferencesStore holds strings). */
interface RegistryEntry {
  id: string;
  name: string;
  url: string;
  updatedAt: number;
  nodeCount: number;
  updateIntervalHours: number;
  active: boolean;
}

export interface SubscriptionOpResult {
  ok: boolean;
  record?: SubscriptionRecord;
  data?: ParsedSubscriptionData;
  error?: string;
}

export class Subscriptions {
  private prefs: IPreferencesStore | null = null;
  private logger: ILogger | null = null;
  private filesDir: string = '';
  private records: Array<SubscriptionRecord> = [];
  private activeId: string = '';
  /** id -> parsed data memory cache (populated by local reads and fetches). */
  private dataCache: Map<string, ParsedSubscriptionData> = new Map();
  private initialized: boolean = false;

  constructor(prefs: IPreferencesStore | null, filesDir: string, logger: ILogger | null) {
    this.prefs = prefs;
    this.filesDir = filesDir;
    this.logger = logger;
  }

  /** Load registry from preferences (idempotent). */
  async init(): Promise<void> {
    if (this.initialized) {
      return;
    }
    const prefs: IPreferencesStore | null = this.prefs;
    if (prefs === null) {
      this.initialized = true;
      return;
    }
    try {
      const raw: string = prefs.getString(KEY_REGISTRY, '[]');
      this.records = this.parseRegistry(raw);
      this.activeId = prefs.getString(KEY_ACTIVE_ID, '');
      if (this.activeId.length === 0 && this.records.length > 0) {
        this.activeId = this.records[0].id;
      }
    } catch (err) {
      this.logWarn('init failed: ' + JSON.stringify(err));
    }
    this.initialized = true;
  }

  /** All subscription records (read-only copy semantics by convention). */
  list(): Array<SubscriptionRecord> {
    return this.records;
  }

  getActiveId(): string {
    return this.activeId;
  }

  getActive(): SubscriptionRecord | null {
    for (let i = 0; i < this.records.length; i++) {
      if (this.records[i].id === this.activeId) {
        return this.records[i];
      }
    }
    return this.records.length > 0 ? this.records[0] : null;
  }

  /** Switch the active subscription. */
  async setActive(id: string): Promise<void> {
    this.activeId = id;
    const prefs: IPreferencesStore | null = this.prefs;
    if (prefs !== null) {
      try {
        await prefs.putString(KEY_ACTIVE_ID, id);
      } catch (err) {
        this.logWarn('setActive persist failed: ' + JSON.stringify(err));
      }
    }
  }

  /**
   * LOCAL-ONLY read of the active subscription's parsed data.
   * Memory cache -> disk YAML. NEVER fetches.
   * Returns null when nothing is cached; callers then point the user at an
   * explicit refresh action.
   */
  async getActiveData(): Promise<ParsedSubscriptionData | null> {
    const active: SubscriptionRecord | null = this.getActive();
    if (active === null) {
      return null;
    }
    return this.loadCached(active.id);
  }

  /** Add a subscription by URL and immediately fetch it (explicit network). */
  async addSubscriptionFromUrl(url: string, name: string): Promise<SubscriptionOpResult> {
    await this.init();
    const trimmed: string = url.trim();
    if (trimmed.length === 0) {
      return { ok: false, error: 'url is empty' };
    }
    // Duplicate URL -> return the existing record untouched.
    for (let i = 0; i < this.records.length; i++) {
      if (this.records[i].url === trimmed) {
        return { ok: true, record: this.records[i] };
      }
    }
    const id: string = Date.now().toString() + '_' + Math.floor(Math.random() * 1000).toString();
    const displayName: string = name.trim().length > 0 ? name.trim() : nameFromUrl(trimmed);
    const record: SubscriptionRecord = {
      id: id,
      name: displayName,
      url: trimmed,
      updatedAt: 0,
      nodeCount: 0,
      updateIntervalHours: 0,
      active: true
    };
    // Fetch first: a registration without data is useless to the user.
    const fetched: SubscriptionOpResult = await this.fetchInto(record);
    if (!fetched.ok) {
      return fetched;
    }
    this.records.push(record);
    if (this.activeId.length === 0) {
      this.activeId = id;
    }
    await this.persist();
    return { ok: true, record: record, data: fetched.data };
  }

  /** Add a subscription from directly pasted YAML / URI text (no network). */
  async addSubscriptionFromText(text: string, name: string): Promise<SubscriptionOpResult> {
    await this.init();
    if (text.trim().length === 0) {
      return { ok: false, error: 'pasted content is empty' };
    }
    const parsed: SubscriptionParseResult = await SubscriptionLoader.parsePasted(text);
    if (!parsed.ok) {
      return { ok: false, error: parsed.error !== undefined ? parsed.error : 'parse failed' };
    }
    const id: string = Date.now().toString() + '_' + Math.floor(Math.random() * 1000).toString();
    const record: SubscriptionRecord = {
      id: id,
      name: name.trim().length > 0 ? name.trim() : 'pasted-' + id.substring(id.length - 4),
      url: '',
      updatedAt: Date.now(),
      nodeCount: parsed.data.proxies.length,
      updateIntervalHours: 0,
      active: true
    };
    await this.writeRawYaml(id, parsed.rawYaml);
    this.dataCache.set(id, parsed.data);
    this.records.push(record);
    if (this.activeId.length === 0) {
      this.activeId = id;
    }
    await this.persist();
    return { ok: true, record: record, data: parsed.data };
  }

  /**
   * EXPLICIT network refresh of one subscription (the ONLY network path
   * besides addSubscriptionFromUrl). Falls back to the previous cache when
   * the fetch fails, so a provider outage never wipes local nodes.
   */
  async refreshSubscription(id: string): Promise<SubscriptionOpResult> {
    await this.init();
    let target: SubscriptionRecord | null = null;
    for (let i = 0; i < this.records.length; i++) {
      if (this.records[i].id === id) {
        target = this.records[i];
        break;
      }
    }
    if (target === null) {
      return { ok: false, error: 'subscription not found' };
    }
    const result: SubscriptionOpResult = await this.fetchInto(target);
    if (result.ok) {
      await this.persist();
    }
    return result;
  }

  /** Remove a subscription: registry entry, disk cache, memory cache. */
  async remove(id: string): Promise<void> {
    const next: Array<SubscriptionRecord> = [];
    for (let i = 0; i < this.records.length; i++) {
      if (this.records[i].id !== id) {
        next.push(this.records[i]);
      }
    }
    this.records = next;
    this.dataCache.delete(id);
    if (this.activeId === id) {
      this.activeId = this.records.length > 0 ? this.records[0].id : '';
      const prefs: IPreferencesStore | null = this.prefs;
      if (prefs !== null) {
        try {
          await prefs.putString(KEY_ACTIVE_ID, this.activeId);
        } catch (err) {
          this.logWarn('remove: activeId persist failed: ' + JSON.stringify(err));
        }
      }
    }
    const path: string = this.cachePath(id);
    try {
      if (fileIo.accessSync(path)) {
        fileIo.unlinkSync(path);
      }
    } catch (err) {
      this.logWarn('remove: cache unlink failed: ' + JSON.stringify(err));
    }
    await this.persist();
  }

  /** Latest loaded node list for the active subscription (empty when none). */
  getLoadedNodes(): Array<ProxyNode> {
    const active: SubscriptionRecord | null = this.getActive();
    if (active === null) {
      return [];
    }
    const data: ParsedSubscriptionData | undefined = this.dataCache.get(active.id);
    return data !== undefined ? data.proxies : [];
  }

  /** Latest loaded group list for the active subscription (empty when none). */
  getLoadedGroups(): Array<ProxyGroup> {
    const active: SubscriptionRecord | null = this.getActive();
    if (active === null) {
      return [];
    }
    const data: ParsedSubscriptionData | undefined = this.dataCache.get(active.id);
    return data !== undefined ? data.groups : [];
  }

  // --------------------------------------------------------------------------
  // internals
  // --------------------------------------------------------------------------

  /** Fetch + cache one record; updates record metadata in place on success. */
  private async fetchInto(record: SubscriptionRecord): Promise<SubscriptionOpResult> {
    if (record.url.length === 0) {
      // Pasted subscriptions have no source URL; nothing to refresh.
      return { ok: false, error: 'subscription has no source url (pasted content)' };
    }
    const parsed: SubscriptionParseResult = await SubscriptionLoader.fetchAndParse(record.url);
    if (!parsed.ok) {
      // Network/parse failure: fall back to whatever cache still exists.
      const cached: ParsedSubscriptionData | null = await this.loadCached(record.id);
      if (cached !== null && cached.proxies.length > 0) {
        return {
          ok: true,
          record: record,
          data: cached,
          error: 'fetch failed, using local cache (' +
            (parsed.error !== undefined ? parsed.error : 'unknown') + ')'
        };
      }
      return { ok: false, error: parsed.error !== undefined ? parsed.error : 'fetch failed' };
    }
    await this.writeRawYaml(record.id, parsed.rawYaml);
    this.dataCache.set(record.id, parsed.data);
    record.updatedAt = Date.now();
    record.nodeCount = parsed.data.proxies.length;
    record.updateIntervalHours = parsed.updateIntervalHours;
    return { ok: true, record: record, data: parsed.data };
  }

  /** Read from memory cache, else parse the on-disk YAML (no network). */
  private async loadCached(id: string): Promise<ParsedSubscriptionData | null> {
    const mem: ParsedSubscriptionData | undefined = this.dataCache.get(id);
    if (mem !== undefined) {
      return mem;
    }
    const path: string = this.cachePath(id);
    try {
      if (!fileIo.accessSync(path)) {
        return null;
      }
      const content: string = fileIo.readTextSync(path);
      if (content.length === 0) {
        return null;
      }
      const data: ParsedSubscriptionData = SubscriptionLoader.parseYaml(content);
      this.dataCache.set(id, data);
      return data;
    } catch (err) {
      this.logWarn('loadCached failed: ' + JSON.stringify(err));
      return null;
    }
  }

  private cachePath(id: string): string {
    return this.filesDir + '/' + SUB_DIR + '/' + id + '.yaml';
  }

  private async writeRawYaml(id: string, yaml: string): Promise<void> {
    if (yaml.length === 0) {
      return;
    }
    try {
      const dir: string = this.filesDir + '/' + SUB_DIR;
      if (!fileIo.accessSync(dir)) {
        fileIo.mkdirSync(dir, true);
      }
      const path: string = this.cachePath(id);
      const f = fileIo.openSync(path,
        fileIo.OpenMode.CREATE | fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.TRUNC);
      try {
        fileIo.writeSync(f.fd, yaml);
      } finally {
        fileIo.closeSync(f);
      }
    } catch (err) {
      this.logWarn('writeRawYaml failed: ' + JSON.stringify(err));
    }
  }

  private parseRegistry(raw: string): Array<SubscriptionRecord> {
    if (raw.length === 0) {
      return [];
    }
    const out: Array<SubscriptionRecord> = [];
    let parsed: Object | null = null;
    try {
      parsed = JSON.parse(raw) as Object | null;
    } catch (err) {
      return out;
    }
    if (!Array.isArray(parsed)) {
      return out;
    }
    const arr: Array<Object> = parsed as Array<Object>;
    for (let i = 0; i < arr.length; i++) {
      const item: Object | null = arr[i];
      if (item === null || item === undefined || typeof item !== 'object') {
        continue;
      }
      const io: Object = item as Object;
      const id: string = strField(io, 'id');
      if (id.length === 0) {
        continue;
      }
      out.push({
        id: id,
        name: strField(io, 'name'),
        url: strField(io, 'url'),
        updatedAt: numField(io, 'updatedAt'),
        nodeCount: numField(io, 'nodeCount'),
        updateIntervalHours: numField(io, 'updateIntervalHours'),
        active: boolField(io, 'active')
      });
    }
    return out;
  }

  private async persist(): Promise<void> {
    const prefs: IPreferencesStore | null = this.prefs;
    if (prefs === null) {
      return;
    }
    try {
      await prefs.putString(KEY_REGISTRY, JSON.stringify(this.records));
      await prefs.putString(KEY_ACTIVE_ID, this.activeId);
    } catch (err) {
      this.logWarn('persist failed: ' + JSON.stringify(err));
    }
  }

  private logWarn(msg: string): void {
    if (this.logger !== null) {
      this.logger.warn(TAG, msg);
    } else {
      console.warn(TAG + ': ' + msg);
    }
  }
}

function strField(obj: Object, key: string): string {
  const v: Object | undefined = (obj as Record<string, Object>)[key];
  return typeof v === 'string' ? v as string : '';
}

function numField(obj: Object, key: string): number {
  const v: Object | undefined = (obj as Record<string, Object>)[key];
  return typeof v === 'number' ? v as number : 0;
}

function boolField(obj: Object, key: string): boolean {
  const v: Object | undefined = (obj as Record<string, Object>)[key];
  return typeof v === 'boolean' ? v as boolean : false;
}

/** Guess a display name from the URL (first host segment). */
function nameFromUrl(url: string): string {
  const marker: string = '://';
  let hostStart: number = url.indexOf(marker);
  if (hostStart < 0) {
    return 'subscription';
  }
  hostStart += marker.length;
  let hostEnd: number = url.indexOf('/', hostStart);
  if (hostEnd < 0) {
    hostEnd = url.length;
  }
  const host: string = url.substring(hostStart, hostEnd);
  const parts: Array<string> = host.split('.');
  return parts.length > 0 && parts[0].length > 0 ? parts[0] : host;
}
