import { NotificationPayload, sanitizeNotificationTargetUrl } from './NotificationModels';

const MAX_PENDING_REPLIES: number = 64;
const PENDING_REPLY_TTL_MS: number = 24 * 60 * 60 * 1000;

/** A navigation event only marks the conversation actually on screen as read. */
export function notificationSessionFromUrl(value: string): string {
  const safe: string = sanitizeNotificationTargetUrl(value);
  if (safe.length === 0) { return ''; }
  const path: RegExpMatchArray | null = safe.match(/\/(?:chats?|threads?)\/([^/?#]+)/);
  const query: RegExpMatchArray | null = safe.match(/[?&](?:session_id|thread_id|conversation_id|chat_id|session|thread|conversation|chat)=([^&#]+)/);
  const match: RegExpMatchArray | null = path !== null ? path : query;
  if (match === null) { return ''; }
  try { return decodeURIComponent(match[1]); } catch (err) { return ''; }
}

export function isViewingReplySession(currentUrl: string, sessionId: string): boolean {
  return sessionId.length > 0 && sessionId === notificationSessionFromUrl(currentUrl);
}

export interface PendingConversationTurn {
  profileId: string;
  sessionId: string;
  requestId: string;
  sentAt: number;
}

/** Native-owned backlog survives SPA route changes without retaining page objects. */
export class ConversationReplies {
  private readonly submissions: Map<string, PendingConversationTurn> = new Map<string, PendingConversationTurn>();
  private readonly pending: Map<string, NotificationPayload> = new Map<string, NotificationPayload>();

  submitted(profileId: string, sessionId: string, requestId: string, nowMs: number): void {
    if (sessionId.length === 0) { return; }
    const turn: PendingConversationTurn = { profileId: profileId, sessionId: sessionId,
      requestId: requestId, sentAt: nowMs };
    this.submissions.set(JSON.stringify([profileId, sessionId, requestId]), turn);
    if (this.submissions.size > MAX_PENDING_REPLIES) {
      const keys: Array<string> = Array.from(this.submissions.keys());
      this.submissions.delete(keys[0]);
    }
  }

  awaiting(profileId: string): Array<PendingConversationTurn> {
    const turns: Array<PendingConversationTurn> = [];
    this.submissions.forEach((turn: PendingConversationTurn): void => {
      if (turn.profileId === profileId && Date.now() - turn.sentAt < PENDING_REPLY_TTL_MS) { turns.push(turn); }
    });
    return turns;
  }

  private key(payload: NotificationPayload): string {
    return JSON.stringify([payload.profileId, payload.sessionId, payload.messageId || payload.eventId]);
  }

  remember(payload: NotificationPayload, nowMs: number = Date.now()): void {
    this.prune(nowMs);
    if (payload.replyComplete === true) {
      const awaiting: Array<PendingConversationTurn> = this.awaiting(payload.profileId);
      const matched: PendingConversationTurn | undefined = awaiting.find((turn: PendingConversationTurn): boolean =>
        turn.sessionId === payload.sessionId);
      if (matched !== undefined) {
        this.submissions.delete(JSON.stringify([matched.profileId, matched.sessionId, matched.requestId]));
      }
    }
    const key: string = this.key(payload);
    const previous: NotificationPayload | undefined = this.pending.get(key);
    if (previous !== undefined && (previous.contentStage === 'replacement' ||
      (previous.contentStage === 'final' && payload.contentStage === 'preview'))) { return; }
    this.pending.set(key, payload);
    if (this.pending.size > MAX_PENDING_REPLIES) {
      const keys: Array<string> = Array.from(this.pending.keys());
      this.pending.delete(keys[0]);
    }
  }

  forProfile(profileId: string, nowMs: number = Date.now()): Array<NotificationPayload> {
    this.prune(nowMs);
    const replies: Array<NotificationPayload> = [];
    this.pending.forEach((payload: NotificationPayload): void => {
      if (payload.profileId === profileId) { replies.push(payload); }
    });
    return replies;
  }

  complete(payload: NotificationPayload): void {
    // An older publish finishing late must not discard a newer final body.
    if (this.pending.get(this.key(payload)) === payload) { this.pending.delete(this.key(payload)); }
  }

  viewed(profileId: string, currentUrl: string): Array<NotificationPayload> {
    const replies: Array<NotificationPayload> = this.forProfile(profileId);
    const viewed: Array<NotificationPayload> = [];
    for (const payload of replies) {
      if (isViewingReplySession(currentUrl, payload.sessionId)) {
        this.complete(payload);
        viewed.push(payload);
      }
    }
    return viewed;
  }

  clear(): void { this.pending.clear(); this.submissions.clear(); }

  private prune(nowMs: number): void {
    const expired: Array<string> = [];
    this.pending.forEach((payload: NotificationPayload, key: string): void => {
      const ageMs: number = nowMs - payload.timestamp;
      if (ageMs < 0 || ageMs >= PENDING_REPLY_TTL_MS) { expired.push(key); }
    });
    for (const key of expired) { this.pending.delete(key); }
  }
}
