'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));

const aborts = [];
let nextHandle = 0;
let failInit = false;
let failFinish = true;
let failAbort = false;
const huks = {
  HuksTag: { HUKS_TAG_ALGORITHM: 1, HUKS_TAG_KEY_SIZE: 2, HUKS_TAG_PURPOSE: 3,
    HUKS_TAG_BLOCK_MODE: 4, HUKS_TAG_PADDING: 5, HUKS_TAG_NONCE: 6, HUKS_TAG_AE_TAG: 7 },
  HuksKeyAlg: { HUKS_ALG_AES: 1 },
  HuksKeySize: { HUKS_AES_KEY_SIZE_256: 256 },
  HuksKeyPurpose: { HUKS_KEY_PURPOSE_ENCRYPT: 1, HUKS_KEY_PURPOSE_DECRYPT: 2 },
  HuksCipherMode: { HUKS_MODE_GCM: 1 },
  HuksKeyPadding: { HUKS_PADDING_NONE: 1 },
  initSession: async () => {
    if (failInit) throw Error('synthetic init failure');
    return { handle: ++nextHandle };
  },
  finishSession: async () => {
    if (failFinish) throw Error('synthetic finish failure');
    return { outData: new Uint8Array(17).fill(9) };
  },
  abortSession: async handle => {
    aborts.push(handle);
    if (failAbort) throw Error('synthetic abort failure');
  },
  isKeyItemExist: async () => true,
  generateKeyItem: async () => {}
};
const kit = {
  '@kit.CryptoArchitectureKit': { cryptoFramework: {
    createRandom: () => ({ generateRandomSync: length => ({ data: new Uint8Array(length).fill(7) }) })
  } },
  '@kit.UniversalKeystoreKit': { huks },
  '@kit.BasicServicesKit': {
    SuppressWarnings: () => () => {},
    SuppressWarningsType: { SYSCAP: 'SYSCAP' }
  },
  '../../contracts/CoreContracts': {},
  '../RetryableInit': { RetryableInit: class { run(operation) { return operation(); } } },
  '../logging/SafeLogger': { appLogger: { info() {}, warn() {}, error() {} } }
};
const originalLoad = Module._load;
const originalEtsLoader = require.extensions['.ets'];
Module._load = function (name, parent, main) {
  return Object.hasOwn(kit, name) ? kit[name] : originalLoad.call(this, name, parent, main);
};
require.extensions['.ets'] = (loadedModule, filename) => {
  loadedModule._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};
global.canIUse = () => true;

const vaultModule = require(path.join(__dirname, '../entry/src/main/ets/core/security/HuksVault.ets'));
const vault = new vaultModule.HuksVault();
vault.ready = true;

async function main() {
  await assert.rejects(vault.encryptBytes(new Uint8Array([1, 2, 3])), /synthetic finish failure/);
  assert.deepEqual(aborts, [1], 'encrypt finish failure aborts its initialized HUKS handle');

  const envelope = new Uint8Array(1 + vaultModule.IV_LENGTH_BYTES + vaultModule.GCM_TAG_LENGTH_BYTES + 1);
  envelope[0] = vaultModule.ENVELOPE_VERSION;
  failAbort = true;
  await assert.rejects(vault.decryptBytes(envelope), /synthetic finish failure/,
    'an abort failure cannot replace the original decrypt failure');
  assert.deepEqual(aborts, [1, 2], 'decrypt finish failure also aborts its initialized HUKS handle');

  failFinish = false;
  failAbort = false;
  await vault.encryptBytes(new Uint8Array([4, 5, 6]));
  assert.deepEqual(aborts, [1, 2], 'a completed finish does not abort the session');

  failInit = true;
  await assert.rejects(vault.encryptBytes(new Uint8Array([7])), /synthetic init failure/);
  assert.deepEqual(aborts, [1, 2], 'an init failure has no session handle to abort');
  console.log('PASS encrypt/decrypt finish failures abort HUKS handles without masking crypto errors');
}

main().catch(error => { console.error(error); process.exitCode = 1; })
  .finally(() => {
    Module._load = originalLoad;
    if (originalEtsLoader) require.extensions['.ets'] = originalEtsLoader;
    else delete require.extensions['.ets'];
  });
