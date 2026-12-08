/**
 * FrameRateHelper.ets — SDK-26 verified 120 Hz frame-rate primitives.
 *
 * Two building blocks, both deliberately small:
 *   1. `FRAME_RATE_120HZ` + `animateAt120Hz()` — every explicit ArkUI
 *      animation requests the locked `{ expected: 120, min: 60, max: 120 }`
 *      range, so sheets / drawers / tab switches render on the 120 Hz vsync
 *      pipeline on 120 Hz panels and degrade cleanly on 60 Hz panels.
 *   2. `DisplaySync120HzBooster` — a lifecycle-safe `displaySync` burst
 *      controller for continuous scroll / drag gestures. `boostFor(ms)`
 *      starts a 120 Hz frame pump and re-arms its idle timeout on every
 *      gesture tick; when the gesture stops the pump tears itself down and
 *      the compositor immediately relaxes to its idle frame rate.
 *
 * SDK verification (HarmonyOS 6 / API 26):
 *   - `ExpectedFrameRateRange { min, max, expected }` — global, since 11.
 *   - `AnimateParam.expectedFrameRateRange` — global, since 11.
 *   - `displaySync.create() / setExpectedFrameRateRange() / on('frame') /
 *     off('frame') / start() / stop()` — @ohos.graphics.displaySync, since 11.
 *
 * Everything except the booster's frame pump is pure and unit-testable.
 */

import { displaySync } from '@kit.ArkGraphics2D';
import { UIContext } from '@kit.ArkUI';

/**
 * Locked 120 Hz request: render at 120 fps, never below 60 fps, never above
 * 120 fps. This is the canonical range for every explicit ArkUI animation in
 * the app.
 */
export const FRAME_RATE_120HZ: ExpectedFrameRateRange = {
  expected: 120,
  min: 60,
  max: 120
};

/** Lower bound for `animateAt120Hz` durations (0 = apply immediately). */
export const MIN_ANIMATION_DURATION_MS: number = 0;

/** Upper bound so a hostile duration can never pin the animator forever. */
export const MAX_ANIMATION_DURATION_MS: number = 60000;

/** Shortest display-sync burst — one 120 Hz frame period. */
export const MIN_BOOST_DURATION_MS: number = 16;

/** Longest display-sync burst before the idle timeout force-relaxes. */
export const MAX_BOOST_DURATION_MS: number = 60000;

/** Clamps a finite duration into [minValue, maxValue]; NaN/Infinity → min. */
function clampDurationMs(value: number, minValue: number, maxValue: number): number {
  if (!isFinite(value)) {
    return minValue;
  }
  if (value < minValue) {
    return minValue;
  }
  if (value > maxValue) {
    return maxValue;
  }
  return value;
}

/** Rounds and clamps an animation duration to [0, 60000] ms. */
export function sanitizeAnimationDurationMs(durationMs: number): number {
  return Math.round(clampDurationMs(durationMs, MIN_ANIMATION_DURATION_MS,
    MAX_ANIMATION_DURATION_MS));
}

/** Rounds and clamps a display-sync burst to [16, 60000] ms. */
export function sanitizeBoostDurationMs(durationMs: number): number {
  return Math.round(clampDurationMs(durationMs, MIN_BOOST_DURATION_MS,
    MAX_BOOST_DURATION_MS));
}

/** True when a frame-rate range is finite, ordered and internally consistent. */
export function isValidFrameRateRange(range: ExpectedFrameRateRange): boolean {
  if (!isFinite(range.min) || !isFinite(range.max) || !isFinite(range.expected)) {
    return false;
  }
  if (range.min < 0 || range.max < range.min) {
    return false;
  }
  return range.expected >= range.min && range.expected <= range.max;
}

/**
 * Runs one state mutation inside a 120 Hz `animateTo`.
 *
 * The `update` callback is invoked synchronously by `animateTo`, so the
 * visual state changes on the SAME tap frame (zero tap delay); the 120 Hz
 * range only tells the render pipeline how fast to interpolate it.
 *
 * Safe fallback: if `animateTo` rejects the parameters (or the UIContext is
 * already detached), `update` still runs exactly once so the UI can never be
 * left in a stale state.
 */
export function animateAt120Hz(uiContext: UIContext, durationMs: number,
  curve: ICurve, update: () => void): void {
  const safeDuration: number = sanitizeAnimationDurationMs(durationMs);
  if (safeDuration <= 0) {
    update();
    return;
  }
  let applied: boolean = false;
  try {
    uiContext.animateTo({
      duration: safeDuration,
      curve: curve,
      expectedFrameRateRange: FRAME_RATE_120HZ
    }, (): void => {
      applied = true;
      update();
    });
  } catch (err) {
    // AnimateParam rejected (detached context / invalid curve): never leave
    // the state half-applied.
    if (!applied) {
      update();
    }
  }
}

/** Optional per-frame observer: receives the current frame timestamp (ns). */
export type DisplaySyncFrameListener = (timestampNanos: number) => void;

/**
 * Lifecycle-safe 120 Hz `displaySync` burst controller.
 *
 * Typical gesture usage:
 *   `onTouch` / `onScroll` → `booster.boostFor(120)`
 *   gesture end / page hide  → `booster.stop()` (idle timeout does it anyway)
 *   component unmount        → `booster.dispose()`
 *
 * Every `boostFor()` call re-arms the idle timeout, so a continuous gesture
 * keeps the 120 Hz pump alive while a single stray event relaxes after the
 * requested window. `stop()` is idempotent; `dispose()` permanently disables
 * the booster so a late async continuation cannot restart the pump.
 */
export class DisplaySync120HzBooster {
  private instance: displaySync.DisplaySync | null = null;
  private idleTimer: number = -1;
  private running: boolean = false;
  private disposed: boolean = false;
  private frameListener: DisplaySyncFrameListener | null = null;

  /** Stable arrow handler so `off('frame', handler)` matches `on(...)`. */
  private readonly frameHandler: (info: displaySync.IntervalInfo) => void =
    (info: displaySync.IntervalInfo): void => {
      const listener: DisplaySyncFrameListener | null = this.frameListener;
      if (!this.disposed && listener !== null) {
        listener(info.timestamp);
      }
    };

  constructor(frameListener?: DisplaySyncFrameListener) {
    this.frameListener = frameListener === undefined ? null : frameListener;
  }

  /** True while the 120 Hz pump is started. */
  isRunning(): boolean {
    return this.running;
  }

  /** True after `dispose()` — the booster can never start again. */
  isDisposed(): boolean {
    return this.disposed;
  }

  /**
   * Requests a locked 120 Hz burst for `durationMs`, restarting the pump if
   * it had already relaxed. Re-entrant and safe to call on every gesture
   * event: each call simply extends the idle window.
   */
  boostFor(durationMs: number): void {
    if (this.disposed) {
      return;
    }
    if (!this.ensureRunning()) {
      return;
    }
    this.armIdleTimer(sanitizeBoostDurationMs(durationMs));
  }

  /** Stops the pump and relaxes to the compositor's idle frame rate. */
  stop(): void {
    this.clearIdleTimer();
    const instance: displaySync.DisplaySync | null = this.instance;
    this.instance = null;
    this.running = false;
    if (instance === null) {
      return;
    }
    try {
      instance.off('frame', this.frameHandler);
    } catch (err) {
      // Already detached — nothing to unsubscribe.
    }
    try {
      instance.stop();
    } catch (err) {
      // Already stopped — idempotent by contract.
    }
  }

  /** Permanent teardown for `aboutToDisappear()`. Idempotent. */
  dispose(): void {
    if (this.disposed) {
      return;
    }
    this.disposed = true;
    this.frameListener = null;
    this.stop();
  }

  /** Creates + starts the displaySync pump on first use. */
  private ensureRunning(): boolean {
    if (this.running && this.instance !== null) {
      return true;
    }
    let created: displaySync.DisplaySync | null = null;
    try {
      created = displaySync.create();
      created.setExpectedFrameRateRange(FRAME_RATE_120HZ);
      created.on('frame', this.frameHandler);
      created.start();
      this.instance = created;
      this.running = true;
      return true;
    } catch (err) {
      // displaySync unavailable / rejected the range: stay on the default
      // frame rate instead of throwing into the gesture handler.
      if (created !== null) {
        try {
          created.off('frame', this.frameHandler);
        } catch (offErr) {
          // Not subscribed yet.
        }
        try {
          created.stop();
        } catch (stopErr) {
          // Never started.
        }
      }
      this.instance = null;
      this.running = false;
      return false;
    }
  }

  /** (Re-)arms the automatic idle timeout that relaxes the pump. */
  private armIdleTimer(durationMs: number): void {
    this.clearIdleTimer();
    this.idleTimer = setTimeout((): void => {
      this.idleTimer = -1;
      this.stop();
    }, durationMs);
  }

  private clearIdleTimer(): void {
    if (this.idleTimer !== -1) {
      clearTimeout(this.idleTimer);
      this.idleTimer = -1;
    }
  }
}
