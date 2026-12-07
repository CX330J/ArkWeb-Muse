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
import lazy { http } from '@kit.NetworkKit';
import lazy { image } from '@kit.ImageKit';
import lazy { photoAccessHelper } from '@kit.MediaLibraryKit';
import lazy { fileIo } from '@kit.CoreFileKit';
import { BusinessError } from '@kit.BasicServicesKit';

const TAG: string = 'WebContextMenu';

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
    console.warn(TAG + ' classify failed: ' + JSON.stringify(err));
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
    console.warn(TAG + ' actions failed: ' + JSON.stringify(err));
  }
  return actions;
}

/**
 * Downloads an image URL as ArrayBuffer (B1: expectDataType is MANDATORY) and
 * saves it into the system gallery via photoAccessHelper.createAsset.
 * Call this from inside a SaveButton onClick so the security component's
 * temporary WRITE_IMAGEVIDEO authorization covers the write. Never throws.
 */
export async function saveNetworkImageToGallery(imageUrl: string, context: common.UIAbilityContext): Promise<boolean> {
  if (imageUrl.length === 0) {
    return false;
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
      usingProxy: true
    });
    if (response.responseCode !== http.ResponseCode.OK) {
      console.error(TAG + ' http status ' + response.responseCode);
      return false;
    }
    const imageData: ArrayBuffer = response.result as ArrayBuffer;
    if (!imageData || imageData.byteLength === 0) {
      console.error(TAG + ' empty image body');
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
    const be: BusinessError = err as BusinessError;
    console.error(TAG + ' save image failed: ' + be.code + ', ' + be.message);
    return false;
  } finally {
    if (fileFd >= 0) {
      try {
        await fileIo.close(fileFd);
      } catch (err) {
        console.warn(TAG + ' close fd failed: ' + JSON.stringify(err));
      }
    }
    if (pixelMap !== undefined) {
      try {
        await pixelMap.release();
      } catch (err) {
        console.warn(TAG + ' release pixelMap failed: ' + JSON.stringify(err));
      }
    }
    if (imageSource !== undefined) {
      try {
        await imageSource.release();
      } catch (err) {
        console.warn(TAG + ' release imageSource failed: ' + JSON.stringify(err));
      }
    }
    if (imagePackerApi !== undefined) {
      try {
        await imagePackerApi.release();
      } catch (err) {
        console.warn(TAG + ' release packer failed: ' + JSON.stringify(err));
      }
    }
    if (httpInstance !== undefined) {
      try {
        httpInstance.destroy();
      } catch (err) {
        console.warn(TAG + ' destroy http failed: ' + JSON.stringify(err));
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
    const be: BusinessError = err as BusinessError;
    console.error(TAG + ' copy failed: ' + be.code + ', ' + be.message);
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
  @Prop kind: ContextMenuKind = ContextMenuKind.NONE;
  /** Host-derived action payloads (see buildContextMenuActions). */
  @Prop copyText: string = '';
  @Prop navigateUrl: string = '';
  @Prop saveImageUrl: string = '';
  /** Dark-mode aware colors. */
  @Prop isDark: boolean = false;
  /** Live result handle from OnContextMenuShowEvent.result. */
  menuResult: WebContextMenuResult | null = null;
  /** Host callbacks (navigation + toasts). */
  onNavigate: (url: string) => void = (_url: string) => {
  };
  onSaved: (ok: boolean) => void = (_ok: boolean) => {
  };
  /** Ability context used for the gallery write. */
  hostContext: common.UIAbilityContext | null = null;

  private menuBg(): string {
    return this.isDark ? '#262626' : '#FFFFFF';
  }

  private menuText(): string {
    return this.isDark ? '#E5E5E5' : '#182431';
  }

  private menuDivider(): string {
    return this.isDark ? '#3A3A3A' : '#EEEEEE';
  }

  /** Close exactly once per interaction — never leave ArkWeb frozen. */
  private closeMenu(): void {
    if (this.menuResult === null) {
      return;
    }
    try {
      this.menuResult.closeContextMenu();
    } catch (err) {
      console.warn(TAG + ' closeContextMenu failed: ' + JSON.stringify(err));
    }
  }

  private closeAfterWebEdit(edit: () => void): void {
    if (this.menuResult !== null) {
      try {
        edit();
      } catch (err) {
        console.warn(TAG + ' web edit failed: ' + JSON.stringify(err));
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
            saveNetworkImageToGallery(targetUrl, ctx).then((ok: boolean) => {
              this.onSaved(ok);
            });
          })
        if (this.visibleItems().length > 0) {
          Divider()
            .color(this.menuDivider())
            .strokeWidth(1)
            .margin({ top: 4, bottom: 4 })
        }
      }
      ForEach(this.visibleItems(), (item: ContextMenuItem) => {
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
