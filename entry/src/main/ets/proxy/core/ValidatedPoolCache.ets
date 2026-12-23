import { ProxyNode } from '../../contracts/ProxyContracts';

export const VALIDATED_POOL_TTL_MS: number = 24 * 60 * 60 * 1000;
/**
 * Cross-network warm-start TTL. Exact-network samples remain valid for the
 * full day, but a recently verified route from Wi-Fi can still seed the first
 * fresh probes after a switch to cellular. These samples are ordering hints
 * only: the manager re-probes every candidate before using it.
 */
export const VALIDATED_POOL_CROSS_NETWORK_TTL_MS: number = 45 * 60 * 1000;
const MIN_EXACT_NETWORK_CANDIDATES: number = 4;
const MAX_SAMPLES: number = 256;
/** In-memory latency-sample retention after a memory-pressure trim. */
export const VALIDATED_POOL_MEMORY_SAMPLE_CAP: number = 64;
const MAX_MEMBERS: number = 60;
const MAX_FIELD_LENGTH: number = 512;
const MAX_IMPORT_CHARS: number = 1048576;
const MAX_EXPORT_BYTES: number = 131072;

/** Count UTF-8 bytes without allocating an encoded copy of the JSON payload. */
function utf8ByteLength(value: string): number {
  let bytes: number = 0;
  for (let i = 0; i < value.length; i++) {
    const code: number = value.charCodeAt(i);
    if (code <= 0x7f) { bytes++; }
    else if (code <= 0x7ff) { bytes += 2; }
    else if (code >= 0xd800 && code <= 0xdbff && i + 1 < value.length &&
      value.charCodeAt(i + 1) >= 0xdc00 && value.charCodeAt(i + 1) <= 0xdfff) {
      bytes += 4;
      i++;
    } else { bytes += 3; }
  }
  return bytes;
}

interface PoolSample {
  identity: string;
  nodeName: string;
  route: string;
  delayMs: number;
  testedAt: number;
  network: string;
  mode: string;
  topology: string;
}

interface PoolEnvelope {
  version: number;
  members: Array<string>;
  samples: Array<PoolSample>;
}

/** Restored ordering hints, tagged so the caller can verify exact-network
 * candidates before recent cross-network fallbacks. */
export interface ValidatedPoolRestoreResult {
  delays: Map<string, number>;
  exact: Set<string>;
  crossNetwork: Set<string>;
}

/** Hash configuration, including credentials, without persisting their values. */
export function poolFingerprint(value: string): string {
  let first: number = 2166136261;
  let second: number = 5381;
  for (let i = 0; i < value.length; i++) {
    first = Math.imul(first ^ value.charCodeAt(i), 16777619);
    second = Math.imul(second, 33) ^ value.charCodeAt(i);
  }
  return (first >>> 0).toString(16) + ':' + (second >>> 0).toString(16);
}

export function poolNodeIdentity(node: ProxyNode): string {
  const config: Array<string> = node.lines.filter((line: string): boolean => !/^\s*-?\s*name:/.test(line));
  return poolFingerprint(node.type + '|' + node.server + '|' + node.port.toString() + '|' +
    node.airport + '|' + config.join('\n'));
}

/** Historical samples rank candidates; they never certify a live verified exit. */
export class ValidatedPoolCache {
  private samples: Array<PoolSample> = [];
  private members: Array<string> = [];

  importJson(raw: string): void {
    this.samples = [];
    this.members = [];
    if (raw.length > MAX_IMPORT_CHARS) { return; }
    try {
      const envelope: PoolEnvelope = JSON.parse(raw);
      if (envelope === null || envelope.version !== 1 || !Array.isArray(envelope.samples)) { return; }
      const validSamples: Array<PoolSample> = envelope.samples.filter((sample: PoolSample): boolean => sample !== null &&
        typeof sample.identity === 'string' && typeof sample.route === 'string' &&
        typeof sample.nodeName === 'string' && typeof sample.network === 'string' &&
        typeof sample.mode === 'string' && typeof sample.topology === 'string' &&
        Number.isFinite(sample.testedAt) && Number.isFinite(sample.delayMs) && sample.delayMs > 0 &&
        this.sampleFits(sample));
      const latestByKey: Map<string, PoolSample> = new Map<string, PoolSample>();
      for (const sample of validSamples) {
        const key: string = JSON.stringify([sample.identity, sample.route, sample.mode,
          sample.network, sample.topology]);
        const previous: PoolSample | undefined = latestByKey.get(key);
        if (previous === undefined || sample.testedAt >= previous.testedAt) {
          latestByKey.set(key, sample);
        }
      }
      this.samples = [];
      for (const sample of latestByKey.values()) { this.samples.push(sample); }
      this.samples = this.samples.slice(-MAX_SAMPLES);
      this.members = Array.isArray(envelope.members)
        ? envelope.members.filter((name: string): boolean => typeof name === 'string')
          .filter((name: string): boolean => name.length <= MAX_FIELD_LENGTH).slice(0, MAX_MEMBERS) : [];
    } catch (err) { this.samples = []; this.members = []; }
  }

  exportJson(): string {
    let json: string = this.serialize();
    while (utf8ByteLength(json) > MAX_EXPORT_BYTES) {
      // Geometric eviction bounds serialization work even for worst-case
      // escaped fields. Members alone can exceed the byte budget too.
      if (this.samples.length > 0) {
        this.samples.splice(0, Math.max(1, Math.floor(this.samples.length / 4)));
      } else if (this.members.length > 0) {
        this.members.splice(Math.floor(this.members.length * 3 / 4));
      } else { break; }
      json = this.serialize();
    }
    return json;
  }

  setMembers(members: Array<string>): void {
    this.members = members.filter((name: string): boolean => name.length <= MAX_FIELD_LENGTH).slice(0, MAX_MEMBERS);
  }

  record(node: ProxyNode, route: string, delayMs: number, network: string,
    mode: string, topology: string, nowMs: number): void {
    if (!Number.isFinite(delayMs) || delayMs <= 0 || !Number.isFinite(nowMs)) { return; }
    const identity: string = poolNodeIdentity(node);
    const sample: PoolSample = { identity: identity, nodeName: node.name, route: route,
      delayMs: delayMs, testedAt: nowMs, network: network, mode: mode, topology: topology };
    if (!this.sampleFits(sample)) { return; }
    this.samples = this.samples.filter((sample: PoolSample): boolean =>
      !(sample.identity === identity && sample.route === route && sample.mode === mode &&
        sample.network === network && sample.topology === topology));
    this.samples.push(sample);
    this.samples = this.samples.slice(-MAX_SAMPLES);
  }

  invalidate(route: string, network: string, mode: string): void {
    this.samples = this.samples.filter((sample: PoolSample): boolean =>
      !(sample.route === route && sample.network === network && sample.mode === mode));
  }

  clear(): void {
    this.samples = [];
    this.members = [];
  }

  /** Keep the existing memory-pressure hook while bounding retained history. */
  trimForMemoryPressure(maxSamples: number = VALIDATED_POOL_MEMORY_SAMPLE_CAP): void {
    let safeMax: number = VALIDATED_POOL_MEMORY_SAMPLE_CAP;
    if (Number.isFinite(maxSamples) && maxSamples > 0) {
      safeMax = Math.min(Math.floor(maxSamples), MAX_SAMPLES);
    }
    if (this.samples.length > safeMax) {
      this.samples = this.samples.slice(-safeMax);
    }
  }

  private sampleFits(sample: PoolSample): boolean {
    // Never truncate matching keys: a shortened route could alias another node.
    return sample.identity.length <= MAX_FIELD_LENGTH && sample.nodeName.length <= MAX_FIELD_LENGTH &&
      sample.route.length <= MAX_FIELD_LENGTH && sample.network.length <= MAX_FIELD_LENGTH &&
      sample.mode.length <= MAX_FIELD_LENGTH && sample.topology.length <= MAX_FIELD_LENGTH;
  }

  private serialize(): string {
    const envelope: PoolEnvelope = { version: 1, members: this.members, samples: this.samples };
    return JSON.stringify(envelope);
  }

  /** Exact, recent successes on any radio can prioritize a fresh probe.
   * Do not project plain aliases or change the live pool during this read.
   * When `networkKey` is provided, exact-network samples (full TTL) come first
   * ordered by latency, followed by recent cross-network warm-start samples
   * (short TTL). Omitting it keeps the historical any-network ordering. */
  orderingSamples(nodes: Array<ProxyNode>, mode: string, topology: string,
    nowMs: number, networkKey?: string): Map<string, number> {
    const delays: Map<string, number> = new Map<string, number>();
    if (this.samples.length === 0 || nodes.length === 0) { return delays; }
    const byName: Map<string, ProxyNode> = new Map<string, ProxyNode>();
    for (const node of nodes) { byName.set(node.name, node); }
    if (networkKey === undefined || networkKey.length === 0) {
      const latest: Map<string, number> = new Map<string, number>();
      for (const sample of this.samples) {
        const age: number = nowMs - sample.testedAt;
        if (age < 0 || age >= VALIDATED_POOL_TTL_MS || sample.mode !== mode ||
          sample.topology !== topology || sample.testedAt < (latest.get(sample.route) ?? 0) ||
          (mode === 'chained') === (sample.route === sample.nodeName)) { continue; }
        const node: ProxyNode | undefined = byName.get(sample.nodeName);
        if (node === undefined || poolNodeIdentity(node) !== sample.identity) { continue; }
        latest.set(sample.route, sample.testedAt);
        delays.set(sample.route, sample.delayMs);
      }
      return delays;
    }
    const exactDelays: Map<string, number> = new Map<string, number>();
    const exactTestedAt: Map<string, number> = new Map<string, number>();
    const crossDelays: Map<string, number> = new Map<string, number>();
    const crossTestedAt: Map<string, number> = new Map<string, number>();
    for (const sample of this.samples) {
      const age: number = nowMs - sample.testedAt;
      if (age < 0 || sample.mode !== mode || sample.topology !== topology ||
        (mode === 'chained') === (sample.route === sample.nodeName)) { continue; }
      const exactSample: boolean = sample.network === networkKey;
      const ttl: number = exactSample ? VALIDATED_POOL_TTL_MS : VALIDATED_POOL_CROSS_NETWORK_TTL_MS;
      if (age >= ttl) { continue; }
      const node: ProxyNode | undefined = byName.get(sample.nodeName);
      if (node === undefined || poolNodeIdentity(node) !== sample.identity) { continue; }
      const targetDelays: Map<string, number> = exactSample ? exactDelays : crossDelays;
      const targetTestedAt: Map<string, number> = exactSample ? exactTestedAt : crossTestedAt;
      const previousAt: number | undefined = targetTestedAt.get(sample.route);
      if (previousAt !== undefined && sample.testedAt < previousAt) { continue; }
      targetTestedAt.set(sample.route, sample.testedAt);
      targetDelays.set(sample.route, sample.delayMs);
    }
    for (const route of this.orderRestoredKeys(exactDelays, exactTestedAt)) {
      delays.set(route, exactDelays.get(route)!);
    }
    for (const route of this.orderRestoredKeys(crossDelays, crossTestedAt)) {
      if (delays.has(route)) { continue; }
      delays.set(route, crossDelays.get(route)!);
    }
    return delays;
  }

  private restoredRouteKeys(sample: PoolSample, node: ProxyNode, mode: string): Array<string> {
    const keys: Array<string> = [];
    // Legacy chained entries sometimes contained a plain 1-hop mirror.
    if (mode === 'chained' && sample.route === sample.nodeName) { return keys; }
    // A renamed front may change the structured route label too. Keep its
    // ranking score, but never revive the old structured route by substring.
    if (mode === 'chained') {
      // A chained score belongs to its full route. Never restore a plain
      // node alias from a chained sample, including legacy renamed entries.
      if (node.name === sample.nodeName && sample.route !== sample.nodeName &&
        sample.route !== node.name) {
        keys.push(sample.route);
      }
    } else if (sample.route === sample.nodeName) {
      keys.push(node.name);
    } else if (node.name === sample.nodeName) {
      keys.push(sample.route);
      keys.push(node.name);
    }
    return keys;
  }

  private orderRestoredKeys(delays: Map<string, number>, testedAt: Map<string, number>): Array<string> {
    const keys: Array<string> = [];
    delays.forEach((_delay: number, key: string): void => { keys.push(key); });
    keys.sort((left: string, right: string): number => {
      const leftDelay: number = delays.get(left) ?? Number.MAX_SAFE_INTEGER;
      const rightDelay: number = delays.get(right) ?? Number.MAX_SAFE_INTEGER;
      if (leftDelay !== rightDelay) { return leftDelay - rightDelay; }
      const leftAt: number = testedAt.get(left) ?? 0;
      const rightAt: number = testedAt.get(right) ?? 0;
      if (leftAt !== rightAt) { return rightAt - leftAt; }
      return left < right ? -1 : (left > right ? 1 : 0);
    });
    return keys;
  }

  /** Restore exact-network hints first. When those are sparse, append recent
   * valid cross-network hints within the shorter warm-start TTL. */
  restoreDetailed(nodes: Array<ProxyNode>, network: string, mode: string, topology: string,
    nowMs: number): ValidatedPoolRestoreResult {
    const identities: Map<string, ProxyNode> = new Map<string, ProxyNode>();
    for (const node of nodes) { identities.set(poolNodeIdentity(node), node); }
    // Restoring is a read-only view: a smaller or truncated identity subset
    // must not destroy valid history for nodes that are temporarily absent
    // (e.g. a filtered catalogue view or an in-progress refresh). Only truly
    // expired samples beyond the full TTL may be pruned here.
    this.samples = this.samples.filter((sample: PoolSample): boolean =>
      nowMs - sample.testedAt < VALIDATED_POOL_TTL_MS);
    const exactDelays: Map<string, number> = new Map<string, number>();
    const exactTestedAt: Map<string, number> = new Map<string, number>();
    for (const sample of this.samples) {
      if (sample.network !== network || sample.mode !== mode || sample.topology !== topology) { continue; }
      const age: number = nowMs - sample.testedAt;
      if (age < 0 || age >= VALIDATED_POOL_TTL_MS) { continue; }
      const node: ProxyNode | undefined = identities.get(sample.identity);
      if (node === undefined) { continue; }
      const keys: Array<string> = this.restoredRouteKeys(sample, node, mode);
      for (const key of keys) {
        const previousAt: number | undefined = exactTestedAt.get(key);
        if (previousAt === undefined || sample.testedAt >= previousAt) {
          exactTestedAt.set(key, sample.testedAt);
          exactDelays.set(key, sample.delayMs);
        }
      }
    }
    const crossDelays: Map<string, number> = new Map<string, number>();
    const crossTestedAt: Map<string, number> = new Map<string, number>();
    if (exactDelays.size < MIN_EXACT_NETWORK_CANDIDATES) {
      for (const sample of this.samples) {
        if (sample.network === network || sample.mode !== mode || sample.topology !== topology) { continue; }
        const age: number = nowMs - sample.testedAt;
        if (age < 0 || age >= VALIDATED_POOL_CROSS_NETWORK_TTL_MS) { continue; }
        const node: ProxyNode | undefined = identities.get(sample.identity);
        if (node === undefined) { continue; }
        const keys: Array<string> = this.restoredRouteKeys(sample, node, mode);
        for (const key of keys) {
          if (exactDelays.has(key)) { continue; }
          const previousAt: number | undefined = crossTestedAt.get(key);
          if (previousAt === undefined || sample.testedAt >= previousAt) {
            crossTestedAt.set(key, sample.testedAt);
            crossDelays.set(key, sample.delayMs);
          }
        }
      }
    }
    const delays: Map<string, number> = new Map<string, number>();
    const exact: Set<string> = new Set<string>();
    const crossNetwork: Set<string> = new Set<string>();
    for (const key of this.orderRestoredKeys(exactDelays, exactTestedAt)) {
      delays.set(key, exactDelays.get(key)!);
      exact.add(key);
    }
    for (const key of this.orderRestoredKeys(crossDelays, crossTestedAt)) {
      if (delays.has(key)) { continue; }
      delays.set(key, crossDelays.get(key)!);
      crossNetwork.add(key);
    }
    // The returned view only exposes keys for the requested nodes; retained
    // member history is not destructively narrowed by this temporary subset.
    const result: ValidatedPoolRestoreResult = { delays: delays, exact: exact, crossNetwork: crossNetwork };
    return result;
  }

  restore(nodes: Array<ProxyNode>, network: string, mode: string, topology: string,
    nowMs: number): Map<string, number> {
    return this.restoreDetailed(nodes, network, mode, topology, nowMs).delays;
  }
}
