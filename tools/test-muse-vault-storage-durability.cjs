'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.env.ARKWEB_TYPESCRIPT ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

const root = path.resolve(__dirname, '../entry/src/main/ets');

function methodSource(relativePath, className, methodName) {
  const file = path.join(root, relativePath);
  const source = fs.readFileSync(file, 'utf8');
  const parsed = ts.createSourceFile(file, source, ts.ScriptTarget.Latest, true, ts.ScriptKind.TS);
  const owner = parsed.statements.find(node => ts.isClassDeclaration(node) && node.name?.text === className);
  assert.ok(owner, className + ' declaration');
  const method = owner.members.find(node => ts.isMethodDeclaration(node) &&
    node.name?.getText(parsed) === methodName);
  assert.ok(method, className + '.' + methodName);
  return method.getText(parsed);
}

function createClass(source, filename, values) {
  const compiled = ts.transpileModule(source, {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText;
  const sandbox = Object.assign({ module: { exports: {} }, exports: {} }, values);
  vm.runInNewContext(compiled, sandbox, { filename });
  return sandbox.module.exports;
}

const repositoryFile = path.join(root, 'profiles/ProfileRepository.ets');
const repositorySource = fs.readFileSync(repositoryFile, 'utf8');
const repositoryMethods = [
  methodSource('profiles/ProfileRepository.ets', 'ProfileRepository', 'loadVault'),
  methodSource('profiles/ProfileRepository.ets', 'ProfileRepository', 'loadVaultLocked'),
  methodSource('profiles/ProfileRepository.ets', 'ProfileRepository', 'loadVaultStrictLocked')
].join('\n');
const ProfileRepository = createClass(
  'class ProfileRepository {\n' +
    'constructor() { this.entry = { cookieCount: 0 }; this.cipher = null; this.vault = { decryptString: async value => value }; }\n' +
    'serialize(action) { return action(); }\n' +
    'assertInitialized() {}\n' +
    'findEntry() { return this.entry; }\n' +
    'vaultPath() { return "vault.enc"; }\n' +
    'async readAccountFile() { return this.cipher; }\n' +
    'async parseVaultJson(raw) { return JSON.parse(raw); }\n' +
    repositoryMethods +
    '\n}\nmodule.exports = ProfileRepository;',
  repositoryFile,
  {}
);

const isolatorFile = path.join(root, 'profiles/SessionIsolator.ets');
const captureMethod = methodSource('profiles/SessionIsolator.ets', 'SessionIsolator', 'captureActiveProfile');
const restoreMethod = methodSource('profiles/SessionIsolator.ets', 'SessionIsolator', 'restoreProfileSession');
const SessionIsolator = createClass(
  'class SessionIsolator {\n' +
    'constructor(repo, cookies) { this.repo = repo; this.restoreHealthy = false; this.logger = { warn() {}, error() {}, info() {} }; this.ops = { fetchAllCookies: async () => cookies }; }\n' +
    'static mapWebCookies(raw) { return raw; }\n' +
    captureMethod + '\n' + restoreMethod +
    '\n}\nmodule.exports = SessionIsolator;',
  isolatorFile,
  {
    TAG: 'SessionIsolator',
    AUTHENTICATED_VAULT_COOKIE_THRESHOLD: 20,
    buildStorageCaptureJs: () => '',
    parseStorageCaptureJson: () => ({
      origin: 'https://muse.ai', localStorage: [], sessionStorage: [], capturedAt: 1
    }),
    isAllowedMuseHost: () => true,
    sanitizeStorageSnapshot: snapshot => snapshot,
    sanitizeVaultPayload: loaded => loaded,
    shouldSkipSuspiciousEmptyVaultOverwrite: (stored, captured, loaded) =>
      stored >= 20 && (captured === 0 || (!loaded && captured < stored))
  }
);

(async () => {
  const repository = new ProfileRepository();
  assert.equal(await repository.loadVault('profile-a'), null,
    'an absent vault with a zero-cookie index entry is a genuine missing session');
  repository.entry.cookieCount = 1;
  await assert.rejects(repository.loadVault('profile-a'), /Missing saved session/,
    'a missing vault contradicting the index is a read error');
  repository.entry.cookieCount = 0;
  repository.cipher = '';
  await assert.rejects(repository.loadVault('profile-a'), /Empty session file/,
    'an empty on-disk vault is not confused with an absent vault');
  repository.cipher = 'cipher';
  repository.vault = { decryptString: async () => { throw new Error('HUKS unavailable'); } };
  await assert.rejects(repository.loadVault('profile-a'), /HUKS unavailable/,
    'decrypt failures propagate instead of becoming null');

  let saveCalls = 0;
  const failingRepo = {
    async loadVault() { throw new Error('transient vault read failure'); },
    async saveVault() { saveCalls++; }
  };
  const blocked = new SessionIsolator(failingRepo, []);
  const skippedPayload = await blocked.captureActiveProfile('profile-a',
    'https://muse.ai/app', async () => '{}', false, false);
  assert.equal(skippedPayload.cookies.length, 0);
  assert.equal(saveCalls, 0, 'read failure plus an untrusted capture never overwrites the vault');
  await assert.rejects(blocked.captureActiveProfile('profile-a',
    'https://muse.ai/app', async () => '{}', false, true), /无法读取现有账号会话/,
  'durable capture reports the failed vault read');

  const authenticatedCookies = Array.from({ length: 20 }, (_, index) => ({ name: 'c' + index }));
  const authenticated = new SessionIsolator(failingRepo, authenticatedCookies);
  await authenticated.captureActiveProfile('profile-a', 'https://muse.ai/app',
    async () => '{}', true, false);
  assert.equal(saveCalls, 1,
    'a completed authenticated capture may replace a vault after an unreadable prior vault');

  const restoreFailure = new SessionIsolator({
    async loadVault() { throw new Error('decrypt failed'); }
  }, []);
  assert.equal(await restoreFailure.restoreProfileSession('profile-a'), null);
  assert.equal(restoreFailure.restoreHealthy, false, 'decrypt failure never certifies a clean jar');
  const missingRestore = new SessionIsolator({ async loadVault() { return null; } }, []);
  assert.equal(await missingRestore.restoreProfileSession('profile-a'), null);
  assert.equal(missingRestore.restoreHealthy, true, 'a real missing vault is a healthy fresh session');

  assert.match(repositorySource, /loadVaultLocked\(profileId: string\)[\s\S]*?return this\.loadVaultStrictLocked\(profileId\);/);
  const prefsFile = path.join(root, 'core/storage/PreferencesStore.ets');
  const prefsMethods = [
    methodSource('core/storage/PreferencesStore.ets', 'PreferencesStore', 'putString'),
    methodSource('core/storage/PreferencesStore.ets', 'PreferencesStore', 'getString'),
    methodSource('core/storage/PreferencesStore.ets', 'PreferencesStore', 'putStringDurable'),
    methodSource('core/storage/PreferencesStore.ets', 'PreferencesStore', 'getNumber'),
    methodSource('core/storage/PreferencesStore.ets', 'PreferencesStore', 'putNumber'),
    methodSource('core/storage/PreferencesStore.ets', 'PreferencesStore', 'putNumberDurable'),
    methodSource('core/storage/PreferencesStore.ets', 'PreferencesStore', 'requireReadyStore'),
    methodSource('core/storage/PreferencesStore.ets', 'PreferencesStore', 'scheduleFlush'),
    methodSource('core/storage/PreferencesStore.ets', 'PreferencesStore', 'drainFlush'),
    methodSource('core/storage/PreferencesStore.ets', 'PreferencesStore', 'flushDurable')
  ].join('\n');
  const PreferencesStore = createClass(
    'class PreferencesStore {\n' +
      'constructor() { this.store = null; this.flushInFlight = null; this.writeRevision = 0; this.durableWrites = new Map(); }\n' +
      prefsMethods +
      '\n}\nmodule.exports = PreferencesStore;',
    prefsFile,
    { TAG: 'PrefsStore', appLogger: { error() {}, errorObject() {}, warn() {} } }
  );
  const memory = new Map([['epoch', 7], ['registry', 'before']]);
  let disk = new Map(memory);
  let failFlush = true;
  const preferences = new PreferencesStore();
  preferences.store = {
    putSync(key, value) { memory.set(key, value); },
    deleteSync(key) { memory.delete(key); },
    getSync(key, fallback) { return memory.has(key) ? memory.get(key) : fallback; },
    hasSync(key) { return memory.has(key); },
    async flush() {
      if (failFlush) throw new Error('synthetic disk failure');
      disk = new Map(memory);
    }
  };
  await assert.rejects(preferences.putNumberDurable('epoch', 8), /关键状态保存失败/,
    'putNumberDurable reports a failed disk flush');
  assert.equal(memory.get('epoch'), 7,
    'putNumberDurable restores the prior number in memory when the flush fails');
  failFlush = false;
  await preferences.putNumber('unrelated', 1);
  assert.equal(disk.get('epoch'), 7,
    'a later unrelated flush cannot commit a rejected number draft');

  failFlush = true;
  await assert.rejects(preferences.putNumberDurable('newEpoch', 9), /关键状态保存失败/,
    'putNumberDurable reports a failed first write');
  assert.equal(memory.has('newEpoch'), false,
    'a failed number write for an absent key is removed from memory');

  failFlush = true;
  await assert.rejects(preferences.putString('registry', 'after'), /关键状态保存失败/,
    'putString observes a failed durable flush');
  assert.equal(memory.get('registry'), 'before',
    'putString restores the prior string in memory when the flush fails');

  memory.set('counter', 1);
  disk = new Map(memory);
  const first = preferences.putNumberDurable('counter', 2);
  const second = preferences.putNumberDurable('counter', 3);
  await assert.rejects(first, /关键状态保存失败/);
  await assert.rejects(second, /关键状态保存失败/);
  assert.equal(memory.get('counter'), 1,
    'same-key durable number writes roll back serially to the last committed value');

  console.log('PASS Muse vault and preference durability regressions');
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
