/**
 * WebFileChooser.ets — native `<input type="file">` bridge for the embedded
 * muse.ai web experience (HarmonyOS 7 / API 26).
 *
 * Bowen's framework shipped no onShowFileSelector at all, so file uploads did
 * nothing. This module routes by accept types / capture flag:
 *   - capture                    → cameraPicker.pick (@kit.CameraKit)
 *   - image/* / video/* or media extensions → photoAccessHelper.PhotoViewPicker
 *   - everything else (incl. empty accept) → picker.DocumentViewPicker
 * `handleShowFileSelector` guarantees `event.result.handleFileList([])` is
 * called on cancel, error, or exception so the web page never hangs in a
 * permanent "waiting for file" state.
 *
 * Strict ArkTS: no `any`, no deprecated getContext() (explicit
 * common.UIAbilityContext parameter).
 */
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import lazy { cameraPicker } from '@kit.CameraKit';
import lazy { photoAccessHelper } from '@kit.MediaLibraryKit';
import lazy { picker } from '@kit.CoreFileKit';
import { appLogger } from '../core/logging/SafeLogger';
import { describeCatchError } from './WebErrorText';

const TAG: string = 'WebFileChooser';

let activePickerCount: number = 0;
let pickerReturnGuardUntilMs: number = 0;

export function isFilePickerActive(): boolean {
  return activePickerCount > 0 || Date.now() < pickerReturnGuardUntilMs;
}

function beginFilePicker(): void {
  activePickerCount++;
}

function endFilePicker(): void {
  if (activePickerCount > 0) {
    activePickerCount--;
  }
  pickerReturnGuardUntilMs = Date.now() + 2000;
}

/** Max files one upload may pick (chat attachments; matches reference UX). */
const MAX_SELECT_COUNT: number = 9;

/** Image extensions routed to the photo picker (without the leading dot). */
const IMAGE_EXTS: Set<string> = new Set<string>([
  'jpg', 'jpeg', 'png', 'gif', 'webp', 'bmp', 'heic', 'heif', 'avif', 'svg'
]);

/** Video extensions routed to the photo picker (without the leading dot). */
const VIDEO_EXTS: Set<string> = new Set<string>([
  'mp4', 'mov', 'm4v', 'webm', 'avi', 'mkv', '3gp'
]);

/** Where a file selection should be satisfied from. */
export enum FileChooserRoute {
  CAMERA = 0,
  PHOTO_PICKER = 1,
  DOCUMENT_PICKER = 2
}

/**
 * Pure routing decision for a show-file-selector event.
 *
 * Rules:
 * - `isCapture === true` wins immediately → CAMERA (the page asked to shoot).
 * - otherwise inspect acceptTypes: any `image/*` or known image ext, or any
 *   `video/*` / known video ext → PHOTO_PICKER (system gallery, mixed list).
 * - everything else — including an empty accept list and document
 *   extensions like `.pdf` — → DOCUMENT_PICKER.
 */
export function classifyFileChooserRoute(acceptTypes: Array<string>, isCapture: boolean): FileChooserRoute {
  if (isCapture) {
    return FileChooserRoute.CAMERA;
  }
  let hasImage: boolean = false;
  let hasVideo: boolean = false;
  let hasOther: boolean = false;
  for (const raw of acceptTypes) {
    const t: string = raw.trim().toLowerCase();
    if (t.length === 0) {
      continue;
    }
    if (t.startsWith('image/')) {
      hasImage = true;
    } else if (t.startsWith('video/')) {
      hasVideo = true;
    } else if (t.startsWith('audio/')) {
      // Muse may accept audio uploads; the photo picker has no audio view and
      // camera capture is wrong, so treat audio as "other".
      hasOther = true;
    } else if (t.startsWith('.')) {
      const ext: string = t.substring(1);
      if (IMAGE_EXTS.has(ext)) {
        hasImage = true;
      } else if (VIDEO_EXTS.has(ext)) {
        hasVideo = true;
      } else {
        hasOther = true;
      }
    } else if (t.includes('/')) {
      // Unknown well-formed MIME type → conservative document route.
      hasOther = true;
    } else {
      // Bare token (e.g. "pdf") → conservative document route.
      hasOther = true;
    }
  }
  if (hasOther) {
    // Non-media types present (mixed media + documents, or pure documents):
    // the document picker can select every listed type, the photo picker
    // cannot — conservative route wins.
    return FileChooserRoute.DOCUMENT_PICKER;
  }
  if (hasImage || hasVideo) {
    return FileChooserRoute.PHOTO_PICKER;
  }
  // Empty accept list → generic documents.
  return FileChooserRoute.DOCUMENT_PICKER;
}

/** Best-effort single-line log of the event we are about to route. */
function describeSelectorEvent(event: OnShowFileSelectorEvent): string {
  try {
    return 'accept=' + JSON.stringify(event.fileSelector.getAcceptType())
      + ', capture=' + event.fileSelector.isCapture()
      + ', mode=' + event.fileSelector.getMode();
  } catch (err) {
    return 'uninspectable';
  }
}

/**
 * Native onShowFileSelector implementation. Returns `true` synchronously and
 * back-fills `event.result.handleFileList(...)` when a picker resolves.
 * EVERY failure path calls handleFileList([]) exactly once so the web page's
 * file input never stays armed forever.
 */
export function handleShowFileSelector(event: OnShowFileSelectorEvent, context: common.UIAbilityContext): boolean {
  if (!event) {
    return false;
  }
  beginFilePicker();
  let acceptTypes: Array<string> = [];
  let isCapture: boolean = false;
  try {
    acceptTypes = event.fileSelector.getAcceptType();
    isCapture = event.fileSelector.isCapture();
  } catch (err) {
    appLogger.warn(TAG, 'fileSelector introspection failed: ' + describeCatchError(err));
    abortFileSelection(event);
    return true;
  }
  const route: FileChooserRoute = classifyFileChooserRoute(acceptTypes, isCapture);
  appLogger.info(TAG, 'onShowFileSelector routed: ' + describeSelectorEvent(event) + ' → ' + route);
  try {
    if (route === FileChooserRoute.CAMERA) {
      openCameraPicker(event, context);
    } else if (route === FileChooserRoute.PHOTO_PICKER) {
      openPhotoPicker(event);
    } else {
      openDocumentPicker(event, context);
    }
  } catch (err) {
    appLogger.error(TAG, 'picker launch failed: ' + describeCatchError(err));
    abortFileSelection(event);
  }
  return true;
}

/** Always called on cancel/error so ArkWeb's file input never hangs. */
function abortFileSelection(event: OnShowFileSelectorEvent): void {
  try {
    event.result.handleFileList([]);
  } catch (err) {
    appLogger.warn(TAG, 'handleFileList([]) failed: ' + describeCatchError(err));
  }
  endFilePicker();
}

/** Fill one handleFileList, guarding both re-entry and throw paths. */
function deliverFileList(event: OnShowFileSelectorEvent, uris: Array<string>): void {
  let done: boolean = false;
  try {
    event.result.handleFileList(uris);
    done = true;
  } catch (err) {
    appLogger.warn(TAG, 'handleFileList failed: ' + describeCatchError(err));
  }
  if (!done) {
    abortFileSelection(event);
    return;
  }
  endFilePicker();
}

/** capture → system camera via cameraPicker.pick (no CAMERA permission needed). */
function openCameraPicker(event: OnShowFileSelectorEvent, context: common.UIAbilityContext): void {
  const profile: cameraPicker.PickerProfile = new cameraPicker.PickerProfile();
  cameraPicker.pick(context, [cameraPicker.PickerMediaType.PHOTO], profile)
    .then((result: cameraPicker.PickerResult) => {
      if (result.resultCode === 0 && result.resultUri !== undefined && result.resultUri.length > 0) {
        deliverFileList(event, [result.resultUri]);
      } else {
        // User cancelled or the camera failed: empty list = clean abort.
        abortFileSelection(event);
      }
    })
    .catch((err: BusinessError) => {
      appLogger.warn(TAG, 'cameraPicker.pick failed: ' + describeCatchError(err));
      abortFileSelection(event);
    });
}

/** image/* / video/* → system gallery via photoAccessHelper.PhotoViewPicker. */
function openPhotoPicker(event: OnShowFileSelectorEvent): void {
  const acceptTypes: Array<string> = event.fileSelector.getAcceptType();
  let wantsVideo: boolean = false;
  for (const raw of acceptTypes) {
    const t: string = raw.trim().toLowerCase();
    if (t.startsWith('video/') || (t.startsWith('.') && VIDEO_EXTS.has(t.substring(1)))) {
      wantsVideo = true;
    }
  }
  const photoPicker = new photoAccessHelper.PhotoViewPicker();
  const options = new photoAccessHelper.PhotoSelectOptions();
  // P2-APP-21: a mixed `image/*,video/*` input must open the combined picker;
  // the old `wantsVideo && !wantsImage` check silently limited it to images.
  if (wantsVideo) {
    options.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_VIDEO_TYPE;
  } else {
    options.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
  }
  options.maxSelectNumber = MAX_SELECT_COUNT;
  photoPicker.select(options)
    .then((result: photoAccessHelper.PhotoSelectResult) => {
      deliverFileList(event, result.photoUris);
    })
    .catch((err: BusinessError) => {
      appLogger.warn(TAG, 'PhotoViewPicker.select failed: ' + describeCatchError(err));
      abortFileSelection(event);
    });
}

/** Generic files → system document picker via picker.DocumentViewPicker. */
function openDocumentPicker(event: OnShowFileSelectorEvent, context: common.UIAbilityContext): void {
  // API 26 recommended constructor: pass the ability context explicitly
  // instead of relying on the deprecated zero-arg form.
  const docPicker = new picker.DocumentViewPicker(context);
  const options = new picker.DocumentSelectOptions();
  options.maxSelectNumber = MAX_SELECT_COUNT;
  docPicker.select(options)
    .then((uris: Array<string>) => {
      deliverFileList(event, uris);
    })
    .catch((err: BusinessError) => {
      appLogger.warn(TAG, 'DocumentViewPicker.select failed: ' + describeCatchError(err));
      abortFileSelection(event);
    });
}
