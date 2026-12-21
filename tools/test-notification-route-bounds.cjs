'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2] || path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));

const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = name => fs.readFileSync(path.join(root, name + '.ets'), 'utf8');
require.extensions['.ets'] = (module, filename) => {
  const result = ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  });
  module._compile(result.outputText, filename);
};

const models = require(path.join(root, 'core/notifications/NotificationModels.ets'));
const config = require(path.join(root, 'core/constants/AppConfig.ets'));
const policy = require(path.join(root, 'core/notifications/DirectPushPolicy.ets'));

function statements(source, names) {
  const file = ts.createSourceFile('fixture.ts', source, ts.ScriptTarget.Latest, true);
  return names.map(name => {
    const statement = file.statements.find(node => node.name?.text === name);
    assert.ok(statement, `Missing production declaration: ${name}`);
    return statement.getText(file);
  }).join('\n');
}

function methods(source, className, names) {
  const file = ts.createSourceFile('fixture.ts', source, ts.ScriptTarget.Latest, true);
  const klass = file.statements.find(node => ts.isClassDeclaration(node) && node.name?.text === className);
  assert.ok(klass, `Missing production class: ${className}`);
  return names.map(name => {
    const member = klass.members.find(node => node.name?.getText(file) === name);
    assert.ok(member, `Missing production method: ${name}`);
    return member.getText(file);
  }).join('\n');
}

const abilitySource = read('entryability/EntryAbility');
const abilityCode = ts.transpileModule(
  statements(abilitySource, ['parseBoundedWantNumber']) +
  '\nclass Harness {' + methods(abilitySource, 'EntryAbility', [
    'extractNotificationRoute', 'readWantString', 'readWantNumber', 'hasOversizedWantField'
  ]) + '}\nmodule.exports = Harness;',
  { compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS } }
).outputText;
const abilityModule = { exports: {} };
vm.runInNewContext(abilityCode, {
  module: abilityModule,
  exports: abilityModule.exports,
  serializeNotificationRoute: models.serializeNotificationRoute,
  DIRECT_PUSH_ACTION: policy.DIRECT_PUSH_ACTION,
  validDirectPushRoute: policy.validDirectPushRoute,
  extractStrictMuseHttpsUrl: config.extractStrictMuseHttpsUrl,
  MAX_NOTIFICATION_ROUTE_FIELD_LENGTH: models.MAX_NOTIFICATION_ROUTE_FIELD_LENGTH,
  Number
});
const Ability = abilityModule.exports;

let passed = 0;
function test(name, body) {
  body();
  passed++;
  console.log('PASS ' + name);
}

const valid = {
  profileId: 'profile_A',
  sessionId: 'session_1',
  url: 'https://muse.ai/thread/session_1',
  mainConversation: false,
  notificationId: 7,
  action: 'open',
  nonce: 1730000000000
};

test('route JSON and individual fields stay within bounded budgets', () => {
  const giant = 'x'.repeat(models.MAX_NOTIFICATION_ROUTE_FIELD_LENGTH + 1);
  assert.equal(models.parseNotificationRoute(JSON.stringify({ ...valid, profileId: giant })), null);
  assert.equal(models.parseNotificationRoute(JSON.stringify({ ...valid, sessionId: giant })), null);
  assert.equal(models.parseNotificationRoute(JSON.stringify({ ...valid, url: 'https://muse.ai/' + giant })), null);
  assert.equal(models.parseNotificationRoute(JSON.stringify({ ...valid, action: giant })), null);
  assert.equal(models.parseNotificationRoute(' '.repeat(models.MAX_NOTIFICATION_ROUTE_JSON_LENGTH + 1)), null);
  assert.equal(models.serializeNotificationRoute({ ...valid, profileId: giant }), '');
  assert.equal(models.serializeNotificationRoute({ ...valid, action: giant }), '');
});

test('route parser rejects arrays, nulls, wrong field types and non-finite numbers', () => {
  assert.equal(models.parseNotificationRoute(null), null);
  assert.equal(models.parseNotificationRoute({}), null);
  assert.equal(models.parseNotificationRoute('[]'), null);
  assert.equal(models.parseNotificationRoute('null'), null);
  for (const patch of [
    { profileId: 1 }, { sessionId: 1 }, { url: 1 }, { action: 1 },
    { mainConversation: 'true' }, { notificationId: '7' }, { nonce: '7' },
    { notificationId: 1.5 }, { notificationId: -1 }, { notificationId: 2147483648 },
    { nonce: 1.5 }, { nonce: 0 }, { nonce: 9007199254740992 }
  ]) {
    assert.equal(models.parseNotificationRoute(JSON.stringify({ ...valid, ...patch })), null, JSON.stringify(patch));
  }
  assert.equal(models.parseNotificationRoute('{"profileId":"p","notificationId":1e400}'), null);
});

test('normal route serialization and parsing remain compatible', () => {
  const encoded = models.serializeNotificationRoute(valid);
  assert.ok(encoded.length > 0);
  const parsed = models.parseNotificationRoute(encoded);
  assert.equal(parsed.profileId, valid.profileId);
  assert.equal(parsed.sessionId, valid.sessionId);
  assert.equal(parsed.url, valid.url);
  assert.equal(parsed.notificationId, valid.notificationId);
  assert.equal(parsed.nonce, valid.nonce);
  assert.equal(models.serializeNotificationRoute({ ...valid, profileId: { toString() { return 'p'; } } }), '');
});

test('oversized Want fields are discarded before a route can be queued', () => {
  const ability = new Ability();
  const giant = 'x'.repeat(models.MAX_NOTIFICATION_ROUTE_FIELD_LENGTH + 1);
  const direct = {
    parameters: {
      'muse.profileId': 'profile_A',
      'muse.sessionId': giant,
      'muse.url': 'https://muse.ai/thread/session_1',
      'muse.mainConversation': 'false',
      'muse.notificationId': '7',
      'muse.action': policy.DIRECT_PUSH_ACTION,
      'muse.serviceId': 'muse',
      'muse.nonce': '1730000000000'
    }
  };
  assert.equal(ability.extractNotificationRoute(direct), '');
});

test('Want string conversion failures are contained', () => {
  const ability = new Ability();
  let conversions = 0;
  const hostile = { toString() { throw new Error('fixture'); } };
  assert.equal(ability.readWantString({ bad: hostile }, 'bad'), '');
  const changing = { toString() { conversions++; return conversions === 1 ? 'p' : 'x'.repeat(5000); } };
  assert.equal(ability.extractNotificationRoute({ parameters: { 'muse.profileId': changing } }), '');
  assert.equal(conversions, 0, 'validation must not execute hostile conversion methods');
});

console.log(`Notification route bounds: ${passed} tests passed.`);
