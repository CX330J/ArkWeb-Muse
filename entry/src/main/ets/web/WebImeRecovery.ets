import { webview } from '@kit.ArkWeb';
import { appLogger } from '../core/logging/SafeLogger';

/**
 * One Web editor attachment owns at most one close correction. Native sheets,
 * floating keyboards without an overlap, and untouched documents never arm it.
 * The short settling interval absorbs the two window sources and quick reopens.
 */
const IME_SETTLE_MS: number = 96;
const IME_ATTACH_WINDOW_MS: number = 1500;

export class WebImeRecovery {
  private waitingForHeight: boolean = false;
  private attachedAt: number = 0;
  private overlap: number = 0;
  private pending: boolean = false;
  private timer: number = -1;
  private epoch: number = 0;
  private foreground: boolean = true;
  private resumeEditor: boolean = false;
  private lastClosedAt: number = -1;
  private readonly restore: (imeVp: number) => void;

  constructor(restore: (imeVp: number) => void) {
    this.restore = restore;
  }

  attach(imeVp: number, foreground: boolean): void {
    this.reset();
    this.foreground = foreground;
    this.waitingForHeight = true;
    this.attachedAt = Date.now();
    this.heightChanged(imeVp);
  }

  heightChanged(imeVp: number): void {
    if (!this.waitingForHeight || !Number.isFinite(imeVp) || imeVp < 0) { return; }
    if (imeVp > 0) {
      // An editor using a physical or floating keyboard must not claim a
      // later, unrelated keyboard opened by a native settings sheet.
      if (this.overlap === 0 && Date.now() - this.attachedAt > IME_ATTACH_WINDOW_MS) {
        this.reset();
        return;
      }
      if (this.foreground) { this.resumeEditor = false; }
      if (this.pending) { this.cancelTimer(); }
      // Keep the full height when the IME reports intermediate closing frames.
      this.overlap = this.pending ? imeVp : Math.max(this.overlap, imeVp);
      this.pending = false;
    } else if (this.overlap > 0 && !this.pending) {
      this.pending = true;
      this.schedule();
    }
  }

  setForeground(foreground: boolean): void {
    if (this.foreground === foreground) { return; }
    this.foreground = foreground;
    if (!foreground) {
      // A focused editor can dismiss before the Home transition finishes.
      this.resumeEditor = this.overlap > 0 ||
        (this.lastClosedAt >= 0 && Date.now() - this.lastClosedAt < 500);
      this.cancelTimer();
    } else if (this.resumeEditor && !this.waitingForHeight) {
      // ArkWeb can reopen this same editor without another attach callback.
      this.attach(0, true);
    } else {
      this.schedule();
    }
  }

  reset(): void {
    this.cancelTimer();
    this.waitingForHeight = false;
    this.resumeEditor = false;
    this.lastClosedAt = -1;
    this.overlap = 0;
    this.pending = false;
  }

  private cancelTimer(): void {
    this.epoch++;
    if (this.timer >= 0) {
      clearTimeout(this.timer);
      this.timer = -1;
    }
  }

  private schedule(): void {
    if (!this.foreground || !this.pending || this.timer >= 0) { return; }
    const epoch: number = this.epoch;
    this.timer = setTimeout((): void => {
      if (epoch !== this.epoch) { return; }
      this.timer = -1;
      const overlap: number = this.overlap;
      const resumeEditor: boolean = this.resumeEditor;
      this.reset();
      if (resumeEditor) { this.attach(0, true); }
      this.lastClosedAt = Date.now();
      this.restore(overlap);
    }, IME_SETTLE_MS);
  }
}

/**
 * A site may retain the IME-sized layout even when the visible viewport has
 * returned to normal. Ask the site's own resize handlers to remeasure only
 * when a wide bottom nav still has an IME-sized gap. No DOM writes, focus
 * changes, draft access, scrolling, polling, or permanent page listeners.
 */
export function buildImeLayoutRepair(imeVp: number): string {
  const height: number = Number.isFinite(imeVp) ? Math.max(0, Math.round(imeVp)) : 0;
  return '(function(){try{' +
    'if(window!==window.top||document.hidden||document.fullscreenElement){return;}' +
    'var v=window.visualViewport,h=window.innerHeight,w=window.innerWidth,k=' + height.toString() + ';' +
    'if(!(w>0&&h>0&&k>0)||(v&&(Math.abs(v.scale-1)>0.02||v.height<h-8))){return;}' +
    'var ns=document.getElementsByTagName("nav");' +
    'for(var i=0;i<ns.length&&i<8;i++){' +
      'var r=ns[i].getBoundingClientRect(),gap=h-r.bottom;' +
      'if(r.width<w*0.65||r.height<16||r.bottom<h*0.30||gap<Math.max(64,k*0.45)||gap>k*1.65+48){continue;}' +
      'window.dispatchEvent(new Event("resize"));' +
      'if(v){v.dispatchEvent(new Event("resize"));}return;' +
    '}' +
  '}catch(e){}})();';
}

export function restoreImeViewport(controller: webview.WebviewController, imeVp: number): void {
  // Zero releases any remaining viewport inset and preserves RESIZE_CONTENT
  // on the next edit. Never request an additional non-zero avoidance area.
  try {
    controller.avoidVisibleViewportBottom(0);
  } catch (_err) {
    appLogger.debug('WebImeRecovery', 'Web viewport reset unavailable');
  }
  try {
    controller.runJavaScript(buildImeLayoutRepair(imeVp)).catch((): void => {
      appLogger.debug('WebImeRecovery', 'Web document changed during keyboard dismissal');
    });
  } catch (_err) {
    appLogger.debug('WebImeRecovery', 'Web detached during keyboard dismissal');
  }
}
