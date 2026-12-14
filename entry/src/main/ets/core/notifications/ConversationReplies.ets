import { NotificationPayload, sanitizeNotificationTargetUrl } from './NotificationModels';

const MAX_PENDING_REPLIES: number = 64;
const MAX_COMPLETED_IDENTITIES: number = MAX_PENDING_REPLIES * 2;
const MAX_READ_REPLIES: number = 512;
const MAX_COMPLETED_SUBMISSIONS: number = 512;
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

export function isViewingReplySession(currentUrl: string, sessionId: string,
  mainConversation: boolean = false): boolean {
  if (mainConversation && sessionId.length > 0) {
    const safe: string = sanitizeNotificationTargetUrl(currentUrl);
    return /^https:\/\/[^/?#]+\/(?:chat\/?)?$/.test(safe);
  }
  return sessionId.length > 0 && sessionId === notificationSessionFromUrl(currentUrl);
}

export interface PendingConversationTurn {
  profileId: string;
  sessionId: string;
  requestId: string;
  sentAt: number;
}

interface DeliveredConversationReply {
  profileId: string;
  sessionId: string;
  messageId: string;
  mainConversation: boolean;
  deliveredAt: number;
}

/** Native-owned backlog survives SPA route changes without retaining page objects. */
export class ConversationReplies {
  private readonly submissions: Map<string, PendingConversationTurn> = new Map<string, PendingConversationTurn>();
  private readonly pending: Map<string, NotificationPayload> = new Map<string, NotificationPayload>();
  private readonly completedIdentities: Map<string, number> = new Map<string, number>();
  private readonly completedSubmissions: Map<string, number> = new Map<string, number>();
  private readonly readReplies: Map<string, number> = new Map<string, number>();
  private readonly deliveredReplies: Map<string, DeliveredConversationReply> =
    new Map<string, DeliveredConversationReply>();

  submitted(profileId: string, sessionId: string, requestId: string, nowMs: number): void {
    this.prune(nowMs);
    if (sessionId.length === 0) { return; }
    const key: string = JSON.stringify([profileId, sessionId, requestId]);
    if (this.submissions.has(key) || this.completedSubmissions.has(key)) { return; }
    const turn: PendingConversationTurn = { profileId: profileId, sessionId: sessionId,
      requestId: requestId, sentAt: nowMs };
    this.submissions.set(key, turn);
    if (this.submissions.size > MAX_PENDING_REPLIES) {
      const keys: Array<string> = Array.from(this.submissions.keys());
      this.submissions.delete(keys[0]);
    }
  }

  awaiting(profileId: string, nowMs: number = Date.now()): Array<PendingConversationTurn> {
    this.prune(nowMs);
    const turns: Array<PendingConversationTurn> = [];
    this.submissions.forEach((turn: PendingConversationTurn): void => {
      if (turn.profileId === profileId) { turns.push(turn); }
    });
    return turns;
  }

  private key(payload: NotificationPayload): string {
    if (payload.kind !== 'chat') {
      return JSON.stringify([payload.profileId, payload.kind, payload.sessionId, payload.messageId || payload.eventId]);
    }
    return JSON.stringify([payload.profileId, payload.sessionId, payload.messageId || payload.eventId]);
  }

  /** A read reply keeps its message identity across foreground and route changes. */
  markRead(payload: NotificationPayload, nowMs: number = Date.now()): void {
    this.prune(nowMs);
    if (payload.kind !== 'chat' || payload.sessionId.length === 0 || payload.messageId.length === 0) { return; }
    const key: string = JSON.stringify([payload.profileId, payload.sessionId, payload.messageId]);
    this.markReadKey(key, nowMs);
    this.pending.delete(this.key(payload));
  }

  private markReadKey(key: string, nowMs: number): void {
    this.deliveredReplies.delete(key);
    this.readReplies.delete(key);
    this.readReplies.set(key, nowMs);
    while (this.readReplies.size > MAX_READ_REPLIES) {
      const keys: Array<string> = Array.from(this.readReplies.keys());
      this.readReplies.delete(keys[0]);
    }
  }

  wasRead(payload: NotificationPayload, nowMs: number = Date.now()): boolean {
    this.prune(nowMs);
    return payload.kind === 'chat' && payload.messageId.length > 0 && this.readReplies.has(
      JSON.stringify([payload.profileId, payload.sessionId, payload.messageId]));
  }

  /** Finish a turn independently of whether its notification will be displayed. */
  replyCompleted(payload: NotificationPayload, nowMs: number = Date.now()): void {
    this.prune(nowMs);
    if (payload.replyComplete !== true || payload.kind !== 'chat' || payload.sessionId.length === 0) { return; }
    const identities: Array<string> = [];
    if (payload.messageId.length > 0) {
      identities.push(JSON.stringify([payload.profileId, payload.sessionId, 'message', payload.messageId]));
    }
    if (payload.eventId.length > 0) {
      identities.push(JSON.stringify([payload.profileId, payload.sessionId, 'event', payload.eventId]));
    }
    if (identities.length === 0) { return; }
    const duplicate: boolean = identities.some((identity: string): boolean => this.completedIdentities.has(identity));
    for (const identity of identities) {
      this.completedIdentities.delete(identity);
      this.completedIdentities.set(identity, nowMs);
    }
    while (this.completedIdentities.size > MAX_COMPLETED_IDENTITIES) {
      const keys: Array<string> = Array.from(this.completedIdentities.keys());
      this.completedIdentities.delete(keys[0]);
    }
    if (duplicate) { return; }
    const awaiting: Array<PendingConversationTurn> = this.awaiting(payload.profileId, nowMs);
    const matched: PendingConversationTurn | undefined = awaiting.find((turn: PendingConversationTurn): boolean =>
      turn.sessionId === payload.sessionId);
    if (matched !== undefined) {
      const key: string = JSON.stringify([matched.profileId, matched.sessionId, matched.requestId]);
      this.submissions.delete(key);
      this.completedSubmissions.set(key, nowMs);
      while (this.completedSubmissions.size > MAX_COMPLETED_SUBMISSIONS) {
        const keys: Array<string> = Array.from(this.completedSubmissions.keys());
        this.completedSubmissions.delete(keys[0]);
      }
    }
  }

  remember(payload: NotificationPayload, nowMs: number = Date.now()): void {
    this.replyCompleted(payload, nowMs);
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

  complete(payload: NotificationPayload, nowMs: number = Date.now()): void {
    // Publication removes retry content, while ids remain available for a later read.
    if (payload.kind === 'chat' && payload.sessionId.length > 0 && payload.messageId.length > 0 &&
      !this.wasRead(payload, nowMs)) {
      const identity: DeliveredConversationReply = {
        profileId: payload.profileId, sessionId: payload.sessionId, messageId: payload.messageId,
        mainConversation: payload.mainConversation === true, deliveredAt: nowMs
      };
      const key: string = this.key(payload);
      this.deliveredReplies.delete(key);
      this.deliveredReplies.set(key, identity);
      while (this.deliveredReplies.size > MAX_READ_REPLIES) {
        const keys: Array<string> = Array.from(this.deliveredReplies.keys());
        this.deliveredReplies.delete(keys[0]);
      }
    }
    // An older publish finishing late must not discard a newer final body.
    if (this.pending.get(this.key(payload)) === payload) { this.pending.delete(this.key(payload)); }
  }

  viewed(profileId: string, currentUrl: string): Array<NotificationPayload> {
    const replies: Array<NotificationPayload> = this.forProfile(profileId);
    const viewed: Array<NotificationPayload> = [];
    for (const payload of replies) {
      if (isViewingReplySession(currentUrl, payload.sessionId, payload.mainConversation === true)) {
        this.markRead(payload);
        this.complete(payload);
        viewed.push(payload);
      }
    }
    const nowMs: number = Date.now();
    this.deliveredReplies.forEach((identity: DeliveredConversationReply, key: string): void => {
      if (identity.profileId === profileId &&
        isViewingReplySession(currentUrl, identity.sessionId, identity.mainConversation)) {
        this.markReadKey(key, nowMs);
      }
    });
    return viewed;
  }

  clear(): void {
    this.pending.clear(); this.submissions.clear(); this.completedIdentities.clear();
    this.completedSubmissions.clear();
    this.readReplies.clear(); this.deliveredReplies.clear();
  }

  private prune(nowMs: number): void {
    const expired: Array<string> = [];
    this.pending.forEach((payload: NotificationPayload, key: string): void => {
      const ageMs: number = nowMs - payload.timestamp;
      if (!Number.isFinite(ageMs) || ageMs < 0 || ageMs >= PENDING_REPLY_TTL_MS) { expired.push(key); }
    });
    for (const key of expired) { this.pending.delete(key); }
    const expiredTurns: Array<string> = [];
    this.submissions.forEach((turn: PendingConversationTurn, key: string): void => {
      const ageMs: number = nowMs - turn.sentAt;
      if (!Number.isFinite(ageMs) || ageMs < 0 || ageMs >= PENDING_REPLY_TTL_MS) { expiredTurns.push(key); }
    });
    for (const key of expiredTurns) { this.submissions.delete(key); }
    const expiredCompletions: Array<string> = [];
    this.completedIdentities.forEach((completedAt: number, key: string): void => {
      const ageMs: number = nowMs - completedAt;
      if (!Number.isFinite(ageMs) || ageMs < 0 || ageMs >= PENDING_REPLY_TTL_MS) { expiredCompletions.push(key); }
    });
    for (const key of expiredCompletions) { this.completedIdentities.delete(key); }
    const expiredSubmissions: Array<string> = [];
    this.completedSubmissions.forEach((completedAt: number, key: string): void => {
      const ageMs: number = nowMs - completedAt;
      if (!Number.isFinite(ageMs) || ageMs < 0 || ageMs >= PENDING_REPLY_TTL_MS) { expiredSubmissions.push(key); }
    });
    for (const key of expiredSubmissions) { this.completedSubmissions.delete(key); }
    const expiredRead: Array<string> = [];
    this.readReplies.forEach((readAt: number, key: string): void => {
      const ageMs: number = nowMs - readAt;
      if (!Number.isFinite(ageMs) || ageMs < 0 || ageMs >= PENDING_REPLY_TTL_MS) { expiredRead.push(key); }
    });
    for (const key of expiredRead) { this.readReplies.delete(key); }
    const expiredDelivered: Array<string> = [];
    this.deliveredReplies.forEach((identity: DeliveredConversationReply, key: string): void => {
      const ageMs: number = nowMs - identity.deliveredAt;
      if (!Number.isFinite(ageMs) || ageMs < 0 || ageMs >= PENDING_REPLY_TTL_MS) { expiredDelivered.push(key); }
    });
    for (const key of expiredDelivered) { this.deliveredReplies.delete(key); }
  }
}
