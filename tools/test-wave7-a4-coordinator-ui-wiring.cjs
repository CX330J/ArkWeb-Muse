'use strict';
// Wave A task A4 — coordinator / proxy UI wiring regression checks.
// Mix of dynamic (real transpiled modules) and static source assertions so a
// silent revert of the A4 fixes fails loudly.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = rel => fs.readFileSync(path.join(root, rel), 'utf8');

const ts = require(process.env.ARKWEB_TYPESCRIPT ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
require.extensions['.ets'] = (module, filename) => {
  module._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};

const delay = ms => new Promise(resolve => setTimeout(resolve, ms));

let checks = 0;
async function test(name, body) {
  await body();
  checks++;
  console.log('PASS ' + name);
}

(async () => {
  const queue = require(path.join(root, 'app/ProxyLifecycleQueue.ets'));
  const Queue = queue.ProxyLifecycleQueue;
  const Priority = queue.ProxyTransitionPriority;
  const Outcome = queue.ProxyTransitionOutcome;

  await test('urgent handoff preempts a background idle wait and runs first', async () => {
    let busy = true;
    const q = new Queue(() => busy,
      { idlePollMs: 4, idleBudgetMs: 300, busyRetryDelayMs: 1, maxBusyRetries: 0 });
    const order = [];
    const bg = q.enqueue('pool-reload', 'bg',
      async () => { order.push('bg'); return queue.proxyTransitionDone(); },
      queue.ProxyBusyPolicy.QUEUE_RETRY, Priority.BACKGROUND);
    // Let the background intent become active and enter its idle wait.
    await delay(10);
    const urgent = q.enqueueUrgent('recovery', 'handoff',
      async () => { order.push('urgent'); return queue.proxyTransitionDone(); });
    // Give the background wait a poll to observe the higher-priority pending.
    await delay(20);
    busy = false;
    const [bgDone, urgentDone] = await Promise.all([bg, urgent]);
    assert.equal(urgentDone.result.outcome, Outcome.COMPLETED);
    assert.equal(bgDone.result.outcome, Outcome.COMPLETED);
    assert.deepEqual(order, ['urgent', 'bg'],
      'the requeued background intent must still run, just after the urgent one');
    assert.equal(q.isIdle(), true);
  });

  await test('urgent enqueue supersedes queued background work and keeps user lanes', async () => {
    let busy = true;
    const q = new Queue(() => busy,
      { idlePollMs: 4, idleBudgetMs: 300, busyRetryDelayMs: 1, maxBusyRetries: 0 });
    const bg1 = q.enqueue('pool-a', 'bg1',
      async () => queue.proxyTransitionDone(),
      queue.ProxyBusyPolicy.QUEUE_RETRY, Priority.BACKGROUND);
    const bg2 = q.enqueue('pool-b', 'bg2',
      async () => queue.proxyTransitionDone(),
      queue.ProxyBusyPolicy.QUEUE_RETRY, Priority.BACKGROUND);
    const user = q.enqueue('proxy-toggle', 'toggle',
      async () => queue.proxyTransitionDone(),
      queue.ProxyBusyPolicy.QUEUE_RETRY, Priority.NORMAL);
    await delay(8);
    const urgent = q.enqueueUrgent('recovery', 'handoff',
      async () => queue.proxyTransitionDone());
    await delay(8);
    // bg2 was still pending and is background: urgent clears it.
    assert.equal((await bg2).result.outcome, Outcome.SUPERSEDED);
    busy = false;
    const results = await Promise.all([bg1, user, urgent]);
    assert.equal(results[2].result.outcome, Outcome.COMPLETED);
    assert.equal(q.isIdle(), true);
  });

  await test('same-priority intents keep FIFO order', async () => {
    const q = new Queue(() => false,
      { idlePollMs: 1, idleBudgetMs: 1, busyRetryDelayMs: 0, maxBusyRetries: 0 });
    const order = [];
    const p1 = q.enqueue('a', 'a', async () => { order.push('a'); return queue.proxyTransitionDone(); });
    const p2 = q.enqueue('b', 'b', async () => { order.push('b'); return queue.proxyTransitionDone(); });
    const p3 = q.enqueue('c', 'c', async () => { order.push('c'); return queue.proxyTransitionDone(); });
    await Promise.all([p1, p2, p3]);
    assert.deepEqual(order, ['a', 'b', 'c']);
  });

  const uiModels = require(path.join(root, 'ui/proxy/ProxyUiModels.ets'));
  await test('displayed verdict never contradicts a holdDirect decision', () => {
    const held = uiModels.resolveDisplayedAutomationVerdict({
      enabled: true,
      suppressedByManualOverride: false,
      lastDecision: {
        action: 'disable_proxy', holdDirect: true,
        ruleLabel: 'Wi-Fi SSID 待识别', matched: true, networkKey: 'wifi:abc'
      }
    }, { networkKey: 'wifi:abc', transport: 'wifi', ssid: 'abc' });
    assert.equal(held.holdDirect, true);
    assert.equal(held.action, 'keep', 'a hold must render keep, not the raw decision');
    assert.equal(held.fromDecision, true);

    const actioned = uiModels.resolveDisplayedAutomationVerdict({
      enabled: true,
      suppressedByManualOverride: false,
      lastDecision: {
        action: 'enable_chained', holdDirect: false,
        ruleLabel: '蜂窝网络', matched: true, networkKey: 'cell:1'
      }
    }, { networkKey: 'cell:1', transport: 'cellular', ssid: '' });
    assert.equal(actioned.action, 'enable_chained');
    assert.equal(actioned.holdDirect, false);

    const manual = uiModels.resolveDisplayedAutomationVerdict({
      enabled: true,
      suppressedByManualOverride: true,
      lastDecision: {
        action: 'disable_proxy', holdDirect: true,
        ruleLabel: 'Wi-Fi SSID 待识别', matched: true, networkKey: 'wifi:abc'
      }
    }, { networkKey: 'wifi:abc', transport: 'wifi', ssid: 'abc' });
    assert.equal(manual.manualOverride, true);
    assert.equal(manual.action, 'keep');

    const off = uiModels.resolveDisplayedAutomationVerdict({ enabled: false }, { networkKey: '' });
    assert.equal(off.action, 'keep');
  });

  // --- static wiring assertions -------------------------------------------
  const app = read('app/AppCoordinator.ets');
  const helpers = read('app/CoordinatorHelpers.ets');
  const shell = read('app/ShellPanels.ets');
  const queueSrc = read('app/ProxyLifecycleQueue.ets');
  const tab = read('ui/proxy/ProxyTabView.ets');
  const explorer = read('ui/proxy/NodeExplorerView.ets');
  const automationCard = read('ui/proxy/NetworkAutomationCard.ets');
  const poolCard = read('ui/advanced/PoolTargetCard.ets');
  const chainCard = read('ui/advanced/ChainedProxyCard.ets');
  const advancedTab = read('ui/advanced/AdvancedProxyTabView.ets');
  const mapper = read('app/ProxyAutomationMapper.ets');

  await test('ShellPanels wires the silent pool screen and filtered speed test', () => {
    assert.match(shell, /this\.coordinator\?\.triggerSilentPoolScreenNow\(\)/);
    assert.match(shell, /onBatchTest: \(\): void => \{\s*this\.coordinator\?\.batchPingVisibleNodes\(\)/);
    assert.match(shell, /onRequestSpeedTest: \(nodeNames: Array<string>\): void => \{/);
    assert.match(shell, /batchPingVisibleNodes\(nodeNames\)/);
  });

  await test('chained detection is explicit instead of a retired literal', () => {
    assert.match(helpers, /isChained\?: boolean/);
    assert.match(helpers, /isStructuredChainName/);
    assert.match(helpers, /isChained === true \|\|/);
  });

  await test('default chain fallback pool uses the shared constant', () => {
    assert.match(app, /fallbackPoolSize: DEFAULT_CANDIDATE_POOL_SIZE/);
    assert.doesNotMatch(app, /fallbackPoolSize: 60/);
  });

  await test('toggle BUSY and automation-save rollback refresh gate/UI state', () => {
    // BUSY branch must re-sync proxy requirement + gate, not just toast.
    const toggleIdx = app.indexOf('runToggleTransition(enable, seq)');
    assert.ok(toggleIdx > 0);
    const after = app.slice(toggleIdx, toggleIdx + 900);
    assert.match(after, /syncProxyRequirementFromRuntime\(\)/);
    assert.match(after, /refreshGateView\(\)/);
    assert.match(app, /saveNetworkAutomation\(uiState: UiNetworkAutomationState\): Promise<boolean>/);
    assert.match(app, /upsertSsidRule[^]*return await this\.saveNetworkAutomation\(next\)/);
    assert.match(app, /网络规则保存失败，请重试/);
  });

  await test('batch scan supports a filtered subset and honest early-return toasts', () => {
    assert.match(app, /batchPingVisibleNodes\(filterNames\?: Array<string>\)/);
    assert.match(app, /正在自动选优，请稍候再测速/);
    assert.match(app, /正在筛查节点，请稍候再测速/);
    assert.match(app, /筛选结果暂无可测速节点/);
    assert.match(app, /本次 /);
    assert.match(app, /累计 /);
  });

  await test('per-node ping set plus background-freeze recovery are wired', () => {
    assert.match(app, /private pingingNodeNames: Set<string>/);
    assert.match(app, /pingingNodeNames: pingingNames/);
    assert.match(app, /BACKGROUND_SOCKET_RECOVERY_MS: number = 2000/);
    assert.match(app, /BACKGROUND_SOCKET_HARD_FREEZE_MS: number = 12000/);
    assert.match(app, /onPageShow\(backgroundDurationMs\?: number\)/);
    assert.match(app, /transportFrozen/);
    assert.match(app, /pausePrewarmForAccountSwitch/);
    assert.match(app, /ACCOUNT_SWITCH_PREWARM_PAUSE_CAP_MS/);
    assert.match(app, /已记住首选节点，开启代理后生效/);
  });

  await test('lifecycle queue exposes priority scheduling hooks', () => {
    assert.match(queueSrc, /export enum ProxyTransitionPriority/);
    assert.match(queueSrc, /enqueueUrgent\(/);
    assert.match(queueSrc, /hasHigherPriorityPending/);
    assert.match(queueSrc, /insertPending/);
    assert.match(queueSrc, /requeued/);
  });

  await test('proxy tab gates batch/auto-select on screening state', () => {
    assert.match(tab, /pingingNodeNames: Array<string> = \[\]/);
    assert.match(tab, /screeningActive: boolean = false/);
    assert.match(tab, /screeningDraining: boolean = false/);
    assert.match(tab, /screeningBusy/);
    assert.match(tab, /canBatchTest: !this\.autoSelecting && !screeningBusy/);
  });

  await test('node explorer uses per-node in-flight set and filtered recovery', () => {
    assert.match(explorer, /pingingNodeNames: Array<string> = \[\]/);
    assert.match(explorer, /onRequestSpeedTest: \(nodeNames: Array<string>\) => void/);
    assert.match(explorer, /isNodePinging/);
    assert.match(explorer, /recoveryFilterNames/);
  });

  await test('settings cards flush drafts, validate ports and surface save errors', () => {
    assert.match(poolCard, /flushAndSave/);
    assert.match(chainCard, /portError/);
    assert.match(chainCard, /isValidLandingPortText/);
    assert.match(automationCard, /resolveDisplayedAutomationVerdict/);
    assert.match(automationCard, /formSaving/);
    assert.match(automationCard, /offlineAction: 'keep'/);
    assert.match(automationCard, /\+ '_' \+ rule\.note/);
    assert.match(advancedTab, /lastError: this\.filterError/);
    assert.match(mapper, /state\.lastDecision =/);
  });

  console.log('Wave A A4 coordinator/UI wiring: ' + checks + ' checks passed.');
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
