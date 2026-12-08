/**
 * ProfileRepository.ets — Phase 1B per-account profile persistence.
 *
 * Layout under `<filesDir>`:
 *   profiles/index.json                    — profile directory metadata
 *   profiles/<profileId>/vault.enc         — encrypted ProfileVaultPayload
 *
 * Writes are atomic: temp file + rename. Vault payloads are encrypted via
 * the injected ISecureVault (HUKS-backed implementation lives in core/*).
 * The repository enforces the Mobile-US-Chrome-only invariant on every
 * write path: `isMobile` is ALWAYS coerced back to true.
 */

import { fileIo } from '@kit.CoreFileKit';
import {
  ILogger,
  ISecureVault
} from '../contracts/CoreContracts';
import {
  IProfileRepository,
  MobileUsFingerprint,
  MuseAccountProfile,
  ProfileVaultPayload,
  UsTimezoneId
} from '../contracts/ProfileContracts';
import {
  generateUniqueMobileFingerprint,
  normalizeAndValidateFingerprint,
  accentColorForSlot,
  computeFingerprintHash
} from '../fingerprint/FingerprintGenerator';

const TAG: string = 'ProfileRepository';

/** Metadata entry persisted inside index.json. */
interface ProfileIndexEntry {
  id: string;
  name: string;
  badgeText: string;
  accentColor: string;
  createdAt: number;
  lastUsedAt: number;
  cookieCount: number;
  lastUrl: string;
  fingerprint: MobileUsFingerprint;
  isIncognito: boolean;
}

/** Root shape of index.json. */
interface ProfileIndexFile {
  version: number;
  activeProfileId: string;
  nextBadgeNumber: number;
  profiles: Array<ProfileIndexEntry>;
}

/** Pure helper: builds the badge text for a slot number (M1, M2, ...). */
export function buildBadgeText(slotNumber: number): string {
  return 'M' + slotNumber.toString();
}

/** Pure helper: builds the default profile display name (Muse · US-N). */
export function buildProfileName(slotNumber: number): string {
  return 'Muse · US-' + slotNumber.toString();
}

export class ProfileRepository implements IProfileRepository {
  private vault: ISecureVault;
  private logger: ILogger;
  private profilesDir: string;
  private indexPath: string;
  private index: ProfileIndexFile;
  private initialized: boolean;

  constructor(vault: ISecureVault, logger: ILogger) {
    this.vault = vault;
    this.logger = logger;
    this.profilesDir = '';
    this.indexPath = '';
    this.initialized = false;
    this.index = ProfileRepository.emptyIndex();
  }

  private static emptyIndex(): ProfileIndexFile {
    const idx: ProfileIndexFile = {
      version: 1,
      activeProfileId: '',
      nextBadgeNumber: 1,
      profiles: []
    };
    return idx;
  }

  async init(filesDir: string): Promise<void> {
    this.profilesDir = filesDir + '/profiles';
    this.indexPath = this.profilesDir + '/index.json';
    this.ensureDir(this.profilesDir);
    await this.loadOrCreateIndex();
    this.initialized = true;
    this.logger.info(TAG, 'init ok, profiles=' + this.index.profiles.length.toString());
  }

  private assertInitialized(): void {
    if (!this.initialized) {
      throw new Error('ProfileRepository not initialized: call init(filesDir) first');
    }
  }

  /**
   * Create a directory tree, tolerating a concurrent creator. Throws a
   * contextual error only when the directory still does not exist afterwards.
   */
  private ensureDir(dirPath: string): void {
    try {
      if (!fileIo.accessSync(dirPath)) {
        fileIo.mkdirSync(dirPath, true);
      }
    } catch (err) {
      // A racing creator (EEXIST) is success as long as the dir now exists.
      let exists: boolean = false;
      try {
        exists = fileIo.accessSync(dirPath);
      } catch (accessErr) {
        exists = false;
      }
      if (exists) {
        return;
      }
      this.logger.error(TAG, 'ensure dir failed for ' + dirPath + ': ' + JSON.stringify(err));
      throw new Error('ensure dir failed for ' + dirPath + ': ' + JSON.stringify(err));
    }
  }

  /**
   * Best-effort unlink used for temp-file cleanup; the temp path is never a
   * valid last-known-good file, so a failed cleanup is harmless.
   */
  private unlinkQuietly(path: string): void {
    try {
      if (fileIo.accessSync(path)) {
        fileIo.unlinkSync(path);
      }
    } catch (err) {
      // Intentionally ignored: cleanup must never mask the original error.
    }
  }

  /**
   * Recursively deletes a directory tree, including every encrypted vault
   * file (`vault.enc`), `.tmp` leftovers and any nested subdirectory.
   *
   * `fileIo.rmdirSync` only removes an EMPTY directory; calling it directly on
   * `profiles/<id>/` left `vault.enc` (encrypted credential blob) on disk
   * forever. Children are unlinked first, deepest-last, then the now-empty
   * directory is removed. Errors are logged by the caller.
   */
  private removeDirectoryRecursiveSync(dirPath: string): void {
    let names: Array<string> = [];
    try {
      names = fileIo.listFileSync(dirPath);
    } catch (err) {
      // Directory may already be gone; treat as already deleted.
      if (!fileIo.accessSync(dirPath)) {
        return;
      }
      throw new Error('list dir failed for ' + dirPath + ': ' + JSON.stringify(err));
    }
    for (let i = 0; i < names.length; i++) {
      const childPath: string = dirPath + '/' + names[i];
      const stat: fileIo.Stat = fileIo.statSync(childPath);
      if (stat.isDirectory()) {
        this.removeDirectoryRecursiveSync(childPath);
      } else {
        fileIo.unlinkSync(childPath);
      }
    }
    fileIo.rmdirSync(dirPath);
  }

  /**
   * ATOMIC file replacement: write `<path>.tmp`, close the descriptor, then
   * rename it over `<path>`. POSIX rename replaces the destination in ONE
   * step, so a process kill or write failure at any point leaves the previous
   * file fully intact (there is no unlink window). The descriptor is always
   * closed; on failure the temp file is unlinked best-effort and a contextual
   * error is rethrown.
   */
  private writeFileAtomic(path: string, content: string): void {
    const tmpPath: string = path + '.tmp';
    let file: fileIo.File | null = null;
    let committed: boolean = false;
    try {
      file = fileIo.openSync(tmpPath,
        fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      fileIo.writeSync(file.fd, content);
      fileIo.closeSync(file);
      file = null;
      fileIo.renameSync(tmpPath, path);
      committed = true;
    } catch (err) {
      throw new Error('atomic write failed for ' + path + ': ' + JSON.stringify(err));
    } finally {
      if (file !== null) {
        try {
          fileIo.closeSync(file);
        } catch (closeErr) {
          // Descriptor may already be unusable; temp cleanup still applies.
        }
      }
      if (!committed) {
        this.unlinkQuietly(tmpPath);
      }
    }
  }

  private async loadOrCreateIndex(): Promise<void> {
    let loaded: boolean = false;
    try {
      if (fileIo.accessSync(this.indexPath)) {
        const raw: string = fileIo.readTextSync(this.indexPath);
        if (raw.length > 0) {
          const parsed: ProfileIndexFile = JSON.parse(raw) as ProfileIndexFile;
          if (parsed && parsed.profiles) {
            this.index = parsed;
            loaded = true;
          }
        }
      }
    } catch (err) {
      this.logger.warn(TAG, 'index load failed, recreating: ' + JSON.stringify(err));
      loaded = false;
    }
    if (!loaded) {
      this.index = ProfileRepository.emptyIndex();
      await this.createInitialProfile();
      await this.flushIndex();
    }
  }

  /** Creates the first profile (Muse · US-1 / M1, New_York) on fresh install. */
  private async createInitialProfile(): Promise<void> {
    const existingFps: Array<MobileUsFingerprint> = [];
    const fp: MobileUsFingerprint =
      generateUniqueMobileFingerprint(existingFps, undefined, 'America/New_York');
    const entry: ProfileIndexEntry = {
      id: this.newProfileId(),
      name: buildProfileName(1),
      badgeText: buildBadgeText(1),
      accentColor: accentColorForSlot(0),
      createdAt: Date.now(),
      lastUsedAt: Date.now(),
      cookieCount: 0,
      lastUrl: '',
      fingerprint: fp,
      isIncognito: false
    };
    this.index.profiles.push(entry);
    this.index.activeProfileId = entry.id;
    this.index.nextBadgeNumber = 2;
  }

  private newProfileId(): string {
    return 'muse-' + Date.now().toString(36) + '-' + Math.floor(Math.random() * 46656).toString(36);
  }

  /** Atomic index write: temp file → rename (destination replaced in place). */
  private async flushIndex(): Promise<void> {
    const json: string = JSON.stringify(this.index);
    try {
      this.writeFileAtomic(this.indexPath, json);
    } catch (err) {
      this.logger.error(TAG, 'flushIndex failed: ' + JSON.stringify(err));
      throw err as Error;
    }
  }

  listProfiles(): Array<MuseAccountProfile> {
    const out: Array<MuseAccountProfile> = [];
    for (let i = 0; i < this.index.profiles.length; i++) {
      out.push(this.entryToProfile(this.index.profiles[i]));
    }
    return out;
  }

  private entryToProfile(entry: ProfileIndexEntry): MuseAccountProfile {
    const profile: MuseAccountProfile = {
      id: entry.id,
      name: entry.name,
      badgeText: entry.badgeText,
      accentColor: entry.accentColor,
      createdAt: entry.createdAt,
      lastUsedAt: entry.lastUsedAt,
      cookieCount: entry.cookieCount,
      lastUrl: entry.lastUrl,
      fingerprint: entry.fingerprint,
      isIncognito: entry.isIncognito
    };
    return profile;
  }

  getActiveProfile(): MuseAccountProfile {
    for (let i = 0; i < this.index.profiles.length; i++) {
      if (this.index.profiles[i].id === this.index.activeProfileId) {
        return this.entryToProfile(this.index.profiles[i]);
      }
    }
    const first: ProfileIndexEntry | undefined = this.index.profiles[0];
    if (first === undefined) {
      throw new Error('ProfileRepository has no profiles');
    }
    this.index.activeProfileId = first.id;
    return this.entryToProfile(first);
  }

  getProfileById(id: string): MuseAccountProfile | null {
    for (let i = 0; i < this.index.profiles.length; i++) {
      if (this.index.profiles[i].id === id) {
        return this.entryToProfile(this.index.profiles[i]);
      }
    }
    return null;
  }

  private findEntry(id: string): ProfileIndexEntry | null {
    for (let i = 0; i < this.index.profiles.length; i++) {
      if (this.index.profiles[i].id === id) {
        return this.index.profiles[i];
      }
    }
    return null;
  }

  async createProfile(
    name?: string,
    presetId?: string,
    timezone?: UsTimezoneId
  ): Promise<MuseAccountProfile> {
    this.assertInitialized();
    const existingFps: Array<MobileUsFingerprint> = [];
    for (let i = 0; i < this.index.profiles.length; i++) {
      existingFps.push(this.index.profiles[i].fingerprint);
    }
    const fp: MobileUsFingerprint =
      generateUniqueMobileFingerprint(existingFps, presetId, timezone);
    const slotNumber: number = this.index.nextBadgeNumber;
    const entry: ProfileIndexEntry = {
      id: this.newProfileId(),
      name: (name !== undefined && name.length > 0) ? name : buildProfileName(slotNumber),
      badgeText: buildBadgeText(slotNumber),
      accentColor: accentColorForSlot(slotNumber - 1),
      createdAt: Date.now(),
      lastUsedAt: Date.now(),
      cookieCount: 0,
      lastUrl: '',
      fingerprint: fp,
      isIncognito: false
    };
    this.index.profiles.push(entry);
    this.index.nextBadgeNumber = slotNumber + 1;
    await this.flushIndex();
    this.logger.info(TAG, 'created profile ' + entry.id + ' preset=' + fp.presetId);
    return this.entryToProfile(entry);
  }

  async updateProfileMeta(
    id: string,
    name: string,
    accentColor: string
  ): Promise<MuseAccountProfile | null> {
    this.assertInitialized();
    const entry: ProfileIndexEntry | null = this.findEntry(id);
    if (entry === null) {
      return null;
    }
    if (name.length > 0) {
      entry.name = name;
    }
    if (accentColor.length > 0) {
      entry.accentColor = accentColor;
    }
    entry.lastUsedAt = Date.now();
    await this.flushIndex();
    return this.entryToProfile(entry);
  }

  async updateProfileFingerprint(
    id: string,
    fp: MobileUsFingerprint
  ): Promise<MuseAccountProfile | null> {
    this.assertInitialized();
    const entry: ProfileIndexEntry | null = this.findEntry(id);
    if (entry === null) {
      return null;
    }
    // CRITICAL: isMobile must ALWAYS end up true (never persist desktop).
    const normalized: MobileUsFingerprint = normalizeAndValidateFingerprint(fp, false);
    entry.fingerprint = normalized;
    await this.flushIndex();
    this.logger.info(TAG, 'updated fingerprint for ' + id + ' hash=' + normalized.fingerprintHash);
    return this.entryToProfile(entry);
  }

  async regenerateFingerprint(id: string, presetId?: string): Promise<MuseAccountProfile | null> {
    this.assertInitialized();
    const entry: ProfileIndexEntry | null = this.findEntry(id);
    if (entry === null) {
      return null;
    }
    const existingFps: Array<MobileUsFingerprint> = [];
    for (let i = 0; i < this.index.profiles.length; i++) {
      if (this.index.profiles[i].id !== id) {
        existingFps.push(this.index.profiles[i].fingerprint);
      }
    }
    let fp: MobileUsFingerprint =
      generateUniqueMobileFingerprint(existingFps, presetId, undefined);
    // Re-roll until the hash differs from the current one (guard against
    // a collision when the same preset is forced).
    for (let guard = 0; guard < 16; guard++) {
      if (fp.fingerprintHash !== entry.fingerprint.fingerprintHash) {
        break;
      }
      fp.seed = ((Math.imul(fp.seed, 48271) + 11) >>> 0) & 0x7FFFFFFF;
      fp.fingerprintHash = computeFingerprintHash(fp);
    }
    fp = normalizeAndValidateFingerprint(fp, false);
    entry.fingerprint = fp;
    await this.flushIndex();
    return this.entryToProfile(entry);
  }

  async deleteProfile(id: string): Promise<boolean> {
    this.assertInitialized();
    if (this.index.profiles.length <= 1) {
      this.logger.warn(TAG, 'refuse to delete the last remaining profile');
      return false;
    }
    const entry: ProfileIndexEntry | null = this.findEntry(id);
    if (entry === null) {
      return false;
    }
    const dirPath: string = this.profilesDir + '/' + id;
    try {
      if (fileIo.accessSync(dirPath)) {
        // Must recurse: rmdirSync alone refuses a non-empty directory and
        // would leave vault.enc (encrypted credentials) on disk.
        this.removeDirectoryRecursiveSync(dirPath);
      }
    } catch (err) {
      this.logger.error(TAG, 'vault dir cleanup failed for ' + id + ': ' + JSON.stringify(err));
    }
    const remaining: Array<ProfileIndexEntry> = [];
    for (let i = 0; i < this.index.profiles.length; i++) {
      if (this.index.profiles[i].id !== id) {
        remaining.push(this.index.profiles[i]);
      }
    }
    this.index.profiles = remaining;
    if (this.index.activeProfileId === id) {
      this.index.activeProfileId = this.index.profiles[0].id;
    }
    await this.flushIndex();
    this.logger.info(TAG, 'deleted profile ' + id);
    return true;
  }

  async setActiveProfileId(id: string): Promise<void> {
    this.assertInitialized();
    const entry: ProfileIndexEntry | null = this.findEntry(id);
    if (entry === null) {
      return;
    }
    this.index.activeProfileId = id;
    entry.lastUsedAt = Date.now();
    await this.flushIndex();
  }

  private vaultPath(profileId: string): string {
    return this.profilesDir + '/' + profileId + '/vault.enc';
  }

  async saveVault(profileId: string, payload: ProfileVaultPayload): Promise<void> {
    this.assertInitialized();
    const dirPath: string = this.profilesDir + '/' + profileId;
    this.ensureDir(dirPath);
    const plain: string = JSON.stringify(payload);
    const cipher: string = await this.vault.encryptString(plain);
    const path: string = this.vaultPath(profileId);
    try {
      this.writeFileAtomic(path, cipher);
    } catch (err) {
      this.logger.error(TAG, 'saveVault failed for ' + profileId + ': ' + JSON.stringify(err));
      throw err as Error;
    }
    const entry: ProfileIndexEntry | null = this.findEntry(profileId);
    if (entry !== null) {
      entry.cookieCount = payload.cookies.length;
      entry.lastUrl = payload.lastUrl;
      entry.lastUsedAt = Date.now();
      await this.flushIndex();
    }
  }

  async loadVault(profileId: string): Promise<ProfileVaultPayload | null> {
    this.assertInitialized();
    const path: string = this.vaultPath(profileId);
    try {
      if (!fileIo.accessSync(path)) {
        return null;
      }
      const cipher: string = fileIo.readTextSync(path);
      if (cipher.length === 0) {
        return null;
      }
      const plain: string = await this.vault.decryptString(cipher);
      const payload: ProfileVaultPayload = JSON.parse(plain) as ProfileVaultPayload;
      return payload;
    } catch (err) {
      this.logger.error(TAG, 'loadVault failed for ' + profileId + ': ' + JSON.stringify(err));
      return null;
    }
  }

  async clearVault(profileId: string): Promise<void> {
    this.assertInitialized();
    const path: string = this.vaultPath(profileId);
    try {
      if (fileIo.accessSync(path)) {
        fileIo.unlinkSync(path);
      }
    } catch (err) {
      this.logger.warn(TAG, 'clearVault failed: ' + JSON.stringify(err));
    }
    const entry: ProfileIndexEntry | null = this.findEntry(profileId);
    if (entry !== null) {
      entry.cookieCount = 0;
      entry.lastUrl = '';
      await this.flushIndex();
    }
  }

  /**
   * Builds an in-memory incognito profile: unique US mobile fingerprint,
   * never persisted to disk, ephemeral by definition.
   */
  createEphemeralIncognitoProfile(): MuseAccountProfile {
    const existingFps: Array<MobileUsFingerprint> = [];
    for (let i = 0; i < this.index.profiles.length; i++) {
      existingFps.push(this.index.profiles[i].fingerprint);
    }
    const fp: MobileUsFingerprint = generateUniqueMobileFingerprint(existingFps);
    const now: number = Date.now();
    const profile: MuseAccountProfile = {
      id: 'incognito-' + now.toString(36),
      name: 'Incognito · US',
      badgeText: 'IG',
      accentColor: '#475569',
      createdAt: now,
      lastUsedAt: now,
      cookieCount: 0,
      lastUrl: '',
      fingerprint: fp,
      isIncognito: true
    };
    return profile;
  }
}
