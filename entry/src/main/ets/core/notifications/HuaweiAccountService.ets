import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import lazy { authentication } from '@kit.AccountKit';
import { CoreServices } from '../CoreServices';
import { CLOUD_SERVICES_ENABLED } from '../constants/AppConfig';

const AUTH_CAPABILITY: string = 'SystemCapability.AuthenticationServices.HuaweiID.Auth';
const AUTH_CHECKED_KEY: string = 'push.huaweiAccountAuthorized';

export function supportsHuaweiAccount(): boolean {
  return CLOUD_SERVICES_ENABLED && canIUse(AUTH_CAPABILITY);
}

export function hasHuaweiAuthorizationHistory(): boolean {
  return CLOUD_SERVICES_ENABLED && CoreServices.isInitialized && CoreServices.prefs.getBoolean(AUTH_CHECKED_KEY, false);
}

export async function authorizeHuaweiAccount(context: common.Context): Promise<boolean> {
  if (!supportsHuaweiAccount()) { return false; }
  const provider = new authentication.HuaweiIDProvider();
  const request = provider.createLoginWithHuaweiIDRequest();
  const state: string = util.generateRandomUUID(true).replace(/-/g, '');
  request.state = state;
  request.forceLogin = true;

  const controller = new authentication.AuthenticationController(context);
  const result: authentication.AuthenticationResponse = await controller.executeRequest(request);
  const login: authentication.LoginWithHuaweiIDResponse = JSON.parse(JSON.stringify(result));
  const code: string = login.data?.authorizationCode ?? '';
  const openId: string = login.data?.openID ?? '';
  const valid: boolean = login.state === state && (code.length > 0 || openId.length > 0);
  if (valid) {
    await CoreServices.prefs.putBoolean(AUTH_CHECKED_KEY, true);
  }
  return valid;
}
