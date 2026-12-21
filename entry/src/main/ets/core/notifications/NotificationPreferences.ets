import { CoreServices } from '../CoreServices';

export const LOCAL_CHAT_NOTIFICATIONS_KEY: string = 'notifications.localChat.v1';

export type ChatNotificationMode = 'cloud' | 'local' | 'off';

export function localChatNotificationsEnabled(): boolean {
  return !CoreServices.isInitialized ||
    CoreServices.prefs.getString(LOCAL_CHAT_NOTIFICATIONS_KEY, 'on') !== 'off';
}

export function chatNotificationMode(profileId: string): ChatNotificationMode {
  return localChatNotificationsEnabled() ? 'local' : 'off';
}

export async function saveLocalChatNotifications(enabled: boolean): Promise<void> {
  await CoreServices.prefs.putStringDurable(LOCAL_CHAT_NOTIFICATIONS_KEY, enabled ? 'on' : 'off');
  AppStorage.setOrCreate(LOCAL_CHAT_NOTIFICATIONS_KEY, enabled);
}
