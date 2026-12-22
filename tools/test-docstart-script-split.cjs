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

// Reuse the established ETS/native-kit fixture, loading all real script dependencies.
// Empty content/receiver mocks used to inject the text "undefined" into this budget.
require('./test-notification-content.cjs');
const web = require('../entry/src/main/ets/web/WebEnhancementScripts.ets');
const fingerprint = compile('fingerprint/FingerprintScriptBuilder', {
  '../contracts/ProfileContracts': {}
});
const coordinator = fs.readFileSync(path.join(root, 'app/AppCoordinator.ets'), 'utf8');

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
assert.ok(fpScript.length < 33907, 'fingerprint payload stays below the old layout-wrapper budget');
assert.doesNotMatch(fpScript, /getBoundingClientRect\s*=|getClientRects\s*=/,
  'fingerprint payload does not wrap layout-read hot paths');
for (const hook of ['hardwareConcurrency', 'deviceMemory', 'userAgentData',
  'RTCPeerConnection', 'setConfiguration', 'Intl.DateTimeFormat']) {
  assert.ok(fpScript.includes(hook), 'document-start hook retained: ' + hook);
}
assert.ok(fpScript.indexOf('RTCPeerConnection') < fpScript.indexOf('})();'),
  'WebRTC guard remains in the synchronous bundle');

const start = web.buildDefaultEnhancementScripts();
const deferred = web.buildDeferredEnhancementScripts();
const iconScript = start.find(item => item.script === web.ICON_BOOST_JS).script;
const utf8Bytes = script => Buffer.byteLength(script, 'utf8');
const documentStartLoad = start.filter(item => item.script !== web.ICON_BOOST_JS);
const startBytes = documentStartLoad.reduce((total, item) => total + utf8Bytes(item.script), 0);
const deferredBytes = deferred.reduce((total, item) => total + utf8Bytes(item.script), 0);
assert.equal(utf8Bytes(web.WEB_NOTIFICATION_BRIDGE_JS), 55699,
  'notification bridge omits the retired always-accepting side receiver');
assert.equal(startBytes, 72154,
  'document-start load payload includes synchronous activity tracking and excludes after-paint icon injection');
assert.equal(deferredBytes, 13236,
  'document-end media lifecycle and perf probe byte count stays explicit');
assert.doesNotMatch(web.WEB_NOTIFICATION_BRIDGE_JS,
  /WEB_SIDE_REPLY_RECEIVER|TURBOPACK|__museDisposeSideReceivers/,
  'notification bridge does not inject or dispose the retired receiver or touch Turbopack');
assert.equal(start.some(item => item.script === web.WEB_PERF_PROBE_JS), false,
  'post-parse perf probe stays out of document-start');
assert.equal(start.some(item => item.script === web.WEB_BACKGROUND_ACTIVITY_SCRIPT), true,
  'activity tracking installs before the page can submit work');
assert.equal(start.some(item => item.script === web.OFFSCREEN_MEDIA_PAUSER_JS), false,
  'post-parse media pauser stays out of document-start');
assert.equal(deferred.some(item => item.script === web.WEB_PERF_PROBE_JS), true);
assert.equal(deferred.some(item => item.script === web.WEB_BACKGROUND_ACTIVITY_SCRIPT), false);
assert.equal(deferred.some(item => item.script === web.OFFSCREEN_MEDIA_PAUSER_JS), true);
assert.match(iconScript, /nav svg\{filter:opacity\(0\.999\);\}/,
  'SVG raster shield is limited to bottom navigation');
assert.doesNotMatch(iconScript, /SVG_RASTER_CSS="svg\{filter:opacity/,
  'SVG raster shield is not global');
assert.match(iconScript, /coldHoldDeadline=Date\.now\(\)\+HWIN/,
  'hydration hold has an explicit cold-start deadline');
assert.match(iconScript, /mountHydrationHold=function\(\)\{try\{[\s\S]*?coldHoldDeadline<=Date\.now\(\)/,
  'popover and forced reflow path is deadline guarded');
assert.equal((web.HOVER_FIX_JS.match(/getElementById\(STYLE_ID\)/g) || []).length, 1,
  'style installation has one idempotency guard');
assert.match(coordinator, /fingerprintScript:[\s\S]*?scriptRules:\s*\['https:\/\/muse\.ai', 'https:\/\/www\.muse\.ai', 'https:\/\/app\.muse\.ai'\]/,
  'fingerprint injection is Muse-origin scoped');
assert.doesNotMatch(coordinator, /fingerprintScript:[\s\S]*?scriptRules:\s*\['\*'\]/,
  'fingerprint injection is never wildcard scoped');

console.log('PASS document-start byte budgets, synchronous fingerprint hooks and deferred enhancement split');
console.log(JSON.stringify({ notificationBridgeBytes: utf8Bytes(web.WEB_NOTIFICATION_BRIDGE_JS),
  documentStartEnhancementBytes: startBytes, documentEndEnhancementBytes: deferredBytes }));
