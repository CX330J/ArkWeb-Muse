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

function textValueSet(root) {
  const values = new Set();
  for (const entry of lib.walkLayout(root)) {
    if (entry.inWeb || !entry.visible) continue;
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
    return { status: state ? 'settled' : 'layout-unavailable', tapToSettleMs: Date.now() - tapAt };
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
        if (!tab) return false;
        const transition = await tapAndSettle(tab);
        const content = contentMatcher ? lib.findNodeByText(state.root, contentMatcher) : true;
        const verified = transition.status === 'settled' && Boolean(content);
        (record.hub.tabResults ||= []).push({ label: label, status: verified ? 'verified' : 'content-unconfirmed' });
        if (verified) record.hub.tabsVisited.push(label);
        return verified;
      }
      async function exerciseControl(id, matcher, expandedMatcher, clickMatcher, rowAnchor) {
        const located = await ensureVisible(hdc, screen, state, matcher);
        if (!located.node) {
          record.controls.push({ id: id, status: 'not-found' });
          return null;
        }
        state = located.state;
        let initialTarget = rowAnchor
          ? (lib.findRowAction(state.root, rowAnchor, clickMatcher) || located.node)
          : (clickMatcher ? (lib.findNodeByText(state.root, clickMatcher) || located.node) : located.node);
        if (/收起|▴/.test(lib.textOf(initialTarget.attributes || {}).join(' '))) {
          // Normalize a drawer left expanded by a previous pass.
          await tapAndSettle(initialTarget);
        }
        const beforeTextCount = textValueSet(state.root).size;
        const target = rowAnchor
          ? (lib.findRowAction(state.root, rowAnchor, clickMatcher) || located.node)
          : (clickMatcher ? (lib.findNodeByText(state.root, clickMatcher) || located.node) : located.node);
        const expand = await tapAndSettle(target);
        const expandedValues = textValueSet(state.root);
        const expandedContent = Boolean(lib.findNodeByText(state.root, expandedMatcher));
        const expanded = expandedContent && (expandedValues.size > beforeTextCount + 1 ||
          lib.countLabelsMatching(state.summary, label => expandedMatcher.test(label)) > 0);
        let collapsed = lib.UNAVAILABLE;
        const collapseNode = rowAnchor
          ? (lib.findRowAction(state.root, rowAnchor, clickMatcher) || lib.findNodeByText(state.root, matcher))
          : lib.findNodeByText(state.root, clickMatcher || matcher);
        if (collapseNode) {
          const collapse = await tapAndSettle(collapseNode);
          if (collapse.status === 'settled') {
            const afterAction = rowAnchor
              ? lib.findRowAction(state.root, rowAnchor, clickMatcher)
              : lib.findNodeByText(state.root, clickMatcher || matcher);
            const afterText = afterAction ? lib.textOf(afterAction.attributes || {}).join(' ') : '';
            collapsed = /(?:^|\s)(?:规则|调整|查看|展开)(?: ▾)?(?:\s|$)/.test(afterText) &&
              !lib.findNodeByText(state.root, expandedMatcher);
          }
        }
        const entry = {
          id: id,
          status: expand.status === 'settled' && expanded && collapsed === true ? 'settled' : 'verification-failed',
          expanded: expanded,
          collapsed: collapsed,
          tapToSettleMs: expand.tapToSettleMs
        };
        record.controls.push(entry);
        return { entry: entry, expandedValues: expandedValues };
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
          return transition;
        });
        if (control.stateChanged) control.status = 'settled';
        record.controls.push(control);
        if (diagnostics && control.stateChanged) {
          const [open, closed] = control.initiallyExpanded ? [before, after] : [after, before];
          const extra = [...open].filter(value => !closed.has(value) && !/^(?:查看|收起)本地诊断日志$/.test(value));
          const findings = scanPii(extra);
          const visible = extra.some(value => value.startsWith('仅本地记录脱敏事件与耗时'));
          record.diagnostics = { entriesVisible: extra.length, piiPatternsDetected: findings,
            zeroPii: visible ? findings.length === 0 : lib.UNAVAILABLE, sanitizedCopyLinePresent: visible };
        }
      }

      // ---- 多开账号 tab ----
      const accountsTab = await visitTab('多开账号', /新建独立美区账号|打开无痕会话|打开通用设置|通用设置|暂无账号/);
      if (accountsTab) {
        const accountOperations = [
          { id: 'create', labels: ['新建独立美区账号'] },
          { id: 'incognito', labels: ['打开无痕会话', '无痕浏览'] },
          { id: 'general-settings', labels: ['打开通用设置', '通用设置'] }
        ];
        const operationGroups = accountOperations.map(operation => ({
          id: operation.id,
          labels: operation.labels,
          matched: operation.labels.find(label => lib.findNodeByText(state.root, label)) || null
        }));
        const emptyState = Boolean(lib.findNodeByText(state.root, '暂无账号'));
        record.accounts = {
          operationGroups: operationGroups,
          emptyState: emptyState,
          complete: operationGroups.every(operation => operation.matched !== null),
          controlsPresent: operationGroups.flatMap(operation => operation.matched ? [operation.matched] : []),
          controlsExpected: accountOperations.length
        };
        if (app.id === 'muse') {
          const settingsButton = lib.findNodeByText(state.root, '打开通用设置') || lib.findNodeByText(state.root, '通用设置');
          await tapAndSettle(settingsButton);
          if (!lib.findNodeByText(state.root, '返回多开账号')) throw new lib.AuditError('SETTINGS_UNCONFIRMED');
          await museDrawer(lib.MUSE_DRAWERS.diagnostics);
          await tapAndSettle(lib.findNodeByText(state.root, '返回多开账号'));
          if (!lib.findNodeByText(state.root, '打开通用设置') && !lib.findNodeByText(state.root, '通用设置')) throw new lib.AuditError('RETURN_UNCONFIRMED');
        }
      }

      // ---- 代理网络 tab ----
      const proxyTab = await visitTab('代理网络', /代理开关|代理状态|网络切换状态|节点列表/);
      if (proxyTab) {
        if (app.id === 'muse') {
          await museDrawer(lib.MUSE_DRAWERS.network);
          await museDrawer(lib.MUSE_DRAWERS.schedule);
        } else {
          await exerciseControl('network-switch', /^网络切换$/, /收起网络自动切换设置|蜂窝网络/, /^(规则(?: ▾)?|收起(?: ▴)?)$/, /^网络切换$/);
          await exerciseControl('auto-schedule', /^自动优选巡检$|自动切换/, /自动测速间隔|切换冷却时间/, /^(调整(?: ▾)?|收起(?: ▴)?)$/, /^自动优选巡检$|自动切换/);
        }
        const networkValues = [...textValueSet(state.root)].join('\n');
        record.networkSwitch = {
          manualOverrideHintPresent: /手动操作优先|已手动覆盖/.test(networkValues),
          manualOverridePolicy: 'detected-only'
        };
        const diagBefore = textValueSet(state.root);
        const diag = app.id === 'muse' ? null : await exerciseControl('diagnostics', /^本地诊断日志$/, /仅本地记录脱敏事件与耗时|暂无代理诊断事件/, /^(查看(?: ▾)?|收起(?: ▴)?)$/, /^本地诊断日志$/);
        if (diag) {
          const newValues = [...diag.expandedValues].filter(value => !diagBefore.has(value) && !/^(?:查看|收起)本地诊断日志$/.test(value));
          const piiPatternsDetected = scanPii(newValues);
          record.diagnostics = {
            entriesVisible: newValues.length,
            piiPatternsDetected: piiPatternsDetected,
            zeroPii: newValues.length > 0 ? piiPatternsDetected.length === 0 : lib.UNAVAILABLE,
            sanitizedCopyLinePresent: newValues.some(value => value.indexOf('仅本地记录脱敏事件与耗时') >= 0)
          };
        }
        const nodeHeader = app.id === 'muse' ? value => lib.MUSE_DRAWERS.nodes.open.test(value) || lib.MUSE_DRAWERS.nodes.close.test(value) : /^节点列表/;
        const nodeLocated = await ensureVisible(hdc, screen, state, nodeHeader, 10);
        if (nodeLocated.node) {
          state = nodeLocated.state;
          const nodeAction = () => app.id === 'muse'
            ? lib.findNodeByText(state.root, nodeHeader)
            : lib.findRowAction(state.root, /^节点列表/, /^(展开(?: ▾)?|收起(?: ▴)?)$/) || lib.findNodeByText(state.root, /^节点列表/);
          let action = nodeAction();
          if (!action) throw new lib.AuditError('NODE_HEADER_UNAVAILABLE');
          const actionText = lib.textOf(action.attributes || {}).join(' ');
          const wasOpen = /收起|▴/.test(actionText);
          if (wasOpen) {
            // Normalize a previously expanded drawer before measuring expansion.
            await tapAndSettle(action);
            action = nodeAction();
            if (!action || /收起|▴/.test(lib.textOf(action.attributes).join(' '))) throw new lib.AuditError('NODE_COLLAPSE_UNCONFIRMED');
          }
          const expand = await tapAndSettle(action);
          const actionAfterExpand = nodeAction();
          const expandedAtTap = /收起|▴/.test(lib.textOf((actionAfterExpand || action).attributes || {}).join(' ')) ||
            lib.countLabelsMatching(state.summary, label => /搜索节点|仅看可用|地区筛选/.test(label)) > 0;
          const valuesAtExpand = [...textValueSet(state.root)];
          const textInputAtExpand = lib.walkLayout(state.root)
            .some(entry => !entry.inWeb && /textinput/i.test(String(entry.attributes.type || '')));
          // The expanded toolbar can start below the sheet fold; small
          // upward nudges expose the search row without skipping past it.
          const width = typeof screen.width === 'number' && Number.isFinite(screen.width) ? screen.width : 1276;
          const height = typeof screen.height === 'number' && Number.isFinite(screen.height) ? screen.height : 2848;
          let searchNode = lib.findNodeByText(state.root, /搜索节点/);
          for (let attempt = 0; attempt < 6 && !searchNode; attempt += 1) {
            await lib.swipe(hdc, width * 0.5, height * 0.64, width * 0.5, height * 0.50, 800);
            await lib.wait(400);
            await refresh();
            searchNode = lib.findNodeByText(state.root, /搜索节点/);
          }
          const values = [...new Set(valuesAtExpand.concat([...textValueSet(state.root)]))];
          const search = values.some(value => value === '搜索节点') || textInputAtExpand;
          const availableOnly = values.some(value => value.indexOf('仅看可用') >= 0);
          const regionFilterCount = values.filter(value => /^地区筛选 /.test(value)).length;
          const latencyPillCount = values.filter(value => /^测速节点 |^节点 .*延迟 /.test(value)).length;
          const expanded = expandedAtTap || search || availableOnly || regionFilterCount > 0;
          let collapsed = lib.UNAVAILABLE;
          if (app.id === 'muse' && !wasOpen) {
            const close = lib.findNodeByText(state.root, lib.MUSE_DRAWERS.nodes.close);
            if (close) await tapAndSettle(close);
            collapsed = Boolean(close && lib.findNodeByText(state.root, lib.MUSE_DRAWERS.nodes.open));
          }
          record.controls.push({
            id: 'node-list',
            status: collapsed === false ? 'restore-unconfirmed' : expand.status,
            expanded: expanded,
            collapsed,
            tapToSettleMs: expand.tapToSettleMs
          });
          record.nodeList = {
            expanded: expanded,
            toolbarComplete: search && availableOnly,
            searchControl: search,
            availableOnlyControl: availableOnly,
            regionFilterCount: regionFilterCount,
            latencyPillCount: latencyPillCount
          };
        } else {
          record.controls.push({ id: 'node-list', status: 'not-found' });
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
        let smartFilterOpened = false;
        if (filterSegment) {
          await tapAndSettle(filterSegment);
          smartFilterOpened = true;
        }
        const advancedLocated = await ensureVisible(hdc, screen, state, /可用节点目标数|自动选优评分权重|^(?:开始智能筛选|筛选|停止筛选|停止|一键智能筛选)$|高级设置/, 6);
        if (advancedLocated.node) {
          state = advancedLocated.state;
        }
        const values = textValueSet(state.root);
        const cards = ['链式出口设置卡片', '落地代理设置卡片'].filter(label => values.has(label));
        const advancedToggleCount = ['严格协议门控', '跳过证书验证', '拒绝海外 QUIC', '机场域名直连', '容灾池大小', '连续故障阈值']
          .filter(label => values.has(label)).length;
        record.advanced = {
          segmentsPresent: segments,
          smartFilterOpened: smartFilterOpened,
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
      const close = lib.findNodeByText(state.root, /关闭控制中枢/);
      if (close) {
        await tapAndSettle(close);
      } else {
        await lib.inputKey(hdc, 'Back');
        await lib.wait(500);
      }
      await refresh();
      record.hub.closed = Boolean(state && state.root && !lib.findNodeByText(state.root, /^多开账号$|^代理网络$|^高级代理$/));
    }
  } catch (error) {
    record.status = 'failed';
    record.errorCode = error && error.code ? error.code : 'UNEXPECTED_ERROR';
    log('[' + MODULE_ID + '] ' + app.id + ' failed: ' + record.errorCode +
      (error && error.message ? ' — ' + lib.sanitizeText(error.message).slice(0, 160) : ''));
  }
  const faultsAfter = await lib.snapshotFaultlogs(hdc);
  record.faults = { before: faultsBefore, after: faultsAfter };
  record.newFaultlogs = lib.newFaultlogs(faultsBefore, faultsAfter, app.bundle);
  if (record.status === 'running') {
    const gaps = record.controls.filter(item => item.status !== 'settled').length +
      (record.hub.hubOpened && record.hub.closed && record.hub.tabsVisited.length === 3 ? 0 : 1) + record.newFaultlogs.length +
      (record.accounts && record.accounts.complete === false ? 1 : 0) +
      (record.diagnostics && record.diagnostics.zeroPii !== true ? 1 : 0) +
      (record.nodeList && record.nodeList.expanded !== true ? 1 : 0) +
      (record.nodeList && record.nodeList.expanded && record.nodeList.toolbarComplete === false ? 1 : 0) +
      (record.advanced && record.advanced.segmentsPresent && record.advanced.segmentsPresent.length < 2 ? 1 : 0);
    record.status = gaps > 0 ? 'completed-with-gaps' : 'completed';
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
      if (appResult.status === 'blocked_screen_locked') {
        for (const remaining of lib.APP_ORDER.slice(lib.APP_ORDER.indexOf(appId) + 1)) {
          moduleResult.apps.push({ app: remaining, bundle: lib.APPS[remaining].bundle, status: 'skipped', reason: 'blocked_screen_locked' });
        }
        moduleResult.status = 'blocked_screen_locked';
        break;
      }
    } catch (error) {
      moduleResult.apps.push({
        app: appId,
        bundle: lib.APPS[appId].bundle,
        status: 'failed',
        errorCode: error && error.code ? error.code : 'UNEXPECTED_ERROR'
      });
    }
  }
  if (moduleResult.status === 'running') {
    const completed = moduleResult.apps.filter(item => item.status === 'completed').length;
    const withGaps = moduleResult.apps.filter(item => item.status === 'completed-with-gaps').length;
    moduleResult.status = completed === moduleResult.apps.length ? 'completed' : (completed + withGaps > 0 ? 'completed-with-gaps' : 'failed');
  }
  moduleResult.finishedAt = new Date().toISOString();
  moduleResult.summary = {
    appsRequested: lib.APP_ORDER.length,
    appsCompleted: moduleResult.apps.filter(item => item.status === 'completed' || item.status === 'completed-with-gaps').length,
    tabsVisitedTotal: moduleResult.apps.reduce((sum, item) => sum + ((item.hub && item.hub.tabsVisited) ? item.hub.tabsVisited.length : 0), 0),
    controlsExercised: moduleResult.apps.reduce((sum, item) => sum + (item.controls || []).length, 0),
    controlsSettled: moduleResult.apps.reduce((sum, item) => sum + (item.controls || []).filter(control => control.status === 'settled').length, 0),
    destructiveButtonsSkipped: moduleResult.apps.reduce((sum, item) => sum + ((item.destructiveButtons && item.destructiveButtons.found) ? item.destructiveButtons.found.length : 0), 0),
    newFaultlogs: moduleResult.apps.reduce((sum, item) => sum + (item.newFaultlogs || []).length, 0)
  };
  const clean = lib.sanitizeDeep(moduleResult);
  clean.privacy.violations = lib.findPrivacyViolations(JSON.stringify(clean));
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
  const file = path.join(outputDir, '03_ui_sweep.json');
  lib.writeJsonAtomic(file, lib.sanitizeDeep(result));
  console.log(JSON.stringify({ event: 'module-complete', module: MODULE_ID, status: result.status, output: file }));
  if (thrown) throw thrown;
  return result;
}

module.exports = { id: MODULE_ID, run, runOneApp };

if (require.main === module) {
  main(process.argv.slice(2)).then(result => {
    if (result.status === 'failed') process.exitCode = 1;
  }).catch(error => {
    console.error(error && error.code ? error.code : (error && error.message ? error.message : 'UNEXPECTED_ERROR'));
    process.exitCode = 1;
  });
}
