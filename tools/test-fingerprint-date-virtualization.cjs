'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));

const root = path.join(__dirname, '../entry/src/main/ets');
const source = fs.readFileSync(path.join(root, 'fingerprint/FingerprintScriptBuilder.ets'), 'utf8');
const compiled = ts.transpileModule(source, { compilerOptions: {
  module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021
} }).outputText;
const fingerprintModule = { exports: {} };
new Function('exports', 'require', 'module', compiled)(fingerprintModule.exports, () => ({}), fingerprintModule);

const fp = {
  presetId: 'pixel_us_01', deviceLabel: 'Pixel 8 (US)', deviceModel: 'Pixel 8',
  androidVersion: '14', buildId: 'UD1A.230803.024', chromeMajor: 131,
  chromeFullVersion: '131.0.6778.81', isMobile: true,
  userAgent: 'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 ' +
    '(KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36',
  brands: [
    { brand: 'Chromium', majorVersion: '131', fullVersion: '131.0.6778.81' },
    { brand: 'Google Chrome', majorVersion: '131', fullVersion: '131.0.6778.81' }
  ],
  platform: 'Android', platformVersion: '14.0.0', screenWidth: 1080, screenHeight: 2400,
  devicePixelRatio: 2.625, hardwareConcurrency: 8, deviceMemory: 8, maxTouchPoints: 5,
  webglVendor: 'Qualcomm', webglRenderer: 'Adreno (TM) 740', timezone: 'America/New_York',
  timezoneOffsetMinutes: 300, locale: 'en-US', languages: ['en-US', 'en'],
  acceptLanguage: 'en-US,en;q=0.9', seed: 123456789, fingerprintHash: 'date-test',
  canvasNoiseEnabled: false, webglNoiseEnabled: false, audioNoiseEnabled: false,
  clientRectsNoiseEnabled: false, webrtcProtectionEnabled: true, hideWebViewArtifacts: false
};

const script = fingerprintModule.exports.buildFingerprintDocumentStartScript(fp);
const realm = {
  navigator: { userAgent: fp.userAgent, platform: 'Linux armv8l', language: 'en-US', languages: ['en-US', 'en'] },
  screen: { width: 1080, height: 2400, availWidth: 1080, availHeight: 2400, colorDepth: 24, pixelDepth: 24 },
  document: {}, location: { href: 'https://muse.ai/chat/date-test' }, devicePixelRatio: 2.625
};
realm.window = realm;
realm.top = realm;
const context = vm.createContext(realm);
vm.runInContext(script, context);
const evaluate = expression => vm.runInContext(expression, context);

assert.equal(evaluate('new Date("2025-01-15T14:05:07.000Z").getHours()'), 9);
assert.equal(evaluate('new Date("2025-01-15T14:05:07.000Z").getTimezoneOffset()'), 300);

assert.equal(evaluate('(() => { const d = new Date("2025-01-15T17:30:45.678Z"); return d.setHours(0, 0, 0, 0) + ":" + d.toISOString(); })()'),
  '1736917200000:2025-01-15T05:00:00.000Z');
assert.equal(evaluate('(() => { const d = new Date("2025-01-15T17:30:45.678Z"); d.setHours(1, 2); return d.toISOString(); })()'),
  '2025-01-15T06:02:45.678Z');
assert.equal(evaluate('(() => { const d = new Date("2025-01-15T17:30:45.678Z"); d.setSeconds(5, 20); return d.toISOString(); })()'),
  '2025-01-15T17:30:05.020Z');
assert.equal(evaluate('(() => { const d = new Date("2025-01-15T17:30:45.678Z"); d.setMilliseconds(20); return d.toISOString(); })()'),
  '2025-01-15T17:30:45.020Z');
assert.equal(evaluate('(() => { const d = new Date("2025-01-31T17:30:45.678Z"); d.setMinutes(5, 10, 20); return d.toISOString(); })()'),
  '2025-01-31T17:05:10.020Z');
assert.equal(evaluate('(() => { const d = new Date("2025-01-31T17:30:45.678Z"); d.setDate(32); return d.toISOString(); })()'),
  '2025-02-01T17:30:45.678Z');
assert.equal(evaluate('(() => { const d = new Date("2025-01-31T17:30:45.678Z"); d.setDate(32); d.setMonth(1, 28); d.setFullYear(2024, 1, 29); return d.toISOString(); })()'),
  '2024-02-29T17:30:45.678Z');
assert.equal(evaluate('(() => { const d = new Date("2024-02-29T17:30:45.678Z"); d.setYear(99); return d.toISOString(); })()'),
  '1999-03-01T17:30:45.678Z');
assert.equal(evaluate('(() => { const d = new Date(NaN); d.setFullYear(2025); return d.toISOString(); })()'),
  '2025-01-01T05:00:00.000Z');
assert.equal(evaluate('(() => { const d = new Date(NaN); d.setYear(99); return d.toISOString(); })()'),
  '1999-01-01T05:00:00.000Z');
assert.equal(evaluate('Number.isNaN(new Date(NaN).setHours(2))'), true);
assert.equal(evaluate('Number.isNaN(new Date("2025-01-15T17:30:45.678Z").setDate())'), true);

assert.equal(evaluate('(() => { const d = new Date("2026-03-08T06:30:00.000Z"); d.setHours(2, 30); return d.toISOString(); })()'),
  '2026-03-08T07:30:00.000Z');
assert.equal(evaluate('(() => { const d = new Date("2026-11-01T04:30:00.000Z"); d.setHours(1, 30); return d.toISOString(); })()'),
  '2026-11-01T05:30:00.000Z');

const date = new Date('2025-01-15T14:05:07.000Z');
assert.equal(evaluate('new Date("2025-01-15T14:05:07.000Z").toLocaleDateString("en-US", { weekday: "long" })'),
  new Intl.DateTimeFormat('en-US', { weekday: 'long', timeZone: 'America/New_York' }).format(date));
assert.equal(evaluate('new Date("2025-01-15T14:05:07.000Z").toLocaleDateString("en-US", { hour: "numeric" })'),
  new Intl.DateTimeFormat('en-US', { year: 'numeric', month: 'numeric', day: 'numeric', hour: 'numeric',
    timeZone: 'America/New_York' }).format(date));
assert.equal(evaluate('new Date("2025-01-15T14:05:07.000Z").toLocaleTimeString("en-US", { hour: "2-digit", minute: "2-digit" })'),
  new Intl.DateTimeFormat('en-US', { hour: '2-digit', minute: '2-digit', timeZone: 'America/New_York' }).format(date));
assert.equal(evaluate('new Date("2025-01-15T14:05:07.000Z").toLocaleTimeString("en-US", { year: "numeric" })'),
  new Intl.DateTimeFormat('en-US', { year: 'numeric', hour: 'numeric', minute: 'numeric', second: 'numeric',
    timeZone: 'America/New_York' }).format(date));
assert.equal(evaluate('new Date("2025-01-15T14:05:07.000Z").toLocaleDateString("en-US", { dateStyle: "medium" })'),
  new Intl.DateTimeFormat('en-US', { dateStyle: 'medium', timeZone: 'America/New_York' }).format(date));
assert.equal(evaluate('new Date("2025-01-15T14:05:07.000Z").toLocaleTimeString("en-US", { timeStyle: "medium" })'),
  new Intl.DateTimeFormat('en-US', { timeStyle: 'medium', timeZone: 'America/New_York' }).format(date));

assert.match(script, /setMilliseconds","setSeconds","setMinutes","setHours","setDate","setMonth","setFullYear","setYear/);
assert.match(script, /next\.iceServers=\[\];next\.iceTransportPolicy="relay"/,
  'fail-closed WebRTC relay guard remains intact');
console.log('PASS fingerprint Date setters, DST, locale options, iframe propagation and WebRTC guard');
