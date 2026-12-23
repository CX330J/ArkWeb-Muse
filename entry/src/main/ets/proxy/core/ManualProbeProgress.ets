import { IPreferencesStore } from '../../contracts/CoreContracts';

// Only fingerprints, counts and measurements are saved. No route labels,
// providers, SSIDs or credentials. This file never writes to the routing cache.
const PROGRESS_KEY: string = 'proxy.manual_scan_progress_v1';
const MAX_AGE_MS: number = 24 * 60 * 60 * 1000;
const SAVE_GAP_MS: number = 4000;
const MAX_SOURCES: number = 4;
const MAX_RESULTS: number = 16384;
const MAX_JSON_BYTES: number = 4 * 1024 * 1024;
const FINGERPRINT: RegExp = /^[a-f0-9]{1,8}:[a-f0-9]{1,8}$/;

interface SavedMeasurement {
  id: string;
  delay: number;
}

interface SavedScan {
  source: string;
  total: number;
  updated: number;
  rows: Array<SavedMeasurement>;
  /** Hashed network scope; absent/empty on legacy unscoped checkpoints. */
  network?: string;
  /** Attempted routes that failed or timed out (delay <= 0). */
  failed?: Array<SavedMeasurement>;
}

/** Same deterministic two-hash layout as poolFingerprint, kept local so the
 * network scope never leaks raw SSID or bearer values into preferences. */
function networkFingerprint(networkKey?: string): string {
  if (networkKey === undefined || networkKey.length === 0) { return ''; }
  let first: number = 2166136261;
  let second: number = 5381;
  for (let i = 0; i < networkKey.length; i++) {
    const code: number = networkKey.charCodeAt(i);
    first = Math.imul(first ^ code, 16777619);
    second = Math.imul(second, 33) ^ code;
  }
  return (first >>> 0).toString(16) + ':' + (second >>> 0).toString(16);
}

function scanKeyOf(source: string, networkHash: string): string {
  return networkHash.length > 0 ? source + '|' + networkHash : source;
}

function failedRowsOf(scan: SavedScan): Array<SavedMeasurement> {
  return scan.failed !== undefined ? scan.failed : [];
}

/** Progress belongs to a user-initiated sweep, independent of the live exit.
 * A previous network can satisfy coverage but can never certify a new route.
 * Checkpoints are scoped by a hashed network key so a Wi-Fi sweep never skips
 * unverified routes after switching to cellular, while omitting the key keeps
 * legacy unscoped behavior for callers that predate per-network progress. */
export class ManualProbeProgress {
  private prefs: IPreferencesStore | null = null;
  private scans: Map<string, SavedScan> = new Map<string, SavedScan>();
  private lastSave: number = 0;
  private revision: number = 0;
  private saving: Promise<void> = Promise.resolve();
  private dirty: boolean = false;
  private failed: boolean = false;

  attach(prefs: IPreferencesStore): void {
    this.prefs = prefs;
    this.scans.clear();
    try {
      const raw: string = prefs.getString(PROGRESS_KEY, '');
      if (!raw || raw.length > MAX_JSON_BYTES) { return; }
      const scans: Array<SavedScan> = JSON.parse(raw);
      if (!Array.isArray(scans) || scans.length > MAX_SOURCES) { return; }
      for (const scan of scans) {
        if (!scan || typeof scan.source !== 'string' || !FINGERPRINT.test(scan.source) ||
          !Number.isSafeInteger(scan.total) || scan.total <= 0 || !this.fresh(scan) ||
          !Array.isArray(scan.rows)) { continue; }
        let network: string = '';
        if (scan.network !== undefined) {
          if (typeof scan.network !== 'string' ||
            (scan.network.length > 0 && !FINGERPRINT.test(scan.network))) { continue; }
          network = scan.network;
        }
        let failed: Array<SavedMeasurement> = [];
        if (scan.failed !== undefined) {
          if (!Array.isArray(scan.failed)) { continue; }
          failed = scan.failed;
        }
        if (scan.rows.length + failed.length === 0 ||
          scan.rows.length + failed.length >= scan.total ||
          scan.rows.length > MAX_RESULTS || failed.length > MAX_RESULTS) { continue; }
        const seen: Set<string> = new Set<string>();
        const validRows: boolean = scan.rows.every((row: SavedMeasurement): boolean => {
          if (!row || typeof row.id !== 'string' || !FINGERPRINT.test(row.id) || seen.has(row.id) ||
            !Number.isSafeInteger(row.delay) || row.delay <= 0) { return false; }
          seen.add(row.id);
          return true;
        });
        if (!validRows) { continue; }
        const validFailed: boolean = failed.every((row: SavedMeasurement): boolean => {
          if (!row || typeof row.id !== 'string' || !FINGERPRINT.test(row.id) || seen.has(row.id) ||
            !Number.isSafeInteger(row.delay) || row.delay > 0) { return false; }
          seen.add(row.id);
          return true;
        });
        if (!validFailed) { continue; }
        if (network.length > 0) { scan.network = network; }
        if (failed.length > 0) { scan.failed = failed; }
        this.scans.set(scanKeyOf(scan.source, network), scan);
      }
    } catch (_) {
      // A damaged optional checkpoint must not prevent proxy startup.
      this.scans.clear();
    }
  }

  private fresh(scan: SavedScan): boolean {
    const age: number = Date.now() - scan.updated;
    return Number.isSafeInteger(scan.updated) && age >= 0 && age < MAX_AGE_MS;
  }

  private attemptedCountOf(scan: SavedScan): number {
    return scan.rows.length + failedRowsOf(scan).length;
  }

  private findScan(source: string, networkKey?: string): SavedScan | undefined {
    if (networkKey !== undefined) {
      return this.scans.get(scanKeyOf(source, networkFingerprint(networkKey)));
    }
    const exact: SavedScan | undefined = this.scans.get(source);
    if (exact !== undefined) { return exact; }
    let freshest: SavedScan | undefined = undefined;
    this.scans.forEach((scan: SavedScan): void => {
      if (scan.source === source && (freshest === undefined || scan.updated > freshest.updated)) {
        freshest = scan;
      }
    });
    return freshest;
  }

  hasProgress(): boolean { return this.scans.size > 0; }

  summary(source: string, networkKey?: string): string {
    const scan: SavedScan | undefined = this.findScan(source, networkKey);
    if (!scan || !this.fresh(scan)) { return ''; }
    const attempted: number = this.attemptedCountOf(scan);
    if (attempted === 0) { return ''; }
    return '已测 ' + attempted.toString() + '/' + scan.total.toString() +
      (this.failed ? ' · 仅本次运行保留' : '');
  }

  /** Reconcile by actual route identity, independent of pool order and size.
   * Attempted failures/timeouts advance progress for this network/session and
   * are skipped by default; pass `retryFailed = true` to re-probe them while
   * still skipping verified positives. */
  resume(source: string, identities: Set<string>, total: number,
    networkKey?: string, retryFailed: boolean = false): Set<string> {
    const done: Set<string> = new Set<string>();
    if (!Number.isSafeInteger(total) || total <= 0) { return done; }
    const key: string = scanKeyOf(source, networkFingerprint(networkKey));
    const scan: SavedScan | undefined = this.scans.get(key);
    if (!scan) { return done; }
    const fresh: boolean = this.fresh(scan);
    const rows: Array<SavedMeasurement> = fresh
      ? scan.rows.filter((row: SavedMeasurement): boolean => identities.has(row.id)) : [];
    const rowIds: Set<string> = new Set<string>();
    rows.forEach((row: SavedMeasurement): void => { rowIds.add(row.id); });
    const previousFailed: Array<SavedMeasurement> = failedRowsOf(scan);
    let failed: Array<SavedMeasurement> = [];
    if (fresh && !retryFailed) {
      failed = previousFailed.filter((row: SavedMeasurement): boolean =>
        identities.has(row.id) && !rowIds.has(row.id));
    }
    if (rows.length !== scan.rows.length || failed.length !== previousFailed.length ||
      total !== scan.total) {
      scan.rows = rows;
      scan.failed = failed;
      scan.total = total;
      this.dirty = true;
    }
    const attempted: number = rows.length + failed.length;
    if (attempted === 0 || attempted >= total) {
      this.scans.delete(key);
      this.dirty = true;
    }
    rows.forEach((row: SavedMeasurement): void => { done.add(row.id); });
    if (!retryFailed) {
      failed.forEach((row: SavedMeasurement): void => { done.add(row.id); });
    }
    return done;
  }

  // The plan's eligible.delete(name) guard admits each identity only once.
  record(source: string, total: number, id: string, delay: number,
    networkKey?: string): void {
    // Failures/timeouts (delay <= 0) describe attempts too: they advance
    // progress for this network instead of disappearing from the checkpoint.
    if (!Number.isSafeInteger(total) || total <= 0 || id.length === 0 ||
      !Number.isSafeInteger(delay)) { return; }
    const now: number = Date.now();
    const networkHash: string = networkFingerprint(networkKey);
    const key: string = scanKeyOf(source, networkHash);
    let scan: SavedScan | undefined = this.scans.get(key);
    if (!scan) {
      scan = { source: source, total: total, updated: now, rows: [] };
      if (networkHash.length > 0) { scan.network = networkHash; }
      if (this.scans.size >= MAX_SOURCES) {
        let oldest: number = Number.MAX_VALUE;
        let oldestKey: string = '';
        this.scans.forEach((item: SavedScan, itemKey: string): void => {
          if (item.updated < oldest) { oldest = item.updated; oldestKey = itemKey; }
        });
        if (oldestKey.length > 0) { this.scans.delete(oldestKey); }
      }
      this.scans.set(key, scan);
    }
    scan.updated = now;
    scan.total = total;
    const rows: Array<SavedMeasurement> = scan.rows.filter((row: SavedMeasurement): boolean => row.id !== id);
    const failed: Array<SavedMeasurement> = failedRowsOf(scan)
      .filter((row: SavedMeasurement): boolean => row.id !== id);
    if (delay > 0) {
      rows.push({ id: id, delay: delay });
    } else {
      failed.push({ id: id, delay: delay });
    }
    scan.rows = rows;
    scan.failed = failed;
    if (rows.length + failed.length >= total) { this.scans.delete(key); }
    this.dirty = true;
    if (now - this.lastSave >= SAVE_GAP_MS) { this.flush(); }
  }

  /** Serialize foreground, interruption and lifecycle writes. Superseded
   * queued snapshots cannot resurrect a completed sweep. */
  flush(): void {
    const prefs: IPreferencesStore | null = this.prefs;
    if (!this.dirty || prefs === null) { return; }
    this.dirty = false;
    this.lastSave = Date.now();
    const revision: number = ++this.revision;
    this.saving = this.saving.then(async (): Promise<void> => {
      if (revision !== this.revision) { return; }
      const saved: Array<SavedScan> = [];
      this.scans.forEach((scan: SavedScan): void => {
        if (this.fresh(scan)) {
          const entry: SavedScan = { source: scan.source, updated: scan.updated, total: scan.total,
            rows: scan.rows.slice(0, MAX_RESULTS) };
          if (scan.network !== undefined && scan.network.length > 0) { entry.network = scan.network; }
          const failed: Array<SavedMeasurement> = failedRowsOf(scan);
          if (failed.length > 0) { entry.failed = failed.slice(0, MAX_RESULTS); }
          saved.push(entry);
        }
      });
      const raw: string = saved.length > 0 ? JSON.stringify(saved) : '';
      if (prefs.putStringDurable !== undefined) { await prefs.putStringDurable(PROGRESS_KEY, raw); }
      else { await prefs.putString(PROGRESS_KEY, raw); }
      if (revision === this.revision) { this.failed = false; }
    }).catch((): void => {
      if (revision === this.revision) { this.dirty = true; this.failed = true; }
    });
  }
}
