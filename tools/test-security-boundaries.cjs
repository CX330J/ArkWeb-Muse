// Wave 5 security-boundary audit regression: web permission origin/resource
// fail-closed gates, scheme router blocks (javascript:/file:/data:), and the
// notification bridge's permission JSON + defensive Muse-origin checks.
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

require.extensions['.ets'] = (m, f) => {
  let source = fs.readFileSync(f, 'utf8');
  // ArkTS `import lazy { ... }` is not understood by standalone TypeScript.
  source = source.replace(/^import lazy \{/gm, 'import {');
  m._compile(ts.transpileModule(source, {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, f);
};
const { isAllowedMuseHost } = require('../entry/src/main/ets/core/constants/AppConfig.ets');

let systemGrantStatus = 0;
let systemRequestResult = 0;
const permissionRequests = [];
const abilityAccessCtrl = {
  GrantStatus: { PERMISSION_GRANTED: 0 },
  createAtManager: () => ({
    checkAccessTokenSync: () => systemGrantStatus,
    requestPermissionsFromUser: async (_context, wanted) => {
      permissionRequests.push(Array.isArray(wanted) ? wanted.slice() : wanted);
      return { authResults: wanted.map(() => systemRequestResult) };
    }
  })
};
class Want {
  constructor() {
    this.action = '';
    this.entities = [];
    this.uri = '';
  }
}
const hilog = { debug() {}, info() {}, warn() {}, error() {}, fatal() {} };
const kit = {
  '@kit.AbilityKit': {
    abilityAccessCtrl,
    common: {},
    Want,
    AbilityConstant: {
      MemoryLevel: {
        MEMORY_LEVEL_MODERATE: 0,
        MEMORY_LEVEL_LOW: 1,
        MEMORY_LEVEL_CRITICAL: 2,
        MEMORY_LEVEL_UI_HIDDEN: 3,
        MEMORY_LEVEL_BACKGROUND_MODERATE: 4,
        MEMORY_LEVEL_BACKGROUND_LOW: 5,
        MEMORY_LEVEL_BACKGROUND_CRITICAL: 6
      }
    }
  },
  '@kit.ArkUI': { promptAction: {} },
  '@kit.BasicServicesKit': {
    BusinessError: class BusinessError extends Error {},
    deviceInfo: { deviceType: 'phone' },
    SuppressWarnings: () => () => {},
    SuppressWarningsType: { SYSCAP: 'SYSCAP' }
  },
  '@kit.TelephonyKit': { call: { makeCall: async () => {} } },
  '@kit.PerformanceAnalysisKit': { hilog },
  '@kit.ArkWeb': {
    webview: {
      PressureLevel: { MEMORY_PRESSURE_LEVEL_CRITICAL: 2, MEMORY_PRESSURE_LEVEL_MODERATE: 1 },
      WebviewController: class {}
    }
  }
};
const originalLoad = Module._load;
Module._load = function (name, parent, main) {
  if (Object.prototype.hasOwnProperty.call(kit, name)) {
    return kit[name];
  }
  return originalLoad.call(this, name, parent, main);
};

const root = path.resolve(__dirname, '../entry/src/main/ets');
const webPermissions = require(path.join(root, 'web/WebPermissions.ets'));
const schemeRouter = require(path.join(root, 'web/WebSchemeRouter.ets'));
const lifecycle = require(path.join(root, 'web/WebLifecycle.ets'));
const {
  WEB_RESOURCE_AUDIO_CAPTURE,
  WEB_RESOURCE_VIDEO_CAPTURE,
  PERM_CAMERA,
  PERM_MICROPHONE,
  normalizeTrustedPermissionOrigin,
  isTrustedPermissionOrigin,
  filterGrantableWebResources,
  mapWebResourcesToOhosPermissions,
  WebPermissionCoordinator
} = webPermissions;
const {
  SchemeActionKind,
  DEFAULT_IN_APP_HOSTS,
  evaluateUrlNavigation,
  evaluateWebViewLoadIntercept,
  dispatchExternalScheme,
  isAllowedExternalDispatchUrl
} = schemeRouter;
const { buildNotifyBridgePermission, isMuseOrigin } = lifecycle;

let count = 0;
async function test(name, body) {
  systemGrantStatus = 0;
  systemRequestResult = 0;
  permissionRequests.length = 0;
  await body();
  count++;
  console.log('PASS ' + name);
}

function permissionEvent(origin, resources) {
  const calls = { granted: [], denied: 0 };
  const event = {
    request: {
      getAccessibleResource: () => resources.slice(),
      getOrigin: () => origin,
      grant: (granted) => { calls.granted.push(Array.isArray(granted) ? granted.slice() : granted); },
      deny: () => { calls.denied++; }
    }
  };
  return { event, calls };
}

function permissionContext() {
  const context = {
    applicationInfo: { accessTokenId: 7 },
    abilityInfo: { bundleName: 'com.muse.app' },
    startAbility: async () => {}
  };
  return context;
}

function permissionUiContext(choice, dialogs) {
  return {
    getPromptAction: () => ({
      showDialog: async (options) => {
        dialogs.push(options);
        return { index: choice };
      }
    })
  };
}

(async () => {
  await test('Muse host validator rejects browser authority normalization ambiguities', async () => {
    assert.equal(isAllowedMuseHost('https://muse.ai'), true);
    assert.equal(isAllowedMuseHost('https://evil.test\\@muse.ai/'), false);
    assert.equal(isAllowedMuseHost('https://evil.test%5c.muse.ai/'), false);
    assert.equal(isAllowedMuseHost('https://muse.ai./'), false);
    assert.equal(isAllowedMuseHost('https://muse.ai:0/'), false);
    assert.equal(isAllowedMuseHost('https://muse.ai:65536/'), false);
    assert.equal(isAllowedMuseHost('https://[::1]/'), false);
    assert.equal(isAllowedMuseHost('https://muse.ai/%0a'), false);
  });
  await test('trusted permission origins are strict bare HTTPS Muse origins', () => {
    const accepted = [
      ['https://muse.ai', 'https://muse.ai'],
      ['  HTTPS://MUSE.AI/  ', 'https://muse.ai'],
      ['https://muse.ai///', 'https://muse.ai'],
      ['https://www.muse.ai', 'https://www.muse.ai'],
      ['https://app.muse.ai', 'https://app.muse.ai'],
      ['https://auth.muse.ai', 'https://auth.muse.ai'],
      ['https://sub.app.muse.ai:8443', 'https://sub.app.muse.ai:8443'],
      ['https://muse.ai:443', 'https://muse.ai:443'],
      ['HTTPS://WWW.MUSE.AI/', 'https://www.muse.ai']
    ];
    for (const [input, expected] of accepted) {
      assert.equal(normalizeTrustedPermissionOrigin(input), expected, input);
      assert.equal(isTrustedPermissionOrigin(input), true, input);
    }
    const rejected = [
      '', ' ', 'muse.ai', 'http://muse.ai', 'http://www.muse.ai',
      'https://evil.com', 'https://muse.ai.evil.com', 'https://notmuse.ai',
      'https://evil-muse.ai', 'https://user@muse.ai', 'https://muse.ai/path',
      'https://muse.ai?x=1', 'https://muse.ai#frag', 'https://muse.ai:0',
      'https://muse.ai:65536', 'https://muse.ai:abc', 'https://muse.ai:',
      'https://.muse.ai', 'https://sub..muse.ai', 'https://-muse.ai',
      'https://muse-.ai', 'https://muse.ai.', 'https://muse.ai\\@evil.com',
      'https://muse.ai%2f.evil.com', 'https://muse\t.ai', 'https://muse.ai\n.evil',
      'https://muse.ai:443:80', 'https://[::1]',
      'javascript:alert(1)', 'file:///etc/passwd', 'data:text/html,hi',
      'resource://rawfile/fp_selftest.html', 'about:blank'
    ];
    for (const input of rejected) {
      assert.equal(normalizeTrustedPermissionOrigin(input), '', input);
      assert.equal(isTrustedPermissionOrigin(input), false, input);
    }
  });

  await test('per-origin grants reject untrusted origins and unknown permissions', () => {
    const coordinator = new WebPermissionCoordinator();
    coordinator.grantForOrigin('https://evil.example', [PERM_CAMERA]);
    assert.equal(coordinator.isOriginGranted('https://evil.example', PERM_CAMERA), false);
    coordinator.grantForOrigin('https://muse.ai.evil.com', [PERM_MICROPHONE]);
    assert.equal(coordinator.isOriginGranted('https://muse.ai.evil.com', PERM_MICROPHONE), false);
    coordinator.grantForOrigin('https://muse.ai', ['ohos.permission.INTERNET']);
    assert.equal(coordinator.isOriginGranted('https://muse.ai', 'ohos.permission.INTERNET'), false);

    coordinator.grantForOrigin('https://muse.ai/', [PERM_CAMERA, 'ohos.permission.INTERNET']);
    assert.equal(coordinator.isOriginGranted('HTTPS://MUSE.AI', PERM_CAMERA), true);
    assert.equal(coordinator.isOriginGranted('https://muse.ai', 'ohos.permission.INTERNET'), false);
    assert.equal(coordinator.isOriginGranted('https://www.muse.ai', PERM_CAMERA), false);
    assert.equal(coordinator.isOriginGranted('https://muse.ai', PERM_MICROPHONE), false);

    coordinator.resetSessionGrants();
    assert.equal(coordinator.isOriginGranted('https://muse.ai', PERM_CAMERA), false);
  });

  await test('web resources are filtered to audio/video capture only', () => {
    const mixed = [
      'TYPE_PROTECTED_MEDIA_ID',
      WEB_RESOURCE_AUDIO_CAPTURE,
      WEB_RESOURCE_VIDEO_CAPTURE,
      WEB_RESOURCE_AUDIO_CAPTURE,
      'TYPE_MIDI'
    ];
    assert.deepEqual(filterGrantableWebResources(mixed),
      [WEB_RESOURCE_AUDIO_CAPTURE, WEB_RESOURCE_VIDEO_CAPTURE]);
    assert.deepEqual(filterGrantableWebResources(['TYPE_PROTECTED_MEDIA_ID']), []);
    assert.deepEqual(mapWebResourcesToOhosPermissions([WEB_RESOURCE_AUDIO_CAPTURE]), [PERM_MICROPHONE]);
    assert.deepEqual(mapWebResourcesToOhosPermissions([WEB_RESOURCE_VIDEO_CAPTURE]), [PERM_CAMERA]);
    assert.deepEqual(mapWebResourcesToOhosPermissions([WEB_RESOURCE_AUDIO_CAPTURE, WEB_RESOURCE_AUDIO_CAPTURE]),
      [PERM_MICROPHONE]);
    assert.deepEqual(mapWebResourcesToOhosPermissions(['TYPE_UNKNOWN_RESOURCE']), []);
  });

  await test('permission requests fail closed on untrusted origins and unknown resources', async () => {
    const coordinator = new WebPermissionCoordinator();
    const context = permissionContext();
    const dialogs = [];
    const ui = permissionUiContext(2, dialogs);

    for (const origin of [
      'https://evil.example',
      'http://muse.ai',
      'https://muse.ai.evil.com',
      'https://muse.ai/path',
      'https://user@muse.ai',
      'javascript:alert(1)',
      'file:///etc/passwd',
      'data:text/html,hi',
      ''
    ]) {
      const { event, calls } = permissionEvent(origin, [WEB_RESOURCE_AUDIO_CAPTURE]);
      await coordinator.handlePermissionRequest(event, context, ui);
      assert.equal(calls.denied, 1, origin + ' must be denied');
      assert.equal(calls.granted.length, 0, origin + ' must never be granted');
    }
    assert.equal(dialogs.length, 0, 'untrusted origins must not open a consent dialog');

    const unknown = permissionEvent('https://muse.ai', ['TYPE_PROTECTED_MEDIA_ID', 'TYPE_MIDI']);
    await coordinator.handlePermissionRequest(unknown.event, context, ui);
    assert.equal(unknown.calls.denied, 1);
    assert.equal(unknown.calls.granted.length, 0);
    assert.equal(dialogs.length, 0, 'unknown-only resource requests must not open a dialog');
  });

  await test('trusted request grants only filtered resources and caches per origin', async () => {
    const coordinator = new WebPermissionCoordinator();
    const context = permissionContext();
    const dialogs = [];
    const ui = permissionUiContext(2, dialogs);
    const mixed = [
      WEB_RESOURCE_AUDIO_CAPTURE,
      'TYPE_PROTECTED_MEDIA_ID',
      WEB_RESOURCE_VIDEO_CAPTURE,
      WEB_RESOURCE_AUDIO_CAPTURE
    ];
    const first = permissionEvent('HTTPS://MUSE.AI/', mixed);
    await coordinator.handlePermissionRequest(first.event, context, ui);
    assert.equal(first.calls.denied, 0);
    assert.deepEqual(first.calls.granted, [[WEB_RESOURCE_AUDIO_CAPTURE, WEB_RESOURCE_VIDEO_CAPTURE]]);
    assert.equal(dialogs.length, 1);
    assert.match(dialogs[0].message, /https:\/\/muse\.ai/);
    assert.equal(coordinator.isOriginGranted('https://muse.ai', PERM_CAMERA), true);
    assert.equal(coordinator.isOriginGranted('https://muse.ai', PERM_MICROPHONE), true);

    const second = permissionEvent('https://muse.ai', [WEB_RESOURCE_AUDIO_CAPTURE]);
    await coordinator.handlePermissionRequest(second.event, context, ui);
    assert.equal(second.calls.denied, 0);
    assert.deepEqual(second.calls.granted, [[WEB_RESOURCE_AUDIO_CAPTURE]]);
    assert.equal(dialogs.length, 1, 'cached origin must skip the consent dialog');
  });

  await test('system permission denial blocks the grant even after allow-once', async () => {
    systemGrantStatus = 1;
    systemRequestResult = 1;
    const coordinator = new WebPermissionCoordinator();
    const context = permissionContext();
    const dialogs = [];
    const ui = permissionUiContext(2, dialogs);
    const { event, calls } = permissionEvent('https://muse.ai', [WEB_RESOURCE_AUDIO_CAPTURE]);
    await coordinator.handlePermissionRequest(event, context, ui);
    assert.equal(calls.denied, 1);
    assert.equal(calls.granted.length, 0);
    assert.equal(coordinator.isOriginGranted('https://muse.ai', PERM_MICROPHONE), false);
    assert.equal(permissionRequests.length >= 1, true);
  });

  await test('concurrent permission requests are serialized by the dialog mutex', async () => {
    const coordinator = new WebPermissionCoordinator();
    const context = permissionContext();
    let releaseDialog;
    let dialogs = 0;
    const ui = {
      getPromptAction: () => ({
        showDialog: () => {
          dialogs++;
          return new Promise((resolve) => { releaseDialog = () => resolve({ index: 0 }); });
        }
      })
    };
    const first = permissionEvent('https://muse.ai', [WEB_RESOURCE_AUDIO_CAPTURE]);
    const pending = coordinator.handlePermissionRequest(first.event, context, ui);
    for (let i = 0; i < 6; i++) {
      await Promise.resolve();
    }
    assert.equal(coordinator.hasDialogInFlight(), true);
    const second = permissionEvent('https://muse.ai', [WEB_RESOURCE_AUDIO_CAPTURE]);
    await coordinator.handlePermissionRequest(second.event, context, ui);
    assert.equal(second.calls.denied, 1);
    assert.equal(second.calls.granted.length, 0);
    assert.equal(dialogs, 1);
    releaseDialog();
    await pending;
    assert.equal(first.calls.denied, 1);
    assert.equal(coordinator.hasDialogInFlight(), false);
  });

  await test('scheme router blocks javascript:, file: and data: top-level navigations', () => {
    const blocked = [
      'javascript:alert(1)',
      'JAVASCRIPT:alert(1)',
      '  javascript:alert(1)',
      'java\tscript:alert(1)',
      'java\nscript:alert(1)',
      'vbscript:msgbox(1)',
      'file:///etc/passwd',
      'FILE:///data/storage/x',
      'data:text/html,<script>alert(1)</script>',
      'DATA:text/html,hello',
      'data:image/svg+xml,<svg/>',
      'customproto://payload'
    ];
    for (const url of blocked) {
      const intercept = evaluateWebViewLoadIntercept(url);
      assert.equal(intercept.action, SchemeActionKind.BLOCK_UNSAFE, 'intercept ' + url);
      assert.equal(intercept.reason, 'scheme-blocked', 'intercept reason ' + url);
      const navigation = evaluateUrlNavigation(url, DEFAULT_IN_APP_HOSTS);
      assert.equal(navigation.action, SchemeActionKind.BLOCK_UNSAFE, 'navigation ' + url);
      assert.equal(navigation.reason, 'scheme-blocked', 'navigation reason ' + url);
    }
  });

  await test('scheme router keeps safe internal, web and external app schemes', () => {
    assert.equal(evaluateWebViewLoadIntercept('https://muse.ai/chat').action, SchemeActionKind.ALLOW_IN_WEB);
    assert.equal(evaluateWebViewLoadIntercept('http://cdn.example.org/x.js').action, SchemeActionKind.ALLOW_IN_WEB);
    assert.equal(evaluateWebViewLoadIntercept('blob:https://muse.ai/id').action, SchemeActionKind.ALLOW_IN_WEB);
    assert.equal(evaluateWebViewLoadIntercept('about:blank').action, SchemeActionKind.ALLOW_IN_WEB);
    assert.equal(evaluateWebViewLoadIntercept('resource://rawfile/fp_selftest.html').action,
      SchemeActionKind.ALLOW_IN_WEB);
    assert.equal(evaluateWebViewLoadIntercept('weixin://dl/business/?t=abc').action,
      SchemeActionKind.OPEN_EXTERNAL_WANT);
    assert.equal(evaluateWebViewLoadIntercept('mailto:user@example.com?subject=hi').target, 'user@example.com');
    assert.equal(evaluateWebViewLoadIntercept('tel:+12125550123').action, SchemeActionKind.DIAL_PHONE);
    assert.equal(evaluateWebViewLoadIntercept('sms:+12125550123?body=hi').action,
      SchemeActionKind.OPEN_EXTERNAL_WANT);

    const inApp = evaluateUrlNavigation('https://app.muse.ai/home', DEFAULT_IN_APP_HOSTS);
    assert.equal(inApp.action, SchemeActionKind.ALLOW_IN_WEB);
    assert.equal(inApp.reason, 'in-app-host');
    assert.equal(evaluateUrlNavigation('https://example.com/page', DEFAULT_IN_APP_HOSTS).action,
      SchemeActionKind.OPEN_EXTERNAL_WANT);
  });

  await test('external dispatch allowlist refuses unsafe crafted decisions', async () => {
    const safe = ['https://muse.ai/chat', 'http://example.com', 'mailto:user@example.com',
      'sms:+12125550123', 'weixin://dl/business'];
    for (const url of safe) {
      assert.equal(isAllowedExternalDispatchUrl(url), true, url);
    }
    const unsafe = ['javascript:alert(1)', 'file:///etc/passwd', 'data:text/html,hi',
      'tel:+12125550123', 'customproto://x', '', '   '];
    for (const url of unsafe) {
      assert.equal(isAllowedExternalDispatchUrl(url), false, url);
    }
    let startCalls = [];
    const context = { startAbility: async (want) => { startCalls.push(want); } };
    for (const url of ['javascript:alert(1)', 'file:///etc/passwd', 'data:text/html,hi', 'customproto://x']) {
      const ok = await dispatchExternalScheme(context, {
        action: SchemeActionKind.OPEN_EXTERNAL_WANT, url, target: '', reason: 'crafted'
      });
      assert.equal(ok, false, url);
    }
    assert.equal(startCalls.length, 0);
    const accepted = await dispatchExternalScheme(context, {
      action: SchemeActionKind.OPEN_EXTERNAL_WANT,
      url: 'https://muse.ai/chat',
      target: '',
      reason: 'external-host'
    });
    assert.equal(accepted, true);
    assert.equal(startCalls.length, 1);
    assert.equal(startCalls[0].action, 'ohos.want.action.viewData');
    assert.deepEqual(startCalls[0].entities, ['entity.system.browsable']);
    assert.equal(startCalls[0].uri, 'https://muse.ai/chat');
  });

  await test('bridge permission JSON is HTTPS-only and restricted to Muse hosts', () => {
    const raw = buildNotifyBridgePermission();
    const parsed = JSON.parse(raw);
    const rules = parsed.javascriptProxyPermission.urlPermissionList;
    assert.ok(Array.isArray(rules) && rules.length > 0);
    const allowedHosts = new Set(['muse.ai', 'www.muse.ai', 'app.muse.ai', 'auth.muse.ai', '*.muse.ai']);
    for (const rule of rules) {
      assert.equal(rule.scheme, 'https');
      assert.equal(allowedHosts.has(rule.host), true, 'unexpected bridge host ' + rule.host);
      assert.equal(rule.port, '');
      assert.equal(rule.path, '');
    }
    assert.equal(raw.includes('http://'), false);
    assert.equal(raw.includes('"scheme":"http"'), false);
    assert.equal(raw.includes('evil'), false);
  });

  await test('isMuseOrigin rejects malformed Muse hosts and accepts real subdomains', () => {
    const valid = [
      'https://muse.ai', 'https://www.muse.ai/chat?x=1', 'https://app.muse.ai/feed',
      'https://auth.muse.ai/sso/callback', '  HTTPS://APP.MUSE.AI/path  ', 'https://muse.ai:443/'
    ];
    for (const url of valid) {
      assert.equal(isMuseOrigin(url), true, url);
    }
    const invalid = [
      'http://muse.ai', 'https://evil.com', 'https://muse.ai.evil.com', 'https://notmuse.ai',
      'https://user@muse.ai', 'https://muse.ai:443.evil.com', 'https://muse.ai:', '',
      'javascript:alert(1)', 'resource://rawfile/fp_selftest.html', 'https://.muse.ai',
      'https://sub..muse.ai', 'https://-bad.muse.ai', 'https://bad-.muse.ai',
      'https://muse.ai%2f.evil.com', 'https://muse.ai\\@evil.com'
    ];
    for (const url of invalid) {
      assert.equal(isMuseOrigin(url), false, url);
    }
  });

  await test('MuseWebHost wires the proxy permission JSON and defensive origin checks', () => {
    const host = fs.readFileSync(path.join(root, 'web/MuseWebHost.ets'), 'utf8');
    assert.match(host, /const NOTIFY_BRIDGE_PERMISSION: string = buildNotifyBridgePermission\(\);/);
    assert.match(host, /\.javaScriptProxy\(\{[\s\S]*?name: 'museNotifyBridge'[\s\S]*?permission: NOTIFY_BRIDGE_PERMISSION/);
    assert.match(host, /private isTrustedBridgePage\(\): boolean \{\s*return !this\.disposed && isMuseOrigin\(this\.currentUrlSafe\(\)\);/);
    const snippets = [
      'this.notifyBridge.onNotify =',
      'this.notifyBridge.onCancel =',
      'this.notifyBridge.onSheetChange =',
      'this.notifyBridge.isEnabledProvider =',
      'this.notifyBridge.isForegroundProvider =',
      'this.notifyBridge.onNotificationInputIntent =',
      'this.notifyBridge.notificationKeyboardDeferred ='
    ];
    for (const needle of snippets) {
      let from = 0;
      let wired = false;
      while (from >= 0) {
        const idx = host.indexOf(needle, from);
        if (idx < 0) {
          break;
        }
        if (/isTrustedBridgePage\(\)/.test(host.slice(idx, idx + 320))) {
          wired = true;
          break;
        }
        from = idx + needle.length;
      }
      assert.equal(wired, true, needle + ' must be gated by the defensive Muse-origin check');
    }

    const sheet = fs.readFileSync(path.join(root, 'web/WebOAuthSheet.ets'), 'utf8');
    assert.match(sheet,
      /evaluateWebViewLoadIntercept\(target\)[\s\S]*?this\.popupNetworkReady\(\) && this\.recentUserGesture\(\) &&\s*decision\.action === SchemeActionKind\.ALLOW_IN_WEB &&\s*extractWebUrlHost\(target\)\.length > 0[\s\S]*?popupController\.loadUrl\(target, buildAcceptLanguageHeaders\(this\.acceptLanguage\)\)/);
  });

  console.log('OK ' + count + ' security-boundary tests passed');
})().catch((err) => {
  console.error(err);
  process.exit(1);
});
