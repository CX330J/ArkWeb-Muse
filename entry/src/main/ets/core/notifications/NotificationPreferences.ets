import { CoreServices } from '../CoreServices';
import { PERSONAL_PUSH_MODE } from '../constants/AppConfig';
import { cloudOwnsChat } from './MuseTimer';
import { directPushOwnsChat } from './DirectPushSettings';

export const LOCAL_CHAT_NOTIFICATIONS_KEY: string = 'notifications.localChat.v1';

export type ChatNotificationMode = 'cloud' | 'local' | 'off';

export function localChatNotificationsEnabled(): boolean {
  return !CoreServices.isInitialized ||
    CoreServices.prefs.getString(LOCAL_CHAT_NOTIFICATIONS_KEY, 'on') !== 'off';
}

export function chatNotificationMode(profileId: string): ChatNotificationMode {
  if (directPushOwnsChat(profileId) || (PERSONAL_PUSH_MODE && cloudOwnsChat(profileId))) {
    return 'cloud';
  }
  return localChatNotificationsEnabled() ? 'local' : 'off';
}

export async function saveLocalChatNotifications(enabled: boolean): Promise<void> {
  await CoreServices.prefs.putStringDurable(LOCAL_CHAT_NOTIFICATIONS_KEY, enabled ? 'on' : 'off');
  AppStorage.setOrCreate(LOCAL_CHAT_NOTIFICATIONS_KEY, enabled);
}
