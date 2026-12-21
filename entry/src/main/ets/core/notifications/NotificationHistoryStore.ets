import { CoreServices } from '../CoreServices';

export interface NotificationHistoryItem {
  id: string;
  title: string;
  body: string;
  threadId: string;
  timestamp: number;
}

const HISTORY_KEY: string = 'cloud_notification_history_v1';
const MAX_HISTORY_ITEMS: number = 50;
const MAX_TITLE_LENGTH: number = 120;
const MAX_BODY_LENGTH: number = 180;
const MAX_THREAD_ID_LENGTH: number = 128;

let cachedHistory: Array<NotificationHistoryItem> | null = null;
let writeTail: Promise<void> = Promise.resolve();

function cleanText(value: string, maximum: number): string {
  const normalized: string = value.replace(/[\r\n\t]+/g, ' ').trim();
  return normalized.length > maximum ? normalized.slice(0, maximum - 1) + '…' : normalized;
}

function normalizeItem(item: NotificationHistoryItem): NotificationHistoryItem | null {
  if (typeof item.id !== 'string' || typeof item.title !== 'string' ||
    typeof item.body !== 'string' || typeof item.threadId !== 'string' ||
    typeof item.timestamp !== 'number' || !Number.isFinite(item.timestamp) || item.timestamp <= 0) {
    return null;
  }
  return {
    id: cleanText(item.id, 180),
    title: cleanText(item.title, MAX_TITLE_LENGTH),
    body: cleanText(item.body, MAX_BODY_LENGTH),
    threadId: cleanText(item.threadId, MAX_THREAD_ID_LENGTH),
    timestamp: Math.floor(item.timestamp)
  };
}

function readHistory(): Array<NotificationHistoryItem> {
  const raw: string = CoreServices.prefs.getString(HISTORY_KEY, '');
  if (raw.length === 0) {
    return [];
  }
  try {
    const parsed: Array<NotificationHistoryItem> = JSON.parse(raw);
    const result: Array<NotificationHistoryItem> = [];
    parsed.forEach((item: NotificationHistoryItem): void => {
      const normalized: NotificationHistoryItem | null = normalizeItem(item);
      if (normalized !== null) {
        result.push(normalized);
      }
    });
    return result.slice(0, MAX_HISTORY_ITEMS);
  } catch (err) {
    return [];
  }
}

function copyHistory(items: Array<NotificationHistoryItem>): Array<NotificationHistoryItem> {
  return items.map((item: NotificationHistoryItem): NotificationHistoryItem => ({
    id: item.id,
    title: item.title,
    body: item.body,
    threadId: item.threadId,
    timestamp: item.timestamp
  }));
}

function ensureLoaded(): Array<NotificationHistoryItem> {
  if (cachedHistory === null) {
    cachedHistory = readHistory();
  }
  return cachedHistory;
}

async function persist(items: Array<NotificationHistoryItem>): Promise<void> {
  const serialized: string = JSON.stringify(items.slice(0, MAX_HISTORY_ITEMS));
  const operation: Promise<void> = writeTail.then(async (): Promise<void> => {
    await CoreServices.prefs.putStringDurable(HISTORY_KEY, serialized);
  });
  writeTail = operation.catch((): void => {});
  await operation;
}

export function loadNotificationHistory(): Array<NotificationHistoryItem> {
  cachedHistory = readHistory();
  return copyHistory(cachedHistory);
}

export function getNotificationHistory(): Array<NotificationHistoryItem> {
  return copyHistory(ensureLoaded());
}

export function recordNotificationHistory(title: string, body: string, threadId: string,
  timestamp: number = Date.now()): Promise<void> {
  const safeTimestamp: number = Number.isFinite(timestamp) && timestamp > 0 ? Math.floor(timestamp) : Date.now();
  const safeTitle: string = cleanText(title, MAX_TITLE_LENGTH);
  const safeBody: string = cleanText(body, MAX_BODY_LENGTH);
  const safeThreadId: string = cleanText(threadId, MAX_THREAD_ID_LENGTH);
  const item: NotificationHistoryItem = {
    id: safeTimestamp.toString() + ':' + safeThreadId + ':' + safeTitle,
    title: safeTitle.length > 0 ? safeTitle : '后台推送',
    body: safeBody,
    threadId: safeThreadId,
    timestamp: safeTimestamp
  };
  const current: Array<NotificationHistoryItem> = ensureLoaded();
  const next: Array<NotificationHistoryItem> = [item];
  current.forEach((existing: NotificationHistoryItem): void => {
    if (existing.id !== item.id) {
      next.push(existing);
    }
  });
  cachedHistory = next.slice(0, MAX_HISTORY_ITEMS);
  return persist(cachedHistory);
}

export function clearNotificationHistory(): Promise<void> {
  cachedHistory = [];
  return persist(cachedHistory);
}
