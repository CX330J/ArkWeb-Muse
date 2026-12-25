'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.TYPESCRIPT_MODULE || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.resolve(__dirname, '..');
function methodText(text, marker) {
  const start = text.indexOf(marker);
  assert.ok(start >= 0, marker);
  const open = text.indexOf('{', start);
  let depth = 0;
  let quote = '';
  for (let i = open; i < text.length; i++) {
    const ch = text[i];
    if (quote) { if (ch === quote && text[i - 1] !== '\\') quote = ''; continue; }
    if (ch === '\'' || ch === '"' || ch === '`') { quote = ch; continue; }
    if (ch === '{') depth++;
    if (ch === '}' && --depth === 0) return text.slice(start, i + 1);
  }
  throw new Error('unbalanced ' + marker);
}
require.extensions['.ets'] = (module, filename) => module._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
  compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
}).outputText, filename);

async function schedulerCases() {
  const { ProxyProbeScheduler, ProbePriority } = require(path.join(root, 'entry/src/main/ets/proxy/core/ProxyProbeScheduler.ets'));
  const scheduler = new ProxyProbeScheduler();
  let release;
  let cancelled = 0;
  const operation = pending => new Promise(resolve => {
    release = value => resolve(value);
    pending.add(() => { cancelled++; resolve(-2); });
  });
  const key = scheduler.probeKey('node', 'fixture', 1, ProbePriority.ACTIVE, 1000);
  const pendingA = new Set();
  const pendingB = new Set();
  let firstCurrent = true;
  let secondCurrent = true;
  const first = scheduler.run(key, 1, 1, () => firstCurrent, operation, pendingA);
  const second = scheduler.run(key, 1, 1, () => secondCurrent, operation, pendingB);
  assert.notEqual(first, second, 'joining owners receive independent waiter promises');
  for (const cancel of [...pendingA]) cancel();
  assert.equal(await first, -2, 'first owner is released independently');
  assert.equal(cancelled, 0, 'one owner leaving does not cancel the shared operation');
  release(37);
  assert.equal(await second, 37, 'remaining owner receives the shared result');
  firstCurrent = false;
  secondCurrent = false;
  assert.equal(scheduler.pendingCount(), 0);

  let activeResolve;
  const active = scheduler.runRound(['slow'], {
    generation: 1, networkEpoch: 1, deadlineAt: Date.now() + 1000,
    chained: false, priority: ProbePriority.RESERVE, url: 'fixture', probeTimeoutMs: 1000,
    current: () => true, probe: () => new Promise(resolve => { activeResolve = resolve; })
  });
  const deferredOptions = {
    generation: 1, networkEpoch: 1, deadlineAt: Date.now() + 1000,
    chained: false, priority: ProbePriority.RESERVE, url: 'other', probe: async () => 1,
    current: () => true
  };
  deferredOptions.probeTimeoutMs = 1000;
  const deferred = scheduler.runRound(['manual'], deferredOptions);
  assert.equal(scheduler.wasBusyRoundDeferred(deferred), true, 'busy result is scoped to its own deferred promise');
  assert.equal(scheduler.wasBusyRoundDeferred(deferred), false, 'deferred marker is consumed once');
  activeResolve(1);
  await active;
  const manual = scheduler.runRound(['manual'], {
    generation: 1, networkEpoch: 1, deadlineAt: Date.now() + 1000,
    chained: false, priority: ProbePriority.MANUAL_BATCH, url: 'manual', probeTimeoutMs: 1000, probe: async () => 1,
    current: () => true
  });
  assert.equal(scheduler.wasBusyRoundDeferred(manual), false, 'later manual round cannot inherit a stale busy marker');
  await manual;
  const coalesceOptions = {
    generation: 3, networkEpoch: 1, deadlineAt: Date.now() + 1000,
    chained: false, priority: ProbePriority.RESERVE, url: 'coalesce', probeTimeoutMs: 1000,
    current: () => true, probeCalls: 0, probe: async () => { coalesceOptions.probeCalls++; return 1; }
  };
  const coalescedA = scheduler.runRound(['same'], coalesceOptions);
  const coalescedB = scheduler.runRound(['same'], coalesceOptions);
  assert.notEqual(coalescedA, coalescedB, 'joined rounds get per-caller current-filtered promises');
  const coalescedRows = await Promise.all([coalescedA, coalescedB]);
  assert.deepEqual(coalescedRows.map(rows => rows.map(row => row.name)), [['same'], ['same']]);
  assert.equal(coalesceOptions.probeCalls, 1, 'identical rounds still share their probe operation');

  const ownerFlightScheduler = new ProxyProbeScheduler();
  const currentOwnerA = new Set();
  const currentOwnerB = new Set();
  let sharedProbeRelease;
  let canceledRequests = 0;
  const sharedRun = (pending) => new Promise(resolve => {
    sharedProbeRelease = resolve;
    pending.add(() => { canceledRequests++; resolve(-2); });
  });
  const ownerKey = ownerFlightScheduler.probeKey('node', 'owner-fixture', 1, ProbePriority.ACTIVE, 1000);
  const ownerProbeA = ownerFlightScheduler.run(ownerKey, 1, 1, () => true, sharedRun, currentOwnerA);
  const ownerProbeB = ownerFlightScheduler.run(ownerKey, 1, 1, () => true, sharedRun, currentOwnerB);
  for (const cancel of [...currentOwnerA]) cancel();
  assert.equal(canceledRequests, 0, 'one owner leaving does not abort the shared HTTP request');
  sharedProbeRelease(55);
  assert.equal(await ownerProbeA, -2);
  assert.equal(await ownerProbeB, 55);
  assert.equal(ownerFlightScheduler.pendingCount(), 0);
  const allOwnersScheduler = new ProxyProbeScheduler();
  const allOwnersA = new Set();
  const allOwnersB = new Set();
  let allOwnerCancelCount = 0;
  const allOwnerKey = allOwnersScheduler.probeKey('node', 'all-owner-fixture', 1, ProbePriority.ACTIVE, 1000);
  const allOwnerOperation = pending => new Promise(resolve => {
    pending.add(() => { allOwnerCancelCount++; resolve(-2); });
  });
  const allOwnerProbeA = allOwnersScheduler.run(allOwnerKey, 1, 1, () => true,
    allOwnerOperation, allOwnersA);
  const allOwnerProbeB = allOwnersScheduler.run(allOwnerKey, 1, 1, () => true,
    allOwnerOperation, allOwnersB);
  for (const cancel of [...allOwnersA]) cancel();
  assert.equal(allOwnerCancelCount, 0, 'shared operation survives the first owner leaving');
  for (const cancel of [...allOwnersB]) cancel();
  assert.equal(allOwnerCancelCount, 1, 'shared operation aborts when its last owner leaves');
  assert.deepEqual(await Promise.all([allOwnerProbeA, allOwnerProbeB]), [-2, -2]);
  for (let i = 0; i < 4; i++) await Promise.resolve();
  assert.equal(allOwnersScheduler.pendingCount(), 0);
  const unownedScheduler = new ProxyProbeScheduler();
  let firstUnownedCurrent = true;
  let secondUnownedCurrent = true;
  let unownedRelease;
  const unownedKey = unownedScheduler.probeKey('node', 'unowned-fixture', 1, ProbePriority.ACTIVE, 1000);
  const unownedOperation = () => new Promise(resolve => { unownedRelease = resolve; });
  const firstUnowned = unownedScheduler.run(unownedKey, 1, 1, () => firstUnownedCurrent, unownedOperation);
  const secondUnowned = unownedScheduler.run(unownedKey, 1, 1, () => secondUnownedCurrent, unownedOperation);
  firstUnownedCurrent = false;
  unownedRelease(56);
  assert.equal(await firstUnowned, -2, 'a stale unowned caller cannot borrow another caller current predicate');
  assert.equal(await secondUnowned, 56, 'a current unowned caller receives the shared result');
  const roundDeadline = Date.now() + 1000;
  const ownerA = new Set();
  const ownerB = new Set();
  let roundResolve;
  let currentA = true;
  const options = (current, owner) => ({
    generation: 2, networkEpoch: 1, deadlineAt: roundDeadline,
    chained: false, priority: ProbePriority.RESERVE, url: 'shared', probeTimeoutMs: 1000,
    current, owner, probe: () => new Promise(resolve => { roundResolve = resolve; })
  });
  const roundA = scheduler.runRound(['joined'], options(() => currentA, ownerA));
  const roundB = scheduler.runRound(['joined'], options(() => true, ownerB));
  currentA = false;
  scheduler.cancelRoundOwner(ownerA);
  assert.equal(ownerA.size, 0);
  assert.equal(ownerB.size, 1, 'the remaining owner retains its cancellation callback');
  roundResolve(44);
  assert.deepEqual(await roundA, [], 'departed owner receives no stale rows');
  assert.equal((await roundB).length, 1, 'one owner leaving does not cancel shared round work');
  assert.equal(ownerB.size, 0, 'completed round removes its owner callback');
  const unownedRoundScheduler = new ProxyProbeScheduler();
  let unownedRoundRelease;
  let joinedCurrent = true;
  const unownedRoundOptions = {
    generation: 4, networkEpoch: 1, deadlineAt: Date.now() + 1000,
    chained: false, priority: ProbePriority.RESERVE, url: 'unowned-round', probeTimeoutMs: 1000,
    current: () => true, probe: () => new Promise(resolve => { unownedRoundRelease = resolve; })
  };
  const unownedPrimary = unownedRoundScheduler.runRound(['joined'], unownedRoundOptions);
  const unownedJoined = unownedRoundScheduler.runRound(['joined'], {
    ...unownedRoundOptions, current: () => joinedCurrent
  });
  joinedCurrent = false;
  unownedRoundRelease(45);
  assert.equal((await unownedPrimary).length, 1);
  assert.deepEqual(await unownedJoined, [], 'a stale unowned round caller receives no shared rows');
  console.log('PASS scheduler multi-owner cancellation and scoped busy results');
}

function sourceCases() {
  const manager = fs.readFileSync(path.join(root, 'entry/src/main/ets/proxy/core/ProxyManager.ets'), 'utf8');
  assert.match(manager, /const HANDOFF_SETTLE_MS: number = 200;/);
  assert.match(manager, /private scheduleHandoffRetry\(generation: number, epoch: number, networkId: number, key: string,\s*delayMs: number = HANDOFF_SETTLE_MS\)/);
  assert.match(manager, /if \(this\.handoffRetryTimer !== -1 \|\| this\.handoffRetryEpoch === epoch \|\| this\.poolTasksStopped \|\|/);
  assert.match(manager, /this\.snapshot\.networkTransitionPending = true;/);
  assert.match(manager, /this\.persistValidatedPool\(\);\s*return;/);
  assert.match(manager, /if \(!this\.appForeground\)/);
  const ui = fs.readFileSync(path.join(root, 'entry/src/main/ets/ui/proxy/ProxyUiModels.ets'), 'utf8');
  const card = fs.readFileSync(path.join(root, 'entry/src/main/ets/ui/advanced/ChainedProxyCard.ets'), 'utf8');
  assert.match(ui, /tls\?: boolean;/);
  assert.match(ui, /tls: parsed\.tls/);
  assert.match(card, /tls\?: boolean;/);
  assert.match(card, /tls: draft\.tls/);
  assert.match(card, /const tlsOverridden: boolean = editor\.tls !== undefined/);
  assert.match(card, /tls: this\.editTlsOverride && \(!landingEndpointUnchanged \|\| this\.editTls\) \? this\.editTls/);
  global.AppStorage = { get: () => false, set: () => {} };
  const uiModels = require(path.join(root, 'entry/src/main/ets/ui/proxy/ProxyUiModels.ets'));
  const httpsDraft = uiModels.parseQuickLandingPreview('https://secure.example:443');
  const httpDraft = uiModels.parseQuickLandingPreview('http://secure.example:443');
  const socksDraft = uiModels.parseQuickLandingPreview('socks5+tls://secure.example:1080');
  assert.equal(httpsDraft.tls, true);
  assert.equal(httpDraft.tls, false);
  assert.equal(socksDraft.tls, true);
  const editorFunction = ts.transpileModule(
    methodText(card, 'export function quickDraftToEditor').replace('export function', 'function') + '\n',
    { compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.None } }).outputText;
  const quickDraftToEditor = new Function(editorFunction + '; return quickDraftToEditor;')();
  assert.equal(quickDraftToEditor(httpsDraft).tls, true);
  const socksEditor = quickDraftToEditor(socksDraft);
  const emitMethod = methodText(card, 'private emitConfig');
  const emitClass = ts.transpileModule('class Card { ' + emitMethod + ' }', {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText;
  const Card = new Function('stripLegacyLandingPrefix', 'parsePortOr', emitClass + '; return Card;')
    (value => value, (value, fallback) => Number(value) || fallback);
  const instance = new Card();
  instance.config = { enabled: true, transitMode: 'auto', pinnedTransitNode: '',
    landing: { enabled: true, name: '', protocol: httpsDraft.protocol, server: httpsDraft.server,
      port: httpsDraft.port, username: '', passwordEncrypted: '', uuidOrSecretEncrypted: '',
      sni: '', skipCertVerify: false, tls: true },
    probeTransitSeparately: true, consecutiveFailThreshold: 3, switchCooldownSeconds: 1,
    fallbackPoolSize: 1, maxSlotsPerSharedHost: 1, strictProtocolGate: true,
    rejectOverseasQuic: true, bypassAirportDomains: [] };
  Object.assign(instance, { editName: '', editProtocol: httpsDraft.protocol, editServer: httpsDraft.server,
    editPortText: String(httpsDraft.port), editUsername: '', editSecret: '', editSni: '',
    editSkipCertVerify: false, editTls: false, editTlsOverride: false, onConfigChange: () => {} });
  assert.equal(instance.emitConfig().landing.tls, true, 'same endpoint preserves previous TLS');
  const sameEndpointHttp = new Card();
  Object.assign(sameEndpointHttp, instance);
  Object.assign(sameEndpointHttp, { editProtocol: httpDraft.protocol, editServer: httpDraft.server,
    editPortText: String(httpDraft.port), editTls: httpDraft.tls, editTlsOverride: true });
  assert.equal(sameEndpointHttp.emitConfig().landing.tls, true,
    'an explicit non-TLS scheme cannot erase saved TLS for the unchanged endpoint');
  const changedHttpEndpoint = new Card();
  Object.assign(changedHttpEndpoint, sameEndpointHttp);
  Object.assign(changedHttpEndpoint, { editServer: 'other.example' });
  assert.equal(changedHttpEndpoint.emitConfig().landing.tls, false,
    'a changed endpoint adopts the explicit non-TLS scheme');
  const socksInstance = new Card();
  Object.assign(socksInstance, instance);
  socksInstance.config = { ...instance.config, landing: { ...instance.config.landing,
    protocol: socksDraft.protocol, server: socksDraft.server, port: socksDraft.port, tls: false } };
  Object.assign(socksInstance, { editProtocol: socksEditor.protocol, editServer: socksEditor.server,
    editPortText: socksEditor.portText, editTls: socksEditor.tls, editTlsOverride: true });
  assert.equal(socksInstance.emitConfig().landing.tls, true, 'socks5+tls draft emits TLS true');
  const saveMethod = methodText(manager, 'private scheduleValidatedPoolSave');
  const saveClass = ts.transpileModule('class Manager { ' + saveMethod + ' }', {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText;
  const Manager = new Function('POOL_PERSIST_DEBOUNCE_MS', saveClass + '; return Manager;')(1000);
  const save = new Manager();
  let writes = 0;
  let timers = 0;
  save.poolTasksStopped = false;
  save.poolPersistTimer = -1;
  save.persistValidatedPool = () => { writes++; };
  const oldSetTimeout = global.setTimeout;
  global.setTimeout = () => { timers++; return 1; };
  let clears = 0;
  const oldClearTimeout = global.clearTimeout;
  global.clearTimeout = id => { if (id === 7) clears++; };
  save.appForeground = false;
  save.scheduleValidatedPoolSave();
  assert.equal(writes, 1);
  assert.equal(timers, 0, 'background pool save has no debounce timer');
  save.appForeground = true;
  save.scheduleValidatedPoolSave();
  assert.equal(timers, 1, 'foreground pool save keeps debounce');
  save.appForeground = false;
  save.poolPersistTimer = 7;
  save.scheduleValidatedPoolSave();
  assert.equal(writes, 2, 'backgrounding persists a pending foreground save immediately');
  assert.equal(clears, 1, 'backgrounding cancels the old debounce wakeup');
  assert.equal(save.poolPersistTimer, -1);
  global.setTimeout = oldSetTimeout;
  global.clearTimeout = oldClearTimeout;
  console.log('PASS handoff retry, background pool save and landing TLS wiring checks');
}

function webRuntimeCases() {
  const { HandoffNavigation } = require(path.join(root, 'entry/src/main/ets/web/HandoffNavigation.ets'));
  const { shouldReloadOnGateReopen } = require(path.join(root, 'entry/src/main/ets/web/HandoffGatePolicy.ets'));
  const nav = new HandoffNavigation();
  nav.request('https://fixture.example/path', 4);
  assert.equal(nav.presentForCurrentGate('https://fixture.example/path', 5, true), true,
    'a retained document can present for the current unlocked gate');
  assert.equal(nav.hasContent, true);
  assert.equal(shouldReloadOnGateReopen(true, false, true), false,
    'unlocked reload stays suppressed for retained content');
  assert.equal(shouldReloadOnGateReopen(false, false, true), true);
  console.log('PASS P1-1/P1-2 gate presentation and unlocked reload runtime cases');
}

function refreshAfterSwitchCases() {
  const coordinatorText = fs.readFileSync(path.join(root, 'entry/src/main/ets/app/AppCoordinator.ets'), 'utf8');
  const refreshMethod = methodText(coordinatorText, 'private refreshWebAfterProxySwitch');
  const refreshClass = ts.transpileModule('class Coordinator { ' + refreshMethod + ' }', {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText;
  const Coordinator = new Function('WebEgressGate', refreshClass + '; return Coordinator;')
    ({ isOpen: () => true });
  const coordinator = new Coordinator();
  let refreshes = 0;
  Object.assign(coordinator, { refreshAfterSwitch: true, disposed: false, switching: false,
    currentUrl: 'https://fixture.example/path', controller: { refresh: () => { refreshes++; } },
    proxyGateReady: true });
  coordinator.refreshWebAfterProxySwitch();
  assert.equal(refreshes, 1, 'enabled refresh-after-switch policy refreshes the current web page');
  coordinator.refreshAfterSwitch = false;
  coordinator.refreshWebAfterProxySwitch();
  assert.equal(refreshes, 1, 'disabled refresh-after-switch policy leaves the page intact');
  console.log('PASS P2-3 refresh-after-switch runtime policy cases');
}

(async () => {
  await schedulerCases();
  sourceCases();
  webRuntimeCases();
  refreshAfterSwitchCases();
})().catch(error => { console.error(error.stack); process.exitCode = 1; });
