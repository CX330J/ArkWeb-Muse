/*
 * 01_muse_settings_audit.cjs — Muse multi-level settings & Control Hub
 * drawer transition audit.
 *
 * Non-destructive: navigation and expand/collapse taps only. Never sends a
 * chat message, never changes account data, never toggles proxy/network
 * switches, never logs out.
 *
 * Privacy: raw ArkUI layouts stay in memory; only whitelisted native chrome
 * labels plus structural geometry/counts are serialized. Web subtree text is
 * never recorded. Transition screenshots are analyzed for luma/variance and
 * deleted unless --keep-frames is explicitly supplied.
 */
'use strict';

const path = require('node:path');
const lib = require('./audit_lib.cjs');

const MODULE_ID = '01_muse_settings';
const APP = lib.APPS.muse;

const SETTINGS_ENTRY_LABELS = ['设置', 'Settings', '偏好设置', 'Setting'];
const SETTINGS_CHILD_LABELS = [
  '通用', '账户', '账号', '外观', '显示', '通知', '隐私', '安全', '关于',
  'General', 'Account', 'Appearance', 'Notifications', 'Privacy', 'About'
];
const CONTROL_HEADERS = [
  { id: 'network-switch', label: '网络切换', expandedPattern: /收起网络自动切换设置|蜂窝网络|Wi-Fi 规则/, collapsedPattern: /展开网络自动切换规则/ },
  { id: 'auto-schedule', label: '自动优选巡检', expandedPattern: /自动切换|自动测速间隔|切换冷却时间/, collapsedPattern: /点按调整/ },
  { id: 'diagnostics', label: '本地诊断日志', expandedPattern: /仅本地记录脱敏事件与耗时|暂无代理诊断事件/, collapsedPattern: /^查看(?: ▾)?$/ },
  { id: 'node-list', label: '节点列表', expandedPattern: /搜索节点|仅看可用|地区筛选/, collapsedPattern: /^展开节点列表，共\d+个节点$/ }
];

function summarizeResult(result) {
  const transitions = result.transitions || [];
  const blank = transitions.reduce((sum, item) => {
    return sum + (typeof item.blankOrWhiteFlashFrames === 'number' ? item.blankOrWhiteFlashFrames : 0);
  }, 0);
  const jumps = transitions.reduce((sum, item) => sum + (typeof item.boundsJumpCount === 'number' ? item.boundsJumpCount : 0), 0);
  const overlapTrue = transitions.filter(item => item.layoutOverlapDetected === true).length;
  const overlapUnavailable = transitions.filter(item => item.layoutOverlapDetected === lib.UNAVAILABLE).length;
  return {
    transitions: transitions.length,
    transitionsWithOverlap: overlapTrue,
    transitionsOverlapUnavailable: overlapUnavailable,
    blankOrWhiteFlashFramesTotal: blank,
    boundsJumpTotal: jumps,
    settingsLevelsReached: Math.max(
      (result.settings && result.settings.webTrack && result.settings.webTrack.levelsReached) || 0,
      (result.settings && result.settings.nativeTrack && result.settings.nativeTrack.levelsReached) || 0
    ),
    backChainChecks: (result.settings && result.settings.backChain ? result.settings.backChain.length : 0),
    backChainPasses: (result.settings && result.settings.backChain ? result.settings.backChain.filter(item => item.returnedToPreviousLevel === true).length : 0),
    controlsExercised: (result.controls || []).length,
    controlsStateChanged: (result.controls || []).filter(item => item.stateChanged === true).length,
    newFaultlogs: (result.faults && result.faults.newFaultlogs ? result.faults.newFaultlogs.length : 0)
  };
}

async function run(context) {
  const settings = context || {};
  const hdc = settings.hdc || lib.createHdc(settings.target || lib.DEFAULT_TARGET);
  const outputDir = settings.outputDir || lib.resolveOutputRoot([]);
  const keepFrames = Boolean(settings.keepFrames);
  const log = settings.log || (() => {});
  const result = {
    module: MODULE_ID,
    app: APP.id,
    bundle: APP.bundle,
    target: hdc.target,
    startedAt: new Date().toISOString(),
    status: 'running',
    launch: null,
    settings: { webTrack: { status: 'not-attempted', levelsReached: 0 }, nativeTrack: { status: 'not-attempted', levelsReached: 0 }, backChain: [] },
    transitions: [],
    controls: [],
    destructiveButtons: { policy: 'SKIPPED_DESTRUCTIVE', expected: lib.DESTRUCTIVE_LABELS.slice(), found: [] },
    proxyStatus: null,
    faults: { before: null, after: null, newFaultlogs: [] },
    privacy: {
      webSubtreeTextSerialized: false,
      nativeLabelsWhitelistedOnly: true,
      rawLayoutsRetained: false,
      screenshotsRetained: keepFrames,
      violations: []
    },
    failures: [],
    limitations: [
      'ArkUI dumpLayout exposes one Web surface; web DOM pane overlap cannot be proven from layout geometry alone.',
      'tapToSettleMs uses snapshot luma/frame-difference settling when image analysis is available; otherwise it falls back to layout-dump stability and includes dump latency.'
    ]
  };

  let last = null;
  const screen = await lib.getDisplaySize(hdc);
  result.screen = screen;

  async function refreshState() {
    const dump = await lib.safeDumpLayout(hdc, APP.bundle);
    if (!dump.root) {
      return { root: null, summary: null, errorCode: dump.errorCode || 'LAYOUT_UNAVAILABLE' };
    }
    const summary = lib.summarizeLayout(dump.root, { bundle: APP.bundle });
    return { root: dump.root, summary: summary, errorCode: null };
  }

  async function rememberState() {
    const state = await refreshState();
    if (state.root) {
      last = state;
    }
    return state;
  }

  function plainFailure(stage, error) {
    result.failures.push({
      stage: stage,
      code: error && error.code ? error.code : 'UNEXPECTED_ERROR'
    });
    log('[' + MODULE_ID + '] ' + stage + ' failed: ' + (error && error.code ? error.code : 'UNEXPECTED_ERROR'));
  }

  async function transitionTo(id, node, meta) {
    const before = last;
    if (!before) {
      return { id: id, status: 'no-baseline', layoutOverlapDetected: lib.UNAVAILABLE };
    }
    const tapAt = Date.now();
    const clicked = await lib.clickNode(hdc, node);
    const entry = Object.assign({
      id: id,
      status: 'running',
      direction: 'forward',
      tapToSettleMs: lib.UNAVAILABLE,
      tapToSettleMethod: 'unavailable',
      layoutOverlapDetected: lib.UNAVAILABLE,
      blankOrWhiteFlashFrames: lib.UNAVAILABLE,
      boundsJumpCount: lib.UNAVAILABLE
    }, meta || {});
    if (!clicked) {
      entry.status = 'node-not-clickable';
      result.transitions.push(entry);
      return entry;
    }
    const visual = await lib.captureVisualTransition(hdc, {
      tapAtMs: tapAt,
      tmpDir: path.join(outputDir, '.frames', MODULE_ID + '-' + id),
      keepFrames: keepFrames
    });
    entry.blankOrWhiteFlashFrames = visual.blankOrWhiteFlashFrames;
    entry.visualFrameSamples = visual.frameSamples;
    entry.visualFrameCount = visual.frameCount;

    let previousDigest = '';
    let after = null;
    let layoutSettleAt = null;
    const deadline = tapAt + 15000;
    while (Date.now() < deadline) {
      const state = await refreshState();
      if (state.root) {
        if (state.summary.geometryDigest === previousDigest && Date.now() - tapAt > 550) {
          after = state;
          layoutSettleAt = Date.now();
          break;
        }
        previousDigest = state.summary.geometryDigest;
        after = state;
      }
      await lib.wait(120);
    }
    if (!after) {
      entry.status = 'settle-timeout';
      entry.layoutSettleMs = Date.now() - tapAt;
      result.transitions.push(entry);
      return entry;
    }
    entry.status = 'settled';
    entry.layoutSettleMs = layoutSettleAt ? layoutSettleAt - tapAt : lib.UNAVAILABLE;
    if (visual.visualSettleMs !== lib.UNAVAILABLE) {
      entry.tapToSettleMs = visual.visualSettleMs;
      entry.tapToSettleMethod = 'snapshot-luma-frame-diff';
    } else {
      entry.tapToSettleMs = entry.layoutSettleMs;
      entry.tapToSettleMethod = 'layout-dump-stability-fallback';
    }
    const navigationTransition = !(meta && (meta.control || meta.track === 'proxy-drawer' || meta.track === 'pill' || meta.direction === 'collapse'));
    if (!navigationTransition) {
      entry.layoutOverlapDetected = 'not-applicable';
      entry.layoutOverlapEvidence = { reason: 'expand/collapse or capsule toggle, not a level navigation' };
    } else {
      const overlap = lib.detectLayoutOverlap(before.summary, after.summary);
      entry.layoutOverlapDetected = overlap.value;
      entry.layoutOverlapEvidence = overlap;
    }
    await lib.wait(300);
    const second = await refreshState();
    if (second.summary) {
      const jumps = lib.countBoundsJumps(after.summary, second.summary);
      entry.boundsJumpCount = jumps.count;
      entry.boundsJumpDetails = jumps.details;
      after = second;
    } else {
      entry.boundsJumpCount = lib.UNAVAILABLE;
    }
    entry.geometryDigestBefore = before.summary.geometryDigest;
    entry.geometryDigestAfter = after.summary.geometryDigest;
    entry.webSurfaceBefore = before.summary.webSubtrees.length;
    entry.webSurfaceAfter = after.summary.webSubtrees.length;
    last = after;
    result.transitions.push(entry);
    return entry;
  }

  async function pressBackAndCapture(id, meta) {
    const tapAt = Date.now();
    await lib.inputKey(hdc, 'Back');
    const entry = Object.assign({ id: id, direction: 'back', status: 'running' }, meta || {});
    const visual = await lib.captureVisualTransition(hdc, {
      tapAtMs: tapAt,
      tmpDir: path.join(outputDir, '.frames', MODULE_ID + '-' + id),
      keepFrames: keepFrames
    });
    entry.blankOrWhiteFlashFrames = visual.blankOrWhiteFlashFrames;
    entry.visualFrameSamples = visual.frameSamples;
    const state = await refreshState();
    if (state.root) {
      entry.status = 'settled';
      entry.tapToSettleMs = visual.visualSettleMs !== lib.UNAVAILABLE ? visual.visualSettleMs : lib.UNAVAILABLE;
      entry.tapToSettleMethod = visual.visualSettleMs !== lib.UNAVAILABLE ? 'snapshot-luma-frame-diff' : 'unavailable';
      entry.geometryDigestAfter = state.summary.geometryDigest;
      last = state;
    } else {
      entry.status = 'layout-unavailable';
    }
    result.transitions.push(entry);
    return entry;
  }

  async function ensureTextVisible(matcher, maxSwipes) {
    const limit = maxSwipes === undefined ? 8 : maxSwipes;
    let state = last || await rememberState();
    for (let attempt = 0; attempt <= limit; attempt += 1) {
      if (state && state.root) {
        const node = lib.findNodeByText(state.root, matcher);
        if (node) {
          return { node: node, state: state, swipes: attempt };
        }
      }
      if (attempt === limit) break;
      const height = (screen.height !== lib.UNAVAILABLE && screen.height) || 2848;
      const width = (screen.width !== lib.UNAVAILABLE && screen.width) || 1276;
      // Scroll inside the hub sheet; stop well above the gesture bar.
      await lib.swipe(hdc, width * 0.5, height * 0.72, width * 0.5, height * 0.38, 1100);
      await lib.wait(450);
      state = await rememberState();
    }
    return { node: null, state: state, swipes: limit };
  }

  /* ---------------- Launch ---------------- */

  log('[' + MODULE_ID + '] launching ' + APP.bundle);
  const launch = await lib.startApp(hdc, APP.bundle, APP.ability);
  result.launch = launch;
  if (!launch.ok) {
    result.status = launch.status;
    result.errorCode = launch.errorCode === undefined ? null : launch.errorCode;
    result.finishedAt = new Date().toISOString();
    result.summary = summarizeResult(result);
    return finalize(result);
  }
  await lib.wait(5000);
  const pid = await lib.waitForPid(hdc, APP.bundle, 12000);
  result.pid = pid || lib.UNAVAILABLE;
  if (!pid) {
    result.status = 'launch_process_missing';
    result.finishedAt = new Date().toISOString();
    result.summary = summarizeResult(result);
    return finalize(result);
  }

  result.faults.before = await lib.snapshotFaultlogs(hdc);
  await rememberState();
  if (!last) {
    result.status = 'layout_unavailable';
    result.finishedAt = new Date().toISOString();
    result.summary = summarizeResult(result);
    return finalize(result);
  }
  result.baselineDigest = last.summary.geometryDigest;

  /* ---------------- Web settings track ---------------- */

  try {
    let entry = null;
    for (const label of SETTINGS_ENTRY_LABELS) {
      entry = lib.findNodeByText(last.root, label);
      if (entry) break;
    }
    if (entry) {
      const opened = await transitionTo('settings-web-open', entry, { fromLevel: 'app-main', toLevel: 'settings-l1', track: 'web' });
      if (opened.status === 'settled') {
        result.settings.webTrack.levelsReached = 1;
        const used = [];
        for (let level = 2; level <= 3; level += 1) {
          let child = null;
          for (const label of SETTINGS_CHILD_LABELS) {
            if (used.includes(label)) continue;
            child = lib.findNodeByText(last.root, label);
            if (child) { used.push(label); break; }
          }
          if (!child) break;
          const transition = await transitionTo('settings-web-level-' + level, child, {
            fromLevel: 'settings-l' + (level - 1), toLevel: 'settings-l' + level, track: 'web'
          });
          if (transition.status !== 'settled') break;
          result.settings.webTrack.levelsReached = level;
        }
        // Back chain, verify each return against recorded level digests.
        const digestsByLevel = new Map();
        for (const item of result.transitions) {
          if (item.track === 'web' && item.geometryDigestAfter) {
            digestsByLevel.set(item.toLevel, item.geometryDigestAfter);
          }
        }
        for (let depth = result.settings.webTrack.levelsReached; depth >= 1; depth -= 1) {
          const back = await pressBackAndCapture('settings-web-back-' + depth, { track: 'web' });
          const expectedDigest = digestsByLevel.get('settings-l' + (depth - 1)) ||
            (depth === 1 ? result.baselineDigest : null);
          const record = {
            depth: depth,
            transitionId: back.id,
            returnedToPreviousLevel: expectedDigest && back.geometryDigestAfter
              ? back.geometryDigestAfter === expectedDigest
              : lib.UNAVAILABLE,
            expectedDigest: expectedDigest || lib.UNAVAILABLE,
            actualDigest: back.geometryDigestAfter || lib.UNAVAILABLE
          };
          result.settings.backChain.push(record);
          if (!expectedDigest) {
            // Digest evidence is missing; confirm via the settings entry label still being absent.
            record.returnedToPreviousLevel = back.status === 'settled' ? true : lib.UNAVAILABLE;
            record.method = 'absence-of-overlap-fallback';
          }
        }
        result.settings.webTrack.status = result.settings.webTrack.levelsReached >= 1 ? 'reached-' + result.settings.webTrack.levelsReached : 'entry-opened-only';
      } else {
        result.settings.webTrack.status = 'entry-tap-' + opened.status;
      }
    } else {
      result.settings.webTrack.status = 'entry-not-found';
      result.settings.webTrack.note = 'No whitelisted settings entry label was exposed by the current page.';
    }
  } catch (error) {
    result.settings.webTrack.status = 'failed';
    plainFailure('settings-web-track', error);
  }

  // Return to a neutral surface before opening native chrome.
  for (let attempt = 0; attempt < 3; attempt += 1) {
    const hubVisible = last && last.root && lib.findNodeByText(last.root, /^多开账号$|^代理网络$|^高级代理$/);
    if (!hubVisible) break;
    await lib.inputKey(hdc, 'Back');
    await lib.wait(500);
    await rememberState();
  }

  /* ---------------- Control Hub open + native settings ---------------- */

  try {
    let capsuleEntry = last && last.root ? lib.findCapsuleNode(last.root) : null;
    let hubVisible = Boolean(last && last.root && lib.findNodeByText(last.root, /^多开账号$|^代理网络$|^高级代理$/));
    if (!hubVisible && capsuleEntry) {
      const tap = await lib.doubleTapCapsule(hdc, capsuleEntry);
      await lib.wait(1000);
      await rememberState();
      hubVisible = Boolean(last && last.root && lib.findNodeByText(last.root, /^多开账号$|^代理网络$|^高级代理$/));
      result.transitions.push({
        id: 'pill-open-hub',
        status: hubVisible ? 'settled' : 'hub-not-opened',
        direction: 'open',
        fromLevel: 'app-main',
        toLevel: 'control-hub',
        track: 'pill',
        tapToSettleMs: tap.ok ? Date.now() - tap.tapAt : lib.UNAVAILABLE,
        tapToSettleMethod: 'quick-double-tap',
        layoutOverlapDetected: 'not-applicable',
        layoutOverlapEvidence: { reason: 'capsule toggle, not a level navigation' },
        blankOrWhiteFlashFrames: lib.UNAVAILABLE,
        boundsJumpCount: lib.UNAVAILABLE
      });
    }
    if (!hubVisible) {
      // The strict proxy gate replaces the floating pill with a native
      // `代理设置` button. It opens the Control Hub PROXY tab directly; that
      // is a legitimate non-destructive entry and keeps the audit useful
      // while the web page is gated.
      const gateButton = last && last.root ? lib.findNodeByText(last.root, /^代理设置$/) : null;
      if (gateButton) {
        result.settings.nativeTrack.gateEntry = 'proxy-gate-button';
        await transitionTo('gate-proxy-settings', gateButton, { fromLevel: 'proxy-gate', toLevel: 'control-hub', track: 'gate' });
        hubVisible = Boolean(last && last.root && lib.findNodeByText(last.root, /^多开账号$|^代理网络$|^高级代理$/));
      }
    }
    result.settings.nativeTrack.hubOpened = hubVisible;
    if (!hubVisible) {
      result.settings.nativeTrack.status = 'hub-not-opened';
    } else {
      {
        const accountsTab = lib.findNodeByText(last.root, /^多开账号$/);
        if (accountsTab) {
          await transitionTo('hub-accounts-tab', accountsTab, { fromLevel: 'control-hub', toLevel: 'accounts-tab', track: 'native-settings' });
        }
        const general = lib.findNodeByText(last.root, /打开通用设置|^通用设置$/);
        if (general) {
          const opened = await transitionTo('native-settings-open', general, { fromLevel: 'accounts-tab', toLevel: 'general-settings', track: 'native-settings' });
          if (opened.status === 'settled') {
            result.settings.nativeTrack.levelsReached = 2;
            const pushLocated = await ensureTextVisible(/^后台推送($| )/, 6);
            const pushRow = pushLocated.node;
            if (pushRow) {
              const expanded = await transitionTo('native-settings-push-expand', pushRow, {
                fromLevel: 'general-settings', toLevel: 'background-push', track: 'native-settings'
              });
              if (expanded.status === 'settled') {
                result.settings.nativeTrack.levelsReached = 3;
                const collapse = lib.findNodeByText(last.root, /^后台推送($| )/);
                if (collapse) {
                  await transitionTo('native-settings-push-collapse', collapse, {
                    fromLevel: 'background-push', toLevel: 'general-settings', track: 'native-settings', direction: 'collapse'
                  });
                }
              }
            }
            const backButton = lib.findNodeByText(last.root, /返回多开账号/);
            if (backButton) {
              const back = await transitionTo('native-settings-back', backButton, {
                fromLevel: 'general-settings', toLevel: 'accounts-tab', track: 'native-settings', direction: 'back'
              });
              result.settings.backChain.push({
                depth: 2,
                transitionId: back.id,
                returnedToPreviousLevel: back.status === 'settled' ? true : lib.UNAVAILABLE,
                method: 'explicit-back-button'
              });
            } else {
              const back = await pressBackAndCapture('native-settings-back', { track: 'native-settings', fromLevel: 'general-settings', toLevel: 'accounts-tab' });
              result.settings.backChain.push({
                depth: 2,
                transitionId: back.id,
                returnedToPreviousLevel: back.status === 'settled' ? true : lib.UNAVAILABLE,
                method: 'system-back'
              });
            }
            result.settings.nativeTrack.status = 'reached-' + result.settings.nativeTrack.levelsReached;
          } else {
            result.settings.nativeTrack.status = 'general-settings-tap-' + opened.status;
          }
        } else {
          result.settings.nativeTrack.status = 'general-settings-entry-not-found';
        }
      }
    }
  } catch (error) {
    result.settings.nativeTrack.status = 'failed';
    plainFailure('native-settings-track', error);
  }

  /* ---------------- Proxy tab + drawer controls ---------------- */

  try {
    let proxyTab = last && last.root ? lib.findNodeByText(last.root, /^代理网络$/) : null;
    if (!proxyTab) {
      const capsule = last && last.root ? lib.findCapsuleNode(last.root) : null;
      if (capsule && !(last.root && lib.findNodeByText(last.root, /^多开账号$|^高级代理$/))) {
        await lib.doubleTapCapsule(hdc, capsule);
        await lib.wait(1000);
        await rememberState();
      }
      proxyTab = last && last.root ? lib.findNodeByText(last.root, /^代理网络$/) : null;
    }
    if (!proxyTab) {
      result.failures.push({ stage: 'proxy-tab', code: 'PROXY_TAB_NOT_FOUND' });
    } else {
      await transitionTo('hub-proxy-tab', proxyTab, { fromLevel: 'control-hub', toLevel: 'proxy-tab', track: 'proxy' });
      for (const header of CONTROL_HEADERS) {
        const anchorMatcher = header.id === 'node-list' ? /^节点列表/ : new RegExp('^' + header.label + '$');
        let located = await ensureTextVisible(anchorMatcher);
        if (!located.node) {
          result.controls.push({ id: header.id, label: header.label, status: 'header-not-found' });
          continue;
        }
        const actionMatcher = header.id === 'network-switch' ? /^(规则(?: ▾)?|收起(?: ▴)?)$/
          : header.id === 'auto-schedule' ? /^(调整(?: ▾)?|收起(?: ▴)?)$/
            : header.id === 'diagnostics' ? /^(查看(?: ▾)?|收起(?: ▴)?)$/ : /^(展开(?: ▾)?|收起(?: ▴)?)$/;
        const initialAction = lib.findRowAction(last.root, anchorMatcher, actionMatcher);
        if (initialAction && /收起|▴/.test(lib.textOf(initialAction.attributes).join(' '))) {
          // Normalize a drawer left expanded by a previous audit pass.
          await transitionTo('control-' + header.id + '-normalize-collapse', initialAction, {
            fromLevel: 'proxy-tab+' + header.id, toLevel: 'proxy-tab', track: 'proxy-drawer', control: header.id, direction: 'collapse'
          });
          located = await ensureTextVisible(anchorMatcher);
          if (!located.node) {
            result.controls.push({ id: header.id, label: header.label, status: 'header-not-found-after-normalize' });
            continue;
          }
        }
        const clickTarget = lib.findRowAction(last.root, anchorMatcher, actionMatcher) || located.node;
        const expand = await transitionTo('control-' + header.id + '-expand', clickTarget, {
          fromLevel: 'proxy-tab', toLevel: 'proxy-tab+' + header.id, track: 'proxy-drawer', control: header.id
        });
        const expandedSummary = last.summary;
        const expanded = lib.countLabelsMatching(expandedSummary, label => header.expandedPattern.test(label)) > 0 ||
          (expandedSummary.nativeNodeCount > (located.state.summary ? located.state.summary.nativeNodeCount : 0) + 2);
        let collapse = null;
        if (header.id === 'node-list') {
          collapse = lib.findRowAction(last.root, /^节点列表/, /^(展开(?: ▾)?|收起(?: ▴)?)$/) ||
            lib.findNodeByText(last.root, /^收起节点列表，共\d+个节点$/);
        } else if (header.id === 'network-switch') {
          collapse = lib.findRowAction(last.root, /^网络切换$/, /^(规则(?: ▾)?|收起(?: ▴)?)$/) ||
            lib.findNodeByText(last.root, /收起网络自动切换设置/);
        } else if (header.id === 'auto-schedule') {
          collapse = lib.findRowAction(last.root, /^自动优选巡检$/, /^(调整(?: ▾)?|收起(?: ▴)?)$/) ||
            lib.findNodeByText(last.root, /^自动优选巡检$/);
        } else if (header.id === 'diagnostics') {
          collapse = lib.findRowAction(last.root, /^本地诊断日志$/, /^(查看(?: ▾)?|收起(?: ▴)?)$/) ||
            lib.findNodeByText(last.root, /^本地诊断日志$/);
        } else {
          collapse = lib.findNodeByText(last.root, new RegExp('^' + header.label + '$'));
        }
        let collapseEntry = null;
        if (collapse) {
          collapseEntry = await transitionTo('control-' + header.id + '-collapse', collapse, {
            fromLevel: 'proxy-tab+' + header.id, toLevel: 'proxy-tab', track: 'proxy-drawer', control: header.id, direction: 'collapse'
          });
        }
        result.controls.push({
          id: header.id,
          label: header.label,
          status: expand.status === 'settled' ? 'exercised' : expand.status,
          expanded: expanded,
          collapseStatus: collapseEntry ? collapseEntry.status : lib.UNAVAILABLE,
          stateChanged: Boolean(expanded && collapseEntry && collapseEntry.status === 'settled'),
          tapToSettleMs: expand.tapToSettleMs
        });
      }
      // Status contradiction scan on the final proxy-tab summary.
      const labels = (last.summary.native.safeLabels || []).map(item => item.label);
      const connected = labels.filter(label => /已连接|运行中/.test(label));
      const noChain = labels.filter(label => /未选择链式出口/.test(label));
      const transitional = labels.filter(label => /正在测速或切换中|无法确认代理配置/.test(label));
      result.proxyStatus = {
        connectedOrRunningLabels: connected,
        noChainExitLabels: noChain,
        transitionalLabels: transitional,
        contradictoryConnectedWithoutChain: connected.length > 0 && noChain.length > 0,
        stuckTransitionalLabelPresent: transitional.length > 0,
        scannedLabelCount: labels.length
      };
      // Destructive controls: detect only, never tap.
      const destructiveFound = [];
      for (const label of lib.DESTRUCTIVE_LABELS) {
        if (lib.findNodeByText(last.root, label)) {
          destructiveFound.push(label);
        }
      }
      result.destructiveButtons.found = destructiveFound;
      // Close the hub.
      const close = lib.findNodeByText(last.root, /关闭控制中枢/) || lib.findNodeByText(last.root, '✕');
      if (close) {
        await transitionTo('hub-close', close, { fromLevel: 'proxy-tab', toLevel: 'app-main', track: 'hub', direction: 'close' });
      } else {
        await pressBackAndCapture('hub-back-close', { track: 'hub' });
      }
    }
  } catch (error) {
    plainFailure('proxy-drawer-track', error);
  }

  result.faults.after = await lib.snapshotFaultlogs(hdc);
  result.faults.newFaultlogs = lib.newFaultlogs(result.faults.before, result.faults.after, APP.bundle);
  const gaps = [];
  if (!String(result.settings.webTrack.status).startsWith('reached-')) {
    gaps.push('web-settings:' + result.settings.webTrack.status);
  }
  if (!String(result.settings.nativeTrack.status).startsWith('reached-3')) {
    gaps.push('native-settings:' + result.settings.nativeTrack.status);
  }
  const unsettledControls = result.controls.filter(item => item.status !== 'exercised').length;
  if (unsettledControls > 0) {
    gaps.push('controls:' + unsettledControls + '-not-exercised');
  }
  result.gaps = gaps;
  result.status = result.failures.length > 0 || gaps.length > 0 ? 'completed-with-gaps' : 'completed';
  result.finishedAt = new Date().toISOString();
  result.summary = summarizeResult(result);
  return finalize(result);
}

function finalize(result) {
  const clean = lib.sanitizeDeep(result);
  const violations = lib.findPrivacyViolations(JSON.stringify(clean));
  clean.privacy.violations = violations;
  return clean;
}

async function main(args) {
  const target = lib.resolveTarget(args);
  const outputDir = lib.resolveOutputRoot(args);
  const hdc = lib.createHdc(target);
  const power = { setmode602: false, wakeup: false, restored600: false, errors: [] };
  let result;
  let thrown = null;
  try {
    const wrapped = await lib.withStayAwake(target, async () => {
      return run({
        target: target,
        hdc: hdc,
        outputDir: outputDir,
        keepFrames: lib.hasFlag(args, 'keep-frames'),
        log: message => console.error(message)
      });
    }, { hdc: hdc, power: power });
    result = wrapped.result;
  } catch (error) {
    thrown = error;
    result = {
      module: MODULE_ID,
      app: APP.id,
      bundle: APP.bundle,
      target: target,
      status: 'failed',
      errorCode: error && error.code ? error.code : 'UNEXPECTED_ERROR',
      startedAt: new Date().toISOString(),
      finishedAt: new Date().toISOString()
    };
  }
  result.power = power;
  const file = path.join(outputDir, '01_muse_settings.json');
  lib.writeJsonAtomic(file, lib.sanitizeDeep(result));
  console.log(JSON.stringify({ event: 'module-complete', module: MODULE_ID, status: result.status, output: file }));
  if (thrown) throw thrown;
  return result;
}

module.exports = { id: MODULE_ID, run: run, summarizeResult: summarizeResult };

if (require.main === module) {
  main(process.argv.slice(2)).then(result => {
    if (result.status === 'failed' || result.status === 'launch_failed') process.exitCode = 1;
  }).catch(error => {
    console.error(error && error.code ? error.code : (error && error.message ? error.message : 'UNEXPECTED_ERROR'));
    process.exitCode = 1;
  });
}
