/** One main-frame navigation and the document that is still visible underneath it. */
export class HandoffNavigation {
  private target: string = '';
  private epoch: number = -1;
  hasContent: boolean = false;

  private documentUrl(url: string): string {
    if (!url.startsWith('https://') && !url.startsWith('http://')) {
      return '';
    }
    const fragment: number = url.indexOf('#');
    return fragment < 0 ? url : url.substring(0, fragment);
  }

  request(url: string, epoch: number): void {
    this.target = url;
    this.epoch = epoch;
  }

  requestedUrl(): string {
    return this.target;
  }

  matches(url: string): boolean {
    const targetDocument: string = this.documentUrl(this.target);
    return targetDocument.length > 0 && this.documentUrl(url) === targetDocument;
  }

  present(url: string): void {
    if (this.matches(url)) {
      this.hasContent = true;
    }
  }

  acceptsError(url: string, epoch: number): boolean {
    return this.epoch === epoch && this.matches(url);
  }

  clear(): void {
    this.target = '';
    this.epoch = -1;
    this.hasContent = false;
  }
}
