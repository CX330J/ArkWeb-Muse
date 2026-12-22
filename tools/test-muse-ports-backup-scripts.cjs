'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = file => fs.readFileSync(path.join(root, file + '.ets'), 'utf8');
function compile(source, globals = {}, imports = {}) {
  const module = { exports: {} };
  const js = ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
  } }).outputText;
  new Function('module', 'exports', 'require', ...Object.keys(globals), js)(module, module.exports,
    name => { assert.ok(Object.hasOwn(imports, name), 'unexpected import: ' + name); return imports[name]; },
    ...Object.values(globals));
  return module.exports;
}
function section(source, start, end) {
  const from = source.indexOf(start), to = end ? source.indexOf(end, from) : source.length;
  assert.ok(from >= 0 && to > from, 'missing source boundary: ' + start);
  return source.slice(from, to);
}
const constants = compile(read('proxy/core/ProxyConstants'));
const settings = compile(read('proxy/core/ProxySettings'), {}, {
  '../../core/logging/SafeLogger': { appLogger: { warn() {} } },
  '../../contracts/ProxyContracts': {
    ProxyMode: { DIRECT: 'direct', STANDARD: 'standard', CHAINED: 'chained' },
    LandingProtocol: { VLESS: 'vless' }, TransitSelectionMode: { AUTO_FALLBACK_POOL: 'auto' }
  },
  '../../contracts/NetworkAutomationContracts': {},
  './NetworkAutoRuleEngine': { createDefaultAutomationConfig: () => ({}) },
  './ProxyConstants': constants
});
const defaults = { mixedPort: constants.DEFAULT_MIXED_PORT, controllerPort: constants.DEFAULT_CONTROLLER_PORT };
const service = read('core/backup/CapsuleBackupService');
const view = fs.readFileSync(path.resolve(__dirname, '../entry/src/main/ets/ui/proxy/ProxyTabView.ets'), 'utf8');
const webScripts = read('web/WebEnhancementScripts');
let passed = 0;
async function test(name, body) { await body(); passed++; console.log('PASS ' + name); }

function portCases() {
  const cases = [
    [1, 65535, { mixedPort: 1, controllerPort: 65535 }],
    [65535, 1, { mixedPort: 65535, controllerPort: 1 }],
    [23456, 34567, { mixedPort: 23456, controllerPort: 34567 }],
    [23456, 23456, defaults],
    [0, defaults.mixedPort, defaults],
    [defaults.controllerPort, 0, defaults]
  ];
  for (const invalid of [-1, 0, 1.5, 65535.5, 65536, Infinity, -Infinity, NaN, '8080', null, undefined]) {
    cases.push([invalid, 23456, { mixedPort: defaults.mixedPort, controllerPort: 23456 }]);
    cases.push([23456, invalid, { mixedPort: 23456, controllerPort: defaults.controllerPort }]);
  }
  return cases;
}

(async () => {
  await test('listener ports reject invalid bounds and reset both on direct/fallback collision', () => {
    for (const [mixed, controller, expected] of portCases()) {
      assert.deepEqual(settings.resolveListenerPorts(mixed, controller), expected);
    }
  });
  await test('loadAll validates the persisted pair before publishing the snapshot', async () => {
    for (const [mixed, controller, expected] of portCases()) {
      const prefs = {
        getNumber(key, fallback) {
          return key === settings.KEY_MIXED_PORT ? mixed : key === settings.KEY_CONTROLLER_PORT ? controller : fallback;
        },
        getString: (_key, fallback) => fallback, getBoolean: (_key, fallback) => fallback
      };
      const store = new settings.ProxySettingsStore(prefs, null);
      const snapshot = await store.loadAll();
      assert.equal(snapshot.mixedPort, expected.mixedPort);
      assert.equal(snapshot.controllerPort, expected.controllerPort);
    }
  });
  await test('capsule restore normalizes ports before persisting, including omitted ports', async () => {
    for (const [mixed, controller, expected] of portCases()) {
      const writes = new Map(), events = [];
      const snapshot = { settings: [{ id: 'mixedPort', value: mixed }, { id: 'controllerPort', value: controller }],
        subscriptions: [], activeSubscription: '' };
      const api = compile(section(service, 'export async function applyPendingCapsuleRestore('), {
        PENDING_RESTORE: '/restore', SUB_DIR: 'subs', KEY_AUTO_SCHEDULE: 'schedule', KEY_REGISTRY: 'registry', KEY_ACTIVE_ID: 'active',
        fileExists: async () => true, readText: async () => '{}', readCapsuleSnapshot: () => snapshot,
        parsePendingRestoreText: () => snapshot,
        quarantinePendingRestore: async () => {},
        resolveListenerPorts: settings.resolveListenerPorts,
        CAPSULE_FIELDS: [{ id: 'mixedPort', key: 'mixed' }, { id: 'controllerPort', key: 'controller' }],
        getStore: () => ({ putSync: (k, v) => writes.set(k, v), deleteSync: k => writes.delete(k),
          flush: async () => events.push('flush') }),
        removeFile: async () => events.push('remove')
      });
      await api.applyPendingCapsuleRestore({ filesDir: '/fixture' });
      assert.equal(writes.get('mixed'), expected.mixedPort);
      assert.equal(writes.get('controller'), expected.controllerPort);
      assert.deepEqual(events, ['flush', 'remove']);
    }
  });
  const invalidCapsule = compile(section(read('core/backup/CapsuleBackupCodec'),
    'export function invalidCapsule()', '/** UTF-8 size')).invalidCapsule;
  await test('landing credentials convert malformed JSON to a clean capsule error without side effects', async () => {
    const calls = [];
    const api = compile(section(service, 'async function transferLandingCredentials(', '\nasync function transferSecret(')
      + '\nmodule.exports = { transferLandingCredentials };', {
      invalidCapsule, transferSecret: async (...args) => { calls.push(args); return 'converted'; }
    });
    for (const restore of [false, true]) {
      for (const value of ['{', '{"landing":', 'not-json', '[', 'null', '{}']) {
        const setting = { value };
        await assert.rejects(api.transferLandingCredentials(setting, restore), error => {
          assert.equal(error.message, invalidCapsule().message);
          assert.equal(error instanceof SyntaxError, false);
          return true;
        });
        assert.equal(setting.value, value);
      }
    }
    assert.deepEqual(calls, []);
  });
  await test('valid landing credentials still transfer both secrets in export and restore directions', async () => {
    for (const restore of [false, true]) {
      const calls = [], setting = { value: JSON.stringify({ landing: {
        passwordEncrypted: 'password-fixture', uuidOrSecretEncrypted: 'uuid-fixture', server: 'fixture.invalid'
      } }) };
      const api = compile(section(service, 'async function transferLandingCredentials(', '\nasync function transferSecret(')
        + '\nmodule.exports = { transferLandingCredentials };', {
        invalidCapsule, transferSecret: async (value, direction) => { calls.push([value, direction]); return 'converted-' + value; }
      });
      await api.transferLandingCredentials(setting, restore);
      assert.deepEqual(calls, [['password-fixture', restore], ['uuid-fixture', restore]]);
      assert.deepEqual(JSON.parse(setting.value).landing, { passwordEncrypted: 'converted-password-fixture',
        uuidOrSecretEncrypted: 'converted-uuid-fixture', server: 'fixture.invalid' });
    }
  });
  await test('preset chip ForEach keys remain stable as selection state changes', () => {
    const gain = section(view, 'ForEach(SWITCH_GAIN_PRESETS', '\n            }');
    const probe = section(view, 'ForEach(PROBE_INTERVAL_PRESETS', '\n            }');
    const cooldown = section(view, 'ForEach(SWITCH_COOLDOWN_PRESETS', '\n            }');
    assert.match(gain, /\(gain: number\) => 'g_' \+ gain\.toString\(\)\)/);
    assert.match(probe, /\(seconds: number\) => 'p_' \+ seconds\.toString\(\)\)/);
    assert.match(cooldown, /\(seconds: number\) => 'c_' \+ seconds\.toString\(\)\)/);
    for (const block of [gain, probe, cooldown]) {
      assert.doesNotMatch(block, /_on|_off/);
      assert.match(block, /this\.[\s\S]*(?:Chip|PresetChip)/);
    }
    assert.match(section(view, 'probePresetChip(seconds: number, label: string)', '\n  @Builder'),
      /this\.autoProbeIntervalSec === seconds/);
    assert.match(section(view, 'cooldownPresetChip(seconds: number, label: string)', '\n  @Builder'),
      /this\.autoSwitchCooldownSec === seconds/);
    assert.match(section(view, 'gainPresetChip(gain: number)', '\n  @Builder'),
      /this\.autoSwitchGainMs === gain/);
  });
  await test('nav SVGs are batch-measured before raster-reset writes and navProbe stays layout-free', () => {
    const flush = section(webScripts, "'var flushNavQueue=", "'var scheduleNavReset=");
    const measure = flush.indexOf('navSvgReady(svg)');
    const firstWrite = flush.indexOf('resetNavSvg(ready[j],true)');
    assert.ok(measure >= 0 && firstWrite > measure);
    assert.match(flush, /var ready=\[\]/);
    assert.equal((flush.match(/navSvgReady\(svg\)/g) || []).length, 1);
    const probe = section(webScripts, "'var navProbe=", "'var scheduleHoldCheck=");
    assert.ok(probe.includes('VEC.indexOf(nm)>=0){return false;}'));
    assert.doesNotMatch(probe, /offset(?:Height|Width)|getBoundingClientRect|getComputedStyle/);
    assert.match(webScripts, /entry\.added\.push\(\{node:an0,styleHit:anStyle,navHit:anNav\}\);/);
    assert.match(webScripts, /entry\.removed\.push\(\{node:rn0,styleHit:rnStyle,navHit:rnNav\}\);/);
    assert.match(webScripts, /if\(an\.navHit\)\{/);
    assert.match(webScripts, /if\(rn\.navHit\)\{strong=true;hit=true;\}/);
    assert.match(webScripts, /navMutations\.push\(entry\)/);
  });
  console.log('PASS total=' + passed);
})().catch(err => { console.error(err); process.exitCode = 1; });
