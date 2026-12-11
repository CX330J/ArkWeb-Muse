import { NotificationPayload, sanitizeNotificationTargetUrl } from './NotificationModels';

export const PUSH_PRESENCE_INTERVAL_MS: number = 30000;
export const PUSH_PRESENCE_TTL_SECONDS: number = 90;
export const PUSH_LOCAL_CLAIM_TTL_SECONDS: number = 15;
const ROUTING_ID: RegExp = /^[A-Za-z0-9._:-]{1,128}$/;

export interface PushHandledReply {
  conversationId: string;
  replyId: string;
}

export interface PushPresenceUpdate {
  leaseId: string;
  ttlSeconds: number;
  handled?: PushHandledReply;
}

export interface PushConversationRoute {
  conversationId: string;
  url: string;
}

export interface PushLocalClaimUpdate {
  leaseId: string;
  conversationId: string;
  replyId: string;
  ttlSeconds: number;
}

/** A failed or stale native publication releases its reservation for the cloud retry. */
export async function publishClaimedReply(claim: () => Promise<boolean>, isCurrent: () => boolean,
  publish: () => Promise<boolean>, release: () => Promise<void>): Promise<boolean> {
  if (!await claim()) { return false; }
  try {
    if (!isCurrent()) {
      await release();
      return false;
    }
    const published: boolean = await publish();
    if (!published) { await release(); }
    return published;
  } catch (err) {
    await release();
    if (err instanceof Error) { throw err; }
    throw new Error('Native notification publication failed');
  }
}

/** Only protocol message ids qualify; legacy notification tags never acknowledge a reply. */
export function handledReplyForPayload(payload: NotificationPayload): PushHandledReply | null {
  const reply: PushHandledReply | null = claimableReplyForPayload(payload);
  if (reply === null) { return null; }
  if (payload.replyComplete === false) { return null; }
  if (payload.replyComplete !== true && !payload.cloudReceipt && payload.contentStage !== 'final' &&
    payload.contentStage !== 'replacement') {
    return null;
  }
  return reply;
}

/** Preview and final publications share the protocol id and the same local reservation. */
export function claimableReplyForPayload(payload: NotificationPayload): PushHandledReply | null {
  if (payload.kind !== 'chat' || payload.source !== 'websocket' ||
    !ROUTING_ID.test(payload.sessionId) || !ROUTING_ID.test(payload.messageId)) {
    return null;
  }
  if (!payload.eventId.startsWith('ws:delta.message_done:') &&
    !payload.eventId.startsWith('ws:message.assistant:')) {
    return null;
  }
  const handled: PushHandledReply = { conversationId: payload.sessionId, replyId: payload.messageId };
  return handled;
}

/** Derive a conversation only from an exact page route, never by rewriting an unrelated URL. */
export function pushConversationRoute(rawUrl: string, sessionId: string = ''): PushConversationRoute | null {
  const url: string = sanitizeNotificationTargetUrl(rawUrl);
  const origin: RegExpMatchArray | null = url.match(/^https:\/\/(?:muse\.ai|www\.muse\.ai|app\.muse\.ai)(\/[^?#]*)?(?:\?([^#]*))?(?:#(\/.*))?$/);
  if (origin === null) {
    return null;
  }
  const path: string = origin[3] ?? origin[1] ?? '/';
  const side: RegExpMatchArray | null = path.match(/^\/(?:chat|chats|conversation|conversations|thread|threads)\/([A-Za-z0-9._:-]{1,128})\/?$/);
  let id: string = side === null ? '' : side[1];
  const query: string = origin[2] ?? '';
  if (query.length > 0) {
    const pairs: Array<string> = query.split('&');
    for (const pair of pairs) {
      const equal: number = pair.indexOf('=');
      const key: string = equal < 0 ? '' : pair.substring(0, equal);
      const value: string = equal < 0 ? '' : pair.substring(equal + 1);
      if (/^(?:session|session_id|sessionId|chat|chat_id|chatId|thread|thread_id|threadId|conversation|conversation_id|conversationId)$/.test(key) &&
        ROUTING_ID.test(value)) {
        if (id.length > 0 && id !== value) { return null; }
        id = value;
      }
    }
  }
  if (id.length === 0 && /^(?:\/|\/chat\/?|\/chats\/?)$/.test(path)) {
    id = 'main';
  }
  if (!ROUTING_ID.test(id) || (sessionId.length > 0 && id !== 'main' && id !== sessionId)) {
    return null;
  }
  const route: PushConversationRoute = { conversationId: id, url: url };
  return route;
}
