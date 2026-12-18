/**
 * WebDownloadService.ets — clean, non-singleton download pipeline for the
 * embedded muse.ai web experience (HarmonyOS 7 / API 26).
 *
 * Bowen defects fixed here:
 *   B2  path separator: `buildSafeDownloadPath` always joins with '/' and
 *       recursively mkdirs `${cacheDir}/web_download` (mkdirSync(dir, true)).
 *   B3  dialog state reset: DownloadConfirmDialog reads a DownloadTaskUiState
 *       that beginDownloadSession() resets (isDownloading/percent/completed/
 *       errorText) on EVERY new download, and aboutToDisappear resets again.
 *   B4  emitter leak: the dialog stores the exact listener references returned
 *       by emitter.on and passes the SAME references to emitter.off in
 *       aboutToDisappear (no fresh arrow functions).
 *   B9  OOM: streamCopyFile copies in 64 KB chunks via the ASYNC
 *       fileIo.open/read/write APIs — the whole file is never held in RAM
 *       and the UI/JS thread never blocks on disk I/O while saving
 *       50–100 MB media downloads.
 *
 * WebDownloadCoordinator is bound per WebviewController via attachToController
 * and fully detach()able: no static globals, no leaked listeners.
 *
 * Strict ArkTS: no `any`, no index signatures, no deprecated getContext()
 * (context flows in explicitly) and no deprecated bare promptAction.
 */
import { webview } from '@kit.ArkWeb';
import { common } from '@kit.AbilityKit';
import { emitter } from '@kit.BasicServicesKit';
import { fileIo, picker } from '@kit.CoreFileKit';
import { DownloadTaskUiState } from '../contracts/WebContracts';
import { CoreServices } from '../core/CoreServices';
import { describeCatchError } from './WebErrorText';
import { WebEgressGate } from '../proxy/core/WebEgressGate';
import { extractWebUrlHost, evaluateWebViewLoadIntercept, SchemeActionKind } from './WebSchemeRouter';

const TAG: string = 'WebDownloadService';

/** Streaming copy chunk size (64 KB) — B9: never buffer whole files. */
const COPY_CHUNK_SIZE: number = 64 * 1024;

/** The coordinator and dialog both consume a plain, sanitized string. */
export const DOWNLOAD_NAME_EVENT: string = 'webDownloadName';

/** cacheDir subdirectory for in-flight downloads. */
const DOWNLOAD_SUBDIR: string = 'web_download';

/** Unique cache names prevent a new transfer overwriting a pending save. */
let nextDownloadSequence: number = 1;

/**
 * Pure filename sanitizer + path builder (B2).
 * - strips /\:*?"<>| plus control chars (prevents separator injection),
 * - collapses/neutralizes `..` segments (prevents path traversal),
 * - caps the base name at 120 chars (extension preserved where possible),
 * - falls back to `download_<millis>.<fallbackExt|bin>` on empty results,
 * - joins as `${cacheDir}/web_download/${safeName}` with a real separator.
 */
export function buildSafeDownloadPath(cacheDir: string, suggestedName: string, fallbackExt?: string): string {
  const safeName: string = sanitizeDownloadFileName(suggestedName, fallbackExt);
  return cacheDir + '/' + DOWNLOAD_SUBDIR + '/' + safeName;
}

/** Sanitize only (shared by the save-file picker naming step). */
export function sanitizeDownloadFileName(suggestedName: string, fallbackExt?: string): string {
  let name: string = suggestedName;
  // Neutralize traversal: every '..' segment becomes '_'.
  while (name.indexOf('..') >= 0) {
    name = name.replace('..', '_');
  }
  // Strip separators and characters illegal on Windows/POSIX targets.
  name = name.replace(/[/\\:*?"<>|\x00-\x1F]/g, '_').trim();
  // Collapse whitespace runs and underscores left by stripping.
  while (name.indexOf('__') >= 0) {
    name = name.replace('__', '_');
  }
  name = name.trim();
  // Treat dot-only names as empty (they are traversal-shaped).
  let isDotOnly: boolean = name.length > 0;
  for (let i = 0; i < name.length; i++) {
    if (name.charAt(i) !== '.') {
      isDotOnly = false;
      break;
    }
  }
  if (name.length === 0 || isDotOnly) {
    name = '';
  }
  if (name.length === 0) {
    const extPart: string = (fallbackExt === undefined || fallbackExt === null) ? '' : fallbackExt.trim();
    return 'download_' + Date.now() + (extPart.length === 0 ? '.bin' : '.' + extPart);
  }
  if (name.length <= 120) {
    return name;
  }
  // Cap at 120 chars, preserving the extension when one exists.
  const dotIndex: number = name.lastIndexOf('.');
  if (dotIndex > 0 && dotIndex < name.length - 1) {
    const ext: string = name.substring(dotIndex + 1);
    const extLen: number = ext.length + 1;
    if (extLen < 120) {
      return name.substring(0, 120 - extLen) + '.' + ext;
    }
  }
  return name.substring(0, 120);
}

/**
 * Streaming chunked copy (B9). Reads `srcPath` in 64 KB buffers and writes to
 * the SAF `dstUri` returned by DocumentViewPicker.save().
 *
 * Every descriptor operation uses the Promise-based `fileIo` API (verified
 * API 26 `@ohos.file.fs`: open/read/write/close all return Promises), so the
 * copy of a 50–100 MB media/artifact download never blocks the UI/JS thread.
 * Both descriptors are always closed in `finally`, even on error paths.
 */
export async function streamCopyFile(srcPath: string, dstUri: string): Promise<void> {
  let srcFd: number = -1;
  let dstFd: number = -1;
  let srcFile: fileIo.File | null = null;
  let dstFile: fileIo.File | null = null;
  try {
    srcFile = await fileIo.open(srcPath, fileIo.OpenMode.READ_ONLY);
    srcFd = srcFile.fd;
    dstFile = await fileIo.open(dstUri,
      fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    dstFd = dstFile.fd;
    // One 64 KB buffer reused for the whole copy: the final partial chunk is
    // written with an explicit `length` instead of slicing a fresh ArrayBuffer
    // per read, so large downloads create zero per-chunk garbage.
    const buffer: ArrayBuffer = new ArrayBuffer(COPY_CHUNK_SIZE);
    while (true) {
      const readLen: number = await fileIo.read(srcFd, buffer);
      if (readLen === 0) {
        break;
      }
      if (readLen < 0 || (await fileIo.write(dstFd, buffer, { length: readLen })) !== readLen) {
        throw new Error('Incomplete download copy');
      }
    }
  } catch (err) {
    // Rethrow unchanged: the caller reports 保存失败, and the finally below
    // still closes both descriptors on every error path.
    throw err as Error;
  } finally {
    if (srcFile !== null) {
      try {
        await fileIo.close(srcFile);
      } catch (err) {
        CoreServices.logger.warn(TAG, 'close src failed: ' + describeCatchError(err));
      }
    }
    if (dstFile !== null) {
      try {
        await fileIo.close(dstFile);
      } catch (err) {
        throw new Error('Failed to close download destination');
      }
    }
  }
}

/** Ensure `${cacheDir}/web_download` exists (recursive; EEXIST tolerated). */
export function ensureDownloadDir(cacheDir: string): void {
  const dir: string = cacheDir + '/' + DOWNLOAD_SUBDIR;
  try {
    if (!fileIo.accessSync(dir)) {
      fileIo.mkdirSync(dir, true);
    }
  } catch (err) {
    const be: BusinessError = err as BusinessError;
    // 13900015 = EEXIST: concurrent creation, fine.
    if (be.code !== 13900015) {
      CoreServices.logger.error(TAG, 'mkdirSync failed: code=' + be.code);
    }
  }
}

/** Quiet unlink used for temp cleanup; failures never break the flow. */
function deleteQuietly(path: string): void {
  if (path.length === 0) {
    return;
  }
  try {
    fileIo.unlink(path).catch((err: BusinessError) => {
      CoreServices.logger.warn(TAG, 'unlink failed: code=' + err.code);
    });
  } catch (err) {
    CoreServices.logger.warn(TAG, 'unlink threw: ' + describeCatchError(err));
  }
}

/** Strip any path portion + URL-encoding from a full path or URL. */
function extractFileName(rawPath: string): string {
  let raw: string = rawPath;
  const slashIdx: number = raw.lastIndexOf('/');
  const backIdx: number = raw.lastIndexOf('\\');
  const cut: number = slashIdx > backIdx ? slashIdx : backIdx;
  if (cut >= 0) {
    raw = raw.substring(cut + 1);
  }
  const qIdx: number = raw.indexOf('?');
  if (qIdx >= 0) {
    raw = raw.substring(0, qIdx);
  }
  try {
    raw = decodeURIComponent(raw);
  } catch (err) {
    // keep the raw tail if it is not valid percent-encoding
  }
  return raw;
}

/**
 * Download confirm / progress dialog (B3, B4).
 *
 * State model: the coordinator owns one `DownloadTaskUiState` object; this
 * dialog mirrors it via @Prop/@Link-free plain @State and resets cleanly every
 * time a new session opens (openWithUiState) and again in aboutToDisappear —
 * a reused dialog instance can never show stale progress from a prior
 * download. The two emitter listeners are stored by reference and removed with
 * the same references (B4).
 */
@CustomDialog
export struct DownloadConfirmDialog {
  @State isDownloading: boolean = false;
  @State percent: number = 0;
  @State completed: boolean = false;
  @State errorText: string = '';
  @State fileName: string = '';
  dialogController: CustomDialogController;
  readState: () => DownloadTaskUiState | null = (): DownloadTaskUiState | null => null;
  onResolve: (save: boolean) => void = (save: boolean): void => {};

  // B4: keep the exact listener references passed to emitter.on.
  private progressListener: Callback<emitter.GenericEventData<number>> | null = null;
  private stateListener: Callback<emitter.GenericEventData<number>> | null = null;

  aboutToAppear(): void {
    // Idempotent registration: never stack duplicate listeners if the same
    // dialog instance re-appears without a matching disappear.
    this.detachListeners();
    // Reset on open (B3): a fresh dialog never inherits a previous download.
    this.resetLocalState();
    // A small file can finish before ArkUI mounts the dialog.
    const snapshot = this.readState();
    if (snapshot !== null) {
      this.fileName = snapshot.fileName;
      this.percent = snapshot.percent;
      this.completed = snapshot.completed;
      this.isDownloading = snapshot.isDownloading;
      this.errorText = snapshot.errorText;
    }
    const progressListener: Callback<emitter.GenericEventData<number>> =
      (eventData: emitter.GenericEventData<number>): void => {
        const value: number = eventData?.data ?? 0;
        if (value < 0 || value > 100) {
          return; // dirty data guard
        }
        this.percent = value;
      };
    emitter.on<number>(DOWNLOAD_PROGRESS_EVENT_ID, progressListener);
    this.progressListener = progressListener;

    const stateListener: Callback<emitter.GenericEventData<number>> =
      (eventData: emitter.GenericEventData<number>): void => {
        const value: number = eventData?.data ?? 0;
        if (value === DOWNLOAD_STATE_DOWNLOADING) {
          this.isDownloading = true;
          this.completed = false;
          this.errorText = '';
          this.percent = 0;
          this.fileName = this.readState()?.fileName ?? this.fileName;
        } else if (value === DOWNLOAD_STATE_SUCCESS) {
          this.isDownloading = false;
          this.completed = true;
          this.errorText = '';
        } else if (value === DOWNLOAD_STATE_FAILED) {
          this.isDownloading = false;
          this.completed = false;
          this.errorText = '下载失败，请重试';
        } else {
          // idle/reset
          this.isDownloading = false;
          this.completed = false;
          this.errorText = '';
        }
      };
    emitter.on<number>(DOWNLOAD_STATE_EVENT_ID, stateListener);
    this.stateListener = stateListener;
  }

  aboutToDisappear(): void {
    // B4: unregister with the SAME references (not fresh arrow functions).
    this.detachListeners();
    this.resetLocalState();
  }

  private detachListeners(): void {
    if (this.progressListener !== null) {
      emitter.off<number>(DOWNLOAD_PROGRESS_EVENT_ID, this.progressListener);
      this.progressListener = null;
    }
    if (this.stateListener !== null) {
      emitter.off<number>(DOWNLOAD_STATE_EVENT_ID, this.stateListener);
      this.stateListener = null;
    }
  }

  private resetLocalState(): void {
    this.isDownloading = false;
    this.percent = 0;
    this.completed = false;
    this.errorText = '';
    // `fileName` is an incoming @State assigned by the host before
    // aboutToAppear; resetting it here wiped the name the dialog was given
    // (P2-APP-7). It is refreshed on every new dialog instance instead.
  }

  private handleCancel(): void {
    // Only the host owns and closes the CustomDialogController.
    this.onResolve(false);
  }

  build() {
    Column() {
      Column() {
        if (this.completed) {
          Text('下载完成')
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
          Text(this.fileName)
            .fontSize(12)
            .opacity(0.7)
            .margin({ top: 4 })
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Row({ space: 12 }) {
            Button('取消下载')
              .width(132).height(40)
              .onClick(() => { this.handleCancel(); })
            Button('保存')
              .width(132).height(40)
              .onClick(() => { this.onResolve(true); })
          }.margin({ top: 16 })
        } else if (this.isDownloading) {
          Text('下载中 ' + this.percent + '%')
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
          Progress({ value: this.percent, type: ProgressType.Linear })
            .width('86%')
            .margin({ top: 12 })
          Button('取消下载')
            .width(148)
            .height(40)
            .margin({ top: 16 })
            .backgroundColor('#1A182431')
            .onClick(() => {
              this.handleCancel();
            })
        } else {
          Text(this.errorText || '正在准备下载')
            .fontSize(16)
          Button('关闭')
            .margin({ top: 16 })
            .onClick(() => { this.handleCancel(); })
        }
      }
      .padding(20)
      .borderRadius(24)
      .backgroundColor('#FFFFFF')
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
  }

}

/** Emitter ids (string form is the fully-typed generic API on API 26). */
const DOWNLOAD_PROGRESS_EVENT_ID: string = 'webDownloadProgress';
const DOWNLOAD_STATE_EVENT_ID: string = 'webDownloadState';
const DOWNLOAD_STATE_DOWNLOADING: number = 1;
const DOWNLOAD_STATE_SUCCESS: number = 2;
const DOWNLOAD_STATE_FAILED: number = 3;

/**
 * Non-singleton download coordinator bound to exactly one WebviewController.
 * Instantiate per web host session, call attachToController(controller), and
 * detach() when the session dies: zero static globals, zero emitter leaks.
 */
export class WebDownloadCoordinator {
  private readonly controller: webview.WebviewController | null = null;
  private readonly delegate: webview.WebDownloadDelegate = new webview.WebDownloadDelegate();
  private readonly cacheDir: string;
  private readonly proxyRequired: boolean;
  private readonly proxyGateReady: boolean;

  private currentItem: webview.WebDownloadItem | null = null;
  private currentGuid: string = '';
  private currentTempPath: string = '';
  private currentSuggestedName: string = '';
  private completed: boolean = false;
  private readonly activeSavePaths: Set<string> = new Set<string>();
  /** Defensive cap for overlapping save-picker operations in long sessions. */
  private static readonly MAX_ACTIVE_SAVES: number = 8;
  private percent: number = 0;
  private callbacksBound: boolean = false;
  private attached: boolean = false;

  constructor(controller: webview.WebviewController, cacheDir: string,
    proxyRequired: boolean = true, proxyGateReady: boolean = true) {
    this.controller = controller;
    this.cacheDir = cacheDir;
    this.proxyRequired = proxyRequired;
    this.proxyGateReady = proxyGateReady;
  }

  /** Bind the download delegate to this controller (idempotent). */
  attachToController(): void {
    if (this.controller === null || this.attached) {
      return;
    }
    try {
      this.controller.setDownloadDelegate(this.delegate);
      this.attached = true;
      if (!this.callbacksBound) {
        this.bindDelegateCallbacks();
        this.callbacksBound = true;
      }
    } catch (err) {
      CoreServices.logger.error(TAG, 'attachToController failed: ' + describeCatchError(err));
    }
  }

  /** Unbind: cancel any in-flight download, drop listeners and references. */
  detach(): void {
    this.attached = false;
    this.cancelQuietly();
    this.currentItem = null;
    this.currentGuid = '';
    this.currentTempPath = '';
    this.percent = 0;
  }

  /** True while a download is awaiting user confirmation or transferring. */
  hasActiveDownload(): boolean {
    return this.currentItem !== null;
  }

  private readGuid(item: webview.WebDownloadItem): string {
    try {
      return item.getGuid() ?? '';
    } catch (err) {
      return '';
    }
  }

  private matchesCurrent(item: webview.WebDownloadItem): boolean {
    return this.attached && this.currentItem !== null && (item === this.currentItem ||
      (this.currentGuid.length > 0 && this.currentGuid === this.readGuid(item)));
  }

  private bindDelegateCallbacks(): void {
    this.delegate.onBeforeDownload((item: webview.WebDownloadItem) => {
      if (!WebEgressGate.isOpen() || (this.proxyRequired && !this.proxyGateReady) ||
        WebEgressGate.isWaitingForRoute()) {
        try { item.cancel(); } catch (err) { /* detached item */ }
        return;
      }
      if (!this.attached) {
        try {
          item.cancel();
        } catch (err) {
          CoreServices.logger.warn(TAG, 'cancel detached download failed');
        }
        return;
      }
      try {
        const sourceUrl: string = item.getUrl();
        const decision = evaluateWebViewLoadIntercept(sourceUrl);
        if (sourceUrl.length === 0 || sourceUrl !== sourceUrl.trim() || extractWebUrlHost(sourceUrl).length === 0 ||
          decision.action !== SchemeActionKind.ALLOW_IN_WEB) {
          item.cancel();
          return;
        }
        // P2-19: a new download supersedes any previous session. Cancel the
        // stale item and drop its temp file BEFORE it can replace this
        // coordinator's state, so the old transfer never keeps running (or
        // reports into the new session's progress/state UI).
        const stale: webview.WebDownloadItem | null = this.currentItem;
        if (stale !== null && stale !== item) {
          try {
            stale.cancel();
          } catch (err) {
            CoreServices.logger.warn(TAG, 'cancel stale download failed: ' + describeCatchError(err));
          }
          this.deleteTempQuietly();
        }
        this.currentItem = item;
        this.completed = false;
        this.currentGuid = this.readGuid(item);
        this.percent = 0;
        const suggested: string = this.safeSuggestedName(item);
        const cacheDir: string = this.resolveCacheDir();
        ensureDownloadDir(cacheDir);
        const safeName: string = sanitizeDownloadFileName(suggested);
        this.currentSuggestedName = safeName;
        this.currentTempPath = buildSafeDownloadPath(cacheDir, Date.now().toString()
          + '_' + (nextDownloadSequence++).toString() + '_' + safeName);
        // P2-20: publish the SANITIZED suggested name before the transfer
        // starts so the dialog can render the real file name immediately.
        this.postDownloadName(safeName);
        // Start immediately into the cache dir; the save picker runs on finish.
        this.postState(DOWNLOAD_STATE_DOWNLOADING);
        item.start(this.currentTempPath);
      } catch (err) {
        CoreServices.logger.error(TAG, 'onBeforeDownload failed: ' + describeCatchError(err));
        this.deleteTempQuietly();
        this.clearSession();
        this.postState(DOWNLOAD_STATE_FAILED);
      }
    });
    this.delegate.onDownloadUpdated((item: webview.WebDownloadItem) => {
      // P2-19: stale-item events from a superseded/cancelled transfer must
      // never advance the CURRENT session's progress bar.
      if (this.completed || !this.matchesCurrent(item)) {
        return;
      }
      try {
        const pct: number = item.getPercentComplete();
        if (pct !== this.percent) {
          this.percent = pct;
          this.postProgress(pct);
        }
      } catch (err) {
        CoreServices.logger.warn(TAG, 'onDownloadUpdated failed: ' + describeCatchError(err));
      }
    });
    this.delegate.onDownloadFailed((item: webview.WebDownloadItem) => {
      // P2-19: a stale failure (e.g. the item replaced above was cancelled)
      // must not tear down the live session or flash 下载失败 for it.
      if (this.completed || !this.matchesCurrent(item)) {
        return;
      }
      try {
        this.deleteTempQuietly();
        this.postState(DOWNLOAD_STATE_FAILED);
      } finally {
        this.clearSession();
      }
    });
    this.delegate.onDownloadFinish((item: webview.WebDownloadItem) => {
      // P2-19: a stale finish (previous session) must not mark the current
      // transfer as completed.
      if (this.completed || !this.matchesCurrent(item)) {
        return;
      }
      this.completed = true;
      this.postState(DOWNLOAD_STATE_SUCCESS);
    });
  }

  private clearSession(): void {
    this.completed = false;
    this.currentItem = null;
    this.currentGuid = '';
    this.currentTempPath = '';
    this.currentSuggestedName = '';
    this.percent = 0;
  }

  private safeSuggestedName(item: webview.WebDownloadItem): string {
    try {
      const name: string = item.getSuggestedFileName();
      return name === null || name === undefined ? '' : name;
    } catch (err) {
      return '';
    }
  }

  private resolveCacheDir(): string {
    // Cache dir captured at construction (createWebDownloadCoordinator); the
    // coordinator never calls deprecated getContext() internally.
    return this.cacheDir;
  }

  // The host clears its dialog snapshot before opening the picker.
  private offerSaveAgain(): void {
    this.postDownloadName(this.currentSuggestedName);
    this.postState(DOWNLOAD_STATE_SUCCESS);
  }

  /** Keep the completed session available until saved or explicitly discarded. */
  async saveCompletedFile(context: common.UIAbilityContext): Promise<void> {
    const tempPath: string = this.currentTempPath;
    const savedItem: webview.WebDownloadItem | null = this.currentItem;
    if (!this.attached || tempPath.length === 0 || this.activeSavePaths.has(tempPath)) {
      return;
    }
    if (this.activeSavePaths.size >= WebDownloadCoordinator.MAX_ACTIVE_SAVES) {
      this.offerSaveAgain();
      return;
    }
    let saved: boolean = false;
    this.activeSavePaths.add(tempPath);
    try {
      const rawName: string = this.currentSuggestedName.length > 0
        ? this.currentSuggestedName : extractFileName(tempPath);
      const saveOptions = new picker.DocumentSaveOptions();
      saveOptions.newFileNames = [rawName];
      const picker2 = new picker.DocumentViewPicker(context);
      const uris: Array<string> = await picker2.save(saveOptions);
      if (!this.attached || this.currentItem !== savedItem || this.currentTempPath !== tempPath ||
        uris.length === 0 || uris[0].length === 0) {
        return;
      }
      await streamCopyFile(tempPath, uris[0]);
      saved = true;
    } catch (err) {
      CoreServices.logger.error(TAG, 'saveCompletedFile failed: ' + describeCatchError(err));
    } finally {
      this.activeSavePaths.delete(tempPath);
      const current: boolean = this.attached && this.currentItem === savedItem && this.currentTempPath === tempPath;
      if (saved || !current) {
        // Active saves defer dismissal/replacement cleanup until all file handles close.
        deleteQuietly(tempPath);
        if (current) { this.clearSession(); }
      } else {
        this.offerSaveAgain();
      }
    }
  }

  /** Cancel the in-flight download (dialog 取消下载 button). */
  cancelQuietly(): void {
    const item: webview.WebDownloadItem | null = this.currentItem;
    if (item !== null) {
      try {
        item.cancel();
      } catch (err) {
        CoreServices.logger.warn(TAG, 'cancel failed: ' + describeCatchError(err));
      }
    }
    this.deleteTempQuietly();
    this.clearSession();
  }

  private deleteTempQuietly(): void {
    if (this.currentTempPath.length > 0 && !this.activeSavePaths.has(this.currentTempPath)) {
      deleteQuietly(this.currentTempPath);
    }
  }

  private postProgress(percent: number): void {
    if (!this.attached) {
      return;
    }
    try {
      emitter.emit<number>(DOWNLOAD_PROGRESS_EVENT_ID, { data: percent });
    } catch (err) {
      CoreServices.logger.warn(TAG, 'emit progress failed: ' + describeCatchError(err));
    }
  }

  /** P2-20: publish the sanitized suggested file name of a new download. */
  private postDownloadName(value: string): void {
    if (!this.attached) {
      return;
    }
    try {
      emitter.emit<string>(DOWNLOAD_NAME_EVENT, { data: value });
    } catch (err) {
      CoreServices.logger.warn(TAG, 'emit name failed: ' + describeCatchError(err));
    }
  }

  private postState(state: number): void {
    if (!this.attached) {
      return;
    }
    try {
      emitter.emit<number>(DOWNLOAD_STATE_EVENT_ID, { data: state });
    } catch (err) {
      CoreServices.logger.warn(TAG, 'emit state failed: ' + describeCatchError(err));
    }
  }
}

/**
 * Factory the host page uses: captures cacheDir once per session so the
 * coordinator never needs deprecated getContext() internally.
 */
export function createWebDownloadCoordinator(controller: webview.WebviewController,
  context: common.UIAbilityContext): WebDownloadCoordinator {
  return new WebDownloadCoordinator(controller, context.cacheDir);
}
