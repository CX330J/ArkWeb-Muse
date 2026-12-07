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

/** One subscription's cached data fed into the multi-provider pool merge. */
export interface PooledSubscriptionInput {
  subscriptionName: string;
  data: ParsedSubscriptionData;
}

/** Generated group names that subscription groups must never shadow. */
const RESERVED_GROUP_NAMES: Array<string> = [
  'Muse · 出口', 'Muse · 链式出口', 'Muse · 自动选择',
  '自动容灾优选', '邻近优选池', '远端备用池'
];

/** Placeholder airport tags replaced by the owning subscription's name. */
function isGenericAirportTag(tag: string): boolean {
  const t: string = tag.trim().toLowerCase();
  return t.length === 0 || t === 'airport' || t === 'unknown' || t === 'default';
}

/** Quote a YAML scalar with double quotes (escape backslash + quote). */
function quoteYamlScalar(s: string): string {
  return '"' + s.replace(/\\/g, '\\\\').replace(/"/g, '\\"') + '"';
}

/**
 * Rewrite a node block's `name` scalar in place (first occurrence only),
 * preserving indentation. The new name is ALWAYS quoted: disambiguated names
 * start with `[`, which YAML would otherwise parse as a flow sequence.
 */
function renameNodeLines(lines: Array<string>, newName: string): Array<string> {
  const quoted: string = quoteYamlScalar(newName);
  const out: Array<string> = [];
  let replaced: boolean = false;
  for (let i = 0; i < lines.length; i++) {
    const line: string = lines[i];
    const trimmed: string = line.trim();
    const indent: number = line.length - line.trimStart().length;
    if (!replaced && (trimmed.startsWith('- name:') || trimmed.startsWith('name:'))) {
      const dash: string = trimmed.startsWith('- name:') ? '- ' : '';
      out.push(' '.repeat(indent) + dash + 'name: ' + quoted);
      replaced = true;
      continue;
    }
    out.push(line);
  }
  if (!replaced) {
    out.unshift('- name: ' + quoted);
  }
  return out;
}

/** Clone a node into the pooled view with a unique name + airport tag. */
function cloneNodeForPool(node: ProxyNode, newName: string, airport: string): ProxyNode {
  const lines: Array<string> = newName !== node.name
    ? renameNodeLines(node.lines, newName)
    : node.lines.slice();
  const pooled: ProxyNode = {
    name: newName,
    type: node.type,
    server: node.server,
    port: node.port,
    lines: lines,
    airport: isGenericAirportTag(node.airport) ? airport : node.airport,
    regionCode: node.regionCode,
    regionLabel: node.regionLabel,
    regionTier: node.regionTier,
    isNativeTag: node.isNativeTag,
    delayMs: node.delayMs,
    alive: node.alive
  };
  if (node.multiplier !== undefined) {
    pooled.multiplier = node.multiplier;
  }
  if (node.ispTag !== undefined) {
    pooled.ispTag = node.ispTag;
  }
  return pooled;
}

function findGroup(groups: Array<ProxyGroup>, name: string): ProxyGroup | null {
  for (let i = 0; i < groups.length; i++) {
    if (groups[i].name === name) {
      return groups[i];
    }
  }
  return null;
}

function isBuiltinGroupTarget(name: string): boolean {
  const upper: string = name.toUpperCase();
  return upper === 'DIRECT' || upper === 'REJECT' || upper === 'REJECT-DROP' ||
    upper === 'PASS' || upper === 'COMPATIBLE' || upper === 'GLOBAL';
}

/**
 * Merge ALL saved subscriptions into ONE ParsedSubscriptionData (pure):
 * - every node's `airport` becomes its subscription name (unless the node
 *   already carries a real airport tag), so FallbackComposer can alternate
 *   providers;
 * - duplicate node names are disambiguated as `[<subName>] <origName>` in
 *   BOTH `node.name` and the block's `name:` scalar line;
 * - groups are merged by name, members are remapped through the renames and
 *   dangling references (to filtered/missing nodes or dropped groups) are
 *   removed. Input data is never mutated (nodes are cloned).
 *
 * Rules / rule-providers are intentionally NOT merged: providers ship
 * conflicting rule sets and this app proxies only its own WebView, so the
 * generated ConfigBuilder rules (bypass + QUIC reject + MATCH) are the
 * authoritative routing set for the pooled config.
 */
export function mergeSubscriptionPools(inputs: Array<PooledSubscriptionInput>): ParsedSubscriptionData {
  const proxies: Array<ProxyNode> = [];
  const groups: Array<ProxyGroup> = [];
  const usedNames: Set<string> = new Set<string>();
  for (let s = 0; s < inputs.length; s++) {
    const input: PooledSubscriptionInput = inputs[s];
    const trimmedName: string = input.subscriptionName.trim();
    const subName: string = trimmedName.length > 0
      ? trimmedName : '订阅' + (s + 1).toString();
    const renames: Map<string, string> = new Map<string, string>();
    for (let i = 0; i < input.data.proxies.length; i++) {
      const node: ProxyNode = input.data.proxies[i];
      let name: string = node.name;
      if (usedNames.has(name)) {
        let candidate: string = '[' + subName + '] ' + node.name;
        let suffix: number = 2;
        while (usedNames.has(candidate)) {
          candidate = '[' + subName + ' #' + suffix.toString() + '] ' + node.name;
          suffix++;
        }
        renames.set(node.name, candidate);
        name = candidate;
      }
      usedNames.add(name);
      proxies.push(cloneNodeForPool(node, name, subName));
    }
    for (let g = 0; g < input.data.groups.length; g++) {
      const src: ProxyGroup = input.data.groups[g];
      if (RESERVED_GROUP_NAMES.indexOf(src.name) >= 0) {
        continue;
      }
      let target: ProxyGroup;
      const existing: ProxyGroup | null = findGroup(groups, src.name);
      if (existing === null) {
        const created: ProxyGroup = {
          name: src.name,
          type: src.type,
          members: [],
          now: ''
        };
        groups.push(created);
        target = created;
      } else {
        target = existing;
      }
      for (let m = 0; m < src.members.length; m++) {
        const rawMember: string = src.members[m];
        const renamed: string | undefined = renames.get(rawMember);
        const member: string = renamed !== undefined ? renamed : rawMember;
        if (member.length > 0 && target.members.indexOf(member) < 0) {
          target.members.push(member);
        }
      }
    }
  }
  // Drop references to names that do not exist in the merged config, then
  // drop groups that became empty (mihomo rejects an empty proxies list).
  const nodeNames: Set<string> = new Set<string>();
  for (let i = 0; i < proxies.length; i++) {
    nodeNames.add(proxies[i].name);
  }
  const groupNames: Set<string> = new Set<string>();
  for (let i = 0; i < groups.length; i++) {
    groupNames.add(groups[i].name);
  }
  let changed: boolean = true;
  let guard: number = 0;
  while (changed && guard < 4) {
    changed = false;
    guard++;
    for (let i = groups.length - 1; i >= 0; i--) {
      const g: ProxyGroup = groups[i];
      const kept: Array<string> = [];
      for (let m = 0; m < g.members.length; m++) {
        const member: string = g.members[m];
        if (nodeNames.has(member) || groupNames.has(member) || isBuiltinGroupTarget(member)) {
          kept.push(member);
        } else {
          changed = true;
        }
      }
      g.members = kept;
      if (g.members.length === 0) {
        groups.splice(i, 1);
        groupNames.delete(g.name);
        changed = true;
      }
    }
  }
  const merged: ParsedSubscriptionData = {
    proxies: proxies,
    groups: groups,
    ruleProviders: [],
    rules: []
  };
  return merged;
}

export class Subscriptions {
  private prefs: IPreferencesStore | null = null;
  private logger: ILogger | null = null;
  private filesDir: string = '';
  private records: Array<SubscriptionRecord> = [];
  private activeId: string = '';
  /** id -> parsed data memory cache (populated by local reads and fetches). */
  private dataCache: Map<string, ParsedSubscriptionData> = new Map();
  /** Merged view over ALL saved subscriptions (redundant pool). */
  private pooledNodes: Array<ProxyNode> = [];
  private pooledGroups: Array<ProxyGroup> = [];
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
    // Active-first ordering changed: refresh the merged redundant pool.
    await this.getPooledData();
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

  /**
   * LOCAL-ONLY merged view over ALL saved subscriptions (redundant pool).
   *
   * Memory cache -> disk YAML per record; NEVER touches the network. The
   * active subscription is merged first so its ordering stays primary.
   * Nodes are cloned with a unique name and their `airport` tagged with the
   * owning subscription's display name, so ConfigBuilder/ChainBuilder can
   * build a genuine multi-provider pool (3-4 airports + VPS).
   *
   * Returns null when no saved subscription has cached nodes.
   */
  async getPooledData(): Promise<ParsedSubscriptionData | null> {
    await this.init();
    if (this.records.length === 0) {
      this.pooledNodes = [];
      this.pooledGroups = [];
      return null;
    }
    const ordered: Array<SubscriptionRecord> = this.orderedRecords();
    const inputs: Array<PooledSubscriptionInput> = [];
    for (let i = 0; i < ordered.length; i++) {
      const data: ParsedSubscriptionData | null = await this.loadCached(ordered[i].id);
      if (data !== null && data.proxies.length > 0) {
        const input: PooledSubscriptionInput = {
          subscriptionName: ordered[i].name,
          data: data
        };
        inputs.push(input);
      }
    }
    if (inputs.length === 0) {
      this.pooledNodes = [];
      this.pooledGroups = [];
      return null;
    }
    const merged: ParsedSubscriptionData = mergeSubscriptionPools(inputs);
    this.pooledNodes = merged.proxies;
    this.pooledGroups = merged.groups;
    return merged;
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
        await this.getPooledData();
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
    // Rebuild the merged redundant pool so the new provider is usable.
    await this.getPooledData();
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
    // Rebuild the merged redundant pool so the new provider is usable.
    await this.getPooledData();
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
    // Cache may have changed (or fallen back to disk): refresh the pool.
    await this.getPooledData();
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
    // Rebuild the merged redundant pool without the removed provider.
    await this.getPooledData();
  }

  /**
   * Latest loaded node list: the merged pool across ALL saved subscriptions
   * once it has been built, else the active subscription's cache (empty when
   * none). This is what ProxyManager.getLoadedNodes() exposes to the UI and
   * to ChainBuilder.
   */
  getLoadedNodes(): Array<ProxyNode> {
    if (this.pooledNodes.length > 0) {
      return this.pooledNodes;
    }
    const active: SubscriptionRecord | null = this.getActive();
    if (active === null) {
      return [];
    }
    const data: ParsedSubscriptionData | undefined = this.dataCache.get(active.id);
    return data !== undefined ? data.proxies : [];
  }

  /** Latest loaded group list (merged pool first, else active subscription). */
  getLoadedGroups(): Array<ProxyGroup> {
    if (this.pooledGroups.length > 0) {
      return this.pooledGroups;
    }
    const active: SubscriptionRecord | null = this.getActive();
    if (active === null) {
      return [];
    }
    const data: ParsedSubscriptionData | undefined = this.dataCache.get(active.id);
    return data !== undefined ? data.groups : [];
  }

  /** Records in merge order: active subscription first, then registry order. */
  private orderedRecords(): Array<SubscriptionRecord> {
    const out: Array<SubscriptionRecord> = [];
    for (let i = 0; i < this.records.length; i++) {
      if (this.records[i].id === this.activeId) {
        out.push(this.records[i]);
        break;
      }
    }
    for (let i = 0; i < this.records.length; i++) {
      if (this.records[i].id !== this.activeId) {
        out.push(this.records[i]);
      }
    }
    return out;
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
