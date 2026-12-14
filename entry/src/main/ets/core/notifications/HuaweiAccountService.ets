import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS';
import lazy { authentication } from '@kit.AccountKit';
import { CoreServices } from '../CoreServices';
import { CLOUD_SERVICES_ENABLED } from '../constants/AppConfig';

const AUTH_CAPABILITY: string = 'SystemCapability.AuthenticationServices.HuaweiID.Auth';
const AUTH_CHECKED_KEY: string = 'push.huaweiAccountAuthorized';

class HuaweiAccountAuthorizationError extends Error {
  code: number;

  constructor(code: number) {
    super('华为帐号授权请求失败');
    this.code = code;
  }
}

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
  let result: authentication.AuthenticationResponse;
  try {
    result = await controller.executeRequest(request);
  } catch (err) {
    // Preserve the platform error so the UI can keep showing its specific
    // authorization guidance (including the numeric Huawei error code).
    const error: BusinessError = err;
    throw new HuaweiAccountAuthorizationError(error?.code ?? 0);
  }
  const login: authentication.LoginWithHuaweiIDResponse = JSON.parse(JSON.stringify(result));
  const code: string = login.data?.authorizationCode ?? '';
  const openId: string = login.data?.openID ?? '';
  const valid: boolean = login.state === state && (code.length > 0 || openId.length > 0);
  if (valid) {
    await CoreServices.prefs.putBoolean(AUTH_CHECKED_KEY, true);
  }
  return valid;
}
