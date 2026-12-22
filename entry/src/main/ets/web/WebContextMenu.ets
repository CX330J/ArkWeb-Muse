/**
 * WebContextMenu.ets — light/dark-aware custom long-press context menu for the
 * embedded muse.ai web experience (HarmonyOS 7 / API 26).
 *
 * Bowen defects fixed here:
 *   B1  image save: http.request is issued with
 *       `expectDataType: http.HttpDataType.ARRAY_BUFFER` (Bowen cast the
 *       string-typed default result to ArrayBuffer → undefined byteLength →
 *       every save reported 保存失败), and the bytes stream to the gallery via
 *       photoAccessHelper behind a SaveButton security component.
 *   UX  no fixed black box: colors derive from the isDark flag, and every
 *       dismiss/action path calls result.closeContextMenu() so ArkWeb never
 *       freezes input.
 *
 * Pure helper `classifyContextMenu` maps a WebContextMenuParam to one of
 * IMAGE / LINK / EDITABLE / SELECTION / NONE using the same precedence the
 * reference implementation verified on device: editable → image → selection
 * → link → none.
 *
 * Strict ArkTS: no `any`, no deprecated getContext(), no bare promptAction.
 */
import { common } from '@kit.AbilityKit';
import { pasteboard } from '@kit.BasicServicesKit';
import { connection } from '@kit.NetworkKit';
import lazy { http } from '@kit.NetworkKit';
import lazy { image } from '@kit.ImageKit';
import lazy { photoAccessHelper } from '@kit.MediaLibraryKit';
import lazy { fileIo } from '@kit.CoreFileKit';
import { SuppressWarnings, SuppressWarningsType } from '@kit.BasicServicesKit';
import { appLogger } from '../core/logging/SafeLogger';
import { WebEgressGate } from '../proxy/core/WebEgressGate';
import { describeCatchError } from './WebErrorText';

const TAG: string = 'WebContextMenu';
const MAX_IMAGE_BYTES: number = 20 * 1024 * 1024;

/** What kind of long-press target the menu should serve. */
export enum ContextMenuKind {
  NONE = 0,
  IMAGE = 1,
  LINK = 2,
  EDITABLE = 3,
  SELECTION = 4
}

/** Decisions the host needs to act on (navigate, save, clipboard). */
export interface ContextMenuActions {
  copyText: string;
  navigateUrl: string;
  saveImageUrl: string;
}

/** One rendered menu row: display label + the action it triggers. */
export interface ContextMenuItem {
  label: string;
  action: () => void;
}

/** Routing decision for a network-image save (IP-leak containment). */
export interface ImageProxyDecision {
  allow: boolean;
  useLocalProxy: boolean;
  proxyPort: number;
}

/**
 * Pure image-save proxy policy. The gate arguments are explicit so a stale
 * shell snapshot can never reopen a socket during a handoff.
 */
export function resolveImageDownloadProxy(proxyRequired: boolean, proxyPort: number,
  gateOpen: boolean = false, gateWaiting: boolean = false,
  proxyGateReady: boolean = false): ImageProxyDecision {
  if (!gateOpen || gateWaiting || !proxyGateReady) {
    return {
      allow: false,
      useLocalProxy: false,
      proxyPort: 0
    };
  }
  if (proxyRequired && (!Number.isInteger(proxyPort) || proxyPort <= 0 || proxyPort > 65535)) {
    return {
      allow: false,
      useLocalProxy: false,
      proxyPort: 0
    };
  }
  if (proxyRequired) {
    const throughLocalProxy: ImageProxyDecision = {
      allow: true,
      useLocalProxy: true,
      proxyPort: proxyPort
    };
    return throughLocalProxy;
  }
  const intentionalDirect: ImageProxyDecision = {
    allow: true,
    useLocalProxy: false,
    proxyPort: 0
  };
  return intentionalDirect;
}

/**
 * Pure classification of a context-menu target. Mirrors the on-device
 * precedence: EDITABLE beats IMAGE (an image inside a contenteditable),
 * IMAGE beats SELECTION, SELECTION beats LINK.
 */
export function classifyContextMenu(param: WebContextMenuParam): ContextMenuKind {
  try {
    if (param.isEditable()) {
      return ContextMenuKind.EDITABLE;
    }
    if (param.getMediaType() === ContextMenuMediaType.Image) {
      return ContextMenuKind.IMAGE;
    }
    if (param.getSelectionText().length > 0) {
      return ContextMenuKind.SELECTION;
    }
    if (param.getUnfilteredLinkUrl().length > 0) {
      return ContextMenuKind.LINK;
    }
    return ContextMenuKind.NONE;
  } catch (err) {
    appLogger.warn(TAG, 'classify failed: ' + describeCatchError(err));
    return ContextMenuKind.NONE;
  }
}

/**
 * Extracts the actionable data for a classified param. Empty fields mean "no
 * such action". Never throws.
 */
export function buildContextMenuActions(param: WebContextMenuParam, kind: ContextMenuKind): ContextMenuActions {
  const actions: ContextMenuActions = { copyText: '', navigateUrl: '', saveImageUrl: '' };
  try {
    switch (kind) {
      case ContextMenuKind.IMAGE:
        actions.saveImageUrl = param.getSourceUrl();
        actions.copyText = param.getLinkUrl();
        break;
      case ContextMenuKind.LINK:
        actions.copyText = param.getUnfilteredLinkUrl();
        actions.navigateUrl = param.getUnfilteredLinkUrl();
        break;
      case ContextMenuKind.SELECTION:
        actions.copyText = param.getSelectionText();
        break;
      default:
        break;
    }
  } catch (err) {
    appLogger.warn(TAG, 'actions failed: ' + describeCatchError(err));
  }
  return actions;
}

/**
 * Downloads an image URL as ArrayBuffer (B1: expectDataType is MANDATORY) and
 * saves it into the system gallery via photoAccessHelper.createAsset.
 * Call this from inside a SaveButton onClick so the security component's
 * temporary WRITE_IMAGEVIDEO authorization covers the write. Never throws.
 *
 * The PERMISSION warning is a static-analysis false positive: the temporary
 * grant is issued by the SaveButton security component at click time, and
 * the app deliberately does NOT request a permanent WRITE_IMAGEVIDEO
 * permission in module.json5.
 */
@SuppressWarnings({ rules: [SuppressWarningsType.PERMISSION] })
export async function saveNetworkImageToGallery(imageUrl: string, context: common.UIAbilityContext,
  proxyPort: number = 0, proxyRequired: boolean = true,
  proxyGateReady: boolean = false): Promise<boolean> {
  if (imageUrl.length === 0) {
    return false;
  }
  // P0-1: `usingProxy: true` means "system proxy", i.e. DIRECT when no system
  // proxy is set — every image save leaked the real IP. Route explicitly
  // through 127.0.0.1:<mixedPort>, or fail closed while the proxy is required
  // but not yet running.
  // Consult the process-owned gate at the socket boundary, not only the
  // rendered snapshot passed by ShellPanels.
  const gateOpen: boolean = WebEgressGate.isOpen();
  const gateWaiting: boolean = WebEgressGate.isWaitingForRoute();
  const decision: ImageProxyDecision = resolveImageDownloadProxy(proxyRequired, proxyPort,
    gateOpen, gateWaiting, proxyGateReady);
  if (!decision.allow) {
    appLogger.warn(TAG, 'image save refused: egress gate closed or proxy unavailable');
    return false;
  }
  let proxySetting: boolean | connection.HttpProxy = false;
  if (decision.useLocalProxy) {
    const localProxy: connection.HttpProxy = {
      host: '127.0.0.1',
      port: decision.proxyPort,
      exclusionList: []
    };
    proxySetting = localProxy;
  }
  let httpInstance: http.HttpRequest | undefined = undefined;
  let pixelMap: image.PixelMap | undefined = undefined;
  let imageSource: image.ImageSource | undefined = undefined;
  let imagePackerApi: image.ImagePacker | undefined = undefined;
  let fileFd: number = -1;
  try {
    httpInstance = http.createHttp();
    // B1 fix: without expectDataType the result may parse as string by
    // Content-Type; image decode then fails on an undefined byteLength.
    const response = await httpInstance.request(imageUrl, {
      method: http.RequestMethod.GET,
      connectTimeout: 60000,
      readTimeout: 60000,
      expectDataType: http.HttpDataType.ARRAY_BUFFER,
      maxLimit: MAX_IMAGE_BYTES,
      usingProxy: proxySetting,
      usingCache: false,
      reuseConnections: false
    });
    if (response.responseCode !== http.ResponseCode.OK) {
      appLogger.error(TAG, 'http status ' + response.responseCode.toString());
      return false;
    }
    const imageData: ArrayBuffer = response.result as ArrayBuffer;
    if (!imageData || imageData.byteLength === 0 || imageData.byteLength > MAX_IMAGE_BYTES) {
      appLogger.error(TAG, 'invalid image body size');
      return false;
    }
    // Re-encode through PixelMap → JPEG: gallery assets need a concrete format.
    imageSource = image.createImageSource(imageData);
    pixelMap = await imageSource.createPixelMap();
    imagePackerApi = image.createImagePacker();
    const packOpts: image.PackingOption = { format: 'image/jpeg', quality: 98 };
    const packed: ArrayBuffer = await imagePackerApi.packToData(pixelMap, packOpts);
    const helper = photoAccessHelper.getPhotoAccessHelper(context);
    const uri: string = await helper.createAsset(photoAccessHelper.PhotoType.IMAGE, 'jpg');
    const file = await fileIo.open(uri, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE);
    fileFd = file.fd;
    await fileIo.write(file.fd, packed);
    return true;
  } catch (err) {
    appLogger.error(TAG, 'save image failed: ' + describeCatchError(err));
    return false;
  } finally {
    if (fileFd >= 0) {
      try {
        await fileIo.close(fileFd);
      } catch (err) {
        appLogger.warn(TAG, 'close fd failed: ' + describeCatchError(err));
      }
    }
    if (pixelMap !== undefined) {
      try {
        await pixelMap.release();
      } catch (err) {
        appLogger.warn(TAG, 'release pixelMap failed: ' + describeCatchError(err));
      }
    }
    if (imageSource !== undefined) {
      try {
        await imageSource.release();
      } catch (err) {
        appLogger.warn(TAG, 'release imageSource failed: ' + describeCatchError(err));
      }
    }
    if (imagePackerApi !== undefined) {
      try {
        await imagePackerApi.release();
      } catch (err) {
        appLogger.warn(TAG, 'release packer failed: ' + describeCatchError(err));
      }
    }
    if (httpInstance !== undefined) {
      try {
        httpInstance.destroy();
      } catch (err) {
        appLogger.warn(TAG, 'destroy http failed: ' + describeCatchError(err));
      }
    }
  }
}

/** Copy plain text to the system pasteboard. Never throws. */
export async function copyTextToPasteboard(text: string): Promise<void> {
  if (text.length === 0) {
    return;
  }
  try {
    const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
    await pasteboard.getSystemPasteboard().setData(data);
  } catch (err) {
    appLogger.error(TAG, 'copy failed: ' + describeCatchError(err));
  }
}

/**
 * Light/dark-aware custom context menu view. The host page mounts this inside
 * a bindPopup builder when onContextMenuShow returns true, passing the live
 * WebContextMenuResult; every action executes then closes the menu so the web
 * input is never frozen.
 */
@Component
export struct WebContextMenuView {
  /** Classification driving which rows are shown. */
  @Prop @Watch('onMenuInputsChanged') kind: ContextMenuKind = ContextMenuKind.NONE;
  /** Host-derived action payloads (see buildContextMenuActions). */
  @Prop @Watch('onMenuInputsChanged') copyText: string = '';
  @Prop @Watch('onMenuInputsChanged') navigateUrl: string = '';
  @Prop saveImageUrl: string = '';
  /** Dark-mode aware colors. */
  @Prop isDark: boolean = false;
  /**
   * Live Mihomo mixed port (0 = proxy not running). Wired by the host so the
   * image save goes through 127.0.0.1:<mixedPort> instead of DIRECT.
   */
  @Prop proxyPort: number = 0;
  /** When true, an unavailable proxy refuses the save (fail closed). */
  @Prop proxyRequired: boolean = true;
  /** Snapshot acknowledgement that the coordinator has opened the gate. */
  @Prop proxyGateReady: boolean = false;
  /** Menu rows built once per input change instead of twice per build(). */
  @State private cachedItems: Array<ContextMenuItem> = [];
  /** Live result handle from OnContextMenuShowEvent.result. */
  menuResult: WebContextMenuResult | null = null;
  /** Host callbacks (navigation + toasts). */
  onNavigate: (url: string) => void = (_url: string) => {
  };
  onSaved: (ok: boolean) => void = (_ok: boolean) => {
  };
  /**
   * P2-14: tells the shell the menu is done so it hides the popup and clears
   * its overlay flag. Closing only the native result left the popup on screen
   * after 拷贝, and the next Back press was spent on the stale overlay.
   */
  onDismiss: () => void = (): void => {
  };
  /** Ability context used for the gallery write. */
  hostContext: common.UIAbilityContext | null = null;

  aboutToAppear(): void {
    this.rebuildVisibleItems();
  }

  /** @Watch hook for kind/copyText/navigateUrl: keeps the cache coherent. */
  private onMenuInputsChanged(): void {
    this.rebuildVisibleItems();
  }

  private rebuildVisibleItems(): void {
    this.cachedItems = this.visibleItems();
  }

  private menuBg(): string {
    return this.isDark ? '#262626' : '#FFFFFF';
  }

  private menuText(): string {
    return this.isDark ? '#E5E5E5' : '#182431';
  }

  private menuDivider(): string {
    return this.isDark ? '#3A3A3A' : '#EEEEEE';
  }

  /**
   * Close the native result exactly once per interaction (never leave ArkWeb
   * frozen) and always tell the shell to hide the popup. The shell is notified
   * first so its own close path finds no result left to close twice.
   */
  private closeMenu(): void {
    const result: WebContextMenuResult | null = this.menuResult;
    this.menuResult = null;
    try {
      this.onDismiss();
    } catch (err) {
      appLogger.warn(TAG, 'menu dismiss callback failed: ' + describeCatchError(err));
    }
    if (result === null) {
      return;
    }
    try {
      result.closeContextMenu();
    } catch (err) {
      appLogger.warn(TAG, 'closeContextMenu failed: ' + describeCatchError(err));
    }
  }

  private closeAfterWebEdit(edit: () => void): void {
    if (this.menuResult !== null) {
      try {
        edit();
      } catch (err) {
        appLogger.warn(TAG, 'web edit failed: ' + describeCatchError(err));
      }
    }
    this.closeMenu();
  }

  private menuItem(label: string, action: () => void): ContextMenuItem {
    const item: ContextMenuItem = { label: label, action: action };
    return item;
  }

  /** Visible rows for the current kind. */
  private visibleItems(): Array<ContextMenuItem> {
    const items: Array<ContextMenuItem> = [];
    if (this.kind === ContextMenuKind.EDITABLE) {
      items.push(this.menuItem('剪切', (): void => {
        this.closeAfterWebEdit((): void => {
          if (this.menuResult !== null) {
            this.menuResult.cut();
          }
        });
      }));
      items.push(this.menuItem('拷贝', (): void => {
        this.closeAfterWebEdit((): void => {
          if (this.menuResult !== null) {
            this.menuResult.copy();
          }
        });
      }));
      items.push(this.menuItem('粘贴', (): void => {
        this.closeAfterWebEdit((): void => {
          if (this.menuResult !== null) {
            this.menuResult.paste();
          }
        });
      }));
      items.push(this.menuItem('全选', (): void => {
        this.closeAfterWebEdit((): void => {
          if (this.menuResult !== null) {
            this.menuResult.selectAll();
          }
        });
      }));
    } else if (this.kind === ContextMenuKind.IMAGE) {
      // Save Image uses the SaveButton security component below (not a row).
      if (this.copyText.length > 0) {
        items.push(this.menuItem('拷贝图片链接', (): void => {
          copyTextToPasteboard(this.copyText);
          this.closeMenu();
        }));
      }
    } else if (this.kind === ContextMenuKind.LINK) {
      items.push(this.menuItem('拷贝链接', (): void => {
        copyTextToPasteboard(this.copyText);
        this.closeMenu();
      }));
      if (this.navigateUrl.length > 0) {
        items.push(this.menuItem('在当前页打开', (): void => {
          this.closeMenu();
          this.onNavigate(this.navigateUrl);
        }));
      }
    } else if (this.kind === ContextMenuKind.SELECTION) {
      items.push(this.menuItem('拷贝', (): void => {
        copyTextToPasteboard(this.copyText);
        this.closeMenu();
      }));
    }
    return items;
  }

  build() {
    Column() {
      if (this.kind === ContextMenuKind.IMAGE) {
        // SaveButton security component: grants temporary WRITE_IMAGEVIDEO.
        SaveButton()
          .width('100%')
          .height(44)
          .fontSize(14)
          .fontColor(this.menuText())
          .backgroundColor(Color.Transparent)
          .onClick((event: ClickEvent, result: SaveButtonOnClickResult) => {
            if (result !== SaveButtonOnClickResult.SUCCESS) {
              this.closeMenu();
              this.onSaved(false);
              return;
            }
            const targetUrl: string = this.saveImageUrl;
            const ctx: common.UIAbilityContext | null = this.hostContext;
            this.closeMenu();
            if (ctx === null || targetUrl.length === 0) {
              this.onSaved(false);
              return;
            }
            saveNetworkImageToGallery(targetUrl, ctx, this.proxyPort, this.proxyRequired,
              this.proxyGateReady)
              .then((ok: boolean) => {
                this.onSaved(ok);
              });
          })
        if (this.cachedItems.length > 0) {
          Divider()
            .color(this.menuDivider())
            .strokeWidth(1)
            .margin({ top: 4, bottom: 4 })
        }
      }
      ForEach(this.cachedItems, (item: ContextMenuItem) => {
        Text(item.label)
          .fontSize(14)
          .fontColor(this.menuText())
          .height(44)
          .width('100%')
          .maxLines(1)
          .padding({ left: 16, right: 16 })
          .textAlign(TextAlign.Start)
          .onClick(() => {
            item.action();
          })
      }, (item: ContextMenuItem) => item.label)
    }
    .width(180)
    .borderRadius(12)
    .backgroundColor(this.menuBg())
    .shadow({ radius: 16, color: '#33000000', offsetX: 0, offsetY: 4 })
    .clip(true)
  }
}
