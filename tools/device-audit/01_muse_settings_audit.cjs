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
const CONTROL_HEADERS = [lib.MUSE_DRAWERS.network, lib.MUSE_DRAWERS.schedule, lib.MUSE_DRAWERS.nodes];

function webAction(root, label) {
  const matches = lib.findNodes(root, entry => entry.inWeb && !entry.isWebRoot &&
    String(entry.attributes.clickable) === 'true' &&
    /^(button|menuitem|listitem)$/i.test(entry.attributes.role || entry.attributes.type) &&
    lib.textOf(entry.attributes).includes(label));
  return matches.length === 1 ? matches[0] : null;
}

function navigationObserved(transition) {
  return transition.status === 'settled';
}

function webAnchors(root) {
  const labels = [...SETTINGS_ENTRY_LABELS, ...SETTINGS_CHILD_LABELS];
  const headings = lib.findNodes(root, entry => entry.inWeb && /^(heading|h[1-6])$/i.test(entry.attributes.role || entry.attributes.type))
    .flatMap(entry => lib.textOf(entry.attributes).filter(label => labels.includes(label))).sort();
  const actions = labels.filter(label => webAction(root, label));
  return { headings, actions, signature: JSON.stringify([headings, actions]) };
}

function summarizeResult(result) {
  const transitions = result.transitions || [];
  const expectedFrames = transitions.length * lib.FRAME_TIMES.length;
  const valid = transitions.filter(item => {
    const samples = item.visualFrameSamples;
    if (item.visualFrameCount !== lib.FRAME_TIMES.length || !Array.isArray(samples) || samples.length !== item.visualFrameCount ||
        !Number.isInteger(item.blankOrWhiteFlashFrames) ||
        samples.some((sample, index) => sample?.index !== index || sample.atMs < lib.FRAME_TIMES[index])) return false;
    const replay = lib.evaluateTransitionFrames(samples, { available: true, frames: samples });
    return replay.available && replay.blankOrWhiteFlashFrames === item.blankOrWhiteFlashFrames;
  });
  const blanks = valid.map(item => item.blankOrWhiteFlashFrames);
  const analyzedFrames = valid.length * lib.FRAME_TIMES.length;
  const jumps = lib.numericValues(transitions.map(item => item.boundsJumpCount));
  const overlapTrue = transitions.filter(item => item.layoutOverlapDetected === true).length;
  const overlapUnavailable = transitions.filter(item => item.layoutOverlapDetected === lib.UNAVAILABLE).length;
  return {
    transitions: transitions.length,
    transitionsWithOverlap: overlapTrue,
    transitionsOverlapUnavailable: overlapUnavailable,
    visualChecks: blanks.length,
    visualChecksMissing: transitions.length - blanks.length,
    expectedFrames, analyzedFrames, missingFrames: expectedFrames - analyzedFrames,
    blankOrWhiteFlashFramesTotal: blanks.length && analyzedFrames === expectedFrames ? blanks.reduce((sum, count) => sum + count) : lib.UNAVAILABLE,
    boundsJumpTotal: jumps.length ? jumps.reduce((sum, count) => sum + count) : lib.UNAVAILABLE,
    settingsLevelsReached: Math.max(
      (result.settings && result.settings.webTrack && result.settings.webTrack.levelsReached) || 0,
      (result.settings && result.settings.nativeTrack && result.settings.nativeTrack.levelsReached) || 0
    ),
    backChainChecks: (result.settings && result.settings.backChain ? result.settings.backChain.length : 0),
    backChainPasses: (result.settings && result.settings.backChain ? result.settings.backChain.filter(item => item.returnedToPreviousLevel === true).length : 0),
    controlsExercised: (result.controls || []).filter(item => item.status === 'exercised').length,
    controlsStateChanged: (result.controls || []).filter(item => item.stateChanged === true).length,
    newFaultlogs: lib.faultCount(result)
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
    last = state.root ? state : null;
    return state;
  }

  function plainFailure(stage, error) {
    if (/CLEANUP_FAILED/.test(error?.code)) throw error;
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
    const systemBack = meta?.direction === 'back' && !node;
    if (systemBack) await lib.inputKey(hdc, 'Back');
    const clicked = systemBack || await lib.clickNode(hdc, node);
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
    if (!after || !layoutSettleAt) {
      entry.status = 'settle-timeout';
      entry.layoutSettleMs = lib.UNAVAILABLE;
      last = null;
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
    if (entry.track === 'web') {
      entry.layoutOverlapEvidence = { reason: 'Web DOM overlap requires frame review' };
    } else if (!navigationTransition) {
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
      if (after.summary.geometryDigest !== second.summary.geometryDigest ||
          (entry.track === 'web' && webAnchors(after.root).signature !== webAnchors(second.root).signature)) entry.status = 'unstable-layout';
      after = second;
    } else {
      entry.boundsJumpCount = lib.UNAVAILABLE;
      entry.status = 'layout-unavailable';
    }
    entry.geometryDigestBefore = before.summary.geometryDigest;
    entry.geometryDigestAfter = after.summary.geometryDigest;
    entry.webSurfaceBefore = before.summary.webSubtrees.length;
    entry.webSurfaceAfter = after.summary.webSubtrees.length;
    last = second.summary ? after : null;
    result.transitions.push(entry);
    return entry;
  }

  async function pressBackAndCapture(id, meta) {
    return transitionTo(id, null, { ...meta, direction: 'back' });
  }

  async function exerciseDrawer(header, parent) {
    const located = await ensureTextVisible(value => header.open.test(value) || header.close.test(value), 6);
    const toggle = async (node, opening) => {
      const direction = opening ? 'expand' : 'collapse';
      const child = parent + '+' + header.id;
      return transitionTo('control-' + header.id + '-' + direction, node, {
        fromLevel: opening ? parent : child, toLevel: opening ? child : parent,
        track: 'drawer', control: header.id, direction
      });
    };
    const control = await lib.checkDrawer(header, located.node, () => last?.root, toggle);
    result.controls.push(control);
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
      if (!state?.root || attempt === limit) break;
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
    const track = result.settings.webTrack;
    const digests = [result.baselineDigest];
    const anchors = [webAnchors(last.root).signature];
    const used = new Set();
    for (let depth = 1; depth <= 3; depth += 1) {
      const labels = depth === 1 ? SETTINGS_ENTRY_LABELS : SETTINGS_CHILD_LABELS;
      const label = labels.find(candidate => !used.has(candidate) && webAction(last.root, candidate));
      if (!label) break;
      const transition = await transitionTo('settings-web-level-' + depth, webAction(last.root, label), {
        fromLevel: depth === 1 ? 'app-main' : 'settings-l' + (depth - 1), toLevel: 'settings-l' + depth, track: 'web'
      });
      if (!navigationObserved(transition) || transition.webSurfaceAfter !== 1 || !last) break;
      const target = webAnchors(last.root);
      if (target.headings.length !== 1 || target.headings[0] !== label || target.actions.includes(label) ||
          anchors.includes(target.signature)) break;
      anchors.push(target.signature);
      track.levelsReached = depth;
      used.add(label);
      digests.push(transition.geometryDigestAfter);
    }
    let verifiedReturns = 0;
    for (let depth = track.levelsReached; depth >= 1 && last && webAnchors(last.root).signature === anchors[depth]; depth -= 1) {
      const back = await pressBackAndCapture('settings-web-back-' + depth, {
        track: 'web', fromLevel: 'settings-l' + depth, toLevel: depth === 1 ? 'app-main' : 'settings-l' + (depth - 1)
      });
      const returned = navigationObserved(back) && last && back.webSurfaceAfter === 1 ?
        webAnchors(last.root).signature === anchors[depth - 1] : lib.UNAVAILABLE;
      result.settings.backChain.push({
        depth, transitionId: back.id, returnedToPreviousLevel: returned, method: 'allowlisted-heading-and-actions',
        expectedDigest: digests[depth - 1], actualDigest: back.geometryDigestAfter || lib.UNAVAILABLE
      });
      if (returned !== true) break;
      verifiedReturns++;
    }
    track.verifiedReturns = verifiedReturns;
    track.status = verifiedReturns !== track.levelsReached ? 'return-unconfirmed' :
      track.levelsReached ? 'reached-' + track.levelsReached : 'entry-not-confirmed';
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
      const visual = await lib.captureVisualTransition(hdc, { tapAtMs: tap.tapAt, tmpDir: path.join(outputDir, '.frames', MODULE_ID + '-pill'), keepFrames });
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
        blankOrWhiteFlashFrames: visual.blankOrWhiteFlashFrames,
        visualFrameCount: visual.frameCount,
        visualFrameSamples: visual.frameSamples,
        boundsJumpCount: lib.UNAVAILABLE
      });
    }
    if (!hubVisible) {
      // The strict proxy gate replaces the floating pill with a native
      // `代理设置` button. It opens the Control Hub PROXY tab directly; that
      // is a legitimate non-destructive entry and keeps the audit useful
      // while the web page is gated.
      const gateButton = last && last.root ? lib.findNodeByText(last.root, /^(?:打开)?代理设置$/) : null;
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
      const track = result.settings.nativeTrack;
      const accountsTab = lib.findNodeByText(last.root, /^多开账号$/);
      if (accountsTab) {
        await transitionTo('hub-accounts-tab', accountsTab, { fromLevel: 'control-hub', toLevel: 'accounts-tab', track: 'native-settings' });
      }
      const general = last && lib.findNodeByText(last.root, /^打开通用设置$/);
      track.status = 'general-settings-entry-not-found';
      if (general && !lib.findNodeByText(last.root, /^返回多开账号$/)) {
        track.levelsReached = 1;
        const opened = await transitionTo('native-settings-open', general, {
          fromLevel: 'accounts-tab', toLevel: 'general-settings', track: 'native-settings'
        });
        track.status = 'general-settings-not-confirmed';
        if (navigationObserved(opened) && lib.findNodeByText(last.root, /^返回多开账号$/) &&
            !lib.findNodeByText(last.root, /^打开通用设置$/)) {
          track.levelsReached = 2;
          track.status = 'reached-2';
          await exerciseDrawer(lib.MUSE_DRAWERS.diagnostics, 'general-settings');
          const button = last && lib.findNodeByText(last.root, /^返回多开账号$/);
          const back = await transitionTo('native-settings-back', button, {
            fromLevel: 'general-settings', toLevel: 'accounts-tab', track: 'native-settings', direction: 'back'
          });
          const returned = navigationObserved(back) ? Boolean(lib.findNodeByText(last.root, /^打开通用设置$/) &&
            !lib.findNodeByText(last.root, /^返回多开账号$/)) : lib.UNAVAILABLE;
          result.settings.backChain.push({ depth: 2, transitionId: back.id, returnedToPreviousLevel: returned,
            method: button ? 'explicit-back-button' : 'system-back' });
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
      for (const header of CONTROL_HEADERS) await exerciseDrawer(header, 'proxy-tab');
      if (!last) throw new lib.AuditError('LAYOUT_UNAVAILABLE', 'Proxy layout unavailable');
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
      result.settings.nativeTrack.hubClosed = Boolean(last && !lib.findNodeByText(last.root, /^多开账号$|^代理网络$|^高级代理$/) &&
        (lib.findCapsuleNode(last.root) || lib.findNodeByText(last.root, /^(?:打开)?代理设置$/)));
    }
  } catch (error) {
    plainFailure('proxy-drawer-track', error);
  }

  result.faults.after = await lib.snapshotFaultlogs(hdc);
  result.faults.newFaultlogs = lib.newFaultlogs(result.faults.before, result.faults.after, APP.bundle);
  result.summary = summarizeResult(result);
  result.gaps = settingsGaps(result);
  result.status = result.failures.length > 0 || result.gaps.length > 0 ? 'completed-with-gaps' : 'completed';
  result.finishedAt = new Date().toISOString();
  return finalize(result);
}

function settingsGaps(result) {
  const gaps = [];
  const { webTrack = {}, nativeTrack = {}, backChain = [] } = result.settings || {};
  const transitions = result.transitions || [];
  const ids = new Set(transitions.map(item => item.id));
  if (webTrack.levelsReached !== 3 || webTrack.verifiedReturns !== 3 ||
      ![1, 2, 3].every(depth => ids.has('settings-web-level-' + depth))) gaps.push('web-settings');
  if (nativeTrack.levelsReached !== 2 || !ids.has('native-settings-open')) gaps.push('native-settings');
  if (nativeTrack.hubClosed !== true || !(ids.has('hub-close') || ids.has('hub-back-close'))) gaps.push('hub-close');
  const returns = ['settings-web-back-3', 'settings-web-back-2', 'settings-web-back-1', 'native-settings-back'];
  if (backChain.length !== returns.length || returns.some((id, index) => !ids.has(id) ||
      backChain[index]?.transitionId !== id || backChain[index].returnedToPreviousLevel !== true)) gaps.push('back-chain');
  if (result.controls?.length !== CONTROL_HEADERS.length + 1 || !Object.values(lib.MUSE_DRAWERS).every(({ id }) =>
    result.controls.some(item => item.id === id && item.stateChanged === true) &&
    ids.has('control-' + id + '-expand') && ids.has('control-' + id + '-collapse'))) gaps.push('controls');
  if (ids.size !== transitions.length || transitions.some(item => item.status !== 'settled')) gaps.push('unsettled');
  if (transitions.some(item => item.layoutOverlapDetected === true || item.blankOrWhiteFlashFrames > 0 || item.boundsJumpCount > 0)) gaps.push('visual-findings');
  if (lib.faultCount(result) !== 0) gaps.push('faultlogs');
  if (!result.summary.visualChecks || result.summary.visualChecksMissing) gaps.push('visual-samples');
  return gaps;
}

function finalize(result) {
  const clean = lib.sanitizeDeep(result);
  const violations = lib.findPrivacyViolations(JSON.stringify(clean));
  clean.privacy.violations = violations;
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
  result.runId = require('node:crypto').randomUUID();
  result.target = lib.runtimeAlias(target, result.runId);
  result.status = lib.finalStatus(result);
  const file = path.join(outputDir, '01_muse_settings.json');
  lib.writeJsonAtomic(file, lib.sanitizeDeep(result));
  console.log(JSON.stringify({ event: 'module-complete', module: MODULE_ID, status: result.status, output: file }));
  if (thrown && !result.status.startsWith('blocked')) throw thrown;
  return result;
}

module.exports = { id: MODULE_ID, run, summarizeResult, settingsGaps };

if (require.main === module) {
  main(process.argv.slice(2)).then(result => {
    process.exitCode = lib.exitCodeFor(result);
  }).catch(error => {
    console.error(error && error.code ? error.code : (error && error.message ? error.message : 'UNEXPECTED_ERROR'));
    process.exitCode = 1;
  });
}
