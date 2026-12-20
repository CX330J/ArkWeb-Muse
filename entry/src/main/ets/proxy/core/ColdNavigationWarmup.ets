/** Owns one speculative first document while an independent native HTTPS
 * request proves the selected proxy. Page callbacks never approve a route. */
export interface ColdNavigationHost {
  available: () => boolean;
  start: (ticket: number) => boolean;
  cancel: (ticket: number) => void;
}

export class ColdNavigationWarmup {
  private host: ColdNavigationHost | null = null;
  private activeHost: ColdNavigationHost | null = null;
  private sequence: number = 0;
  private active: number = 0;
  private current: () => boolean = (): boolean => false;

  register(host: ColdNavigationHost): () => void {
    this.abort();
    this.host = host;
    return (): void => {
      if (this.host !== host) { return; }
      this.abort();
      this.host = null;
    };
  }

  available(): boolean {
    return this.active === 0 && this.host !== null && this.host.available();
  }

  start(current: () => boolean): number {
    const host: ColdNavigationHost | null = this.host;
    if (host === null || !this.available() || !current()) { return 0; }
    const ticket: number = ++this.sequence;
    this.active = ticket;
    this.activeHost = host;
    this.current = current;
    try {
      if (host.start(ticket) && this.owns(ticket)) { return ticket; }
    } catch (_) {}
    this.abort();
    return 0;
  }

  owns(ticket: number): boolean {
    return ticket > 0 && ticket === this.active && this.current();
  }

  commit(ticket: number): boolean {
    if (!this.owns(ticket)) { return false; }
    this.active = 0;
    this.activeHost = null;
    this.current = (): boolean => false;
    return true;
  }

  abort(): void {
    const host: ColdNavigationHost | null = this.activeHost;
    const ticket: number = this.active;
    this.active = 0;
    this.activeHost = null;
    this.current = (): boolean => false;
    if (host !== null) { host.cancel(ticket); }
  }
}

export const coldNavigationWarmup: ColdNavigationWarmup = new ColdNavigationWarmup();
