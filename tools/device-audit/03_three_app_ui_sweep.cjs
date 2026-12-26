/*
 * 03_three_app_ui_sweep.cjs — three-app native chrome & actionable control
 * sweep.
 *
 * Non-destructive: only tab switches, drawer expand/collapse, and sheet
 * dismissal. Destructive controls are detected and reported as
 * SKIPPED_DESTRUCTIVE; they are never tapped.
 *
 * Privacy: only whitelisted chrome labels, counts and booleans are stored.
 * Diagnostic entry text is inspected in memory for PII patterns and never
 * serialized; only pattern names/counts are reported.
 */
'use strict';

const path = require('node:path');
const lib = require('./audit_lib.cjs');

const MODULE_ID = '03_ui_sweep';
const ACCOUNT_OPERATIONS = [
  { id: 'create', labels: ['新建独立美区账号', '新建账号'] },
  { id: 'incognito', labels: ['打开无痕会话', '无痕浏览'] },
  { id: 'general-settings', labels: ['打开通用设置', '通用设置'] }
];

function sweepStatus(record) {
  const diagnostics = record.diagnostics;
  const faults = lib.faultCount(record);
  if (diagnostics?.zeroPii === false || diagnostics?.piiPatternsDetected?.length || faults > 0) return 'completed-with-failures';
  const groups = record.accounts?.operationGroups;
  const accounts = record.accounts?.complete === true && groups?.length === ACCOUNT_OPERATIONS.length &&
    ACCOUNT_OPERATIONS.every(operation => groups.some(group => group.id === operation.id && operation.labels.includes(group.matched)));
  const hub = record.hub;
  const tabs = hub?.hubOpened === true && hub.closed === true && ['多开账号', '代理网络', '高级代理'].every(label =>
    hub.tabsVisited?.includes(label) && hub.tabResults?.some(item => item.label === label && item.status === 'verified'));
  const controls = record.controls?.length === 4 && Object.values(lib.MUSE_DRAWERS).every(header =>
    record.controls.some(item => item.id === header.id && item.status === 'settled' &&
      (item.stateChanged === true || (item.expanded === true && item.collapsed === true && item.restored === true))));
  const verified = diagnostics?.zeroPii === true && diagnostics.sanitizedCopyLinePresent === true &&
    Number.isSafeInteger(diagnostics.entriesVisible) && diagnostics.entriesVisible > 0 && diagnostics.piiPatternsDetected?.length === 0;
  return faults === 0 && accounts && tabs && controls && verified && record.nodeList?.expanded === true &&
    record.nodeList.toolbarComplete === true && record.advanced?.smartFilterOpened === true &&
    ['链式代理', '智能筛选'].every(label => record.advanced.segmentsPresent?.includes(label)) ? 'completed' : 'completed-with-gaps';
}

function textValueSet(root) {
  const values = new Set();
  for (const entry of lib.findNodes(root, item => !item.inWeb)) {
    for (const value of lib.textOf(entry.attributes)) {
      values.add(value);
    }
  }
  return values;
}

function scanPii(values) {
  const patterns = new Set();
  for (const value of values) {
    for (const finding of lib.findPrivacyViolations(value)) {
      patterns.add(finding);
    }
  }
  return [...patterns];
}

function diagnosticEvidence(open, closed) {
  const extra = [...open].filter(value => !closed.has(value));
  const samples = extra.filter(value => /^(?:(?:0[1-9]|1[0-2])-(?:0[1-9]|[12]\d|3[01])\s+)?(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d\s+\[(?:OK|ERR)\]\s+\S/.test(value));
  const findings = scanPii(extra);
  const visible = extra.some(value => value.startsWith('仅本地记录脱敏事件与耗时'));
  return { entriesVisible: samples.length, piiPatternsDetected: findings, sanitizedCopyLinePresent: visible,
    zeroPii: findings.length ? false : visible && samples.length ? true : lib.UNAVAILABLE };
}

async function ensureVisible(hdc, screen, state, matcher, maxSwipes) {
  const limit = maxSwipes === undefined ? 10 : maxSwipes;
  let current = state;
  for (let attempt = 0; attempt <= limit; attempt += 1) {
    if (current && current.root) {
      const node = lib.findNodeByText(current.root, matcher);
      if (node) return { node: node, state: current, swipes: attempt };
    }
    if (attempt === limit) break;
    const width = typeof screen.width === 'number' && Number.isFinite(screen.width) ? screen.width : 1276;
    const height = typeof screen.height === 'number' && Number.isFinite(screen.height) ? screen.height : 2848;
    await lib.swipe(hdc, width * 0.5, height * 0.72, width * 0.5, height * 0.36, 1100);
    await lib.wait(420);
    const bundle = state.summary.bundle;
    const dump = await lib.safeDumpLayout(hdc, bundle);
    if (!dump.root) throw new lib.AuditError('LAYOUT_UNAVAILABLE');
    current = { root: dump.root, summary: lib.summarizeLayout(dump.root, { bundle }) };
  }
  return { node: null, state: current, swipes: limit };
}

async function runOneApp(app, context) {
  const hdc = context.hdc;
  const outputDir = context.outputDir;
  const log = context.log || (() => {});
  const record = {
    app: app.id,
    bundle: app.bundle,
    status: 'running',
    startedAt: new Date().toISOString(),
    launch: null,
    hub: { pillExpanded: false, hubOpened: false, tabsVisited: [] },
    controls: [],
    diagnostics: { entriesVisible: lib.UNAVAILABLE, piiPatternsDetected: [], zeroPii: lib.UNAVAILABLE },
    nodeList: { expanded: false, toolbarComplete: false, searchControl: false, availableOnlyControl: false, regionFilterCount: lib.UNAVAILABLE, latencyPillCount: lib.UNAVAILABLE },
    advanced: { segmentsPresent: [], cardsPresent: [], advancedToggleCount: lib.UNAVAILABLE },
    proxyStatus: null,
    destructiveButtons: { policy: 'SKIPPED_DESTRUCTIVE', expected: lib.DESTRUCTIVE_LABELS.slice(), found: [] },
    faults: { before: null, after: null, newFaultlogs: [] }
  };
  const launch = await lib.startApp(hdc, app.bundle, app.ability);
  record.launch = launch;
  if (!launch.ok) {
    record.status = launch.status;
    record.errorCode = launch.errorCode === undefined ? null : launch.errorCode;
    record.finishedAt = new Date().toISOString();
    return record;
  }
  await lib.wait(5000);
  const pid = await lib.waitForPid(hdc, app.bundle, 12000);
  record.pid = pid || lib.UNAVAILABLE;
  if (!pid) {
    record.status = 'launch_process_missing';
    record.finishedAt = new Date().toISOString();
    return record;
  }
  const screen = await lib.getDisplaySize(hdc);
  record.screen = screen;
  const faultsBefore = await lib.snapshotFaultlogs(hdc);
  let state = null;
  async function refresh() {
    const dump = await lib.safeDumpLayout(hdc, app.bundle);
    if (!dump.root) {
      if (state) throw new lib.AuditError('LAYOUT_UNAVAILABLE');
      return null;
    }
    state = { root: dump.root, summary: lib.summarizeLayout(dump.root, { bundle: app.bundle }) };
    return state;
  }
  await refresh();
  if (!state) {
    record.status = 'layout_unavailable';
    record.finishedAt = new Date().toISOString();
    return record;
  }

  async function tapAndSettle(node) {
    const tapAt = Date.now();
    if (!node || !await lib.clickNode(hdc, node)) throw new lib.AuditError('ACTION_UNAVAILABLE');
    await lib.wait(1000);
    await refresh();
    return { status: 'observed', tapToSettleMs: Date.now() - tapAt };
  }

  async function hubVisible() {
    await refresh();
    return Boolean(state && state.root && lib.findNodeByText(state.root, /^多开账号$|^代理网络$|^高级代理$/));
  }

  try {
    record.hub.hubOpened = Boolean(lib.findNodeByText(state.root, /^多开账号$|^代理网络$|^高级代理$/));
    let capsule = lib.findCapsuleNode(state.root);
    if (!record.hub.hubOpened && capsule) {
      const tap = await lib.doubleTapCapsule(hdc, capsule);
      record.hub.pillExpanded = tap.ok;
      await lib.wait(1200);
      record.hub.hubOpened = await hubVisible();
      record.hub.capsuleOpenMs = tap.ok ? Date.now() - tap.tapAt : lib.UNAVAILABLE;
    }
    if (!record.hub.hubOpened) {
      // Strict proxy gate exposes only `代理设置`; it opens the Control Hub
      // PROXY tab natively and is safe to exercise.
      const gateButton = lib.findNodeByText(state.root, /^(?:打开)?代理设置$/);
      if (gateButton) {
        record.hub.gateEntry = 'proxy-gate-button';
        await tapAndSettle(gateButton);
        record.hub.hubOpened = await hubVisible();
      }
    }
    if (!record.hub.hubOpened) {
      record.status = 'hub-not-opened';
    } else {
      async function visitTab(label, contentMatcher) {
        let tab = lib.findNodeByText(state.root, label);
        if (!tab) {
          const width = typeof screen.width === 'number' && Number.isFinite(screen.width) ? screen.width : 1276;
          const height = typeof screen.height === 'number' && Number.isFinite(screen.height) ? screen.height : 2848;
          for (let attempt = 0; attempt < 4 && !tab; attempt += 1) {
            await lib.swipe(hdc, width * 0.5, height * 0.42, width * 0.5, height * 0.78, 1000);
            await lib.wait(400);
            await refresh();
            tab = lib.findNodeByText(state.root, label);
          }
        }
        if (!tab || String(tab.attributes.clickable) !== 'true' || lib.findNodeByText(state.root, contentMatcher)) return false;
        await tapAndSettle(tab);
        const verified = Boolean(lib.findNodeByText(state.root, contentMatcher));
        (record.hub.tabResults ||= []).push({ label: label, status: verified ? 'verified' : 'content-unconfirmed' });
        if (verified) record.hub.tabsVisited.push(label);
        return verified;
      }
      async function exerciseControl(id, matcher, expandedMatcher, clickMatcher, rowAnchor) {
        const located = await ensureVisible(hdc, screen, state, matcher);
        state = located.state;
        const action = () => rowAnchor ? lib.findRowAction(state.root, rowAnchor, clickMatcher) : lib.findNodeByText(state.root, matcher);
        const read = () => {
          const node = action();
          const values = textValueSet(state.root);
          const open = node && lib.textOf(node.attributes).some(value => /收起|▴/.test(value));
          const content = [...values].some(value => expandedMatcher.test(value));
          return { node, values, open, verified: Boolean(node && open === content) };
        };
        const entry = { id, status: 'not-found', expanded: false, restored: false };
        record.controls.push(entry);
        const before = read();
        if (!located.node || !before.node) return null;
        entry.status = 'state-unconfirmed';
        if (!before.verified) return null;
        entry.initiallyExpanded = before.open;
        const first = await tapAndSettle(before.node);
        entry.tapToSettleMs = first.tapToSettleMs;
        const changed = read();
        if (!changed.node || changed.open === before.open) return null;
        await tapAndSettle(changed.node);
        const restored = read();
        entry.expanded = changed.verified && (before.open || changed.open);
        entry.collapsed = changed.verified && (!before.open || !changed.open);
        entry.restored = restored.verified && restored.open === before.open;
        if (!entry.expanded || !entry.collapsed || !entry.restored) return null;
        entry.status = 'settled';
        return { expandedValues: before.open ? before.values : changed.values, closedValues: before.open ? changed.values : before.values };
      }

      async function museDrawer(header) {
        const match = value => header.open.test(value) || header.close.test(value);
        const located = await ensureVisible(hdc, screen, state, match, 6);
        state = located.state;
        const diagnostics = header === lib.MUSE_DRAWERS.diagnostics;
        const before = diagnostics ? textValueSet(state.root) : null;
        let after;
        const control = await lib.checkDrawer(header, located.node, () => state.root, async node => {
          const transition = await tapAndSettle(node);
          if (diagnostics && !after) after = textValueSet(state.root);
          return { ...transition, status: 'settled' };
        });
        if (control.stateChanged) control.status = 'settled';
        record.controls.push(control);
        if (diagnostics && control.stateChanged) {
          const [open, closed] = control.initiallyExpanded ? [before, after] : [after, before];
          record.diagnostics = diagnosticEvidence(open, closed);
        }
      }

      // ---- 多开账号 tab ----
      const accountContent = /^(新建独立美区账号|新建账号|打开无痕会话|无痕浏览|打开通用设置|通用设置|暂无账号)$/;
      const initiallyAccounts = Boolean(lib.findNodeByText(state.root, accountContent));
      const accountsTab = initiallyAccounts || await visitTab('多开账号', accountContent);
      if (accountsTab) {
        const actions = ACCOUNT_OPERATIONS.map(operation => {
          const candidates = lib.findAllNodesByText(state.root, value => operation.labels.includes(value))
            .filter(item => String(item.attributes.clickable) === 'true');
          return candidates.length === 1 ? candidates[0] : null;
        });
        const operationGroups = ACCOUNT_OPERATIONS.map((operation, index) => ({
          ...operation, matched: operation.labels.find(label => lib.textOf(actions[index]?.attributes).includes(label)) || null
        }));
        const emptyState = Boolean(lib.findNodeByText(state.root, '暂无账号'));
        record.accounts = {
          operationGroups: operationGroups,
          emptyState: emptyState,
          complete: actions.every(Boolean) && new Set(actions.map(item => item.node)).size === ACCOUNT_OPERATIONS.length,
          controlsPresent: operationGroups.flatMap(operation => operation.matched ? [operation.matched] : []),
          controlsExpected: ACCOUNT_OPERATIONS.length
        };
        if (app.id === 'muse' && record.accounts.complete) {
          await tapAndSettle(actions[ACCOUNT_OPERATIONS.findIndex(operation => operation.id === 'general-settings')]);
          if (!lib.findNodeByText(state.root, '返回多开账号')) throw new lib.AuditError('SETTINGS_UNCONFIRMED');
          await museDrawer(lib.MUSE_DRAWERS.diagnostics);
          await tapAndSettle(lib.findNodeByText(state.root, '返回多开账号'));
          if (lib.findNodeByText(state.root, '返回多开账号') || !lib.findNodeByText(state.root, /^(打开)?通用设置$/)) throw new lib.AuditError('RETURN_UNCONFIRMED');
        }
      }

      // ---- 代理网络 tab ----
      const proxyTab = await visitTab('代理网络', /代理开关|代理状态|网络切换|节点列表/);
      if (proxyTab) {
        if (app.id === 'muse') {
          await museDrawer(lib.MUSE_DRAWERS.network);
          await museDrawer(lib.MUSE_DRAWERS.schedule);
        } else {
          await exerciseControl('network-switch', /^网络切换$/, /收起网络自动切换设置|蜂窝网络/, /^(规则(?: ▾)?|收起(?: ▴)?)$/, /^网络切换$/);
          await exerciseControl('auto-schedule', /^自动优选巡检$/, /自动测速间隔|切换冷却时间/, /^(调整(?: ▾)?|收起(?: ▴)?)$/, /^自动优选巡检$/);
        }
        const networkValues = [...textValueSet(state.root)].join('\n');
        record.networkSwitch = {
          manualOverrideHintPresent: /手动操作优先|已手动覆盖/.test(networkValues),
          manualOverridePolicy: 'detected-only'
        };
        if (app.id !== 'muse') {
          const diag = await exerciseControl('diagnostics', /^本地诊断日志$/, /仅本地记录脱敏事件与耗时|暂无代理诊断事件/, /^(查看(?: ▾)?|收起(?: ▴)?)$/, /^本地诊断日志$/);
          if (diag) record.diagnostics = diagnosticEvidence(diag.expandedValues, diag.closedValues);
        }
        const header = lib.MUSE_DRAWERS.nodes;
        const muse = app.id === 'muse';
        const nodes = await exerciseControl('node-list', muse ? value => header.open.test(value) || header.close.test(value) : /^节点列表/,
          /搜索节点|仅看可用|地区筛选/, /^(展开(?: ▾)?|收起(?: ▴)?)$/, muse ? null : /^节点列表/);
        if (nodes) {
          const values = [...nodes.expandedValues];
          const search = values.some(value => value.startsWith('搜索节点'));
          const availableOnly = values.some(value => value.startsWith('仅看可用'));
          record.nodeList = {
            expanded: true, toolbarComplete: search && availableOnly, searchControl: search, availableOnlyControl: availableOnly,
            regionFilterCount: values.filter(value => /^地区筛选 /.test(value)).length,
            latencyPillCount: values.filter(value => /^测速节点 |^节点 .*延迟 /.test(value)).length
          };
        }
      }

      // ---- 高级代理 tab ----
      const advancedTab = await visitTab('高级代理', /链式代理|智能筛选|高级设置|可用节点目标数/);
      if (advancedTab) {
        await lib.wait(400);
        await refresh();
        const topValues = textValueSet(state.root);
        const segments = ['链式代理', '智能筛选'].filter(label => [...topValues].some(value => value === label));
        const filterSegment = lib.findNodeByText(state.root, /^智能筛选$/);
        const filterContent = /可用节点目标数|自动选优评分权重|^(?:开始智能筛选|筛选|停止筛选|停止|一键智能筛选|筛选偏好)$/;
        const canSwitch = String(filterSegment?.attributes.clickable) === 'true' && !lib.findNodeByText(state.root, filterContent);
        if (canSwitch) {
          await tapAndSettle(filterSegment);
        }
        const advancedLocated = await ensureVisible(hdc, screen, state, filterContent, 6);
        state = advancedLocated.state;
        const values = textValueSet(state.root);
        const cards = ['链式出口设置卡片', '落地代理设置卡片'].filter(label => values.has(label));
        const advancedToggleCount = ['严格协议门控', '跳过证书验证', '拒绝海外 QUIC', '机场域名直连', '容灾池大小', '连续故障阈值']
          .filter(label => values.has(label)).length;
        record.advanced = {
          segmentsPresent: segments,
          smartFilterOpened: Boolean(canSwitch && advancedLocated.node),
          smartFilterControlsPresent: ['筛选', '开始智能筛选', '停止', '停止筛选', '一键智能筛选', '筛选偏好'].filter(label => values.has(label)),
          cardsPresent: cards,
          poolTargetPresent: [...values].some(value => value.indexOf('可用节点目标数') >= 0),
          advancedToggleCount: advancedToggleCount
        };
      }

      // ---- Cross-cutting checks ----
      await refresh();
      const labels = (state.summary.native.safeLabels || []).map(item => item.label);
      const connected = labels.filter(label => /已连接|运行中/.test(label));
      const noChain = labels.filter(label => /未选择链式出口/.test(label));
      const transitional = labels.filter(label => /正在测速或切换中|无法确认代理配置/.test(label));
      record.proxyStatus = {
        connectedOrRunningLabels: connected,
        noChainExitLabels: noChain,
        transitionalLabels: transitional,
        contradictoryConnectedWithoutChain: connected.length > 0 && noChain.length > 0,
        stuckTransitionalLabelPresent: transitional.length > 0,
        scannedLabelCount: labels.length
      };
      for (const label of lib.DESTRUCTIVE_LABELS) {
        if (lib.findNodeByText(state.root, label)) {
          record.destructiveButtons.found.push({ label: label, status: 'SKIPPED_DESTRUCTIVE' });
        }
      }
      // Dismiss sheet.
      if (initiallyAccounts) await visitTab('多开账号', accountContent);
      const close = lib.findNodeByText(state.root, /关闭控制中枢/);
      if (close) {
        await tapAndSettle(close);
      } else {
        await lib.inputKey(hdc, 'Back');
        await lib.wait(500);
      }
      await refresh();
      record.hub.closed = Boolean(!lib.findNodeByText(state.root, /^多开账号$|^代理网络$|^高级代理$/) &&
        (lib.findCapsuleNode(state.root) || lib.findNodeByText(state.root, /^(?:打开)?代理设置$/)));
    }
  } catch (error) {
    if (/CLEANUP_FAILED/.test(error?.code)) throw error;
    record.status = 'failed';
    record.errorCode = error && error.code ? error.code : 'UNEXPECTED_ERROR';
    log('[' + MODULE_ID + '] ' + app.id + ' failed: ' + record.errorCode +
      (error && error.message ? ' — ' + lib.sanitizeText(error.message).slice(0, 160) : ''));
  }
  const faultsAfter = await lib.snapshotFaultlogs(hdc);
  record.faults = { before: faultsBefore, after: faultsAfter };
  record.newFaultlogs = lib.newFaultlogs(faultsBefore, faultsAfter, app.bundle);
  if (record.status === 'running') {
    record.status = sweepStatus(record);
  } else if (record.status === 'hub-not-opened') {
    record.status = 'completed-with-gaps';
  }
  record.finishedAt = new Date().toISOString();
  log('[' + MODULE_ID + '] ' + app.id + ' ' + record.status);
  return record;
}

async function run(context) {
  const settings = context || {};
  const hdc = settings.hdc || lib.createHdc(settings.target || lib.DEFAULT_TARGET);
  const outputDir = settings.outputDir || lib.resolveOutputRoot([]);
  const moduleResult = {
    module: MODULE_ID,
    target: hdc.target,
    startedAt: new Date().toISOString(),
    status: 'running',
    apps: [],
    privacy: { diagnosticTextSerialized: false, webTextRecorded: false, destructiveActionsTaken: 0 },
    limitations: [
      'Destructive controls are detected and listed as SKIPPED_DESTRUCTIVE; this sweep never triggers logout, account deletion, data clearing or reset.',
      'Switches/toggles that would change proxy, network or account state are only opened when they are expand/collapse headers; value-changing toggles are not flipped.',
      'Webpage content is not inspected for controls; this module covers native chrome only.'
    ]
  };
  for (const appId of lib.APP_ORDER) {
    try {
      const appResult = await runOneApp(lib.APPS[appId], {
        hdc: hdc,
        outputDir: outputDir,
        log: settings.log
      });
      moduleResult.apps.push(appResult);
    } catch (error) {
      moduleResult.apps.push({
        app: appId,
        bundle: lib.APPS[appId].bundle,
        status: 'failed',
        errorCode: error && error.code ? error.code : 'UNEXPECTED_ERROR'
      });
    }
    const current = moduleResult.apps.at(-1);
    const reason = lib.finalStatus(current);
    if (reason === 'blocked_screen_locked' || reason === 'blocked-cleanup') {
      current.status = reason;
      for (const remaining of lib.APP_ORDER.slice(moduleResult.apps.length)) {
        moduleResult.apps.push({ app: remaining, bundle: lib.APPS[remaining].bundle, status: 'skipped', reason });
      }
      break;
    }
  }
  moduleResult.status = lib.combinedStatus(moduleResult.apps);
  moduleResult.finishedAt = new Date().toISOString();
  moduleResult.summary = {
    appsRequested: lib.APP_ORDER.length,
    appsCompleted: moduleResult.apps.filter(item => item.status === 'completed').length,
    tabsVisitedTotal: moduleResult.apps.reduce((sum, item) => sum + ((item.hub && item.hub.tabsVisited) ? item.hub.tabsVisited.length : 0), 0),
    controlsExercised: moduleResult.apps.reduce((sum, item) => sum + (item.controls || []).length, 0),
    controlsSettled: moduleResult.apps.reduce((sum, item) => sum + (item.controls || []).filter(control => control.status === 'settled').length, 0),
    destructiveButtonsSkipped: moduleResult.apps.reduce((sum, item) => sum + ((item.destructiveButtons && item.destructiveButtons.found) ? item.destructiveButtons.found.length : 0), 0),
    newFaultlogs: moduleResult.apps.every(item => lib.faultCount(item) !== lib.UNAVAILABLE)
      ? moduleResult.apps.reduce((sum, item) => sum + item.newFaultlogs.length, 0) : lib.UNAVAILABLE
  };
  const clean = lib.sanitizeDeep(moduleResult);
  clean.privacy.violations = lib.findPrivacyViolations(JSON.stringify(clean));
  clean.status = lib.finalStatus(clean);
  return clean;
}

async function main(args) {
  if (args.includes('--dry-run')) return require('./run_all_audits.cjs').dryRun(args);
  const target = lib.resolveTarget(args);
  const outputDir = lib.resolveOutputRoot(args);
  const hdc = lib.createHdc(target);
  const power = { setmode602: false, wakeup: false, restored600: false, errors: [] };
  let result;
  let thrown = null;
  try {
    const wrapped = await lib.withStayAwake(target, async () => run({
      target: target,
      hdc: hdc,
      outputDir: outputDir,
      log: message => console.error(message)
    }), { hdc: hdc, power: power });
    result = wrapped.result;
  } catch (error) {
    thrown = error;
    result = { module: MODULE_ID, target: target, status: 'failed', errorCode: error && error.code ? error.code : 'UNEXPECTED_ERROR', apps: [] };
  }
  result.power = power;
  result.runId = require('node:crypto').randomUUID();
  result.target = lib.runtimeAlias(target, result.runId);
  result.status = lib.finalStatus(result);
  const file = path.join(outputDir, '03_ui_sweep.json');
  lib.writeJsonAtomic(file, lib.sanitizeDeep(result));
  console.log(JSON.stringify({ event: 'module-complete', module: MODULE_ID, status: result.status, output: file }));
  if (thrown && !result.status.startsWith('blocked')) throw thrown;
  return result;
}

module.exports = { id: MODULE_ID, run, runOneApp, sweepStatus };

if (require.main === module) {
  main(process.argv.slice(2)).then(result => {
    process.exitCode = lib.exitCodeFor(result);
  }).catch(error => {
    console.error(error && error.code ? error.code : (error && error.message ? error.message : 'UNEXPECTED_ERROR'));
    process.exitCode = 1;
  });
}
