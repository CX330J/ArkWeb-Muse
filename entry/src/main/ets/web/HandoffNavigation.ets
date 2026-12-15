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
  private serial: number = 0;
  private refs: WeakMap<Object, number> = new WeakMap<Object, number>();
  private method: string = 'GET';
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

  request(url: string, epoch: number, request?: WebResourceRequest): void {
    const normalized: string = this.documentUrl(url);
    if (!isValidHandoffEpoch(epoch) || epoch < this.epoch || normalized.length === 0) { return; }
    if (request !== undefined && (request === null || typeof request !== 'object')) { return; }
    if (request !== undefined) {
      const seen: number | undefined = this.refs.get(request);
      if (seen !== undefined && seen !== this.serial) { return; }
    }
    const sameDocument: boolean = normalized === this.normalizedTarget;
    if (!sameDocument || this.epoch !== epoch || this.presented) {
      this.serial++;
      this.pendingBegin = (this.pendingBegin && sameDocument) ||
        (this.previous.length > 0 && this.previous === normalized);
      this.presented = false;
      this.method = 'GET';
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

  begin(url: string, epoch: number): void {
    if (!isValidHandoffEpoch(epoch)) { return; }
    if (this.matches(url) && this.epoch === epoch) { this.pendingBegin = false; }
  }

  present(url: string): void {
    if (this.matches(url) && !this.pendingBegin) {
      this.hasContent = true;
      this.presented = true;
    }
  }

  acceptsError(url: string, epoch: number, request?: WebResourceRequest): boolean {
    if (!isValidHandoffEpoch(epoch) ||
      (request !== undefined && (request === null || typeof request !== 'object'))) { return false; }
    const serial: number | undefined = request === undefined ? undefined : this.refs.get(request);
    return (serial === undefined || serial === this.serial) && !this.presented && !this.pendingBegin &&
      this.epoch === epoch && this.matches(url);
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
    this.method = 'GET';
  }
}
