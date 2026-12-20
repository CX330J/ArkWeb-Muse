import { FrameCallback } from '@kit.ArkUI';

/** Startup token work is deferred until the first content frame is ready. */
export function shouldStartPushTokenRequest(supported: boolean, firstFrameReady: boolean,
  inFlight: boolean): boolean {
  return supported && firstFrameReady && !inFlight;
}

export function maskPushToken(token: string): string {
  if (token.length === 0) { return '尚未获取'; }
  if (token.length <= 8) { return '••••'; }
  return '••••' + token.slice(token.length - 4);
}
/** Run once after a rendered frame, during idle time. */
export class PushTokenFrameCallback extends FrameCallback {
  private delivered: boolean = false;
  private readonly task: () => void;
  constructor(task: () => void) {
    super();
    this.task = task;
  }
  onIdle(_timeLeftInNano: number): void {
    if (this.delivered) { return; }
    this.delivered = true;
    this.task();
  }
}
