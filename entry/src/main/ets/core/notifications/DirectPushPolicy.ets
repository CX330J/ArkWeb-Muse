import { NotificationRoute } from './NotificationModels';

export const DIRECT_PUSH_STATE_KEY: string = 'notifications.directPush.state.v1';
export const DIRECT_PUSH_PENDING_KEY: string = 'notifications.directPush.pending.v1';
export const DIRECT_PUSH_REVISION: string = 'notifications.directPush.revision.v1';
export const DIRECT_PUSH_ACTION: string = 'cloud-chat';
export const DIRECT_PUSH_CHANNEL_PREFIX: string = 'arkweb.muse.direct.v1.';

export interface DirectPushState {
  profileId: string;
  pushProfileId: string;
}

export function emptyDirectPushState(): DirectPushState {
  return { profileId: '', pushProfileId: '' };
}

export function validDirectPushProfile(profileId: string): boolean {
  return /^[A-Za-z0-9_-]{1,128}$/.test(profileId);
}

export function parseDirectPushState(raw: string): DirectPushState {
  if (raw.length === 0 || raw.length > 1024) { return emptyDirectPushState(); }
  try {
    const state: DirectPushState = JSON.parse(raw);
    if (state !== null && typeof state.profileId === 'string' &&
      typeof state.pushProfileId === 'string' && validDirectPushProfile(state.profileId) &&
      /^arkweb\.muse\.direct\.v1\.[a-f0-9]{32}$/.test(state.pushProfileId)) {
      return { profileId: state.profileId, pushProfileId: state.pushProfileId };
    }
  } catch (err) {}
  return emptyDirectPushState();
}

/** Cloud senders may address only a complete account + canonical conversation. */
export function validDirectPushRoute(route: NotificationRoute): boolean {
  if (route.action !== DIRECT_PUSH_ACTION || !validDirectPushProfile(route.profileId)) { return false; }
  if (route.mainConversation === true) {
    return route.sessionId === '' && route.url === 'https://muse.ai/';
  }
  if (!/^[A-Za-z0-9_-][A-Za-z0-9._~-]{0,127}$/.test(route.sessionId)) { return false; }
  return route.url === 'https://muse.ai/thread/' + route.sessionId;
}
