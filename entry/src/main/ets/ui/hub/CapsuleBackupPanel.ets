import { curves } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { pasteboard } from '@kit.BasicServicesKit';
import { CapsuleSnapshot } from '../../core/backup/CapsuleBackupCodec';
import {
  CapsuleImportFile, decryptCapsuleSnapshot, exportCapsule, openCapsule, scheduleCapsuleRestore
} from '../../core/backup/CapsuleBackupService';
import { CoreServices } from '../../core/CoreServices';
import { animateAt120Hz, FRAME_RATE_120HZ } from '../../core/performance/FrameRateHelper';
import {
  ProxyDiagnostics,
  ProxyDiagEntry,
  formatDiagEntryLine
} from '../../proxy/core/ProxyDiagnostics';
import {
  FONT_BODY_SM, FONT_CAPTION, FONT_CONTROL, FONT_ICON, FONT_SECTION, FONT_TITLE, Palette, RADIUS_MD, SPACE_LG,
  SPACE_MD, SPACE_SM, WEIGHT_MEDIUM, WEIGHT_SEMI, getPalette
} from '../theme/DesignTokens';

export const CAPSULE_SETTINGS_OPEN_KEY: string = 'ui.capsule.generalSettingsOpen';

/** 120 Hz interpolation window for the 本地诊断日志 drawer. */
const DRAWER_ANIM_MS: number = 180;

export function capsuleSettingsTransition(): TransitionEffect {
  // Full-width opaque 120 Hz horizontal slide. The old `translate({ x: 12 })`
  // moved only 12 vp over 150 ms while fully opaque, which read as a frozen
  // frame followed by an abrupt vanish ("退出的时候会先卡一下"). Sliding the
  // whole panel off the END edge gives the exit a real first-frame motion
  // with nothing blocking on the teardown frame.
  return TransitionEffect.asymmetric(
    TransitionEffect.move(TransitionEdge.END).animation({
      duration: 200,
      curve: curves.cubicBezierCurve(0.2, 0.85, 0.25, 1),
      expectedFrameRateRange: FRAME_RATE_120HZ
    }),
    TransitionEffect.move(TransitionEdge.END).animation({
      duration: 160,
      curve: curves.cubicBezierCurve(0.35, 0, 0.7, 1),
      expectedFrameRateRange: FRAME_RATE_120HZ
    })
  );
}

@Component
export struct CapsuleBackupPanel {
  @Prop isDark: boolean = false;
  @BuilderParam additionalSettings: () => void = this.emptySettings;
  onBack: () => void = (): void => {};

  @State private busy: boolean = false;
  @State private legacyPassword: string = '';
  @State private legacyArchive: string = '';
  /** 本地诊断日志 expanded? Collapsed by default, loaded on demand. */
  @State private diagExpanded: boolean = false;
  @State private diagLines: Array<string> = [];
  @State private diagCount: number = 0;
  @State private diagCopied: boolean = false;
  private visible: boolean = false;

  @Builder
  private emptySettings() {}

  aboutToAppear(): void {
    this.visible = true;
    // The store was configured + loaded during coordinator bootstrap, so this
    // is an in-memory read on the enter frame (no disk I/O on the animation).
    this.diagCount = ProxyDiagnostics.count();
  }

  aboutToDisappear(): void {
    this.visible = false;
    this.clearLegacy();
    // Deliberately no extra state writes here: the panel instance is being
    // torn down, and the exit transition's first frame must stay free of
    // blocking/teardown work (the old frozen-then-vanish stutter).
  }

  private clearLegacy(): void {
    this.legacyPassword = '';
    this.legacyArchive = '';
  }

  private refreshDiagnostics(): void {
    const entries: Array<ProxyDiagEntry> = ProxyDiagnostics.list(30);
    const lines: Array<string> = [];
    for (let i = 0; i < entries.length; i++) {
      lines.push(formatDiagEntryLine(entries[i]));
    }
    this.diagLines = lines;
    this.diagCount = ProxyDiagnostics.count();
    this.diagCopied = false;
  }

  private copyDiagnostics(): void {
    const text: string = ProxyDiagnostics.exportText(80);
    if (text.length === 0) {
      return;
    }
    try {
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      pasteboard.getSystemPasteboard().setData(data).then((): void => {
        this.diagCopied = true;
      }).catch((): void => {
        this.diagCopied = false;
      });
    } catch (err) {
      this.diagCopied = false;
    }
  }

  private clearDiagnostics(): void {
    ProxyDiagnostics.clear();
    this.diagLines = [];
    this.diagCount = 0;
    this.diagCopied = false;
  }

  private palette(): Palette {
    return getPalette(this.isDark);
  }

  private toast(message: string): void {
    if (this.visible) {
      try {
        this.getUIContext().getPromptAction().showToast({ message: message });
      } catch (err) {
        CoreServices.logger.warn('CapsuleBackup', 'toast failed');
      }
    }
  }

  private async confirmRestore(context: common.Context, backup: CapsuleSnapshot): Promise<void> {
    if (!this.visible) {
      return;
    }
    try {
      const choice = await this.getUIContext().getPromptAction().showDialog({
        title: '导入代理备份',
        message: '恢复备份中的代理设置和 ' + backup.subscriptions.length + ' 条订阅。应用会重新启动。',
        buttons: [
          { text: '取消', color: this.palette().textSecondary },
          { text: '导入', color: this.palette().accent }
        ]
      });
      if (choice.index === 1 && this.visible) {
        if (!await scheduleCapsuleRestore(context, backup)) {
          this.toast('备份将在下次打开应用时生效。');
        }
      }
    } catch (err) {
      CoreServices.logger.warn('CapsuleBackup', 'restore confirmation did not complete');
      this.toast('未能打开导入确认，请重试。');
    }
  }

  private async pickBackup(exporting: boolean): Promise<void> {
    const context: common.Context | undefined = this.getUIContext().getHostContext();
    if (!context || this.busy) {
      return;
    }
    this.clearLegacy();
    this.busy = true;
    try {
      if (exporting) {
        if (await exportCapsule(context)) {
          this.toast('备份已保存。文件含代理凭据，请妥善保管。');
        }
      } else {
        const file: CapsuleImportFile | null = await openCapsule(context);
        if (this.visible && file !== null) {
          if (file.snapshot === null) {
            this.legacyArchive = file.encryptedArchive;
          } else {
            await this.confirmRestore(context, file.snapshot);
          }
        }
      }
    } catch (err) {
      CoreServices.logger.warn('CapsuleBackup', exporting ? 'export did not complete' : 'import did not complete');
      this.toast(exporting ? '未能导出备份，请检查存储位置。' : '未能导入备份，请检查文件后重试。');
    } finally {
      this.busy = false;
    }
  }

  private async unlockLegacy(): Promise<void> {
    const context: common.Context | undefined = this.getUIContext().getHostContext();
    if (!context || this.busy || this.legacyPassword.length === 0 || this.legacyArchive.length === 0) {
      return;
    }
    this.busy = true;
    const password: string = this.legacyPassword;
    this.legacyPassword = '';
    try {
      const backup: CapsuleSnapshot = await decryptCapsuleSnapshot(this.legacyArchive, password);
      this.clearLegacy();
      await this.confirmRestore(context, backup);
    } catch (err) {
      this.toast('无法恢复旧版备份，请核对密码和文件。');
    } finally {
      this.busy = false;
    }
  }

  @Builder
  private backupRow() {
    Row({ space: SPACE_SM }) {
      Text('代理备份')
        .fontSize(FONT_BODY_SM)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(this.palette().textPrimary)
        .layoutWeight(1)
      Button('导出', { type: ButtonType.Normal })
        .fontSize(FONT_CONTROL)
        .fontColor(this.palette().accent)
        .backgroundColor(Color.Transparent)
        .height(44)
        .padding({ left: SPACE_SM, right: SPACE_SM })
        .enabled(!this.busy)
        .accessibilityText('导出代理备份')
        .onClick(() => { this.pickBackup(true); })
      Button('导入', { type: ButtonType.Normal })
        .fontSize(FONT_CONTROL)
        .fontColor(this.palette().accent)
        .backgroundColor(Color.Transparent)
        .height(44)
        .padding({ left: SPACE_SM, right: SPACE_SM })
        .enabled(!this.busy)
        .accessibilityText('导入代理备份')
        .onClick(() => { this.pickBackup(false); })
    }
    .width('100%')
    .height(52)
    .padding({ left: SPACE_MD, right: SPACE_SM })
    .borderRadius(RADIUS_MD)
    .backgroundColor(this.palette().bgCard)
  }

  @Builder
  private legacyUnlock() {
    Column({ space: SPACE_SM }) {
      TextInput({ text: this.legacyPassword, placeholder: '旧版备份密码' })
        .type(InputType.Password)
        .maxLength(128)
        .enableAutoFill(false)
        .enabled(!this.busy)
        .onChange((value: string) => { this.legacyPassword = value; })
      Row({ space: SPACE_SM }) {
        Button('取消', { type: ButtonType.Normal })
          .enabled(!this.busy)
          .onClick(() => { this.clearLegacy(); })
        Button('解锁并导入', { type: ButtonType.Normal })
          .enabled(!this.busy && this.legacyPassword.length > 0)
          .onClick(() => { this.unlockLegacy(); })
      }
      .justifyContent(FlexAlign.End)
      .width('100%')
    }
    .padding(SPACE_MD)
    .width('100%')
    .backgroundColor(this.palette().bgCard)
    .borderRadius(RADIUS_MD)
  }

  /**
   * 本地诊断日志 — collapsed by default; expands on demand to inspect, copy or
   * clear sanitized local proxy diagnostic events (never uploaded).
   */
  @Builder
  private diagnosticsCard() {
    Column({ space: 0 }) {
      Row({ space: SPACE_SM }) {
        Text('本地诊断日志')
          .fontSize(FONT_SECTION)
          .fontWeight(WEIGHT_SEMI)
          .fontColor(this.palette().textPrimary)
          .maxLines(1)
        Text(this.diagCount > 0 ? this.diagCount.toString() + ' 条记录' : '暂无记录')
          .fontSize(FONT_CAPTION)
          .fontColor(this.palette().textSecondary)
          .maxLines(1)
          .textAlign(TextAlign.End)
          .layoutWeight(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.diagExpanded ? '收起 ▴' : '查看 ▾')
          .fontSize(FONT_CONTROL)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(this.palette().accent)
      }
      .width('100%')
      .height(44)
      .alignItems(VerticalAlign.Center)
      // Same touch-down feedback + 120 Hz spring as 自动优选巡检.
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.98 })
      .onClick(() => {
        if (this.diagExpanded) {
          animateAt120Hz(this.getUIContext(), DRAWER_ANIM_MS,
            curves.responsiveSpringMotion(0.3, 0.9), (): void => {
              this.diagExpanded = false;
            });
          return;
        }
        // Load the sanitized entries BEFORE the drawer paints open.
        this.refreshDiagnostics();
        animateAt120Hz(this.getUIContext(), DRAWER_ANIM_MS,
          curves.responsiveSpringMotion(0.3, 0.9), (): void => {
            this.diagExpanded = true;
          });
      })

      if (this.diagExpanded) {
        Column({ space: 6 }) {
          Row({ space: SPACE_SM }) {
            Text('仅本地记录脱敏事件与耗时，不含节点/地址/聊天')
              .fontSize(FONT_CAPTION)
              .fontColor(this.palette().textTertiary)
              .layoutWeight(1)
              .maxLines(2)
            Text('刷新')
              .fontSize(FONT_CONTROL)
              .fontColor(this.palette().accent)
              .padding({ left: 6, right: 6, top: 4, bottom: 4 })
              .onClick(() => this.refreshDiagnostics())
            Text(this.diagCopied ? '已复制' : '复制')
              .fontSize(FONT_CONTROL)
              .fontColor(this.palette().accent)
              .padding({ left: 6, right: 6, top: 4, bottom: 4 })
              .onClick(() => this.copyDiagnostics())
            Text('清空')
              .fontSize(FONT_CONTROL)
              .fontColor(this.palette().danger)
              .padding({ left: 6, right: 6, top: 4, bottom: 4 })
              .onClick(() => this.clearDiagnostics())
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)

          if (this.diagLines.length === 0) {
            Text('暂无代理诊断事件')
              .fontSize(FONT_CAPTION)
              .fontColor(this.palette().textTertiary)
              .width('100%')
              .padding({ top: 4, bottom: 4 })
          } else {
            Column({ space: 3 }) {
              ForEach(this.diagLines, (line: string, idx: number) => {
                Text(line)
                  .fontSize(10)
                  .lineHeight(14)
                  .fontColor(line.indexOf('[ERR]') >= 0
                    ? this.palette().danger
                    : this.palette().textSecondary)
                  .width('100%')
                  .maxLines(2)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }, (line: string, idx: number) => idx.toString() + ':' + line)
            }
            .width('100%')
            .padding(SPACE_SM)
            .borderRadius(SPACE_SM)
            .backgroundColor(this.palette().bgElevated)
          }
        }
        .width('100%')
        .padding({ top: 2, bottom: SPACE_SM })
        .alignItems(HorizontalAlign.Start)
        // Identical 120 Hz opacity transition to the proxy tab drawers.
        .transition(TransitionEffect.OPACITY.animation({
          duration: DRAWER_ANIM_MS,
          curve: curves.responsiveSpringMotion(0.3, 0.9),
          expectedFrameRateRange: FRAME_RATE_120HZ
        }))
      }
    }
    .width('100%')
    .padding({ left: SPACE_MD, right: SPACE_MD, top: 2, bottom: 2 })
    .borderRadius(RADIUS_MD)
    .backgroundColor(this.palette().bgCard)
  }

  build() {
    Column({ space: SPACE_SM }) {
      Row({ space: SPACE_SM }) {
        Button({ type: ButtonType.Normal, stateEffect: true }) {
          SymbolGlyph($r('sys.symbol.chevron_left'))
            .fontSize(FONT_ICON)
            .fontColor([this.palette().textPrimary])
        }
        .width(44)
        .height(44)
        .padding(0)
        .backgroundColor(Color.Transparent)
        .borderRadius(RADIUS_MD)
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
        .accessibilityText('返回多开账号')
        .onClick(() => { this.onBack(); })

        Text('通用设置')
          .fontSize(FONT_TITLE)
          .fontWeight(WEIGHT_SEMI)
          .fontColor(this.palette().textPrimary)
          .layoutWeight(1)
      }
      .width('100%')
      .padding({ left: SPACE_SM, right: SPACE_LG })
      .alignItems(VerticalAlign.Center)

      Scroll() {
        Column({ space: SPACE_SM }) {
          this.backupRow()
          if (this.legacyArchive.length > 0) {
            this.legacyUnlock()
          }
          this.additionalSettings()
          // Relocated from the proxy tab: local-only sanitized proxy events.
          this.diagnosticsCard()
        }
        .width('100%')
      }
      .layoutWeight(1)
      .width('100%')
      .padding({ left: SPACE_LG, right: SPACE_LG, bottom: SPACE_MD })
      .align(Alignment.Top)
      .scrollBar(BarState.Off)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.palette().bgPage)
  }
}
