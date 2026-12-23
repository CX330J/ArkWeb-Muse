// One local generation per dispatched document. Never put a navigation tag on the wire.
const MAX_HANDOFF_URL_LENGTH: number = 4096;

/** True only for finite, non-negative integer network epochs. */
export function isValidHandoffEpoch(epoch: number): boolean {
  return Number.isFinite(epoch) && Number.isInteger(epoch) && epoch >= 0 &&
    epoch <= Number.MAX_SAFE_INTEGER;
}

export class HandoffNavigation {
  private target: string = '';
  private normalizedTarget: string = '';
  private epoch: number = -1;
  private previous: string = '';
  private pendingBegin: boolean = false;
  private presented: boolean = false;
  private failed: boolean = false;
  private recoveryPending: boolean = false;
  private serial: number = 0;
  private refs: WeakMap<Object, number> = new WeakMap<Object, number>();
  private method: string = '';
  hasContent: boolean = false;

  private documentUrl(url: string): string {
    if (typeof url !== 'string' || url.length > MAX_HANDOFF_URL_LENGTH) { return ''; }
    for (let i = 0; i < url.length; i++) {
      const code: number = url.charCodeAt(i);
      if (code <= 0x20 || code === 0x7f || code === 0x5c) { return ''; }
    }
    const raw: string = url.trim();
    if (raw.length === 0 || raw.length > MAX_HANDOFF_URL_LENGTH) { return ''; }
    const lower: string = raw.toLowerCase();
    let prefixLength: number = -1;
    if (lower.startsWith('https://')) { prefixLength = 8; }
    else if (lower.startsWith('http://')) { prefixLength = 7; }
    else { return ''; }
    let rest: string = raw.substring(prefixLength);
    const fragment: number = rest.indexOf('#');
    if (fragment >= 0) { rest = rest.substring(0, fragment); }
    if (rest.length === 0) { return ''; }
    let authorityEnd: number = rest.length;
    for (let i = 0; i < rest.length; i++) {
      const ch: string = rest.charAt(i);
      if (ch === '/' || ch === '?') { authorityEnd = i; break; }
    }
    const authority: string = rest.substring(0, authorityEnd).toLowerCase();
    if (authority.length === 0 || authority.indexOf('@') >= 0 || authority.indexOf('\\') >= 0 ||
      authority.indexOf('%') >= 0) { return ''; }
    const colon: number = authority.lastIndexOf(':');
    let host: string = authority;
    if (colon >= 0) {
      const port: string = authority.substring(colon + 1);
      if (port.length === 0 || port.length > 5) { return ''; }
      let portValue: number = 0;
      for (let i = 0; i < port.length; i++) {
        const digit: number = port.charCodeAt(i) - 48;
        if (digit < 0 || digit > 9) { return ''; }
        portValue = portValue * 10 + digit;
      }
      if (portValue < 1 || portValue > 65535) { return ''; }
      host = authority.substring(0, colon);
    }
    if (host.length > 253) { return ''; }
    const labels: Array<string> = host.split('.');
    for (const label of labels) {
      if (label.length === 0 || label.length > 63 || label.startsWith('-') || label.endsWith('-')) {
        return '';
      }
      for (let i = 0; i < label.length; i++) {
        const code: number = label.charCodeAt(i);
        if (!((code >= 0x30 && code <= 0x39) || (code >= 0x61 && code <= 0x7a) || code === 0x2d)) {
          return '';
        }
      }
    }
    const schemePrefix: string = lower.substring(0, prefixLength);
    if (authorityEnd === rest.length) { return schemePrefix + authority + '/'; }
    const tail: string = rest.substring(authorityEnd);
    return tail.startsWith('/') ? schemePrefix + authority + tail : schemePrefix + authority + '/' + tail;
  }

  request(url: string, epoch: number, request?: WebResourceRequest, hostGet: boolean = false): void {
    const normalized: string = this.documentUrl(url);
    if (!isValidHandoffEpoch(epoch) || epoch < this.epoch || normalized.length === 0) { return; }
    if (request !== undefined && (request === null || typeof request !== 'object')) { return; }
    if (request !== undefined) {
      const seen: number | undefined = this.refs.get(request);
      if (seen !== undefined && seen !== this.serial) { return; }
    }
    const sameDocument: boolean = normalized === this.normalizedTarget;
    // A delayed interception must not revive the failed attempt. Explicit
    // host loads own a new revision even when the URL is unchanged.
    if (this.failed && sameDocument && !hostGet) { return; }
    if (!sameDocument || this.epoch !== epoch || this.presented || this.failed || hostGet) {
      this.serial++;
      this.pendingBegin = (this.pendingBegin && sameDocument) ||
        (this.previous.length > 0 && this.previous === normalized);
      this.presented = false;
      this.failed = false;
      this.recoveryPending = false;
      this.method = hostGet ? 'GET' : '';
    }
    this.previous = '';
    this.normalizedTarget = normalized;
    this.target = url;
    this.epoch = epoch;
    if (request !== undefined) {
      this.refs.set(request, this.serial);
      try { this.method = request.getRequestMethod().toUpperCase(); } catch (err) { this.method = ''; }
    }
  }

  requestedUrl(): string { return this.target; }
  revision(): number { return this.serial; }
  canReplay(): boolean { return this.method === 'GET' && this.documentUrl(this.target).length > 0; }

  matches(url: string): boolean {
    const target: string = this.normalizedTarget;
    return target.length > 0 && this.documentUrl(url) === target;
  }

  begin(url: string, epoch: number): boolean {
    if (this.failed || !isValidHandoffEpoch(epoch) || !this.matches(url) || this.epoch !== epoch) { return false; }
    this.pendingBegin = false;
    return true;
  }

  failedDocument(): boolean { return this.failed; }

  // Preserve the URL for a manual retry, but only a known, safe GET can
  // move from a pending timer to a replacement route. Errors are terminal
  // for this revision even if ArkWeb subsequently reports End or FCP.
  failDocument(safeGet: boolean, pending: boolean, request?: WebResourceRequest): void {
    if (request !== undefined) { this.refs.set(request, this.serial); }
    this.failed = true;
    this.hasContent = false;
    if (!safeGet) { this.method = ''; }
    this.recoveryPending = pending && this.canReplay();
  }

  awaitingRecovery(): boolean { return this.failed && this.recoveryPending; }

  ownsRetry(url: string, epoch: number, revision: number): boolean {
    return this.awaitingRecovery() && this.serial === revision && this.epoch === epoch && this.matches(url);
  }

  present(url: string, epoch: number = this.epoch): boolean {
    if (this.failed || this.pendingBegin || this.epoch !== epoch || !this.matches(url)) { return false; }
    this.hasContent = true;
    this.presented = true;
    return true;
  }

  /**
   * Accept a paint/end callback for the current target after a gate epoch
   * advanced or a same-document request left pendingBegin latched.
   */
  presentForCurrentGate(url: string, epoch: number, gateOpen: boolean): boolean {
    if (this.present(url, epoch)) { return true; }
    if (!gateOpen || this.failed || !this.matches(url) || !isValidHandoffEpoch(epoch)) {
      return false;
    }
    this.pendingBegin = false;
    this.epoch = epoch;
    this.hasContent = true;
    this.presented = true;
    return true;
  }

  acceptsError(url: string, epoch: number, request?: WebResourceRequest): boolean {
    if (!isValidHandoffEpoch(epoch) ||
      (request !== undefined && (request === null || typeof request !== 'object'))) { return false; }
    const serial: number | undefined = request === undefined ? undefined : this.refs.get(request);
    // Before the next Begin, only an intercepted request for this revision
    // proves that a second same-URL failure belongs to the replacement.
    return !this.failed && (serial === undefined || serial === this.serial) && !this.presented &&
      (!this.pendingBegin || serial === this.serial) &&
      this.epoch === epoch && this.matches(url);
  }

  /**
   * Re-base the retained document onto the newly reopened gate epoch without
   * dispatching a navigation. A failed revision is never revived here; a
   * stale epoch can never move backwards.
   */
  refreshForGateOpen(epoch: number, gateOpen: boolean): boolean {
    if (!gateOpen || !isValidHandoffEpoch(epoch) || this.normalizedTarget.length === 0 ||
      this.failed || epoch < this.epoch) {
      return false;
    }
    this.pendingBegin = false;
    this.epoch = epoch;
    return true;
  }

  /** A controlled retained-page reload is allowed only for a proven GET. */
  hasSafeReloadMethod(): boolean {
    return this.method === 'GET';
  }

  clear(): void {
    if (this.target.length > 0) { this.previous = this.documentUrl(this.target); }
    this.serial++;
    this.target = '';
    this.normalizedTarget = '';
    this.epoch = -1;
    this.hasContent = false;
    this.presented = false;
    this.pendingBegin = false;
    this.failed = false;
    this.recoveryPending = false;
    this.method = '';
  }
}
