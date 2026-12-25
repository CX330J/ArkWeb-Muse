'use strict';

const assert = require('node:assert/strict');
const { test } = require('node:test');
const lib = require('./audit_lib.cjs');
const scroll = require('./02_three_app_scroll_stress.cjs');
const { bundle, ability } = lib.APPS.muse;
const parse = text => lib.parseLaunch(text, bundle, ability);

test('aa -W records the reported mode and TotalTime, never WaitTime or host sleep', async () => {
  for (const mode of ['Cold', 'Hot']) {
    const hdc = { shell: async command => {
      assert.equal(command, `aa start -b ${bundle} -a ${ability} -W`);
      return `StartMode: ${mode}\r\nBundleName: ${bundle}\r\nAbilityName: ${ability}\r\nTotalTime: 0 ms\r\nWaitTime: 327`;
    } };
    const receipt = await lib.startApp(hdc, bundle, ability);
    assert.equal(receipt.mode, mode);
    assert.equal(receipt.totalTimeMs, 0);
    assert.equal(receipt.waitTimeMs, 327);
  }
  assert.equal(parse('start ability successfully.\nWaitTime: 50').totalTimeMs, lib.UNAVAILABLE);
  assert.equal(parse('StartMode: Cold\nTotalTime: -4').totalTimeMs, lib.UNAVAILABLE);
});

test('ambiguous, locked, rejected and unrelated launch replies never pass', () => {
  for (const reply of ['', 'unknown option -W', 'error: failed', 'StartMode: Cold\nStartMode: Hot',
    'StartMode: Hot\nBundleName: other', 'StartMode: Cold\nAbilityName: Other', 'StartMode: Hot\n[Fail]']) {
    assert.equal(parse(reply).ok, false);
  }
  assert.equal(parse('Error Code: 10106102').status, 'blocked_screen_locked');
});

test('RSS uses exact kB fields, rejects ambiguous PIDs and never substitutes PSS', async () => {
  for (const text of ['NotVmRSS: 47 kB', 'VmRSS: 42 MB', 'VmRSS: 22 kBytes', 'VmRSS: 1\nkB', 'VmHWM: 99 kB']) {
    assert.equal(lib.parseProcStatus(text).rssKb, null);
  }
  assert.equal(lib.parseProcStatus('Name: test\r\nVmRSS:\t0 kB\r\n').rssKb, 0);
  assert.equal(await lib.pidFor({ tryShell: async () => ({ ok: true, text: '10 20' }) }, bundle), '');
  assert.equal((await lib.sampleMemory({}, '0')).rssKb, lib.UNAVAILABLE);
  const hdc = { tryShell: async command => ({ ok: command.startsWith('hidumper'), text: 'Total 77 0 0 0 0 0 0 0 0 0' }) };
  const sample = await lib.sampleMemory(hdc, 42);
  assert.equal(sample.pssTotalKb, 77);
  assert.equal(sample.rssKb, lib.UNAVAILABLE);
});

test('RSS peak and signed change stay scoped to the initial PID', () => {
  const samples = [100, 170, 90].map(rssKb => ({ pid: 42, rssKb }));
  const valid = scroll.summarizeMemory(samples);
  assert.equal(valid.rssDelta, -10);
  assert.equal(valid.rssPeak, 170);
  const changed = scroll.summarizeMemory([...samples, { pid: 43, rssKb: 300 }]);
  assert.equal(changed.rssPeak, 170);
  assert.equal(changed.rssDelta, lib.UNAVAILABLE);
  assert.equal(changed.rssEnd, lib.UNAVAILABLE);
});
