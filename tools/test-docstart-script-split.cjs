'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.argv[2] ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

const root = path.resolve(__dirname, '../entry/src/main/ets');
function compile(relative, imports) {
  const source = fs.readFileSync(path.join(root, relative + '.ets'), 'utf8');
  const module = { exports: {} };
  const output = ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
  } }).outputText;
  new Function('require', 'module', 'exports', output)(name => imports[name] || {}, module, module.exports);
  return module.exports;
}

const web = compile('web/WebEnhancementScripts', {
  '../core/notifications/NotificationModels': {
    SESSION_COOLDOWN_MS: 1000, TAG_COOLDOWN_MS: 1000, TITLE_STARTUP_GRACE_MS: 1000
  },
  './WebLifecycle': {},
  './WebNotificationKeyboard': { NOTIFICATION_KEYBOARD_INTENT_JS: '' },
  './WebNotificationReceivers': {},
  './WebNotificationContent': {}
});
const fingerprint = compile('fingerprint/FingerprintScriptBuilder', {
  '../contracts/ProfileContracts': {}
});

const profile = {
  brands: [{ brand: 'Chromium', majorVersion: '120', fullVersion: '120.0.0.0' }],
  languages: ['en-US'], seed: 1, fingerprintHash: 'fixture', userAgent: 'Mozilla/5.0',
  maxTouchPoints: 5, hardwareConcurrency: 8, deviceMemory: 8, screenWidth: 390,
  screenHeight: 844, devicePixelRatio: 3, timezone: 'America/New_York',
  timezoneOffsetMinutes: 300, locale: 'en-US', canvasNoiseEnabled: true,
  webglNoiseEnabled: true, audioNoiseEnabled: true, clientRectsNoiseEnabled: true,
  webrtcProtectionEnabled: true, hideWebViewArtifacts: true, webglVendor: 'v',
  webglRenderer: 'r', isMobile: true, deviceModel: 'm', platform: 'Android',
  platformVersion: '14', chromeFullVersion: '120.0.0.0'
};

const fpScript = fingerprint.buildFingerprintDocumentStartScript(profile);
assert.equal(fpScript.length, 33907, 'fingerprint payload byte budget');
for (const hook of ['hardwareConcurrency', 'deviceMemory', 'userAgentData',
  'RTCPeerConnection', 'setConfiguration', 'Intl.DateTimeFormat']) {
  assert.ok(fpScript.includes(hook), 'document-start hook retained: ' + hook);
}
assert.ok(fpScript.indexOf('RTCPeerConnection') < fpScript.indexOf('})();'),
  'WebRTC guard remains in the synchronous bundle');

const start = web.buildDefaultEnhancementScripts();
const deferred = web.buildDeferredEnhancementScripts();
const startBytes = start.reduce((total, item) => total + item.script.length, 0);
const deferredBytes = deferred.reduce((total, item) => total + item.script.length, 0);
assert.equal(startBytes, 70245, 'document-start payload byte budget');
assert.equal(deferredBytes, 11852, 'document-end payload byte budget');
assert.equal(start.some(item => item.script === web.WEB_PERF_PROBE_JS), false,
  'post-parse perf probe stays out of document-start');
assert.equal(start.some(item => item.script === web.OFFSCREEN_MEDIA_PAUSER_JS), false,
  'post-parse media pauser stays out of document-start');
assert.equal(deferred.some(item => item.script === web.WEB_PERF_PROBE_JS), true);
assert.equal(deferred.some(item => item.script === web.OFFSCREEN_MEDIA_PAUSER_JS), true);
assert.equal((web.HOVER_FIX_JS.match(/getElementById\(STYLE_ID\)/g) || []).length, 1,
  'style installation has one idempotency guard');

console.log('PASS document-start byte budgets, synchronous fingerprint hooks and deferred enhancement split');
