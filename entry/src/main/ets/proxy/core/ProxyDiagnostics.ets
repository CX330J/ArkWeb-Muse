/**
 * ProxyDiagnostics.ets — bounded, local-only, sanitized proxy diagnostics log.
 *
 * Privacy contract:
 *  - Only whitelisted event codes, numeric status/duration fields and short
 *    whitelisted/sanitized ASCII tags are accepted.
 *  - Never records node names, server addresses, IPs, URLs, credentials,
 *    subscription links, file paths or user chat content.
 *  - Stored locally inside the app's private `filesDir` with strict entry and
 *    byte caps; never uploaded. Writes use one coalesced 200 ms one-shot timer,
 *    with pending data explicitly flushed on shutdown.
 */

import { fileIo } from '@kit.CoreFileKit';

export const PROXY_DIAG_FILENAME: string = '/proxy_diagnostics.jsonl';
export const PROXY_DIAG_MAX_ENTRIES: number = 200;
export const PROXY_DIAG_MAX_BYTES: number = 32768;
/** In-memory retention after a system memory-pressure trim. */
export const PROXY_DIAG_MEMORY_TRIM_ENTRIES: number = 50;
/** Coalesce bursts of controller failures into one bounded asynchronous write. */
const PROXY_DIAG_PERSIST_DELAY_MS: number = 200;

function utf8ByteLength(value: string): number {
  let bytes: number = 0;
  for (let i = 0; i < value.length; i++) {
    const code: number = value.charCodeAt(i);
    if (code < 0x80) { bytes++; }
    else if (code < 0x800) { bytes += 2; }
    else if (code >= 0xd800 && code <= 0xdbff && i + 1 < value.length &&
      value.charCodeAt(i + 1) >= 0xdc00 && value.charCodeAt(i + 1) <= 0xdfff) {
      bytes += 4;
      i++;
    } else { bytes += 3; }
  }
  return bytes;
}

/** Whitelisted event identifiers (anything else is rejected to `'unknown'`). */
const ALLOWED_EVENTS: Set<string> = new Set<string>([
  'enable_start',
  'enable_ok',
  'enable_fail',
  'disable_ok',
  'handoff_start',
  'handoff_ok',
  'handoff_fail',
  'hot_reload_start',
  'hot_reload_ok',
  'hot_reload_rollback_ok',
  'hot_reload_fail',
  'hot_reload_unsupported',
  'hot_reload_cooldown_skip',
  'control_fail',
  'auto_select_ok',
  'auto_select_fail',
  'manual_select_ok',
  'manual_select_fail',
  'failover_switch',
  'failover_exhausted',
  'kernel_recovery_ok',
  'kernel_recovery_fail'
]);

export type ProxyDiagStage = 'DNS' | 'TRANSIT_DIAL' | 'LANDING_CONNECT' | 'TARGET_TLS' |
  'BUDGET_EXHAUSTED' | 'CANCELED' | 'OFFLINE';

// Accept explicit policy tags only. Never parse or retain free-form errors,
// URLs or node labels to infer a stage. Unknown evidence stays unclassified.
export function classifyDiagStage(tag: string): ProxyDiagStage | undefined {
  switch (tag.trim().toUpperCase()) {
    case 'DNS': return 'DNS';
    case 'TRANSIT_DIAL':
    case 'FRONT_FAIL': return 'TRANSIT_DIAL';
    case 'LANDING_CONNECT':
    case 'EXIT_OR_TRANSIT_FAIL': return 'LANDING_CONNECT';
    case 'TARGET_TLS': return 'TARGET_TLS';
    case 'BUDGET_EXHAUSTED': return 'BUDGET_EXHAUSTED';
    case 'CANCELED':
    case 'CANCELLED': return 'CANCELED';
    case 'OFFLINE': return 'OFFLINE';
    default: return undefined;
  }
}

export interface ProxyDiagEntry {
  ts: number;
  event: string;
  ok: boolean;
  code: number;
  durationMs: number;
  detail: string;
  stage?: ProxyDiagStage;
}

interface RawDiagEntry {
  ts?: number;
  event?: string;
  ok?: boolean;
  code?: number;
  durationMs?: number;
  detail?: string;
  stage?: string;
}

/** Normalize a local controller path to a safe route category (never a node name). */
export function classifyControlRoute(path: string): string {
  const lower: string = path.trim().toLowerCase();
  if (lower.startsWith('/configs')) {
    return 'configs';
  }
  if (lower.indexOf('/delay') >= 0) {
    return 'delay';
  }
  if (lower.startsWith('/proxies')) {
    return 'proxies';
  }
  if (lower.startsWith('/version')) {
    return 'version';
  }
  if (lower.startsWith('/connections')) {
    return 'connections';
  }
  return 'other';
}

/**
 * Strip anything that could resemble a URL, IP, path, credential or non-ASCII
 * node/chat string, leaving only a short ASCII diagnostic tag.
 */
export function sanitizeDiagDetail(raw: string): string {
  if (raw.length === 0) {
    return '';
  }
  const lower: string = raw.toLowerCase();
  if (lower.indexOf('http://') >= 0 || lower.indexOf('https://') >= 0 ||
    lower.indexOf('://') >= 0 || lower.indexOf('bearer ') >= 0 ||
    lower.indexOf('token') >= 0 || lower.indexOf('password') >= 0 ||
    lower.indexOf('secret') >= 0) {
    return 'redacted';
  }
  // Reject IPv4-like patterns.
  if (/\b\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}\b/.test(raw)) {
    return 'redacted';
  }
  // Reject DNS-style host names as well; diagnostics only need policy tags.
  if (/\b[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)+\b/i.test(raw)) {
    return 'redacted';
  }
  let out: string = '';
  for (let i = 0; i < raw.length && out.length < 48; i++) {
    const ch: string = raw.charAt(i);
    const code: number = raw.charCodeAt(i);
    const isAlphaNum: boolean = (code >= 48 && code <= 57) ||
      (code >= 65 && code <= 90) || (code >= 97 && code <= 122);
    if (isAlphaNum || ch === '_' || ch === '-' || ch === ':' || ch === '/' ||
      ch === ',' || ch === ' ') {
      out += ch;
    }
  }
  return out.trim();
}

function pad2(n: number): string {
  return n < 10 ? '0' + n.toString() : n.toString();
}

/** Human-readable local timestamp `MM-DD HH:mm:ss`. */
export function formatDiagTime(ts: number): string {
  const d: Date = new Date(ts);
  return pad2(d.getMonth() + 1) + '-' + pad2(d.getDate()) + ' ' +
    pad2(d.getHours()) + ':' + pad2(d.getMinutes()) + ':' + pad2(d.getSeconds());
}

/** Compact single-line representation for UI / clipboard export. */
export function formatDiagEntryLine(entry: ProxyDiagEntry): string {
  let line: string = formatDiagTime(entry.ts) + ' [' + (entry.ok ? 'OK' : 'ERR') + '] ' + entry.event;
  const stage: ProxyDiagStage | undefined = classifyDiagStage(entry.stage ?? '');
  if (stage !== undefined) {
    line += ' stage=' + stage;
  }
  if (entry.code !== 0) {
    line += ' code=' + entry.code.toString();
  }
  if (entry.durationMs > 0) {
    line += ' ' + Math.round(entry.durationMs).toString() + 'ms';
  }
  if (entry.detail.length > 0) {
    line += ' (' + entry.detail + ')';
  }
  return line;
}

// Each path owns its hydration and records, including writes queued during reconfiguration.
class DiagnosticsSession {
  path: string;
  entries: Array<ProxyDiagEntry> = [];
  bytes: number = 0;
  revision: number = 0;
  memoryLimit: number = PROXY_DIAG_MAX_ENTRIES;
  hydration: Promise<void> = Promise.resolve();

  constructor(path: string) { this.path = path; }

  append(entry: ProxyDiagEntry): void {
    this.entries.push(entry);
    // Sanitized fields are ASCII, so serialized length equals UTF-8 bytes.
    this.bytes += JSON.stringify(entry).length + 1;
    this.trim();
  }

  trim(): void {
    while (this.entries.length > 0 &&
      (this.entries.length > this.memoryLimit || this.bytes > PROXY_DIAG_MAX_BYTES)) {
      this.bytes -= JSON.stringify(this.entries[0]).length + 1;
      this.entries.shift();
    }
  }
}

class ProxyDiagnosticsStore {
  private session: DiagnosticsSession = new DiagnosticsSession('');
  private persistTimer: number = -1;
  private writes: Promise<void> = Promise.resolve();

  configure(filesDir: string): Promise<void> {
    const path: string = filesDir.length > 0 ? filesDir + PROXY_DIAG_FILENAME : '';
    if (path === this.session.path) { return this.session.hydration; }
    this.flush();
    const early: Array<ProxyDiagEntry> = this.session.path.length === 0 ? this.session.entries : [];
    const session: DiagnosticsSession = new DiagnosticsSession(path);
    for (const entry of early) { session.append(entry); }
    this.session = session;
    // Capture the preceding queue before a flush can append a hydration-dependent write.
    session.hydration = this.loadFromDisk(session, this.writes);
    if (early.length > 0) { this.schedulePersist(); }
    return session.hydration;
  }

  record(event: string, ok: boolean, code: number = 0, durationMs: number = 0,
    detail: string = '', stageHint: string = ''): void {
    const entry: ProxyDiagEntry = {
      ts: Date.now(), event: ALLOWED_EVENTS.has(event) ? event : 'unknown', ok: ok,
      code: Number.isFinite(code) ? Math.trunc(code) : 0,
      durationMs: Number.isFinite(durationMs) && durationMs > 0 ? Math.round(durationMs) : 0,
      detail: sanitizeDiagDetail(detail),
      stage: classifyDiagStage(stageHint) ?? classifyDiagStage(detail)
    };
    this.session.append(entry);
    this.schedulePersist();
  }

  /** Queue a durable drain; existing void shutdown callers may fire and forget safely. */
  flush(): Promise<void> {
    if (this.persistTimer === -1) { return this.writes; }
    clearTimeout(this.persistTimer);
    this.persistTimer = -1;
    const session: DiagnosticsSession = this.session;
    this.writes = this.writes.then(async (): Promise<void> => {
      await session.hydration;
      await this.persistToDisk(session);
    });
    return this.writes;
  }

  /** Newest entries first. UI reads only touch the bounded in-memory ring. */
  list(limit: number = 40): Array<ProxyDiagEntry> {
    const entries: Array<ProxyDiagEntry> = this.session.entries;
    const maxCount: number = limit > 0 ? Math.min(limit, entries.length) : entries.length;
    const out: Array<ProxyDiagEntry> = [];
    for (let i = entries.length - 1; i >= 0 && out.length < maxCount; i--) {
      const row: ProxyDiagEntry = entries[i];
      out.push({ ts: row.ts, event: row.event, ok: row.ok, code: row.code,
        durationMs: row.durationMs, detail: row.detail, stage: row.stage });
    }
    return out;
  }

  count(): number { return this.session.entries.length; }

  exportText(limit: number = 80): string {
    return this.list(limit).map((row: ProxyDiagEntry): string => formatDiagEntryLine(row)).join('\n');
  }

  clear(): Promise<void> {
    if (this.persistTimer !== -1) {
      clearTimeout(this.persistTimer);
      this.persistTimer = -1;
    }
    const session: DiagnosticsSession = this.session;
    session.revision++;
    session.entries = [];
    session.bytes = 0;
    this.writes = this.writes.then(async (): Promise<void> => {
      await session.hydration;
      if (session.path.length === 0) { return; }
      try { await fileIo.unlink(session.path); } catch (_) { /* absent journal */ }
      try { await fileIo.unlink(session.path + '.tmp'); } catch (_) { /* absent temp */ }
    });
    return this.writes;
  }

  trimForMemoryPressure(maxEntries: number = PROXY_DIAG_MEMORY_TRIM_ENTRIES): void {
    this.session.memoryLimit = Number.isFinite(maxEntries) && maxEntries > 0
      ? Math.min(Math.floor(maxEntries), PROXY_DIAG_MAX_ENTRIES) : PROXY_DIAG_MEMORY_TRIM_ENTRIES;
    this.session.trim();
  }

  private async loadFromDisk(session: DiagnosticsSession, preceding: Promise<void>): Promise<void> {
    const revision: number = session.revision;
    if (session.path.length === 0) { return; }
    try {
      await preceding;
      const text: string = await fileIo.readText(session.path, { length: PROXY_DIAG_MAX_BYTES + 1 });
      if (session.revision !== revision || text.length > PROXY_DIAG_MAX_BYTES) { return; }
      const early: Array<ProxyDiagEntry> = session.entries;
      session.entries = [];
      session.bytes = 0;
      for (const line of text.split('\n')) {
        try {
          const row: RawDiagEntry = JSON.parse(line) as RawDiagEntry;
          if (!row || typeof row.event !== 'string' ||
            (!ALLOWED_EVENTS.has(row.event) && row.event !== 'unknown')) { continue; }
          const entry: ProxyDiagEntry = {
            ts: typeof row.ts === 'number' && Number.isFinite(row.ts) ? row.ts : 0,
            event: row.event, ok: row.ok === true,
            code: typeof row.code === 'number' && Number.isFinite(row.code) ? Math.trunc(row.code) : 0,
            durationMs: typeof row.durationMs === 'number' && Number.isFinite(row.durationMs)
              ? Math.max(0, Math.round(row.durationMs)) : 0,
            detail: typeof row.detail === 'string' ? sanitizeDiagDetail(row.detail) : '',
            stage: classifyDiagStage(typeof row.stage === 'string' ? row.stage : '') ??
              classifyDiagStage(typeof row.detail === 'string' ? row.detail : '')
          };
          session.append(entry);
        } catch (_) { /* skip malformed rows */ }
      }
      for (const row of early) { session.append(row); }
    } catch (_) { /* preserve records captured before hydration on first run/read failure */ }
  }

  private schedulePersist(): void {
    if (this.session.path.length === 0 || this.persistTimer !== -1) { return; }
    this.persistTimer = setTimeout((): void => { this.flush(); }, PROXY_DIAG_PERSIST_DELAY_MS);
  }

  private async persistToDisk(session: DiagnosticsSession): Promise<void> {
    const path: string = session.path;
    const temp: string = path + '.tmp';
    try {
      if (session.entries.length === 0) {
        await fileIo.unlink(path);
        return;
      }
      const payload: string = session.entries.map((row: ProxyDiagEntry): string => JSON.stringify(row)).join('\n');
      const payloadBytes: number = utf8ByteLength(payload);
      const file: fileIo.File = await fileIo.open(temp,
        fileIo.OpenMode.CREATE | fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.TRUNC);
      try {
        if (await fileIo.write(file.fd, payload) !== payloadBytes) { throw new Error('Short write'); }
        await fileIo.fsync(file.fd);
      } finally {
        await fileIo.close(file);
      }
      await fileIo.rename(temp, path);
    } catch (_) {
      try { await fileIo.unlink(temp); } catch (_) { /* diagnostics never interrupts runtime */ }
    }
  }
}

export const ProxyDiagnostics: ProxyDiagnosticsStore = new ProxyDiagnosticsStore();
