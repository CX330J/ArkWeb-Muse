/**
 * WebPermissions.ets — per-origin, two-stage camera/microphone permission gate
 * for the embedded muse.ai web experience (HarmonyOS 7 / API 26).
 *
 * Fixes the Bowen_ArkWeb_framework defect where a single global
 * `permissionsGranted` flag auto-granted EVERY web resource for EVERY origin
 * once any page had been approved once. Here:
 *   - Stage 1 (system): checkAccessTokenSync, and requestPermissionsFromUser
 *     only when a system grant is still missing.
 *   - Stage 2 (origin): a per-origin allowlist (`grantedOrigins`). Granting
 *     https://muse.ai NEVER auto-grants an unknown third-party origin, and the
 *     origin is displayed verbatim in the consent dialog.
 * A re-entrancy mutex prevents overlapping consent/system dialogs; callers
 * switching Muse accounts MUST call resetSessionGrants().
 *
 * Strict ArkTS: no `any`, no deprecated getContext() (explicit
 * common.UIAbilityContext parameter) and no deprecated bare promptAction
 * (all dialogs go through uiContext.getPromptAction()).
 */
import { common, Permissions, Want } from '@kit.AbilityKit';
import { promptAction } from '@kit.ArkUI';
import lazy { abilityAccessCtrl } from '@kit.AbilityKit';
import { appLogger } from '../core/logging/SafeLogger';
import { describeCatchError } from './WebErrorText';

const TAG: string = 'WebPermissions';

/** Web permission resource names delivered by onPermissionRequest. */
export const WEB_RESOURCE_AUDIO_CAPTURE: string = 'TYPE_AUDIO_CAPTURE';
export const WEB_RESOURCE_VIDEO_CAPTURE: string = 'TYPE_VIDEO_CAPTURE';

/** OHOS system permissions backing the web resources this module gates. */
export const PERM_CAMERA: Permissions = 'ohos.permission.CAMERA';
export const PERM_MICROPHONE: Permissions = 'ohos.permission.MICROPHONE';

/**
 * Maps web permission resources (from event.request.getAccessibleResource())
 * to the OHOS system permissions they require. Unknown resources are filtered
 * out so they can never silently ride along on a grant/deny decision.
 */
export function mapWebResourcesToOhosPermissions(resources: Array<string>): Array<Permissions> {
  const result: Array<Permissions> = [];
  for (const resource of resources) {
    if (resource === WEB_RESOURCE_AUDIO_CAPTURE) {
      if (!result.includes(PERM_MICROPHONE)) {
        result.push(PERM_MICROPHONE);
      }
    } else if (resource === WEB_RESOURCE_VIDEO_CAPTURE) {
      if (!result.includes(PERM_CAMERA)) {
        result.push(PERM_CAMERA);
      }
    }
  }
  return result;
}

/**
 * Filters a web permission request down to the resources this module is
 * allowed to grant: audio + video capture, nothing else.
 *
 * P1-5 / audit-2: `event.request.grant()` accepts the ENTIRE accessible
 * resource list, and Chromium can report additional resource types
 * (e.g. `TYPE_PROTECTED_MEDIA_ID`) in the same request. Granting the raw
 * list would let a hostile page smuggle a resource the user never saw in
 * the consent dialog. Both grant call sites therefore pass ONLY this
 * filtered list, and an empty result denies the request outright.
 *
 * Duplicates are collapsed; order is preserved for deterministic tests.
 */
export function filterGrantableWebResources(resources: Array<string>): Array<string> {
  const grantable: Array<string> = [];
  for (const resource of resources) {
    if (resource !== WEB_RESOURCE_AUDIO_CAPTURE && resource !== WEB_RESOURCE_VIDEO_CAPTURE) {
      continue;
    }
    if (!grantable.includes(resource)) {
      grantable.push(resource);
    }
  }
  return grantable;
}

/**
 * Normalizes an origin into the canonical allowlist key: trimmed, lowercased,
 * trailing slashes removed. Empty input maps to '' which can never be granted.
 */
export function normalizeOriginKey(origin: string): string {
  let key: string = origin.trim().toLowerCase();
  while (key.endsWith('/')) {
    key = key.substring(0, key.length - 1);
  }
  return key;
}

const TRUSTED_PERMISSION_SCHEME_PREFIX: string = 'https://';
const TRUSTED_PERMISSION_HOST: string = 'muse.ai';

/** Strict DNS-label validation for a lowercased Muse host. */
function isValidTrustedPermissionHost(host: string): boolean {
  if (host.length === 0 || host.length > 253) {
    return false;
  }
  const labels: Array<string> = host.split('.');
  if (labels.length < 2) {
    return false;
  }
  for (const label of labels) {
    if (label.length === 0 || label.length > 63) {
      return false;
    }
    for (let i = 0; i < label.length; i++) {
      const code: number = label.charCodeAt(i);
      const isLower: boolean = code >= 97 && code <= 122;
      const isDigit: boolean = code >= 48 && code <= 57;
      const isHyphen: boolean = code === 45;
      if (!isLower && !isDigit && !isHyphen) {
        return false;
      }
    }
    if (label.startsWith('-') || label.endsWith('-')) {
      return false;
    }
  }
  return host === TRUSTED_PERMISSION_HOST || host.endsWith('.' + TRUSTED_PERMISSION_HOST);
}

/** Valid TCP port (1..65535) in decimal digits. */
function isValidPermissionPort(port: string): boolean {
  if (port.length === 0 || port.length > 5) {
    return false;
  }
  let value: number = 0;
  for (let i = 0; i < port.length; i++) {
    const code: number = port.charCodeAt(i);
    if (code < 48 || code > 57) {
      return false;
    }
    value = value * 10 + (code - 48);
  }
  return value >= 1 && value <= 65535;
}

/**
 * Strictly validates a web permission origin and returns its canonical
 * allowlist key, or '' when the value is not a bare HTTPS Muse origin.
 *
 * Fail-closed: rejects non-HTTPS schemes, third-party/lookalike hosts, paths,
 * queries, fragments, userinfo, backslashes, whitespace/control characters,
 * malformed hosts and invalid ports. Only `https://muse.ai` and its valid
 * subdomains (optionally with an explicit numeric port) survive.
 */
export function normalizeTrustedPermissionOrigin(origin: string): string {
  const key: string = normalizeOriginKey(origin);
  if (!key.startsWith(TRUSTED_PERMISSION_SCHEME_PREFIX)) {
    return '';
  }
  const authority: string = key.substring(TRUSTED_PERMISSION_SCHEME_PREFIX.length);
  if (authority.length === 0) {
    return '';
  }
  for (let i = 0; i < authority.length; i++) {
    const code: number = authority.charCodeAt(i);
    if (code <= 32 || code === 127) {
      return '';
    }
  }
  if (authority.indexOf('/') >= 0 || authority.indexOf('?') >= 0 || authority.indexOf('#') >= 0 ||
    authority.indexOf('@') >= 0 || authority.indexOf('\\') >= 0) {
    return '';
  }
  let host: string = authority;
  const colon: number = authority.indexOf(':');
  if (colon >= 0) {
    if (authority.indexOf(':', colon + 1) >= 0) {
      return '';
    }
    const port: string = authority.substring(colon + 1);
    if (!isValidPermissionPort(port)) {
      return '';
    }
    host = authority.substring(0, colon);
  }
  if (!isValidTrustedPermissionHost(host)) {
    return '';
  }
  return key;
}

/** True only for a bare HTTPS origin under muse.ai. */
export function isTrustedPermissionOrigin(origin: string): boolean {
  return normalizeTrustedPermissionOrigin(origin).length > 0;
}

/** Human-readable label for the consent dialog message. */
function describeWebPermissions(perms: Array<Permissions>): string {
  const hasCamera: boolean = perms.includes(PERM_CAMERA);
  const hasMic: boolean = perms.includes(PERM_MICROPHONE);
  if (hasCamera && hasMic) {
    return '相机和麦克风';
  }
  if (hasCamera) {
    return '相机';
  }
  if (hasMic) {
    return '麦克风';
  }
  return '所选权限';
}

/**
 * Launches the system app-settings page for this application so the user can
 * flip system-level permission switches that were permanently denied.
 */
export async function openAppSystemSettings(context: common.UIAbilityContext): Promise<void> {
  try {
    const want: Want = {
      bundleName: 'com.huawei.hmos.settings',
      abilityName: 'com.huawei.hmos.settings.MainAbility',
      uri: 'application_info_entry',
      parameters: { pushParams: context.abilityInfo.bundleName }
    };
    await context.startAbility(want);
  } catch (err) {
    appLogger.error(TAG, 'openAppSystemSettings failed: ' + describeCatchError(err));
  }
}

/**
 * Per-origin two-stage permission coordinator. One instance per web host
 * session — never a global singleton — so switching Muse accounts is a clean
 * resetSessionGrants() away.
 */
export class WebPermissionCoordinator {
  static readonly CHOICE_ALLOW_ONCE: number = 2;
  static readonly CHOICE_OPEN_SETTINGS: number = 1;

  /** origin key → set of granted Permissions (per-origin allowlist). */
  private readonly grantedOrigins: Map<string, Set<string>> = new Map<string, Set<string>>();
  /** Re-entrancy mutex: no overlapping consent/system dialogs. */
  private dialogInFlight: boolean = false;

  /** Whether `permission` was previously approved for `origin` this session. */
  isOriginGranted(origin: string, permission: string): boolean {
    const perms: Set<string> | undefined = this.trustedGrantSet(origin);
    if (perms === undefined) {
      return false;
    }
    return perms.has(permission);
  }

  /** Records an explicit user approval for exactly one trusted origin. */
  grantForOrigin(origin: string, permissions: Array<Permissions>): void {
    const key: string = normalizeTrustedPermissionOrigin(origin);
    if (key.length === 0 || permissions.length === 0) {
      return;
    }
    const allowed: Array<Permissions> = [];
    for (const perm of permissions) {
      if (perm === PERM_CAMERA || perm === PERM_MICROPHONE) {
        allowed.push(perm);
      }
    }
    if (allowed.length === 0) {
      return;
    }
    let perms: Set<string> | undefined = this.grantedOrigins.get(key);
    if (perms === undefined) {
      perms = new Set<string>();
      this.grantedOrigins.set(key, perms);
    }
    for (const perm of allowed) {
      perms.add(perm);
    }
  }

  /** Clears the per-origin allowlist. Call when switching Muse accounts. */
  resetSessionGrants(): void {
    this.grantedOrigins.clear();
  }

  /** True while a consent/system dialog is awaiting the user. */
  hasDialogInFlight(): boolean {
    return this.dialogInFlight;
  }

  /**
   * Entry point wired to Web().onPermissionRequest by the host page.
   * Flow: per-origin fast path → system check/request → per-origin consent
   * dialog (拒绝 / 前往系统设置 / 允许本次) with the origin displayed.
   */
  async handlePermissionRequest(event: OnPermissionRequestEvent, context: common.UIAbilityContext,
    uiContext: UIContext): Promise<void> {
    try {
      const resources: Array<string> = event.request.getAccessibleResource();
      const origin: string = normalizeTrustedPermissionOrigin(event.request.getOrigin());
      // P1-5: NEVER grant the raw accessible-resource list. Only the two
      // capture resources this coordinator gates may ride on a grant; a
      // mixed request carrying e.g. TYPE_PROTECTED_MEDIA_ID is reduced to
      // its capture subset (or denied when nothing grantable remains).
      const grantable: Array<string> = filterGrantableWebResources(resources);
      const wanted: Array<Permissions> = mapWebResourcesToOhosPermissions(grantable);
      if (origin.length === 0 || wanted.length === 0 || grantable.length === 0) {
        WebPermissionCoordinator.denyQuietly(event);
        return;
      }
      // Stage 2 fast path: previously approved for THIS origin only.
      if (this.hasAll(origin, wanted)) {
        try {
          event.request.grant(grantable);
        } catch (err) {
          appLogger.error(TAG, 'grant (cached origin) failed: ' + describeCatchError(err));
        }
        return;
      }
      // Re-entrancy mutex: overlapping requests are denied so the web page can
      // retry later instead of stacking dialogs.
      if (this.dialogInFlight) {
        WebPermissionCoordinator.denyQuietly(event);
        return;
      }
      this.dialogInFlight = true;
      try {
        // Stage 1: system-level grant (check first, request only if missing).
        let systemOk: boolean = await this.ensureSystemPermissions(context, wanted);
        // Stage 2: explicit per-origin consent, origin shown verbatim.
        const choice: number = await this.showOriginConsentDialog(origin, wanted, uiContext);
        if (choice === WebPermissionCoordinator.CHOICE_ALLOW_ONCE) {
          if (!systemOk) {
            systemOk = await this.ensureSystemPermissions(context, wanted);
          }
          if (systemOk) {
            this.grantForOrigin(origin, wanted);
            try {
              event.request.grant(grantable);
            } catch (err) {
              appLogger.error(TAG, 'grant (allow once) failed: ' + describeCatchError(err));
            }
          } else {
            WebPermissionCoordinator.denyQuietly(event);
          }
        } else if (choice === WebPermissionCoordinator.CHOICE_OPEN_SETTINGS) {
          WebPermissionCoordinator.denyQuietly(event);
          await openAppSystemSettings(context);
        } else {
          WebPermissionCoordinator.denyQuietly(event);
        }
      } finally {
        this.dialogInFlight = false;
      }
    } catch (err) {
      appLogger.error(TAG, 'handlePermissionRequest failed: ' + describeCatchError(err));
      WebPermissionCoordinator.denyQuietly(event);
    }
  }

  private static denyQuietly(event: OnPermissionRequestEvent): void {
    try {
      event.request.deny();
    } catch (err) {
      appLogger.error(TAG, 'deny failed: ' + describeCatchError(err));
    }
  }

  /** Trusted-origin grant set for `origin`, or undefined when untrusted/ungranted. */
  private trustedGrantSet(origin: string): Set<string> | undefined {
    const key: string = normalizeTrustedPermissionOrigin(origin);
    if (key.length === 0) {
      return undefined;
    }
    return this.grantedOrigins.get(key);
  }

  private hasAll(origin: string, wanted: Array<Permissions>): boolean {
    const perms: Set<string> | undefined = this.trustedGrantSet(origin);
    if (perms === undefined) {
      return false;
    }
    for (const perm of wanted) {
      if (!perms.has(perm)) {
        return false;
      }
    }
    return true;
  }

  /**
   * Stage 1 helper: returns true when every wanted system permission is
   * granted; otherwise pops requestPermissionsFromUser once and reports the
   * outcome. Never throws.
   */
  private async ensureSystemPermissions(context: common.UIAbilityContext,
    wanted: Array<Permissions>): Promise<boolean> {
    const atManager = abilityAccessCtrl.createAtManager();
    let allGranted: boolean = true;
    try {
      const tokenId: number = context.applicationInfo.accessTokenId;
      for (const perm of wanted) {
        const status = atManager.checkAccessTokenSync(tokenId, perm);
        if (status !== abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) {
          allGranted = false;
          break;
        }
      }
    } catch (err) {
      appLogger.error(TAG, 'checkAccessTokenSync failed: ' + describeCatchError(err));
      allGranted = false;
    }
    if (allGranted) {
      return true;
    }
    try {
      const result = await atManager.requestPermissionsFromUser(context, wanted);
      for (const code of result.authResults) {
        if (code !== 0) {
          return false;
        }
      }
      return true;
    } catch (err) {
      appLogger.error(TAG, 'requestPermissionsFromUser failed: ' + describeCatchError(err));
      return false;
    }
  }

  /**
   * Stage 2 helper: clean 3-button consent dialog via
   * uiContext.getPromptAction() (never the deprecated bare promptAction).
   * Returns CHOICE_ALLOW_ONCE / CHOICE_OPEN_SETTINGS / 0 (拒绝 or dialog error).
   */
  private async showOriginConsentDialog(origin: string, wanted: Array<Permissions>,
    uiContext: UIContext): Promise<number> {
    const label: string = describeWebPermissions(wanted);
    const options: promptAction.ShowDialogOptions = {
      title: '网站权限申请',
      message: origin + ' 请求使用' + label + '。\n仅对您明确允许的网站生效，可随时在系统设置中修改。',
      buttons: [
        { text: '拒绝', color: '#99182431' },
        { text: '前往系统设置', color: '#99182431' },
        { text: '允许本次', color: '#007DFF' }
      ]
    };
    try {
      const result: promptAction.ShowDialogSuccessResponse =
        await uiContext.getPromptAction().showDialog(options);
      return result.index;
    } catch (err) {
      appLogger.error(TAG, 'showDialog failed: ' + describeCatchError(err));
      return -1;
    }
  }
}
