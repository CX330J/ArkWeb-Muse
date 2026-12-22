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
 * ArkWeb download and pending-item semantics:
 * https://developer.huawei.com/consumer/cn/doc/harmonyos-guides/web-download
 * https://developer.huawei.com/consumer/cn/doc/harmonyos-references/arkts-apis-webview-webdownloaddelegate
 */
import { webview } from '@kit.ArkWeb';
import { common, Want } from '@kit.AbilityKit';
import { emitter } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS';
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

/** Local content crosses the bridge one acknowledged 64 KiB chunk at a time. */
const MAX_LOCAL_DOWNLOAD_BYTES: number = 512 * 1024 * 1024;
const DOWNLOAD_BRIDGE_NAME: string = 'museDownloadBridge';
const DOWNLOAD_BRIDGE_PERMISSION: string = '{"javascriptProxyPermission":{"urlPermissionList":[' +
  '{"scheme":"https","host":"muse.ai","port":"","path":""},' +
  '{"scheme":"https","host":"www.muse.ai","port":"","path":""},' +
  '{"scheme":"https","host":"app.muse.ai","port":"","path":""}]}}';

export const WEB_DOWNLOAD_BRIDGE_JS: string =
  '(function(){if(window.__museDownloadInstalled||window!==window.top)return;' +
  'if(!/^https:\\/\\/(?:muse\\.ai|www\\.muse\\.ai|app\\.muse\\.ai)(?:[/:]|$)/i.test(location.href))return;' +
  'window.__museDownloadInstalled=true;' +
  'function local(u){return /^(blob:|data:)/i.test(u);}' +
  'var waiters=Object.create(null);' +
  'function settle(id,state){var list=waiters[id];if(!list||!(state==="ready"||state==="done"||state==="failed"))return;' +
  'delete waiters[id];for(var i=0;i<list.length;i++){if(state==="failed")list[i].reject(new Error("download stopped"));else list[i].resolve(state);}}' +
  'try{Object.defineProperty(window,"__museDownloadState",{value:settle,configurable:false,writable:false});}' +
  'catch(e){window.__museDownloadState=settle;}' +
  'function wait(b,id){return new Promise(function(resolve,reject){var list=waiters[id]||(waiters[id]=[]);' +
  'list.push({resolve:resolve,reject:reject});try{settle(id,b.status(id));}catch(e){if(waiters[id]===list)delete waiters[id];reject(e);}});}' +
  'async function transfer(b,id,u){var content=fetch(u).then(function(r){if(!r.ok)throw new Error("local fetch failed");' +
  'return r.blob();}).catch(function(){return null;});try{await wait(b,id);' +
  'var blob=await content;if(!blob)throw new Error("local fetch failed");' +
  'if(!b.metadata(id,blob.size,blob.type))throw new Error("download too large");' +
  'for(var p=0;p<blob.size;p+=65536){var bytes=await new Promise(function(resolve,reject){' +
  'var f=new FileReader();f.onload=function(){resolve(String(f.result).split(",")[1]||"");};' +
  'f.onerror=reject;f.readAsDataURL(blob.slice(p,p+65536));});' +
  'if(!b.append(id,p,bytes))throw new Error("write rejected");await wait(b,id);}' +
  'if(!b.finish(id))throw new Error("finish rejected");await wait(b,id);' +
  '}catch(e){b.abort(id);}}' +
  'function download(u,n){var b=window.museDownloadBridge;if(!b)return false;' +
  'if(local(u)){var id=b.begin(u,n||"");if(!id)return false;transfer(b,id,u);return true;}' +
  'return b.download(u,n||"");}' +
  'function anchor(a){return a&&a.tagName==="A"&&a.hasAttribute("download")&&download(a.href,a.download);}' +
  'document.addEventListener("click",function(e){var a=e.target&&e.target.closest?e.target.closest("a"):null;' +
  'if(anchor(a)){e.preventDefault();e.stopImmediatePropagation();}},true);' +
  'var click=HTMLAnchorElement.prototype.click;HTMLAnchorElement.prototype.click=function(){' +
  'if(!anchor(this))return click.apply(this,arguments);};' +
  '})();';

class LocalDownloadTask {
  readonly id: string;
  readonly pageUrl: string;
  readonly name: string;
  uri: string = '';
  mimeType: string = 'application/octet-stream';
  file: fileIo.File | null = null;
  state: string = 'pending';
  received: number = 0;
  total: number = -1;
  timer: number = -1;
  io: Promise<void> = Promise.resolve();

  constructor(id: string, pageUrl: string, name: string) {
    this.id = id;
    this.pageUrl = pageUrl;
    this.name = name;
  }
}

/** Synchronous bridge methods return acknowledgements, never file contents. */
class WebDownloadBridge {
  private readonly owner: WebDownloadCoordinator;
  constructor(owner: WebDownloadCoordinator) { this.owner = owner; }
  begin(url: string, name: string): string { return this.owner.beginLocalDownload(url, name); }
  status(id: string): string { return this.owner.localDownloadStatus(id); }
  metadata(id: string, size: number, mime: string): boolean { return this.owner.localDownloadMetadata(id, size, mime); }
  append(id: string, offset: number, data: string): boolean { return this.owner.appendLocalDownload(id, offset, data); }
  finish(id: string): boolean { return this.owner.finishLocalDownload(id); }
  abort(id: string): void { this.owner.abortLocalDownload(id); }
  download(url: string, name: string): boolean { return this.owner.requestDownload(url, name); }
}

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
  onOpen: () => void = (): void => {};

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
          Row({ space: 8 }) {
            Button('关闭')
              .width(88).height(40)
              .onClick(() => { this.handleCancel(); })
            Button('完成')
              .width(88).height(40)
              .onClick(() => { this.onResolve(true); })
            Button('打开文件')
              .width(104).height(40)
              .onClick(() => { this.onOpen(); })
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
  private readonly context: common.UIAbilityContext | null;
  private readonly proxyRequired: boolean;
  private readonly proxyGateReady: boolean;

  private currentItem: webview.WebDownloadItem | null = null;
  private currentGuid: string = '';
  private currentTempPath: string = '';
  private currentSuggestedName: string = '';
  private currentDestinationUri: string = '';
  private currentMimeType: string = 'application/octet-stream';
  private savedUri: string = '';
  private savedMimeType: string = 'application/octet-stream';
  private readonly feedback: (message: string) => void;
  private localTask: LocalDownloadTask | null = null;
  private bridgeRegistered: boolean = false;
  private requestedUrl: string = '';
  private requestedName: string = '';
  private nativeUrl: string = '';
  private fallbackTimer: number = -1;
  private completed: boolean = false;
  private readonly activeSavePaths: Set<string> = new Set<string>();
  /** Defensive cap for overlapping save-picker operations in long sessions. */
  private static readonly MAX_ACTIVE_SAVES: number = 8;
  private percent: number = 0;
  private callbacksBound: boolean = false;
  private attached: boolean = false;

  constructor(controller: webview.WebviewController, cacheDir: string,
    proxyRequired: boolean = true, proxyGateReady: boolean = true,
    context: common.UIAbilityContext | null = null,
    feedback: (message: string) => void = (message: string): void => {}) {
    this.controller = controller;
    this.context = context;
    this.cacheDir = cacheDir;
    this.proxyRequired = proxyRequired;
    this.proxyGateReady = proxyGateReady;
    this.feedback = feedback;
  }

  /** Bind the download delegate to this controller (idempotent). */
  attachToController(): void {
    if (this.controller === null || this.attached) {
      return;
    }
    try {
      if (!this.callbacksBound) {
        this.bindDelegateCallbacks();
        this.callbacksBound = true;
      }
      this.controller.setDownloadDelegate(this.delegate);
      this.attached = true;
      if (this.context !== null) {
        this.controller.registerJavaScriptProxy(new WebDownloadBridge(this), DOWNLOAD_BRIDGE_NAME,
          ['begin', 'status', 'metadata', 'append', 'finish', 'abort', 'download'], [], DOWNLOAD_BRIDGE_PERMISSION);
        this.bridgeRegistered = true;
      }
    } catch (err) {
      CoreServices.logger.error(TAG, 'attachToController failed: ' + describeCatchError(err));
    }
  }

  /** Unbind: cancel any in-flight download, drop listeners and references. */
  detach(): void {
    this.attached = false;
    if (this.fallbackTimer >= 0) { clearTimeout(this.fallbackTimer); this.fallbackTimer = -1; }
    if (this.bridgeRegistered && this.controller !== null) {
      try { this.controller.deleteJavaScriptRegister(DOWNLOAD_BRIDGE_NAME); }
      catch (err) { CoreServices.logger.warn(TAG, 'download bridge already detached'); }
      this.bridgeRegistered = false;
    }
    this.cancelQuietly();
    this.currentItem = null;
    this.currentGuid = '';
    this.currentTempPath = '';
    this.currentDestinationUri = '';
    this.percent = 0;
  }

  /** True while a download is awaiting user confirmation or transferring. */
  hasActiveDownload(): boolean {
    return this.currentItem !== null || this.localTask !== null;
  }

  /** Popup downloads use the same session-bound delegate and proxy engine. */
  attachPopupController(controller: webview.WebviewController): void {
    if (!this.attached) { return; }
    try { controller.setDownloadDelegate(this.delegate); }
    catch (err) { this.feedback('无法准备弹窗下载，请重试'); }
  }

  private routeReady(): boolean {
    return this.attached && WebEgressGate.isOpen() && !WebEgressGate.isWaitingForRoute() &&
      (!this.proxyRequired || this.proxyGateReady);
  }

  private trustedPage(): string {
    if (!this.routeReady() || this.controller === null) { return ''; }
    try {
      const url: string = this.controller.getUrl();
      const host: string = extractWebUrlHost(url);
      return url.startsWith('https://') && (host === 'muse.ai' || host === 'www.muse.ai' || host === 'app.muse.ai')
        ? url : '';
    } catch (err) { return ''; }
  }

  requestDownload(url: string, name: string): boolean {
    if (typeof url !== 'string' || typeof name !== 'string' || name.length > 1024 ||
      this.trustedPage().length === 0 || this.controller === null ||
      extractWebUrlHost(url).length === 0 || url !== url.trim() ||
      evaluateWebViewLoadIntercept(url).action !== SchemeActionKind.ALLOW_IN_WEB) {
      this.feedback('下载不可用，请检查代理连接');
      return false;
    }
    try {
      this.requestedUrl = url;
      this.requestedName = name;
      this.controller.startDownload(url);
      return true;
    } catch (err) {
      this.feedback('无法开始下载，请重试');
      return false;
    }
  }

  /** Older engines report onDownloadStart without creating a delegate item. */
  onDownloadStart(url: string): void {
    if (!this.routeReady() || this.currentItem !== null || this.localTask !== null ||
      this.nativeUrl === url || this.requestedUrl === url) { return; }
    if (this.fallbackTimer >= 0) { clearTimeout(this.fallbackTimer); }
    this.fallbackTimer = setTimeout((): void => {
      this.fallbackTimer = -1;
      if (this.routeReady() && this.currentItem === null && this.localTask === null &&
        this.nativeUrl !== url && this.requestedUrl !== url) {
        this.requestDownload(url, '');
      }
    }, 100);
  }

  beginLocalDownload(url: string, name: string): string {
    const page: string = this.trustedPage();
    if (page.length === 0 || this.context === null || typeof url !== 'string' || typeof name !== 'string' ||
      name.length > 1024 || (!url.startsWith('blob:') && !url.startsWith('data:'))) { return ''; }
    if (url.startsWith('blob:') && extractWebUrlHost(url.substring(5)) !== extractWebUrlHost(page)) { return ''; }
    this.cancelQuietly();
    this.savedUri = '';
    const mime: string = url.startsWith('data:') ? url.substring(5, url.indexOf(',')).split(';')[0] : '';
    const safeName: string = sanitizeDownloadFileName(name, this.fileSuffixFor(mime, ''));
    const task = new LocalDownloadTask((nextDownloadSequence++).toString(), page, safeName);
    this.localTask = task;
    task.timer = setTimeout((): void => { this.failLocalDownload(task); }, 10 * 60 * 1000);
    this.prepareLocalDownload(task);
    return task.id;
  }

  private localTaskCurrent(task: LocalDownloadTask): boolean {
    return this.localTask === task && this.trustedPage() === task.pageUrl;
  }

  private notifyLocalDownloadState(task: LocalDownloadTask): void {
    if (!this.attached || this.controller === null || this.localTask !== task || this.trustedPage().length === 0) { return; }
    const script: string = 'if(typeof window.__museDownloadState==="function"){window.__museDownloadState(' +
      JSON.stringify(task.id) + ',' + JSON.stringify(task.state) + ');}';
    try { this.controller.runJavaScript(script).catch((): void => {}); }
    catch (err) { CoreServices.logger.warn(TAG, 'local download state delivery deferred'); }
  }

  private async prepareLocalDownload(task: LocalDownloadTask): Promise<void> {
    if (this.context === null) { return; }
    try {
      const options = new picker.DocumentSaveOptions();
      options.newFileNames = [task.name];
      const suffix: string = this.fileSuffixFor(task.mimeType, task.name);
      if (suffix.length > 0) { options.fileSuffixChoices = ['.' + suffix]; }
      const uris: Array<string> = await new picker.DocumentViewPicker(this.context).save(options);
      if (!this.localTaskCurrent(task)) { this.failLocalDownload(task); return; }
      if (uris.length === 0 || uris[0].length === 0) {
        this.cancelQuietly();
        this.postState(0);
        return;
      }
      task.uri = uris[0];
      task.file = await fileIo.open(task.uri, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      if (!this.localTaskCurrent(task)) {
        this.failLocalDownload(task);
        this.closeLocalDownload(task, false);
        return;
      }
      task.state = 'ready';
      this.notifyLocalDownloadState(task);
      this.postDownloadName(task.name);
      this.postState(DOWNLOAD_STATE_DOWNLOADING);
      this.feedback('开始下载');
    } catch (err) { this.failLocalDownload(task); }
  }

  localDownloadStatus(id: string): string {
    const task: LocalDownloadTask | null = this.localTask;
    if (task === null || task.id !== id) { return 'failed'; }
    if (!this.localTaskCurrent(task)) { this.failLocalDownload(task); return 'failed'; }
    return task.state;
  }

  localDownloadMetadata(id: string, size: number, mime: string): boolean {
    const task: LocalDownloadTask | null = this.localTask;
    if (task === null || task.id !== id || task.state !== 'ready' || task.total !== -1 ||
      !this.localTaskCurrent(task) || !Number.isInteger(size) || size < 0 || size > MAX_LOCAL_DOWNLOAD_BYTES) {
      if (task !== null && task.id === id) { this.failLocalDownload(task); }
      return false;
    }
    task.total = size;
    task.mimeType = typeof mime === 'string' && mime.length <= 200 && /^[\w.+-]+\/[\w.+-]+$/.test(mime)
      ? mime : 'application/octet-stream';
    return true;
  }

  appendLocalDownload(id: string, offset: number, data: string): boolean {
    const task: LocalDownloadTask | null = this.localTask;
    if (task === null || task.id !== id || task.state !== 'ready' || !this.localTaskCurrent(task) ||
      task.file === null || task.total < 0 || offset !== task.received || typeof data !== 'string' ||
      data.length === 0 || data.length > 87384 || !/^[A-Za-z0-9+/]+={0,2}$/.test(data)) { return false; }
    try {
      const bytes: Uint8Array = new util.Base64Helper().decodeSync(data);
      if (bytes.byteLength > COPY_CHUNK_SIZE || task.received + bytes.byteLength > task.total) { return false; }
      task.state = 'writing';
      task.io = this.writeLocalChunk(task, bytes);
      return true;
    } catch (err) { this.failLocalDownload(task); return false; }
  }

  private async writeLocalChunk(task: LocalDownloadTask, bytes: Uint8Array): Promise<void> {
    try {
      if (task.file === null) { throw new Error('Download file closed'); }
      const written: number = await fileIo.write(task.file.fd, bytes.buffer, { length: bytes.byteLength });
      if (written !== bytes.byteLength || !this.localTaskCurrent(task)) { throw new Error('Download write failed'); }
      const previous: number = task.received;
      task.received += written;
      const percent: number = task.total > 0 ? Math.floor(task.received * 100 / task.total) : 0;
      this.postProgress(percent);
      if (task.total > 0 && Math.floor(percent / 25) > Math.floor(previous * 100 / task.total / 25) && percent < 100) {
        this.feedback('下载中 ' + percent.toString() + '%');
      }
      task.state = 'ready';
      this.notifyLocalDownloadState(task);
    } catch (err) { this.failLocalDownload(task); }
  }

  finishLocalDownload(id: string): boolean {
    const task: LocalDownloadTask | null = this.localTask;
    if (task === null || task.id !== id || task.state !== 'ready' || !this.localTaskCurrent(task) ||
      task.total < 0 || task.received !== task.total) { return false; }
    task.state = 'closing';
    this.closeLocalDownload(task, true);
    return true;
  }

  abortLocalDownload(id: string): void {
    const task: LocalDownloadTask | null = this.localTask;
    if (task !== null && task.id === id && task.state !== 'done') { this.failLocalDownload(task); }
  }

  private failLocalDownload(task: LocalDownloadTask): void {
    if (task.state === 'failed' || task.state === 'done') { return; }
    task.state = 'failed';
    if (task.timer >= 0) { clearTimeout(task.timer); task.timer = -1; }
    if (this.localTask === task) {
      this.notifyLocalDownloadState(task);
      this.localTask = null;
      this.postState(DOWNLOAD_STATE_FAILED);
    }
    this.closeLocalDownload(task, false);
  }

  private async closeLocalDownload(task: LocalDownloadTask, success: boolean): Promise<void> {
    try {
      await task.io;
      const file: fileIo.File | null = task.file;
      task.file = null;
      if (file !== null) { await fileIo.close(file); }
      if (!success || task.state !== 'closing' || !this.localTaskCurrent(task)) { return; }
      if (task.timer >= 0) { clearTimeout(task.timer); task.timer = -1; }
      task.state = 'done';
      this.notifyLocalDownloadState(task);
      this.savedUri = task.uri;
      this.savedMimeType = task.mimeType;
      this.postProgress(100);
      this.postState(DOWNLOAD_STATE_SUCCESS);
    } catch (err) { this.failLocalDownload(task); }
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
      if (this.activeSavePaths.size >= WebDownloadCoordinator.MAX_ACTIVE_SAVES) {
        try { item.cancel(); } catch (err) { /* cancelled item */ }
        this.feedback('正在保存文件，请稍后再下载');
        return;
      }
      try {
        const sourceUrl: string = item.getUrl();
        const decision = evaluateWebViewLoadIntercept(sourceUrl);
        const localDownload: boolean = sourceUrl.startsWith('blob:') || sourceUrl.startsWith('data:');
        if (sourceUrl.length === 0 || sourceUrl !== sourceUrl.trim() ||
          (!localDownload && extractWebUrlHost(sourceUrl).length === 0) ||
          (!localDownload && decision.action !== SchemeActionKind.ALLOW_IN_WEB)) {
          item.cancel();
          return;
        }
        // P2-19: a new download supersedes any previous session. Cancel the
        // stale item and drop its temp file BEFORE it can replace this
        // coordinator's state, so the old transfer never keeps running (or
        // reports into the new session's progress/state UI).
        const stale: webview.WebDownloadItem | null = this.currentItem;
        if (stale !== null && stale !== item) {
          this.deleteTempQuietly();
          this.clearSession();
          try {
            stale.cancel();
          } catch (err) {
            CoreServices.logger.warn(TAG, 'cancel stale download failed: ' + describeCatchError(err));
          }
        }
        if (this.localTask !== null) {
          const local: LocalDownloadTask = this.localTask;
          this.localTask = null;
          this.failLocalDownload(local);
        }
        this.nativeUrl = sourceUrl;
        this.currentItem = item;
        this.currentDestinationUri = '';
        this.savedUri = '';
        this.completed = false;
        this.currentGuid = this.readGuid(item);
        this.percent = 0;
        const suggested: string = sourceUrl === this.requestedUrl && this.requestedName.length > 0
          ? this.requestedName : this.safeSuggestedName(item);
        this.currentMimeType = this.safeMimeType(item);
        const cacheDir: string = this.resolveCacheDir();
        ensureDownloadDir(cacheDir);
        const safeName: string = sanitizeDownloadFileName(suggested, this.fileSuffixFor(this.currentMimeType, ''));
        this.currentSuggestedName = safeName;
        this.currentTempPath = buildSafeDownloadPath(cacheDir, Date.now().toString()
          + '_' + (nextDownloadSequence++).toString() + '_' + safeName);
        // P2-20: publish the SANITIZED suggested name before the transfer
        // starts so the dialog can render the real file name immediately.
        this.postDownloadName(safeName);
        // Pick the destination before assigning the item's filesystem target.
        // ArkWeb may already be receiving data in its own pending-task cache.
        // ArkWeb's item.start() accepts a filesystem path; SAF content URIs are
        // therefore written via streamCopyFile after the download completes.
        this.openSavePicker(item, safeName);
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
          const previous: number = this.percent;
          this.percent = pct;
          this.postProgress(pct);
          if (this.context !== null && pct >= 0 && pct < 100 && Math.floor(pct / 25) > Math.floor(previous / 25)) {
            this.feedback('下载中 ' + pct.toString() + '%');
          }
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
      if (this.context !== null && this.currentDestinationUri.length > 0) {
        this.finishAndSave(item);
      } else {
        this.postState(DOWNLOAD_STATE_SUCCESS);
      }
    });
  }

  private async openSavePicker(item: webview.WebDownloadItem, safeName: string): Promise<void> {
    const tempPath: string = this.currentTempPath;
    try {
      // Context-free callers retain the explicit saveCompletedFile flow.
      // The application factory always supplies the active UI context.
      if (this.context === null) {
        this.postState(DOWNLOAD_STATE_DOWNLOADING);
        item.start(tempPath);
        return;
      }
      const options = new picker.DocumentSaveOptions();
      options.newFileNames = [safeName];
      const suffix: string = this.fileSuffixFor(this.currentMimeType, safeName);
      if (suffix.length > 0) {
        options.fileSuffixChoices = ['.' + suffix];
      }
      const uris: Array<string> = await new picker.DocumentViewPicker(this.context).save(options);
      if (!this.attached || this.currentItem !== item || this.currentTempPath !== tempPath) {
        return;
      }
      if (uris.length === 0 || uris[0].length === 0) {
        this.cancelQuietly();
        this.postState(0);
        return;
      }
      if (!WebEgressGate.isOpen() || WebEgressGate.isWaitingForRoute()) {
        throw new Error('Download route unavailable');
      }
      this.currentDestinationUri = uris[0];
      this.postState(DOWNLOAD_STATE_DOWNLOADING);
      this.feedback('开始下载');
      item.start(tempPath);
    } catch (err) {
      if (!this.attached || this.currentItem !== item || this.currentTempPath !== tempPath) { return; }
      CoreServices.logger.error(TAG, 'open save picker failed: ' + describeCatchError(err));
      this.cancelQuietly();
      this.postState(DOWNLOAD_STATE_FAILED);
    }
  }

  private async finishAndSave(item: webview.WebDownloadItem): Promise<void> {
    const tempPath: string = this.currentTempPath;
    const uri: string = this.currentDestinationUri;
    const mimeType: string = this.currentMimeType;
    this.activeSavePaths.add(tempPath);
    try {
      await streamCopyFile(tempPath, uri);
      if (!this.matchesCurrent(item) || this.currentTempPath !== tempPath) { return; }
      this.savedUri = uri;
      this.savedMimeType = mimeType;
      this.currentTempPath = '';
      this.postProgress(100);
      this.postState(DOWNLOAD_STATE_SUCCESS);
    } catch (err) {
      if (this.matchesCurrent(item) && this.currentTempPath === tempPath) {
        this.clearSession();
        this.postState(DOWNLOAD_STATE_FAILED);
      }
    } finally {
      this.activeSavePaths.delete(tempPath);
      deleteQuietly(tempPath);
    }
  }

  private fileSuffixFor(mimeType: string, fileName: string): string {
    const dot: number = fileName.lastIndexOf('.');
    if (dot > 0 && dot < fileName.length - 1) {
      return fileName.substring(dot + 1);
    }
    if (mimeType === 'application/pdf') { return 'pdf'; }
    if (mimeType === 'text/plain') { return 'txt'; }
    if (mimeType === 'application/zip') { return 'zip'; }
    if (mimeType === 'image/png') { return 'png'; }
    if (mimeType === 'image/jpeg') { return 'jpg'; }
    return '';
  }

  private clearSession(): void {
    this.completed = false;
    this.currentItem = null;
    this.currentGuid = '';
    this.currentTempPath = '';
    this.currentSuggestedName = '';
    this.currentDestinationUri = '';
    this.percent = 0;
  }

  private safeMimeType(item: webview.WebDownloadItem): string {
    try { return item.getMimeType() || 'application/octet-stream'; }
    catch (err) { return 'application/octet-stream'; }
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
    if (this.savedUri.length > 0 && this.currentTempPath.length === 0) {
      this.cancelQuietly();
      return;
    }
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
      const uris: Array<string> = this.currentDestinationUri.length > 0
        ? [this.currentDestinationUri] : await picker2.save(saveOptions);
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

  /** Open only a document already flushed to the user's selected URI. */
  async openCompletedFile(context: common.UIAbilityContext): Promise<void> {
    const uri: string = this.savedUri;
    if (!this.attached || uri.length === 0) {
      return;
    }
    try {
      const want: Want = new Want();
      want.action = 'ohos.want.action.viewData';
      want.uri = uri;
      want.type = this.savedMimeType;
      want.flags = 1; // FLAG_AUTH_READ_URI_PERMISSION for the receiving viewer.
      await context.startAbility(want);
      if (this.savedUri === uri) {
        this.clearSession();
        this.localTask = null;
      }
    } catch (err) {
      this.feedback('无法打开文件，请在文件管理中查看');
    }
  }

  /** Cancel the in-flight download (dialog 取消下载 button). */
  cancelQuietly(): void {
    const local: LocalDownloadTask | null = this.localTask;
    if (local !== null) { this.failLocalDownload(local); }
    this.localTask = null;
    const item: webview.WebDownloadItem | null = this.currentItem;
    this.deleteTempQuietly();
    this.clearSession();
    if (item !== null) {
      try {
        item.cancel();
      } catch (err) {
        CoreServices.logger.warn(TAG, 'cancel failed: ' + describeCatchError(err));
      }
    }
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
      if (this.context !== null && state === DOWNLOAD_STATE_SUCCESS) { this.feedback('文件已保存'); }
      if (this.context !== null && state === DOWNLOAD_STATE_FAILED) { this.feedback('下载或保存失败，请重试'); }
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
  context: common.UIAbilityContext,
  feedback: (message: string) => void = (message: string): void => {}): WebDownloadCoordinator {
  return new WebDownloadCoordinator(controller, context.cacheDir, true, true, context, feedback);
}
