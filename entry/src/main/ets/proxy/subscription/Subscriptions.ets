/**
 * Subscriptions.ets — multi-subscription registry with strict local-only
 * read semantics.
 *
 * Data model:
 *   - Registry metadata (records) persisted via IPreferencesStore as JSON.
 *   - Raw normalized YAML cached per subscription at
 *     <filesDir>/subscriptions/<id>.yaml (written ONLY after a successful
 *     fetch; parsed on demand, never through the network).
 *   - Parsed result cached beside it at <id>.parsed.json. The JSON envelope
 *     carries a fingerprint of the exact YAML it was derived from, so any
 *     YAML rewrite invalidates it; a cold start then deserializes with
 *     JSON.parse instead of re-running the YAML/region-regex pipeline.
 *
 * THE LOCAL-ONLY READ CONTRACT (hard requirement):
 *   getActiveData() NEVER touches the network. It reads memory cache ->
 *   disk YAML. Network fetches happen ONLY through explicit
 *   refreshSubscription(id) / addSubscriptionFromUrl(...) calls, so opening
 *   a settings page can never silently re-download nodes.
 */

import { fileIo } from '@kit.CoreFileKit';
import { ILogger, IPreferencesStore, ISecureVault } from '../../contracts/CoreContracts';
import {
  ProxyGroup,
  ProxyNode,
  RegionMatch,
  RegionTier,
  SubscriptionRecord
} from '../../contracts/ProxyContracts';
import { decodeYamlUnicodeEscapes } from '../chain/ChainModel';
import {
  GROUP_FALLBACK,
  GROUP_NEAR,
  GROUP_PRIMARY,
  GROUP_REMOTE,
  GROUP_PROBE_ONLY
} from '../chain/ChainBuilder';
import { AUTO_GROUP, isInfoOrJunkNode, q, STANDARD_EXIT_GROUP } from '../config/ConfigBuilder';
import { appLogger } from '../../core/logging/SafeLogger';
import { classifyNodeRegion } from '../filter/RegionDict';
import {
  ParsedSubscriptionData,
  parseSubscriptionYamlAsync,
  SUBSCRIPTION_PARSE_OFFLOAD_CHARS,
  SubscriptionLoader,
  SubscriptionParseResult
} from './SubscriptionLoader';

const TAG: string = 'Subscriptions';
const SUBSCRIPTION_POOL_OFFLOAD_NODES: number = 128;

export const KEY_REGISTRY: string = 'subs.registry';
export const KEY_ACTIVE_ID: string = 'subs.active_id';
export const SUB_DIR: string = 'subscriptions';

enum RegistryWrite {
  FAILED,
  PARTIAL,
  UNCONFIRMED,
  DURABLE,
  SKIPPED
}

export enum SubscriptionActivation {
  SKIPPED,
  SESSION_ONLY,
  DURABLE
}

/** Registry JSON model (IPreferencesStore holds strings). */
interface RegistryEntry {
  id: string;
  name: string;
  url: string;
  /**
   * HUKS cipher payload of the subscription URL. When present, `url` holds a
   * REDACTED display form only and `urlEncrypted` is the authoritative
   * source. Legacy records carry a plaintext `url` and no `urlEncrypted`.
   */
  urlEncrypted?: string;
  updatedAt: number;
  nodeCount: number;
  updateIntervalHours: number;
  active: boolean;
  /**
   * Chained-pool membership. Always written so the flag round-trips; a
   * legacy registry entry that predates this field is parsed as `true`.
   */
  enabled: boolean;
}

export interface SubscriptionOpResult {
  ok: boolean;
  poolChanged?: boolean;
  /** True only when a failed refresh returned the unchanged local cache. */
  fromCache?: boolean;
  memoryOnly?: boolean;
  registrySaveFailed?: boolean;
  record?: SubscriptionRecord;
  data?: ParsedSubscriptionData;
  error?: string;
}

/** One subscription's cached data fed into the multi-provider pool merge. */
export interface PooledSubscriptionInput {
  subscriptionName: string;
  data: ParsedSubscriptionData;
}

/** Fault-isolated batch refresh result (one entry per URL subscription). */
export interface BatchRefreshSummary {
  total: number;
  poolChanged?: boolean;
  succeeded: number;
  failed: number;
  failedNames: Array<string>;
  memoryOnly?: number;
  registrySaveFailed?: boolean;
}

/**
 * Numeric-only telemetry for the generation-validated enabled-pool cache.
 * No ids, names, URLs or node data — safe to log if ever surfaced.
 */
export interface PoolCacheStats {
  /** Monotonic pool-data generation (bumped on EVERY mutation). */
  generation: number;
  /** How many enabled-pool merges were actually computed. */
  builds: number;
  /** How many getEnabledPooledData() calls were served from the cache. */
  hits: number;
}

/** Default worker count for refreshAllSubscriptions() (bounded fan-out). */
export const DEFAULT_REFRESH_CONCURRENCY: number = 3;

/**
 * Pure batch summary over one outcome per named subscription.
 *
 * A result counts as SUCCESS only when `ok` is true AND no `error` is set.
 * The `ok: true` + `error` shape is the cache-fallback result (fetch failed,
 * last-known-good cache kept): the provider did NOT update, so it must be
 * reported as failed and retried on the next round. Missing outcomes are
 * treated as failures too, so a name is never silently dropped.
 */
export function summarizeBatchResults(names: Array<string>,
  outcomes: Array<SubscriptionOpResult>): BatchRefreshSummary {
  const total: number = names.length;
  let succeeded: number = 0;
  let memoryOnly: number = 0;
  const failedNames: Array<string> = [];
  for (let i = 0; i < total; i++) {
    if (i >= outcomes.length) {
      failedNames.push(names[i]);
      continue;
    }
    const result: SubscriptionOpResult = outcomes[i];
    if (result.ok && result.fromCache !== true && result.memoryOnly !== true && result.error === undefined) {
      succeeded++;
    } else {
      if (result.ok && result.memoryOnly === true) { memoryOnly++; }
      failedNames.push(names[i]);
    }
  }
  const summary: BatchRefreshSummary = {
    total: total,
    succeeded: succeeded,
    failed: failedNames.length,
    memoryOnly: memoryOnly,
    failedNames: failedNames
  };
  return summary;
}

// --------------------------------------------------------------------------
// Secret-safe URL redaction (pure; applied to every warning/error log so an
// airport subscription token can never reach hilog/console).
// --------------------------------------------------------------------------

/** First `http://` / `https://` at or after `from` in an already-lowered text. */
function findUrlStart(lower: string, from: number): number {
  const plain: number = lower.indexOf('http://', from);
  const secure: number = lower.indexOf('https://', from);
  if (plain < 0) {
    return secure;
  }
  if (secure < 0) {
    return plain;
  }
  return plain < secure ? plain : secure;
}

/** Characters that end a URL inside free-form log text. */
function isUrlTerminator(c: string): boolean {
  if (c === ' ' || c === '\t' || c === '\n' || c === '\r') {
    return true;
  }
  if (c === '"' || c === '\'' || c === '<' || c === '>' ||
    c === ')' || c === ']' || c === '}' || c === ',' || c === ';') {
    return true;
  }
  // Non-ASCII punctuation (e.g. Chinese commas/full stops) ends the URL too.
  return c.charCodeAt(0) > 126;
}

function findUrlEnd(text: string, start: number): number {
  let i: number = start;
  while (i < text.length && !isUrlTerminator(text.charAt(i))) {
    i++;
  }
  return i;
}

/** Replace runs of >= 16 alphanumeric chars (secret path tokens) in a path. */
function redactLongTokens(value: string): string {
  return value.replace(/[A-Za-z0-9]{16,}/g, '<redacted>');
}

/**
 * Redact query values while keeping parameter names: `?token=abc&flag=1` ->
 * `?token=<redacted>&flag=<redacted>`. A bare parameter is a value too.
 */
function redactQueryString(query: string): string {
  if (query.length === 0) {
    return query;
  }
  const parts: Array<string> = query.split('&');
  const out: Array<string> = [];
  for (let i = 0; i < parts.length; i++) {
    const part: string = parts[i];
    if (part.length === 0) {
      out.push('');
      continue;
    }
    const eq: number = part.indexOf('=');
    if (eq >= 0) {
      out.push(part.substring(0, eq) + '=<redacted>');
    } else {
      out.push('<redacted>');
    }
  }
  return out.join('&');
}

/** Redact the path/query/fragment portion of a URL (authority excluded). */
function redactUrlTail(tail: string): string {
  let path: string = tail;
  let fragment: string = '';
  let hasFragment: boolean = false;
  const hashIdx: number = path.indexOf('#');
  if (hashIdx >= 0) {
    fragment = path.substring(hashIdx + 1);
    path = path.substring(0, hashIdx);
    hasFragment = true;
  }
  let query: string = '';
  let hasQuery: boolean = false;
  const queryIdx: number = path.indexOf('?');
  if (queryIdx >= 0) {
    query = path.substring(queryIdx + 1);
    path = path.substring(0, queryIdx);
    hasQuery = true;
  }
  let out: string = redactLongTokens(path);
  if (hasQuery) {
    out += '?' + redactQueryString(query);
  }
  if (hasFragment) {
    out += '#' + redactLongTokens(fragment);
  }
  return out;
}

/** Redact ONE URL: userinfo -> `<redacted>@`, then path/query secrets. */
function redactSingleUrl(url: string): string {
  const marker: string = '://';
  const schemeEnd: number = url.indexOf(marker);
  if (schemeEnd < 0) {
    return url;
  }
  const prefix: string = url.substring(0, schemeEnd + marker.length);
  const rest: string = url.substring(schemeEnd + marker.length);
  let authorityEnd: number = rest.length;
  for (let i = 0; i < rest.length; i++) {
    const c: string = rest.charAt(i);
    if (c === '/' || c === '?' || c === '#') {
      authorityEnd = i;
      break;
    }
  }
  let authority: string = rest.substring(0, authorityEnd);
  // Last '@' separates userinfo from host (a password may itself contain '@').
  const at: number = authority.lastIndexOf('@');
  if (at >= 0) {
    authority = '<redacted>@' + authority.substring(at + 1);
  }
  return prefix + authority + redactUrlTail(rest.substring(authorityEnd));
}

/**
 * SECRET-SAFE URL REDACTION (pure, unit-tested).
 *
 * Subscription URLs carry secrets in three shapes:
 *   1. userinfo      https://user:pass@host/...
 *   2. query values  https://host/sub?token=...&key=...
 *   3. path tokens   https://host/sub/<32-hex-token>
 * Each is rewritten to `<redacted>` while scheme, host and safe path
 * segments survive, so logs stay diagnosable without exposing tokens.
 * Text outside `http(s)://…` spans (HTTP status, timeouts, names) is
 * returned verbatim.
 */
export function redactUrlSecrets(text: string): string {
  if (text.length === 0) {
    return text;
  }
  const lower: string = text.toLowerCase();
  let out: string = '';
  let cursor: number = 0;
  while (cursor < text.length) {
    const start: number = findUrlStart(lower, cursor);
    if (start < 0) {
      out += text.substring(cursor);
      break;
    }
    out += text.substring(cursor, start);
    const end: number = findUrlEnd(text, start);
    out += redactSingleUrl(text.substring(start, end));
    cursor = end;
  }
  return out;
}

/** True when the value is an absolute http(s) URL (case-insensitive). */
function isHttpUrl(value: string): boolean {
  const lower: string = value.toLowerCase();
  return lower.indexOf('http://') === 0 || lower.indexOf('https://') === 0;
}

// --------------------------------------------------------------------------
// Parsed subscription JSON cache (pure helpers; NO disk I/O here).
//
// Cold start used to re-parse every saved subscription's normalized YAML
// line-by-line (181 nodes across 3 airports, including the region regex per
// node). A sibling `<id>.parsed.json` file lets the loader rebuild the exact
// same ParsedSubscriptionData with native JSON.parse instead. Every entry is
// fingerprinted against the raw YAML it was derived from, so ANY YAML rewrite
// (refresh, re-add, provider drift) invalidates it automatically and the
// caller transparently falls back to SubscriptionLoader.parseYaml().
// --------------------------------------------------------------------------

/** Bump when the envelope, parsed shape or parsing semantics change. */
export const PARSED_CACHE_SCHEMA_VERSION: number = 2;

/**
 * Fast deterministic fingerprint of the raw (normalized) YAML cache:
 * `<length>:<fnv1a32 hex>`. The length stamp plus the 32-bit hash catch every
 * practical rewrite; a collision could only cost one stale parse, never wrong
 * data (the parsed result is always derived by re-parsing the YAML anyway).
 */
export function computeSubscriptionYamlFingerprint(rawYaml: string): string {
  let hash: number = 0x811C9DC5;
  for (let i = 0; i < rawYaml.length; i++) {
    hash = hash ^ rawYaml.charCodeAt(i);
    // FNV-1a 32-bit multiply, kept within uint32 using Math.imul.
    hash = Math.imul(hash, 0x01000193) >>> 0;
  }
  let hex: string = hash.toString(16);
  while (hex.length < 8) {
    hex = '0' + hex;
  }
  return rawYaml.length.toString() + ':' + hex;
}

/** On-disk JSON envelope for one parsed subscription cache entry. */
export interface ParsedSubscriptionCacheEnvelope {
  version: number;
  fingerprint: string;
  data: ParsedSubscriptionData;
}

/** Serialize one parsed cache entry bound to the exact raw YAML it came from. */
export function serializeParsedSubscriptionCache(rawYaml: string,
  data: ParsedSubscriptionData): string {
  const envelope: ParsedSubscriptionCacheEnvelope = {
    version: PARSED_CACHE_SCHEMA_VERSION,
    fingerprint: computeSubscriptionYamlFingerprint(rawYaml),
    data: data
  };
  return JSON.stringify(envelope);
}

/** True for a non-null, non-array JSON object safe to probe field-by-field. */
function isPlainJsonObject(value: Object | null | undefined): boolean {
  return value !== null && value !== undefined && typeof value === 'object' &&
    !Array.isArray(value);
}

/**
 * Validate + deserialize one parsed cache entry.
 *
 * Returns the cached ParsedSubscriptionData ONLY when the envelope version
 * matches, the fingerprint still matches `expectedYaml`, and the payload has
 * the arrays every consumer needs. ANY problem — malformed/truncated JSON,
 * schema bump, changed YAML, corrupt shape — returns null so the caller falls
 * back to SubscriptionLoader.parseYaml() exactly as before.
 *
 * Never logs or echoes cache contents: node lines carry credentials.
 */
export function tryDeserializeParsedSubscriptionCache(rawJson: string,
  expectedYaml: string): ParsedSubscriptionData | null {
  if (rawJson.length === 0) {
    return null;
  }
  let parsed: Object | null = null;
  try {
    parsed = JSON.parse(rawJson) as Object | null;
  } catch (err) {
    return null;
  }
  if (!isPlainJsonObject(parsed)) {
    return null;
  }
  const envelope: Record<string, Object> = parsed as Record<string, Object>;
  const version: Object | undefined = envelope['version'];
  if (typeof version !== 'number' || (version as number) !== PARSED_CACHE_SCHEMA_VERSION) {
    return null;
  }
  const fingerprint: Object | undefined = envelope['fingerprint'];
  if (typeof fingerprint !== 'string') {
    return null;
  }
  if ((fingerprint as string) !== computeSubscriptionYamlFingerprint(expectedYaml)) {
    return null;
  }
  const rawData: Object | undefined = envelope['data'];
  if (!isPlainJsonObject(rawData)) {
    return null;
  }
  const data: Record<string, Object> = rawData as Record<string, Object>;
  const proxies: Object | undefined = data['proxies'];
  const groups: Object | undefined = data['groups'];
  const ruleProviders: Object | undefined = data['ruleProviders'];
  const rules: Object | undefined = data['rules'];
  if (!Array.isArray(proxies) || !Array.isArray(groups) ||
    !Array.isArray(ruleProviders) || !Array.isArray(rules)) {
    return null;
  }
  const proxyList: Array<Object> = proxies as Array<Object>;
  if (proxyList.length === 0) {
    return null;
  }
  // Every proxy must carry the fields every consumer dereferences. A corrupt
  // (but fingerprint-valid) cache entry must be a MISS, never a crash inside
  // ConfigBuilder / the pool signature / the node list.
  for (let i = 0; i < proxyList.length; i++) {
    const item: Object | null = proxyList[i];
    if (!isPlainJsonObject(item)) {
      return null;
    }
    const row: Record<string, Object> = item as Record<string, Object>;
    if (typeof row['name'] !== 'string' || (row['name'] as string).length === 0) {
      return null;
    }
    if (typeof row['type'] !== 'string' || typeof row['server'] !== 'string' ||
      typeof row['port'] !== 'number' || !Array.isArray(row['lines'])) {
      return null;
    }
    const proxyLines: Array<Object> = row['lines'] as Array<Object>;
    if (!isStringArray(proxyLines)) {
      return null;
    }
  }
  const groupList: Array<Object> = groups as Array<Object>;
  for (let i = 0; i < groupList.length; i++) {
    const item: Object | null = groupList[i];
    if (!isPlainJsonObject(item)) {
      return null;
    }
    const row: Record<string, Object> = item as Record<string, Object>;
    if (typeof row['name'] !== 'string' || typeof row['type'] !== 'string' ||
      !Array.isArray(row['members']) || !isStringArray(row['members'] as Array<Object>)) {
      return null;
    }
  }
  if (!isStringArray(ruleProviders as Array<Object>) || !isStringArray(rules as Array<Object>)) {
    return null;
  }
  return rawData as ParsedSubscriptionData;
}

/** True when every element of the array is a string. */
function isStringArray(values: Array<Object>): boolean {
  for (let i = 0; i < values.length; i++) {
    if (typeof values[i] !== 'string') {
      return false;
    }
  }
  return true;
}

/** Generated group names that subscription groups must never shadow. */
const RESERVED_GROUP_NAMES: Array<string> = [
  STANDARD_EXIT_GROUP, GROUP_PRIMARY, AUTO_GROUP,
  GROUP_FALLBACK, GROUP_NEAR, GROUP_REMOTE, GROUP_PROBE_ONLY
];

/** Placeholder airport tags replaced by the owning subscription's name. */
function isGenericAirportTag(tag: string): boolean {
  const t: string = tag.trim().toLowerCase();
  return t.length === 0 || t === 'airport' || t === 'unknown' || t === 'default';
}

/**
 * Chained-pool membership for one record. A legacy record that predates the
 * `enabled` field (or any registry JSON written before this flag existed) is
 * ENABLED, preserving the pre-9F "all saved airports form the chain pool"
 * behavior for existing installs.
 */
export function isSubscriptionEnabled(record: SubscriptionRecord): boolean {
  return record.enabled !== false;
}

/**
 * Rewrite a node block's `name` scalar in place (first occurrence only),
 * preserving indentation. The new name is ALWAYS quoted: disambiguated names
 * start with `[`, which YAML would otherwise parse as a flow sequence.
 *
 * A block-scalar name (`name: |` / `>` + indented continuation lines) is
 * consumed whole: renaming the key while leaving its continuation lines
 * behind would orphan that text inside the proxy mapping and corrupt the
 * generated YAML.
 */
function renameNodeLines(lines: Array<string>, newName: string): Array<string> {
  const quoted: string = q(newName);
  const out: Array<string> = [];
  let replaced: boolean = false;
  let blockScalarKeyIndent: number = -1;
  for (let i = 0; i < lines.length; i++) {
    const line: string = lines[i];
    const trimmed: string = line.trim();
    const indent: number = line.length - line.trimStart().length;
    if (blockScalarKeyIndent >= 0) {
      if (trimmed.length === 0) {
        continue;
      }
      if (indent > blockScalarKeyIndent) {
        continue;
      }
      blockScalarKeyIndent = -1;
    }
    if (!replaced && (trimmed.startsWith('- name:') || trimmed.startsWith('name:'))) {
      const isItem: boolean = trimmed.startsWith('- name:');
      const dash: string = isItem ? '- ' : '';
      const rawValue: string = trimmed.substring((isItem ? '- name:' : 'name:').length).trim();
      if (rawValue === '|' || rawValue === '|-' || rawValue === '|+' ||
        rawValue === '>' || rawValue === '>-' || rawValue === '>+') {
        // Column of the KEY (after '- ' for list items); continuations are
        // always indented deeper than this.
        blockScalarKeyIndent = indent + (isItem ? 2 : 0);
      }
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
  // Enrich at merge/load time: a raw node with an empty region is classified
  // from its name + server so the filter pills and alias search always have
  // a real code to work with. Already-classified nodes are never re-guessed.
  let regionCode: string = node.regionCode;
  let regionLabel: string = node.regionLabel;
  let regionTier: RegionTier = node.regionTier;
  if (regionCode.length === 0) {
    const match: RegionMatch = classifyNodeRegion(node.name, node.server);
    regionCode = match.code;
    regionLabel = match.label;
    regionTier = match.tier;
  }
  const pooled: ProxyNode = {
    name: newName,
    type: node.type,
    server: node.server,
    port: node.port,
    lines: lines,
    airport: isGenericAirportTag(node.airport) ? airport : node.airport,
    regionCode: regionCode,
    regionLabel: regionLabel,
    regionTier: regionTier,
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

/**
 * mihomo builtin outbound names. A merged node or group carrying one of
 * these names would shadow / resolve to the builtin (DIRECT = real-IP leak),
 * so such names are never merged as group definitions and never resolve as
 * group members.
 */
function isReservedBuiltinName(name: string): boolean {
  const upper: string = name.trim().toUpperCase();
  return upper === 'DIRECT' || upper === 'REJECT' || upper === 'REJECT-DROP' ||
    upper === 'PASS' || upper === 'COMPATIBLE' || upper === 'GLOBAL';
}

/**
 * Built-in mihomo targets allowed as members of a MERGED subscription group.
 *
 * DIRECT is deliberately absent: a merged airport group that lists DIRECT
 * would give `muse.ai` (and every unmatched flow) a route around the proxy
 * and leak the real device IP. GLOBAL / COMPATIBLE / PASS are excluded too:
 * the first two can resolve to DIRECT and PASS only makes sense in rules.
 * A group left with no members is dropped by the merge loop below.
 */
function isBuiltinGroupTarget(name: string): boolean {
  const upper: string = name.toUpperCase();
  return upper === 'REJECT' || upper === 'REJECT-DROP';
}

/** Propagate empty groups through reverse references once per edge, in any input order. */
function prunePooledGroups(groups: Array<ProxyGroup>, members: Map<string, Set<string>>,
  nodes: Set<string>): Array<ProxyGroup> {
  const parents: Map<string, Array<string>> = new Map();
  const empty: Array<string> = [];
  members.forEach((targets: Set<string>, name: string): void => {
    targets.forEach((target: string): void => {
      if (nodes.has(target) || isBuiltinGroupTarget(target)) { return; }
      if (!members.has(target)) {
        targets.delete(target);
        return;
      }
      const refs: Array<string> = parents.get(target) ?? [];
      refs.push(name);
      parents.set(target, refs);
    });
    if (targets.size === 0) { empty.push(name); }
  });
  for (let i = 0; i < empty.length; i++) {
    const removed: string = empty[i];
    const refs: Array<string> = parents.get(removed) ?? [];
    for (const parent of refs) {
      const targets: Set<string> | undefined = members.get(parent);
      if (targets !== undefined && targets.delete(removed) && targets.size === 0) {
        empty.push(parent);
      }
    }
  }
  const kept: Array<ProxyGroup> = [];
  for (const group of groups) {
    const targets: Set<string> | undefined = members.get(group.name);
    if (targets !== undefined && targets.size > 0) {
      group.members = Array.from(targets);
      kept.push(group);
    }
  }
  return kept;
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
 *   removed. `DIRECT` members are stripped (an airport group must never be
 *   able to leak the real IP) and a group left empty is dropped. Input data
 *   is never mutated (nodes are cloned).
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
  const nextBySubscription: Map<string, Map<string, number>> = new Map();
  const groupMembers: Map<string, Set<string>> = new Map();
  for (let s = 0; s < inputs.length; s++) {
    const input: PooledSubscriptionInput = inputs[s];
    const trimmedName: string = input.subscriptionName.trim();
    const subName: string = trimmedName.length > 0
      ? trimmedName : '订阅' + (s + 1).toString();
    const nextSuffix: Map<string, number> = nextBySubscription.get(subName) ?? new Map<string, number>();
    nextBySubscription.set(subName, nextSuffix);
    const renames: Map<string, string> = new Map<string, string>();
    for (let i = 0; i < input.data.proxies.length; i++) {
      const node: ProxyNode = input.data.proxies[i];
      // YAML/JSON Unicode escapes are normalized BEFORE deduplication:
      // airports ship `\U0001F1F9\U0001F1FC 台湾01` and a raw `🇹🇼 台湾01`
      // sibling, which the kernel later sees as the SAME name and rejects
      // with `duplicate name`. Decoding here makes the two spellings collide
      // in `usedNames` so the second one is disambiguated up front.
      const decodedName: string = decodeYamlUnicodeEscapes(node.name);
      // A name that decodes to nothing (or whitespace) cannot be emitted as a
      // mihomo proxy, so it is dropped with the builtin-named entries.
      if (decodedName.trim().length === 0) {
        continue;
      }
      // A node literally named after a mihomo builtin (DIRECT / REJECT /
      // GLOBAL / COMPATIBLE / PASS / REJECT-DROP) would shadow or resolve to
      // that builtin outbound — DIRECT means a real-IP leak. Such entries are
      // dropped from the pooled `proxies` list ENTIRELY, not merely hidden
      // from the name index.
      if (isReservedBuiltinName(decodedName)) {
        continue;
      }
      let name: string = decodedName;
      if (usedNames.has(name)) {
        let suffix: number = nextSuffix.get(decodedName) ?? 1;
        do {
          const tag: string = suffix === 1 ? subName : subName + ' #' + suffix.toString();
          name = '[' + tag + '] ' + decodedName;
          suffix++;
        } while (usedNames.has(name));
        nextSuffix.set(decodedName, suffix);
      }
      // Group members reference the ORIGINAL scalar, so every rename (escape
      // normalization or duplicate disambiguation) is recorded.
      if (name !== node.name) {
        renames.set(node.name, name);
      }
      usedNames.add(name);
      proxies.push(cloneNodeForPool(node, name, subName));
    }
    for (let g = 0; g < input.data.groups.length; g++) {
      const src: ProxyGroup = input.data.groups[g];
      if (RESERVED_GROUP_NAMES.indexOf(src.name) >= 0 || isReservedBuiltinName(src.name)) {
        continue;
      }
      let members: Set<string> | undefined = groupMembers.get(src.name);
      if (members === undefined) {
        members = new Set<string>();
        groupMembers.set(src.name, members);
        const created: ProxyGroup = {
          name: src.name,
          type: src.type,
          members: [],
          now: ''
        };
        groups.push(created);
      }
      for (let m = 0; m < src.members.length; m++) {
        const rawMember: string = src.members[m];
        const renamed: string | undefined = renames.get(rawMember);
        const member: string = renamed !== undefined ? renamed : rawMember;
        if (member.length > 0) { members.add(member); }
      }
    }
  }
  const merged: ParsedSubscriptionData = {
    proxies: proxies,
    groups: prunePooledGroups(groups, groupMembers, usedNames),
    ruleProviders: [],
    rules: []
  };
  return merged;
}

/** One timed batch can span several foreground sessions. Manual refreshes are independent. */
export interface TimedRefreshControl {
  canFetch: () => boolean;
  started: Set<string>;
}

/** Shared cursor for the bounded batch-refresh worker pool. */
class BatchRefreshState {
  cursor: number = 0;
  generations: Array<number> = [];
}

class RefreshPublication {
  pool: number = 0;
  yaml: number = 0;
}

export class Subscriptions {
  private prefs: IPreferencesStore | null = null;
  private logger: ILogger | null = null;
  private vault: ISecureVault | null = null;
  private filesDir: string = '';
  private records: Array<SubscriptionRecord> = [];
  private activeId: string = '';
  /** id -> HUKS cipher payload of the subscription URL (never logged). */
  private encryptedUrls: Map<string, string> = new Map();
  /** id -> parsed data memory cache (populated by local reads and fetches). */
  private dataCache: Map<string, ParsedSubscriptionData> = new Map();
  private fileWrites: Map<string, Promise<void>> = new Map();
  private registrationSequence: number = 0;
  private requestSequence: number = 0;
  private requestGenerations: Map<string, number> = new Map();
  private publications: Map<string, RefreshPublication> = new Map();
  private pendingImports: Set<string> = new Set<string>();
  private pendingRemovals: Map<string, Promise<void>> = new Map();
  private registryWrite: Promise<RegistryWrite> | null = null;
  private registryFailureAt: number | null = null;
  /** Merged view over ALL saved subscriptions (redundant pool). */
  private pooledNodes: Array<ProxyNode> = [];
  private pooledGroups: Array<ProxyGroup> = [];
  /**
   * Merged view over ENABLED subscriptions only (chained-mode pool). Built by
   * getEnabledPooledData() so ProxyManager.getLoadedNodes() can answer
   * synchronously without ever exposing a disabled provider.
   */
  private enabledPooledNodes: Array<ProxyNode> = [];
  private enabledPooledGroups: Array<ProxyGroup> = [];
  private enabledPooledBuilt: boolean = false;
  /**
   * Monotonic generation counter for everything that can change the merged
   * pool: registry edits, enable toggles, active-id ordering, node data
   * refreshes and on-disk YAML writes. ANY mutation bumps it, which
   * immediately invalidates the enabled-pool cache below.
   */
  private poolGeneration: number = 0;
  /**
   * Generation-validated in-memory cache of the merged ENABLED pool.
   * A cold start used to rebuild this merge (disk YAML / parsed-JSON reads +
   * per-node cloning) once in the coordinator's automation priming and AGAIN
   * inside ProxyManager.buildActiveConfig(); with the cache the second pass
   * is pure memory. Keyed by `(poolGeneration, sortedEnabledIds)`.
   */
  private enabledPoolCache: ParsedSubscriptionData | null = null;
  private enabledPoolCacheKey: string = '';
  private enabledPoolCacheValid: boolean = false;
  private enabledPoolBuildCount: number = 0;
  private enabledPoolHitCount: number = 0;
  private initialized: boolean = false;
  private initializing: Promise<void> | null = null;

  /**
   * The optional 4th `vault` argument keeps every existing 3-argument call
   * site compiling untouched. When supplied, subscription URLs are encrypted
   * at rest (HUKS) and only a redacted display URL is persisted.
   */
  constructor(prefs: IPreferencesStore | null, filesDir: string, logger: ILogger | null,
    vault?: ISecureVault) {
    this.prefs = prefs;
    this.filesDir = filesDir;
    this.logger = logger;
    this.vault = vault !== undefined ? vault : null;
  }

  /** Load registry from preferences (idempotent). */
  init(): Promise<void> {
    if (this.initialized) { return Promise.resolve(); }
    if (this.initializing === null) {
      this.initializing = this.loadRegistry().finally((): void => {
        this.initializing = null;
      });
    }
    return this.initializing;
  }

  private async loadRegistry(): Promise<void> {
    const prefs: IPreferencesStore | null = this.prefs;
    if (prefs === null) {
      this.initialized = true;
      return;
    }
    try {
      const raw: string = prefs.getString(KEY_REGISTRY, '[]');
      this.records = this.parseRegistry(raw);
      this.activeId = prefs.getString(KEY_ACTIVE_ID, '');
      if (!this.records.some((record: SubscriptionRecord): boolean => record.id === this.activeId)) {
        if (this.activeId.length > 0 && this.records.length > 0) { this.registryFailureAt = Date.now(); }
        this.activeId = this.records.length > 0 ? this.records[0].id : '';
      }
      // P0-1: upgrade-path migration. Records written by pre-HUKS builds
      // carry the FULL subscription URL in plaintext. Encrypt them now and
      // rewrite the persisted registry with redacted display URLs only.
      await this.migrateLegacyUrls();
    } catch (err) {
      this.logWarn('init failed: ' + JSON.stringify(err));
    }
    this.initialized = true;
  }

  /**
   * One-shot legacy migration: every record that has no `urlEncrypted` but
   * a real http(s) URL still gets HUKS-encrypted, then its in-memory `url`
   * is replaced by the redacted display form and the registry re-persisted.
   *
   * Failure is fail-closed for PERSISTENCE, not for this session: the URL
   * stays usable in memory, but `persist()` always redacts the stored `url`
   * and never writes a plaintext token back to prefs.
   *
   * Records whose `url` is already a `<redacted>` placeholder are skipped:
   * the secret is unrecoverable and re-encrypting the placeholder would be
   * a lie (they need a re-add, which the UI already allows).
   */
  private async migrateLegacyUrls(): Promise<void> {
    let dirty: boolean = false;
    for (let i = 0; i < this.records.length; i++) {
      const record: SubscriptionRecord = this.records[i];
      if (this.encryptedUrls.has(record.id)) {
        continue;
      }
      const url: string = record.url;
      if (!isHttpUrl(url)) {
        continue;
      }
      if (url.indexOf('<redacted>') >= 0) {
        // Redacted display value with no cipher: nothing to recover.
        continue;
      }
      if (this.vault === null) {
        // Cannot encrypt: leave the record untouched in memory so the URL
        // stays usable this session, but persist() will redact on write.
        continue;
      }
      try {
        const cipher: string = await this.vault.encryptString(url);
        this.encryptedUrls.set(record.id, cipher);
        record.url = redactUrlSecrets(url);
        dirty = true;
      } catch (err) {
        // Never write the plaintext back; keep it in memory for this session.
        this.logWarn('legacy subscription url encryption failed');
      }
    }
    if (dirty) {
      await this.persist();
    }
  }

  /** All subscription records (read-only copy semantics by convention). */
  list(): Array<SubscriptionRecord> {
    return this.records;
  }

  getActiveId(): string {
    return this.activeId;
  }

  /** IDs of subscriptions that feed the chained pool (`enabled !== false`). */
  getEnabledSubscriptionIds(): Array<string> {
    const out: Array<string> = [];
    for (let i = 0; i < this.records.length; i++) {
      if (isSubscriptionEnabled(this.records[i])) {
        out.push(this.records[i].id);
      }
    }
    return out;
  }

  /**
   * True when this subscription has a REAL network source to refresh: a HUKS
   * cipher, or a legacy plaintext http(s) URL. Pasted subscriptions (empty
   * url) and unrecoverable redacted-only records return false, so neither the
   * batch refresh nor the foreground updater fires pointless failing fetches
   * at them every interval.
   */
  hasRefreshableSource(id: string): boolean {
    if (this.pendingRemovals.has(id)) { return false; }
    if (this.encryptedUrls.has(id)) {
      return true;
    }
    for (let i = 0; i < this.records.length; i++) {
      if (this.records[i].id === id) {
        const url: string = this.records[i].url.trim();
        return url.length > 0 && url.indexOf('<redacted>') < 0 && isHttpUrl(url);
      }
    }
    return false;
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
  async setActive(id: string): Promise<SubscriptionActivation> {
    // Idempotent: an early UI switch must not run against an empty registry.
    await this.init();
    const result: RegistryWrite = await this.persist((): boolean => {
      if (!this.records.some((record: SubscriptionRecord): boolean => record.id === id)) { return false; }
      this.activeId = id;
      this.invalidatePoolCache();
      return true;
    });
    if (result === RegistryWrite.SKIPPED || this.activeId !== id) { return SubscriptionActivation.SKIPPED; }
    // Active-first ordering changed: refresh the merged redundant pool.
    await this.getPooledData();
    if (this.activeId !== id) { return SubscriptionActivation.SKIPPED; }
    return result === RegistryWrite.DURABLE ? SubscriptionActivation.DURABLE : SubscriptionActivation.SESSION_ONLY;
  }

  /**
   * Persist one subscription's chained-pool membership.
   *
   * Returns false when the id is unknown (registry untouched). Local-only:
   * no network fetch, only the registry write + enabled-pool rebuild.
   */
  async setSubscriptionEnabled(id: string, enabled: boolean): Promise<boolean> {
    await this.init();
    const result: RegistryWrite = await this.persist((): boolean => {
      const record: SubscriptionRecord | undefined = this.records.find((row: SubscriptionRecord) => row.id === id);
      if (record === undefined) { return false; }
      record.enabled = enabled;
      this.invalidatePoolCache();
      return true;
    });
    if (result === RegistryWrite.SKIPPED) { return false; }
    await this.getEnabledPooledData();
    return true;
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
    const data: ParsedSubscriptionData | null = await this.loadCached(active.id);
    return this.getActive() === active ? data : null;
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
    const completedGeneration: Array<number> = [-1];
    const merged: ParsedSubscriptionData | null =
      await this.buildPooledData(false, completedGeneration);
    // When every provider is enabled, both views are identical. Reuse the
    // successful all-pool merge instead of loading and cloning every node a
    // second time. The generation stamp prevents a mutation queued between
    // the build's completion and this continuation from seeding stale data.
    if (this.records.every(isSubscriptionEnabled) && completedGeneration[0] === this.poolGeneration) {
      const cacheKey: string = this.enabledPoolKey();
      this.enabledPoolCache = merged;
      this.enabledPoolCacheKey = cacheKey;
      this.enabledPoolCacheValid = true;
      this.enabledPoolBuildCount++;
      this.assignPoolView(true,
        merged !== null ? merged.proxies : [],
        merged !== null ? merged.groups : []);
    } else {
      // Mixed enabled/disabled providers still need a separately filtered
      // chained-pool merge. A failed/stale all-pool build also retries here.
      await this.buildPooledData(true);
    }
    return merged;
  }

  /**
   * LOCAL-ONLY merged view over the subscriptions with `enabled !== false`
   * (the chained-mode transit pool). Disabled providers contribute NO nodes
   * and NO groups; legacy records without the flag count as enabled.
   *
   * Returns null when no enabled subscription has cached nodes.
   */
  async getEnabledPooledData(): Promise<ParsedSubscriptionData | null> {
    return this.buildPooledData(true);
  }

  /**
   * Shared pool builder (`enabledOnly` selects the chained-pool view).
   *
   * Enabled-pool builds are generation-validated: when neither the pool
   * generation nor the enabled-id set changed since the last build, the
   * merged result is served straight from memory (no disk YAML / parsed-JSON
   * reads, no per-node cloning). Every mutation calls invalidatePoolCache(),
   * so a stale provider can never survive a toggle/add/remove/refresh.
   *
   * Independent per-subscription cache loads run CONCURRENTLY (Promise.all)
   * and stay in deterministic merge order: Promise.all preserves the input
   * index order, so the active-first registry ordering is unchanged.
   */
  private async buildPooledData(enabledOnly: boolean,
    completedGeneration: Array<number> | null = null): Promise<ParsedSubscriptionData | null> {
    await this.init();
    // A mutation that lands while the per-subscription cache loads below are
    // in flight would make this snapshot stale. Publishing it would let a
    // just-disabled/removed provider survive in the synchronous pool view, so
    // the build is retried (bounded) against the new generation instead.
    let attempt: number = 0;
    while (true) {
      const ordered: Array<SubscriptionRecord> = this.orderedRecords();
      const generation: number = this.poolGeneration;
      const cacheKey: string = enabledOnly ? this.enabledPoolKey() : '';
      if (enabledOnly && this.enabledPoolCacheValid && this.enabledPoolCacheKey === cacheKey) {
        this.enabledPoolHitCount++;
        const cached: ParsedSubscriptionData | null = this.enabledPoolCache;
        if (completedGeneration !== null) {
          completedGeneration[0] = generation;
        }
        this.assignPoolView(true,
          cached !== null ? cached.proxies : [],
          cached !== null ? cached.groups : []);
        return cached;
      }
      const selected: Array<SubscriptionRecord> = [];
      for (let i = 0; i < ordered.length; i++) {
        const record: SubscriptionRecord = ordered[i];
        if (enabledOnly && !isSubscriptionEnabled(record)) {
          continue;
        }
        selected.push(record);
      }
      // Independent local cache loads: launch them all, then merge in input
      // order so the deterministic subscription ordering is preserved.
      const loads: Array<Promise<ParsedSubscriptionData | null>> = [];
      for (let i = 0; i < selected.length; i++) {
        loads.push(this.loadCached(selected[i].id));
      }
      const loaded: Array<ParsedSubscriptionData | null> = await Promise.all(loads);
      const inputs: Array<PooledSubscriptionInput> = [];
      let nodeCount: number = 0;
      for (let i = 0; i < selected.length; i++) {
        const data: ParsedSubscriptionData | null = loaded[i];
        if (data !== null && data.proxies.length > 0) {
          const input: PooledSubscriptionInput = {
            subscriptionName: selected[i].name,
            data: data
          };
          inputs.push(input);
          nodeCount += data.proxies.length;
        }
      }
      let merged: ParsedSubscriptionData | null = null;
      if (inputs.length > 0) {
        merged = nodeCount < SUBSCRIPTION_POOL_OFFLOAD_NODES ? mergeSubscriptionPools(inputs)
          : await (await import('./ProxyParserTask')).mergeLargePool(inputs);
      }
      if (this.poolGeneration !== generation) {
        if (attempt >= 2) { return null; }
        attempt++;
        continue;
      }
      if (completedGeneration !== null) {
        completedGeneration[0] = generation;
      }
      if (enabledOnly) {
        this.enabledPoolBuildCount++;
        // Cache only when the generation did not move while the loads were in
        // flight; a concurrent mutation means this result may already be stale.
        if (this.enabledPoolKey() === cacheKey) {
          this.enabledPoolCache = merged;
          this.enabledPoolCacheKey = cacheKey;
          this.enabledPoolCacheValid = true;
        }
      }
      this.assignPoolView(enabledOnly,
        merged !== null ? merged.proxies : [],
        merged !== null ? merged.groups : []);
      return merged;
    }
  }

  /**
   * Cache key for the enabled-pool view: monotonic generation + the sorted
   * set of enabled ids. A registry reorder alone does not change the id set,
   * but every reorder path bumps the generation anyway.
   */
  private enabledPoolKey(): string {
    const ids: Array<string> = this.getEnabledSubscriptionIds();
    ids.sort();
    return this.poolGeneration.toString() + '|' + ids.join(',');
  }

  /**
   * Invalidate the enabled-pool cache. Called by EVERY mutation (add /
   * update / remove / toggleEnabled / refresh / YAML disk write)
   * so a stale merged view can never be served after the source changed.
   */
  private invalidatePoolCache(): void {
    this.poolGeneration++;
    this.enabledPoolCache = null;
    this.enabledPoolCacheKey = '';
    this.enabledPoolCacheValid = false;
    // The PUBLISHED synchronous view is stale from this instant too. Clearing
    // the built flag makes getEnabledLoadedNodes() fall back to the active
    // subscription (safe) instead of serving a provider that was just
    // disabled/removed until the async rebuild happens to finish.
    this.enabledPooledBuilt = false;
    this.enabledPooledNodes = [];
    this.enabledPooledGroups = [];
  }

  /** Numeric-only cache telemetry (unit tests + boot diagnostics). */
  getPoolCacheStats(): PoolCacheStats {
    const stats: PoolCacheStats = {
      generation: this.poolGeneration,
      builds: this.enabledPoolBuildCount,
      hits: this.enabledPoolHitCount
    };
    return stats;
  }

  /** Publish one pool view (all-provider or enabled-only) as the sync cache. */
  private assignPoolView(enabledOnly: boolean, nodes: Array<ProxyNode>,
    groups: Array<ProxyGroup>): void {
    if (enabledOnly) {
      this.enabledPooledNodes = nodes;
      this.enabledPooledGroups = groups;
      this.enabledPooledBuilt = true;
      return;
    }
    this.pooledNodes = nodes;
    this.pooledGroups = groups;
  }

  /** Add a subscription by URL and immediately fetch it (explicit network). */
  async addSubscriptionFromUrl(url: string, name: string): Promise<SubscriptionOpResult> {
    await this.init();
    const trimmed: string = url.trim();
    if (trimmed.length === 0) {
      return { ok: false, error: 'url is empty' };
    }
    // Duplicate URL -> return the existing record untouched. Encrypted
    // records are compared through their DECRYPTED form, legacy plaintext
    // records through `url` directly.
    for (let i = 0; i < this.records.length; i++) {
      const existing: SubscriptionRecord = this.records[i];
      const existingUrl: string = await this.resolveRecordUrl(existing);
      if (existingUrl.length > 0 && existingUrl === trimmed) {
        const saved: boolean = await this.retryPendingRegistrySave();
        await this.getPooledData();
        if (this.records.indexOf(existing) < 0) {
          return { ok: false, error: '订阅已删除，请重新添加' };
        }
        return this.importResult(existing, saved);
      }
    }
    const id: string = this.nextRegistrationId();
    const displayName: string = name.trim().length > 0 ? name.trim() : nameFromUrl(trimmed);
    let storedUrl: string = trimmed;
    let urlEncrypted: string = '';
    if (this.vault !== null) {
      try {
        urlEncrypted = await this.vault.encryptString(trimmed);
      } catch (err) {
        // Never silently persist a plaintext subscription token.
        this.logWarn('subscription url encryption failed');
        return { ok: false, error: 'failed to secure subscription url' };
      }
      storedUrl = redactUrlSecrets(trimmed);
    }
    const record: SubscriptionRecord = {
      id: id,
      name: displayName,
      url: storedUrl,
      updatedAt: 0,
      nodeCount: 0,
      updateIntervalHours: 0,
      active: true,
      enabled: true
    };
    if (urlEncrypted.length > 0) {
      this.encryptedUrls.set(id, urlEncrypted);
    }
    // Fetch first: a registration without data is useless to the user.
    const generation: number = this.beginRequest(id);
    const fetched: SubscriptionOpResult = await this.fetchInto(record, generation);
    if (this.requestGenerations.get(id) !== generation) {
      return { ok: false, error: '订阅已删除或刷新请求已被替代' };
    }
    if (!fetched.ok) {
      this.requestGenerations.delete(id);
      this.encryptedUrls.delete(id);
      this.dataCache.delete(id);
      return fetched;
    }
    const saved: boolean = await this.persist((): boolean => {
      if (this.requestGenerations.get(id) !== generation) { return false; }
      this.register(record);
      return true;
    }) === RegistryWrite.DURABLE;
    // Rebuild the merged redundant pool so the new provider is usable.
    await this.getPooledData();
    if (this.requestGenerations.get(id) !== generation) {
      return { ok: false, error: '订阅已删除或导入已被替代' };
    }
    return this.importResult(record, saved, fetched.data);
  }

  private register(record: SubscriptionRecord): void {
    this.records.push(record);
    if (this.activeId.length === 0) { this.activeId = record.id; }
    this.invalidatePoolCache();
  }

  private importResult(record: SubscriptionRecord, saved: boolean, data?: ParsedSubscriptionData): SubscriptionOpResult {
    const result: SubscriptionOpResult = { ok: true, record: record, data: data };
    if (!saved) {
      result.registrySaveFailed = true;
      result.error = '配置已导入，但订阅信息未能保存';
    }
    return result;
  }

  /** Add a subscription from directly pasted YAML / URI text (no network). */
  async addSubscriptionFromText(text: string, name: string, replaceId: string = ''): Promise<SubscriptionOpResult> {
    await this.init();
    const existing: SubscriptionRecord | undefined = replaceId.length > 0
      ? this.records.find((row: SubscriptionRecord): boolean => row.id === replaceId) : undefined;
    if (replaceId.length > 0 && (existing === undefined || existing.url.trim().length > 0 ||
      this.encryptedUrls.has(replaceId) || this.pendingRemovals.has(replaceId))) {
      return { ok: false, error: '原粘贴订阅已不存在或来源已更改' };
    }
    if (this.pendingImports.has(replaceId)) {
      return { ok: false, error: '此订阅正在导入，请稍候' };
    }
    const id: string = existing !== undefined ? existing.id : this.nextRegistrationId();
    this.pendingImports.add(id);
    const generation: number = this.beginRequest(id);
    try {
      const parsed: SubscriptionParseResult = await SubscriptionLoader.parsePasted(text);
      if (this.requestGenerations.get(id) !== generation || this.pendingRemovals.has(id)) {
        return { ok: false, error: '订阅已删除或导入已被替代' };
      }
      if (!parsed.ok || !hasUsableSubscriptionProxyNodes(parsed.data.proxies)) {
        return { ok: false, error: '未解析到可用节点，请检查粘贴内容' };
      }
      const cached: boolean = await this.writeRawYaml(id, parsed.rawYaml, parsed.data);
      if (this.requestGenerations.get(id) !== generation) {
        return { ok: false, error: '订阅已删除或导入已被替代' };
      }
      if (!cached) {
        return { ok: false, error: '订阅缓存未能保存，请检查可用空间后重试' };
      }
      const record: SubscriptionRecord = existing ?? {
        id: id, name: name.trim().length > 0 ? name.trim() : 'pasted-' + id.substring(id.length - 4),
        url: '', updatedAt: Date.now(), nodeCount: parsed.data.proxies.length,
        updateIntervalHours: 0, active: true, enabled: true
      };
      const saved: boolean = await this.persist((): boolean => {
        if (this.requestGenerations.get(id) !== generation) { return false; }
        if (existing !== undefined) {
          record.updatedAt = Math.max(Date.now(), record.updatedAt + 1);
          record.nodeCount = parsed.data.proxies.length;
          this.invalidatePoolCache();
        } else {
          this.register(record);
        }
        this.dataCache.set(id, parsed.data);
        return true;
      }) === RegistryWrite.DURABLE;
      await this.getPooledData();
      if (this.requestGenerations.get(id) !== generation) {
        return { ok: false, error: '订阅已删除或导入已被替代' };
      }
      return this.importResult(record, saved, parsed.data);
    } finally {
      this.pendingImports.delete(id);
      if (existing === undefined && !this.dataCache.has(id) && this.requestGenerations.get(id) === generation) {
        this.requestGenerations.delete(id);
      }
    }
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
    if (!this.hasRefreshableSource(id)) {
      return { ok: false, error: '无可用订阅链接，请重新导入' };
    }
    const generation: number = this.beginRequest(target.id);
    const result: SubscriptionOpResult = await this.fetchInto(target, generation);
    const ownsYaml = (): boolean => this.publications.get(id)?.yaml === generation;
    if (ownsYaml() && await this.persist(ownsYaml) !== RegistryWrite.DURABLE) {
      result.registrySaveFailed = true;
    }
    // Cache may have changed (or fallen back to disk): refresh the pool.
    await this.getPooledData();
    if (this.requestGenerations.get(id) !== generation) {
      const published: RefreshPublication | undefined = this.publications.get(id);
      const stale: SubscriptionOpResult = { ok: false, error: '订阅已删除或刷新请求已被替代' };
      if (published?.pool === generation) { stale.poolChanged = true; }
      if (published?.yaml === generation && result.registrySaveFailed === true) { stale.registrySaveFailed = true; }
      return stale;
    }
    return result;
  }

  /**
   * FAULT-ISOLATED batch refresh over ALL URL-backed subscriptions.
   *
   * A bounded worker pool (default concurrency 3) refreshes every saved
   * airport that has a source URL; paste-only records (empty url) are
   * skipped. Failures are isolated per subscription: one airport timing out
   * or returning HTTP 500 neither aborts the batch nor touches that record's
   * last-known-good cached YAML / node count / updatedAt. The merged
   * redundant pool is rebuilt exactly ONCE at the end, and only when at
   * least one fetch actually succeeded.
   */
  async refreshAllSubscriptions(concurrency?: number, timed?: TimedRefreshControl): Promise<BatchRefreshSummary> {
    await this.init();
    if (timed !== undefined && !timed.canFetch()) {
      return { total: 0, succeeded: 0, failed: 0, failedNames: [] };
    }
    const targets: Array<SubscriptionRecord> = [];
    for (let i = 0; i < this.records.length; i++) {
      const record: SubscriptionRecord = this.records[i];
      // Pasted entries and unrecoverable redacted-only records have no
      // fetchable source; counting them would guarantee a failed batch every
      // round (and a misleading 订阅刷新失败 toast).
      if ((timed === undefined || !timed.started.has(record.id)) && this.hasRefreshableSource(record.id)) {
        targets.push(record);
      }
    }
    const total: number = targets.length;
    if (total === 0) {
      return { total: 0, succeeded: 0, failed: 0, failedNames: [] };
    }
    const names: Array<string> = [];
    for (let i = 0; i < total; i++) {
      names.push(targets[i].name);
    }
    const requested: number = concurrency !== undefined && concurrency > 0
      ? Math.floor(concurrency) : DEFAULT_REFRESH_CONCURRENCY;
    const limit: number = requested > 0 ? requested : DEFAULT_REFRESH_CONCURRENCY;
    const workerCount: number = Math.min(limit, total);
    const results: Array<SubscriptionOpResult | null> = [];
    for (let i = 0; i < total; i++) {
      results.push(null);
    }
    const state: BatchRefreshState = new BatchRefreshState();
    // Claim queued slots now so an older batch cannot supersede a later manual refresh.
    for (const target of targets) {
      state.generations.push(this.beginRequest(target.id));
    }
    const workers: Array<Promise<void>> = [];
    for (let w = 0; w < workerCount; w++) {
      workers.push(this.refreshBatchWorker(targets, results, state, timed));
    }
    await Promise.all(workers);
    const ownsYaml = (): boolean => targets.some((target: SubscriptionRecord, index: number): boolean =>
      this.publications.get(target.id)?.yaml === state.generations[index]);
    const ownsPool = (): boolean => targets.some((target: SubscriptionRecord, index: number): boolean =>
      this.publications.get(target.id)?.pool === state.generations[index]);
    const saved: boolean = !ownsYaml() || await this.persist(ownsYaml) === RegistryWrite.DURABLE;
    if (ownsPool()) { await this.getPooledData(); }
    const outcomes: Array<SubscriptionOpResult> = [];
    for (let index = 0; index < total; index++) {
      const result: SubscriptionOpResult | null = results[index];
      const current: boolean = this.requestGenerations.get(targets[index].id) === state.generations[index];
      outcomes.push(current && result !== null ? result : { ok: false, error: 'refresh did not complete' });
    }
    const settled: BatchRefreshSummary = summarizeBatchResults(names, outcomes);
    if (ownsPool()) { settled.poolChanged = true; }
    if (!saved && ownsYaml()) { settled.registrySaveFailed = true; }
    return settled;
  }

  /** Worker body: claim the next index, refresh it, record the result. */
  private async refreshBatchWorker(targets: Array<SubscriptionRecord>,
    results: Array<SubscriptionOpResult | null>, state: BatchRefreshState, timed?: TimedRefreshControl): Promise<void> {
    while (true) {
      const index: number = state.cursor;
      if (index >= targets.length || (timed !== undefined && !timed.canFetch())) {
        return;
      }
      state.cursor = index + 1;
      let result: SubscriptionOpResult;
      try {
        result = await this.fetchInto(targets[index], state.generations[index], timed);
      } catch (err) {
        // Last-resort isolation: fetchInto is defensive, but one provider
        // must never be able to reject the whole batch.
        result = { ok: false, error: 'refresh failed unexpectedly' };
      }
      results[index] = result;
    }
  }

  /** Remove a subscription: registry entry, disk cache, memory cache. */
  async remove(id: string): Promise<void> {
    await this.init();
    const pending: Promise<void> | undefined = this.pendingRemovals.get(id);
    if (pending !== undefined) { return pending; }
    const removal: Promise<void> = this.removeSubscription(id);
    this.pendingRemovals.set(id, removal);
    try {
      await removal;
    } finally {
      this.pendingRemovals.delete(id);
    }
  }

  private async removeSubscription(id: string): Promise<void> {
    const result: RegistryWrite = await this.queueRegistry(async (): Promise<RegistryWrite> => {
      const next: Array<SubscriptionRecord> = this.records.filter((row: SubscriptionRecord) => row.id !== id);
      if (next.length === this.records.length) { return RegistryWrite.SKIPPED; }
      if (this.prefs === null || this.prefs.putStringDurable === undefined) { return RegistryWrite.FAILED; }
      const active: string = this.activeId === id ? (next.length > 0 ? next[0].id : '') : this.activeId;
      const saved: RegistryWrite = await this.saveRegistry(next, active);
      if (saved === RegistryWrite.PARTIAL) {
        await this.saveRegistry(this.records, this.activeId);
        return RegistryWrite.FAILED;
      }
      if (saved !== RegistryWrite.DURABLE) { return RegistryWrite.FAILED; }
      this.requestGenerations.delete(id);
      this.publications.delete(id);
      this.records = next;
      this.activeId = active;
      this.dataCache.delete(id);
      this.pooledNodes = [];
      this.pooledGroups = [];
      this.encryptedUrls.delete(id);
      this.invalidatePoolCache();
      return saved;
    });
    if (result === RegistryWrite.SKIPPED) { return; }
    if (result !== RegistryWrite.DURABLE) { throw new Error('Subscription removal was not persisted'); }
    // Wait behind any in-flight rename for each path. A deleted provider must
    // not reappear if a background serialization finishes after removal.
    await Promise.all([this.removeCacheFile(this.cachePath(id)), this.removeCacheFile(this.parsedCachePath(id))]);
    // Rebuild the merged redundant pool without the removed provider.
    await this.getPooledData();
  }

  /**
   * Latest loaded node list: the merged pool across ALL saved subscriptions
   * once it has been built, else the active subscription's cache (empty when
   * none).
   *
   * Mode-aware callers (ProxyManager) use getActiveLoadedNodes() for STANDARD
   * mode and getEnabledLoadedNodes() for CHAINED mode instead of this legacy
   * all-provider view.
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

  /**
   * STANDARD-mode node view: ONLY the single active subscription's cached
   * nodes. This deliberately never falls back to the merged pool, so another
   * provider's airports can never leak into the standard node list.
   */
  getActiveLoadedNodes(): Array<ProxyNode> {
    const data: ParsedSubscriptionData | null = this.getActiveLoadedData();
    return data !== null ? data.proxies : [];
  }

  /** Loaded policy for synchronous change detection without I/O. */
  getActiveLoadedData(): ParsedSubscriptionData | null {
    const active: SubscriptionRecord | null = this.getActive();
    if (active === null) { return null; }
    const data: ParsedSubscriptionData | undefined = this.dataCache.get(active.id);
    return data !== undefined ? data : null;
  }

  /** STANDARD-mode group view: ONLY the active subscription's groups. */
  getActiveLoadedGroups(): Array<ProxyGroup> {
    const data: ParsedSubscriptionData | null = this.getActiveLoadedData();
    return data !== null ? data.groups : [];
  }

  /**
   * CHAINED-mode node view: the enabled-only merged pool once
   * getEnabledPooledData() has built it. Before that first async build, the
   * active subscription is the only safe sync answer (and only while it is
   * itself enabled), so a disabled provider can never reach the UI.
   */
  getEnabledLoadedNodes(): Array<ProxyNode> {
    if (this.enabledPooledBuilt) {
      return this.enabledPooledNodes;
    }
    const active: SubscriptionRecord | null = this.getActive();
    if (active === null || !isSubscriptionEnabled(active)) {
      return [];
    }
    const data: ParsedSubscriptionData | undefined = this.dataCache.get(active.id);
    return data !== undefined ? data.proxies : [];
  }

  /** CHAINED-mode group view (enabled-only pool; see getEnabledLoadedNodes). */
  getEnabledLoadedGroups(): Array<ProxyGroup> {
    if (this.enabledPooledBuilt) {
      return this.enabledPooledGroups;
    }
    const active: SubscriptionRecord | null = this.getActive();
    if (active === null || !isSubscriptionEnabled(active)) {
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

  /**
   * Resolve a record's REAL source URL: HUKS-decrypted `urlEncrypted` when
   * present, otherwise the legacy plaintext `url`. Returns '' when neither
   * yields a usable URL (pasted subscriptions, decrypt failure).
   */
  private async resolveRecordUrl(record: SubscriptionRecord): Promise<string> {
    const encrypted: string | undefined = this.encryptedUrls.get(record.id);
    if (encrypted !== undefined && encrypted.length > 0) {
      if (this.vault === null) {
        this.logWarn('encrypted subscription url present but no secure vault is wired');
        return '';
      }
      try {
        return await this.vault.decryptString(encrypted);
      } catch (err) {
        this.logWarn('subscription url decryption failed');
        return '';
      }
    }
    return record.url;
  }

  // URL encryption and pasted-text parsing can finish in the same clock
  // tick. Never let two concurrent registrations own the same cache path.
  private nextRegistrationId(): string {
    const prefix: string = Date.now().toString() + '_';
    let id: string;
    do {
      id = prefix + (++this.registrationSequence).toString();
    } while (this.requestGenerations.has(id) || this.records.some((row: SubscriptionRecord): boolean => row.id === id));
    return id;
  }

  private beginRequest(id: string): number {
    const generation: number = ++this.requestSequence;
    this.requestGenerations.set(id, generation);
    return generation;
  }

  /** Each id has one current writer, including while URL decryption is pending. */
  private async fetchInto(record: SubscriptionRecord, reserved?: number,
    timed?: TimedRefreshControl): Promise<SubscriptionOpResult> {
    // A worker can be dequeued after deletion. Only new registrations and
    // batch slots reserved before dispatch may lack a published record.
    if (reserved === undefined && this.records.indexOf(record) < 0) {
      return { ok: false, error: '订阅已删除或刷新请求已被替代' };
    }
    const generation: number = reserved ?? this.beginRequest(record.id);
    const current = (): boolean => this.requestGenerations.get(record.id) === generation;
    const stale: SubscriptionOpResult = { ok: false, error: '订阅已删除或刷新请求已被替代' };
    if (!current() || this.pendingRemovals.has(record.id)) { return stale; }
    const sourceUrl: string = await this.resolveRecordUrl(record);
    if (!current() || this.pendingRemovals.has(record.id) || (timed !== undefined && !timed.canFetch())) {
      return stale;
    }
    if (sourceUrl.length === 0) {
      // Pasted subscriptions have no source URL; nothing to refresh.
      return { ok: false, error: 'subscription has no source url (pasted content)' };
    }
    if (timed !== undefined) { timed.started.add(record.id); }
    const parsed: SubscriptionParseResult = await SubscriptionLoader.fetchAndParse(sourceUrl);
    if (!current() || this.pendingRemovals.has(record.id)) { return stale; }
    if (!parsed.ok) {
      if (this.records.indexOf(record) < 0) {
        return { ok: false, error: parsed.error !== undefined ? parsed.error : '订阅下载失败' };
      }
      // Network/parse failure: fall back to whatever cache still exists.
      const cached: ParsedSubscriptionData | null = await this.loadCached(record.id);
      if (!current()) { return stale; }
      if (cached !== null && hasUsableSubscriptionProxyNodes(cached.proxies)) {
        return {
          ok: true,
          fromCache: true,
          record: record,
          data: cached,
          error: 'fetch failed, using local cache (' +
            (parsed.error !== undefined ? parsed.error : 'unknown') + ')'
        };
      }
      return { ok: false, error: parsed.error !== undefined ? parsed.error : 'fetch failed' };
    }
    if (!hasUsableSubscriptionProxyNodes(parsed.data.proxies)) {
      const cached: ParsedSubscriptionData | null = await this.loadCached(record.id);
      if (!current()) { return stale; }
      if (cached !== null && hasUsableSubscriptionProxyNodes(cached.proxies)) {
        return {
          ok: true,
          fromCache: true,
          record: record,
          data: cached,
          error: 'subscription response had no usable proxy nodes; using local cache'
        };
      }
      return { ok: false, error: 'subscription response contained no usable proxy nodes' };
    }
    const cacheWritten: boolean = await this.writeRawYaml(record.id, parsed.rawYaml, parsed.data);
    if (!current() && (!cacheWritten || this.records.indexOf(record) < 0)) { return stale; }
    if (!cacheWritten && this.records.indexOf(record) < 0) {
      return { ok: false, error: '订阅缓存未能保存，请检查可用空间后重试' };
    }
    const published: RefreshPublication = this.publications.get(record.id) ?? new RefreshPublication();
    if (cacheWritten && generation > published.yaml) {
      published.yaml = generation;
      record.updatedAt = Date.now();
      record.nodeCount = parsed.data.proxies.length;
      record.updateIntervalHours = parsed.updateIntervalHours;
    }
    if (generation > published.pool) {
      published.pool = generation;
      this.dataCache.set(record.id, parsed.data);
      this.invalidatePoolCache();
    }
    this.publications.set(record.id, published);
    if (!current()) { return stale; }
    if (!cacheWritten) {
      // The fresh data is usable for this session (memory cache), but the
      // on-disk last-known-good cache is unchanged. Do NOT advance updatedAt:
      // that would tell the updater "refreshed" and postpone the retry by a
      // full interval while a restart would still load the OLD nodes.
      return {
        ok: true,
        memoryOnly: true,
        record: record,
        data: parsed.data,
        error: 'cache write failed; kept previous cache'
      };
    }
    return { ok: true, record: record, data: parsed.data };
  }

  /** Read from memory cache, else parse the on-disk YAML (no network). */
  private async loadCached(id: string): Promise<ParsedSubscriptionData | null> {
    const mem: ParsedSubscriptionData | undefined = this.dataCache.get(id);
    if (mem !== undefined) {
      return mem;
    }
    const generation: number | undefined = this.requestGenerations.get(id);
    const record: SubscriptionRecord | undefined = this.records.find((item: SubscriptionRecord) => item.id === id);
    if (record === undefined) { return null; }
    try {
      const content: string = await fileIo.readText(this.cachePath(id));
      if (content.length === 0) { return null; }
      const cached: ParsedSubscriptionData | null = await this.readParsedCache(id, content);
      const data: ParsedSubscriptionData = cached ?? await parseSubscriptionYamlAsync(content);
      if (this.records.indexOf(record) < 0) { return null; }
      if (this.requestGenerations.get(id) !== generation) { return this.dataCache.get(id) ?? null; }
      const fresh: ParsedSubscriptionData | undefined = this.dataCache.get(id);
      if (fresh !== undefined) { return fresh; }
      this.dataCache.set(id, data);
      if (cached === null) { await this.writeParsedCache(id, content, data); }
      if (this.records.indexOf(record) < 0) { return null; }
      if (this.requestGenerations.get(id) !== generation) { return this.dataCache.get(id) ?? null; }
      return data;
    } catch (err) {
      this.logWarn('loadCached failed: ' + JSON.stringify(err));
      return null;
    }
  }

  private cachePath(id: string): string {
    return this.filesDir + '/' + SUB_DIR + '/' + id + '.yaml';
  }

  /** Sibling JSON cache path for one subscription's parsed data. */
  private parsedCachePath(id: string): string {
    return this.filesDir + '/' + SUB_DIR + '/' + id + '.parsed.json';
  }

  /** Read + validate the parsed JSON sibling; null on ANY problem (a miss). */
  private async readParsedCache(id: string, rawYaml: string): Promise<ParsedSubscriptionData | null> {
    try {
      const json: string = await fileIo.readText(this.parsedCachePath(id));
      return Math.max(json.length, rawYaml.length) < SUBSCRIPTION_PARSE_OFFLOAD_CHARS
        ? tryDeserializeParsedSubscriptionCache(json, rawYaml)
        : await (await import('./ProxyParserTask')).deserializeLargeCache(json, rawYaml);
    } catch (err) {
      return null;
    }
  }

  // Serialize just one destination. Different subscriptions and the raw and
  // derived files remain independent, including while the parser is busy.
  private async queueFile(path: string, action: () => Promise<void>): Promise<void> {
    const previous: Promise<void> = this.fileWrites.get(path) ?? Promise.resolve();
    const result: Promise<void> = previous.then(action);
    const tail: Promise<void> = result.catch(() => {});
    this.fileWrites.set(path, tail);
    try {
      await result;
    } finally {
      if (this.fileWrites.get(path) === tail) { this.fileWrites.delete(path); }
    }
  }

  private async removeCacheFile(path: string): Promise<void> {
    await this.queueFile(path, async () => {
      await this.unlinkQuietly(path);
      await this.unlinkQuietly(path + '.tmp');
    });
  }

  private async replaceFile(path: string, text: string, id: string, generation: number | undefined): Promise<void> {
    const dir: string = this.filesDir + '/' + SUB_DIR;
    if (!await fileIo.access(dir)) {
      try { await fileIo.mkdir(dir, true); } catch (err) {
        if (!await fileIo.access(dir)) { throw new Error('Subscription directory unavailable'); }
      }
    }
    const temp: string = path + '.tmp';
    try {
      const file: fileIo.File = await fileIo.open(temp,
        fileIo.OpenMode.CREATE | fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.TRUNC);
      try {
        await fileIo.write(file.fd, text);
        await fileIo.fsync(file.fd);
      } finally {
        await fileIo.close(file);
      }
      if (await fileIo.readText(temp) !== text) { throw new Error('Incomplete cache write'); }
      if (this.requestGenerations.get(id) !== generation) { throw new Error('Stale cache write'); }
      await fileIo.rename(temp, path);
    } catch (err) {
      await this.unlinkQuietly(temp);
      throw new Error('Could not replace subscription cache');
    }
  }

  private async writeParsedCache(id: string, rawYaml: string, data: ParsedSubscriptionData): Promise<void> {
    const path: string = this.parsedCachePath(id);
    const generation: number | undefined = this.requestGenerations.get(id);
    try {
      await this.queueFile(path, async () => {
        const json: string = rawYaml.length < SUBSCRIPTION_PARSE_OFFLOAD_CHARS &&
          data.proxies.length < SUBSCRIPTION_POOL_OFFLOAD_NODES
          ? serializeParsedSubscriptionCache(rawYaml, data)
          : await (await import('./ProxyParserTask')).serializeLargeCache(rawYaml, data);
        await this.replaceFile(path, json, id, generation);
      });
    } catch (err) {
      // A previous sibling with a different fingerprint is always a miss.
      this.logWarn('parsed subscription cache write failed');
    }
  }

  private async writeRawYaml(id: string, yaml: string,
    data?: ParsedSubscriptionData): Promise<boolean> {
    if (yaml.length === 0) { return false; }
    const path: string = this.cachePath(id);
    const generation: number | undefined = this.requestGenerations.get(id);
    try {
      await this.queueFile(path, () => this.replaceFile(path, yaml, id, generation));
      if (this.requestGenerations.get(id) !== generation) { return this.requestGenerations.has(id); }
      this.invalidatePoolCache();
      if (data !== undefined) {
        await this.writeParsedCache(id, yaml, data);
      } else {
        await this.removeCacheFile(this.parsedCachePath(id));
      }
      return true;
    } catch (err) {
      this.logWarn('writeRawYaml failed');
      return false;
    }
  }

  private async unlinkQuietly(path: string): Promise<void> {
    try {
      if (await fileIo.access(path)) { await fileIo.unlink(path); }
    } catch (err) {
      // Missing files and temp cleanup must not mask a previous error.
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
    this.encryptedUrls = new Map<string, string>();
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
      const encrypted: string = strField(io, 'urlEncrypted');
      if (encrypted.length > 0) {
        this.encryptedUrls.set(id, encrypted);
      }
      out.push({
        id: id,
        name: strField(io, 'name'),
        url: strField(io, 'url'),
        updatedAt: numField(io, 'updatedAt'),
        nodeCount: numField(io, 'nodeCount'),
        updateIntervalHours: numField(io, 'updateIntervalHours'),
        active: boolField(io, 'active'),
        // Legacy registry entries predate the chained-pool flag: ENABLED.
        enabled: boolFieldDefault(io, 'enabled', true)
      });
    }
    return out;
  }

  get registrySavePending(): boolean {
    return this.registryFailureAt !== null;
  }

  get registrySaveFailedAt(): number {
    return this.registryFailureAt ?? 0;
  }

  async retryPendingRegistrySave(): Promise<boolean> {
    if (this.registryWrite === null && !this.registrySavePending) { return true; }
    const result: RegistryWrite = await this.queueRegistry((): Promise<RegistryWrite> => {
      if (!this.registrySavePending) { return Promise.resolve(RegistryWrite.DURABLE); }
      return this.saveRegistry(this.records, this.activeId);
    });
    return result === RegistryWrite.DURABLE;
  }

  private persist(change?: () => boolean): Promise<RegistryWrite> {
    return this.queueRegistry((): Promise<RegistryWrite> => {
      if (change !== undefined && !change()) { return Promise.resolve(RegistryWrite.SKIPPED); }
      return this.saveRegistry(this.records, this.activeId);
    });
  }

  private queueRegistry(commit: () => Promise<RegistryWrite>): Promise<RegistryWrite> {
    const previous: Promise<RegistryWrite> = this.registryWrite !== null
      ? this.registryWrite : Promise.resolve(RegistryWrite.DURABLE);
    const write: Promise<RegistryWrite> = previous.then(commit, commit);
    this.registryWrite = write;
    return write.finally((): void => {
      if (this.registryWrite === write) { this.registryWrite = null; }
    });
  }

  private async saveRegistry(records: Array<SubscriptionRecord>, activeId: string): Promise<RegistryWrite> {
    const result: RegistryWrite = await this.writeRegistry(records, activeId);
    this.registryFailureAt = result === RegistryWrite.DURABLE ? null : Date.now();
    return result;
  }

  private async writeRegistry(records: Array<SubscriptionRecord>, activeId: string): Promise<RegistryWrite> {
    const prefs: IPreferencesStore | null = this.prefs;
    if (prefs === null) {
      return RegistryWrite.UNCONFIRMED;
    }
    try {
      // Registry entries carry the encrypted URL separately so the persisted
      // `url` field can stay a redacted display value.
      const entries: Array<RegistryEntry> = [];
      for (let i = 0; i < records.length; i++) {
        const record: SubscriptionRecord = records[i];
        const encrypted: string | undefined = this.encryptedUrls.get(record.id);
        const hasCipher: boolean = encrypted !== undefined && encrypted.length > 0;
        if (!hasCipher && isHttpUrl(record.url) && record.url.indexOf('<redacted>') < 0) {
          // Fail-closed backstop: an un-migrated legacy URL must never be
          // written back in plaintext, even if migration could not run.
          this.logWarn('refusing to persist plaintext subscription url');
        }
        const entry: RegistryEntry = {
          id: record.id,
          name: record.name,
          // Redaction is idempotent and applied on EVERY write, so no code
          // path can leak a token into preferences.
          url: redactUrlSecrets(record.url),
          urlEncrypted: encrypted ?? '',
          updatedAt: record.updatedAt,
          nodeCount: record.nodeCount,
          updateIntervalHours: record.updateIntervalHours,
          active: record.active,
          // Materialize the default so the persisted shape is explicit.
          enabled: isSubscriptionEnabled(record)
        };
        entries.push(entry);
      }
      // Registry + active id are one logical snapshot; issue them together so
      // the preferences facade performs a single coalesced flush.
      const registryJson: string = JSON.stringify(entries);
      const durable: boolean = prefs.putStringDurable !== undefined;
      const write = async (key: string, value: string): Promise<void> => {
        if (prefs.putStringDurable !== undefined) { return prefs.putStringDurable(key, value); }
        return prefs.putString(key, value);
      };
      const writes: Array<Promise<void>> = [write(KEY_REGISTRY, registryJson), write(KEY_ACTIVE_ID, activeId)];
      const results: Array<PromiseSettledResult<void>> = await Promise.allSettled(writes);
      if (results[0].status !== results[1].status) {
        this.logWarn('subscription registry write incomplete');
        return RegistryWrite.PARTIAL;
      }
      if (results[0].status === 'rejected') {
        this.logWarn('subscription registry write failed');
        return RegistryWrite.FAILED;
      }
      return durable ? RegistryWrite.DURABLE : RegistryWrite.UNCONFIRMED;
    } catch (err) {
      this.logWarn('subscription registry write failed');
      return RegistryWrite.FAILED;
    }
  }

  private logWarn(msg: string): void {
    // Central choke point: every warning/error log in this file is scrubbed
    // of subscription credentials, query tokens and long path secrets.
    const safe: string = redactUrlSecrets(msg);
    if (this.logger !== null) {
      this.logger.warn(TAG, safe);
    } else {
      appLogger.warn(TAG, safe);
    }
  }
}

function strField(obj: Object, key: string): string {
  const v: Object | undefined = (obj as Record<string, Object>)[key];
  return typeof v === 'string' ? v as string : '';
}

function hasUsableSubscriptionProxyNodes(nodes: Array<ProxyNode>): boolean {
  for (let i = 0; i < nodes.length; i++) {
    if (!isInfoOrJunkNode(nodes[i])) {
      return true;
    }
  }
  return false;
}

function numField(obj: Object, key: string): number {
  const v: Object | undefined = (obj as Record<string, Object>)[key];
  return typeof v === 'number' ? v as number : 0;
}

function boolField(obj: Object, key: string): boolean {
  const v: Object | undefined = (obj as Record<string, Object>)[key];
  return typeof v === 'boolean' ? v as boolean : false;
}

/** Boolean field with an explicit fallback for legacy/absent values. */
function boolFieldDefault(obj: Object, key: string, fallback: boolean): boolean {
  const v: Object | undefined = (obj as Record<string, Object>)[key];
  return typeof v === 'boolean' ? v as boolean : fallback;
}

/**
 * Guess a display name from the URL (first host label).
 *
 * SECRET-SAFE: the URL authority is cut at the LAST `@`, so a userinfo token
 * (`https://user:pass@host/...`, `https://token@host/...`) can never leak
 * into the persisted registry name or the subscription card. A URL without a
 * host (`https://?token=...`) falls back to the generic name.
 */
export function nameFromUrl(url: string): string {
  const marker: string = '://';
  let hostStart: number = url.indexOf(marker);
  if (hostStart < 0) {
    return 'subscription';
  }
  hostStart += marker.length;
  let hostEnd: number = url.length;
  for (let i = hostStart; i < url.length; i++) {
    const ch: string = url.charAt(i);
    if (ch === '/' || ch === '?' || ch === '#') {
      hostEnd = i;
      break;
    }
  }
  let authority: string = url.substring(hostStart, hostEnd);
  const at: number = authority.lastIndexOf('@');
  if (at >= 0) {
    authority = authority.substring(at + 1);
  }
  let host: string = authority;
  if (host.startsWith('[')) {
    const close: number = host.indexOf(']');
    host = close > 0 ? host.substring(1, close) : '';
  } else {
    const colon: number = host.lastIndexOf(':');
    if (colon >= 0) {
      host = host.substring(0, colon);
    }
  }
  if (host.length === 0) {
    return 'subscription';
  }
  const parts: Array<string> = host.split('.');
  if (parts.length > 0 && parts[0].length > 0) {
    return parts[0];
  }
  return host;
}
