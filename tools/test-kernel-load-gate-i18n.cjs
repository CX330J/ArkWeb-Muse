'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');

const managerPath = path.resolve(__dirname,
  '../entry/src/main/ets/proxy/core/ProxyManager.ets');
const managerSource = fs.readFileSync(managerPath, 'utf8');
assert.match(managerSource,
  /appLogger\.error\(TAG, 'kernel load failed: ' \+ loadError\)/,
  'raw native load detail must go through the redacting appLogger');
assert.match(managerSource,
  /return this\.failEnable\(localizeKernelLoadFailure\(loadError\)\)/,
  'the gate must receive only the localized kernel-load message');

// Reuse the existing offline ArkTS/native stubs without touching a device.
const harnessPath = path.join(__dirname, 'test-network-handoff.cjs');
const harness = new Module(harnessPath, module);
harness.filename = harnessPath;
harness.paths = module.paths;
const prefix = fs.readFileSync(harnessPath, 'utf8').split('(async () => {')[0];
harness._compile(prefix +
  "\nmodule.exports = { localizeKernelLoadFailure: require(path.join(root, 'proxy/core/ProxyManager.ets')).localizeKernelLoadFailure };\n",
  harnessPath);
const { localizeKernelLoadFailure } = harness.exports;
assert.equal(typeof localizeKernelLoadFailure, 'function');

const missingKernel = '当前设备未提供 mihomo 内核（x86_64 模拟器常见），无法开启代理';
const genericFailure = '代理内核加载失败，已阻止联网，请重试';
for (const raw of [
  'dlopen failed: library "libmihomo_core.so" not found',
  'open libmihomo_core.so: No such file or directory',
  'NAPI load failed: dlopen returned ENOENT'
]) {
  const userMessage = localizeKernelLoadFailure(raw);
  assert.equal(userMessage, missingKernel);
  assert.doesNotMatch(userMessage, /dlopen|libmihomo_core\.so|No such file/i,
    'native load text must never reach a gate error banner');
}
const unknown = 'native loader returned status 17';
assert.equal(localizeKernelLoadFailure(unknown), genericFailure);
assert.doesNotMatch(localizeKernelLoadFailure(unknown), /status 17/,
  'unknown native detail must also stay out of the user message');

console.log('PASS kernel-load gate localization (raw native errors stay out of UI banners)');
