/*
 * 02_three_app_scroll_stress.cjs — three-app high-load long-conversation
 * scroll stress.
 *
 * Strictly non-destructive: only fling/swipe gestures on the currently
 * loaded conversation, one Home round-trip, and read-only telemetry. Never
 * sends messages, never logs out, never clears data, never changes network
 * rules.
 *
 * Frame metrics are main-app-process NativeWindowFlushBuffer submissions
 * captured with hitrace during the scripted scroll; they are NOT display FPS
 * and NOT renderer FPS. Missing fields remain "unavailable".
 */
'use strict';

const fs = require('node:fs');
const { randomUUID } = require('node:crypto');
const path = require('node:path');
const lib = require('./audit_lib.cjs');

const MODULE_ID = '02_scroll_stress';

function emptyFrameMetrics(reason) {
  return {
    source: 'main app process NativeWindowFlushBuffer submissions during scripted scroll; not display FPS',
    medianFps: lib.UNAVAILABLE,
    p95FrameMs: lib.UNAVAILABLE,
    p99FrameMs: lib.UNAVAILABLE,
    maxFrameMs: lib.UNAVAILABLE,
    longFrameCountOver50ms: lib.UNAVAILABLE,
    droppedFrames: lib.UNAVAILABLE,
    reason: reason || 'trace-unavailable',
    rendererFps: lib.UNAVAILABLE
  };
}

function summarizeMemory(samples) {
  const first = samples[0];
  const last = samples.at(-1);
  const sameProcess = samples.filter(sample => sample.pid === first.pid);
  const rss = lib.numericValues(sameProcess.map(sample => sample.rssKb));
  const end = last.pid === first.pid ? last : {};
  const rssEnd = end.rssKb ?? lib.UNAVAILABLE;
  return {
    pid: first.pid, samples: sameProcess.length, rssSamples: rss.length,
    rssStart: first.rssKb, rssPeak: rss.length ? Math.max(...rss) : lib.UNAVAILABLE, rssEnd,
    rssDelta: Number.isFinite(first.rssKb) && Number.isFinite(rssEnd) ? rssEnd - first.rssKb : lib.UNAVAILABLE,
    pssStartKb: first.pssTotalKb, pssEndKb: end.pssTotalKb ?? lib.UNAVAILABLE,
    pssKb: end.pssTotalKb ?? lib.UNAVAILABLE, threadsEnd: end.threads ?? lib.UNAVAILABLE,
    source: 'starting PID only; sampled /proc/<pid>/status VmRSS and hidumper --mem PSS'
  };
}


async function scrollBurst(hdc, surface, direction, count, velocity, actions) {
  const fromY = surface.top + surface.height * (direction === 'down' ? 0.74 : 0.26);
  const toY = surface.top + surface.height * (direction === 'down' ? 0.26 : 0.74);
  for (let index = 0; index < count; index += 1) {
    await lib.fling(hdc, surface.centerX, fromY, surface.centerX, toY, velocity, 140);
    actions.flings += 1;
    await lib.wait(90);
  }
}

async function runOneApp(app, context) {
  const hdc = context.hdc;
  const outputDir = context.outputDir;
  const activeSeconds = context.activeSeconds || 30;
  const log = context.log || (() => {});
  const record = {
    app: app.id,
    bundle: app.bundle,
    status: 'running',
    startedAt: new Date().toISOString(),
    pidStart: lib.UNAVAILABLE,
    pidEnd: lib.UNAVAILABLE,
    processSurvived: lib.UNAVAILABLE,
    memoryKb: { rssStart: lib.UNAVAILABLE, rssPeak: lib.UNAVAILABLE, rssEnd: lib.UNAVAILABLE, pssKb: lib.UNAVAILABLE },
    frameMetrics: emptyFrameMetrics('not-collected'),
    rafMetrics: lib.UNAVAILABLE,
    stressValid: false,
    nativeCollectionValid: false,
    businessLoadValid: false,
    businessEvidence: { sameSession: false, mixedContent: false, downDisplacement: false, upDisplacement: false, bottomReached: false, topReached: false },
    newFaultlogs: [],
    scrollActions: { flings: 0, topCycles: 0, bottomCycles: 0, backgroundForegroundRoundTrips: 0 },
    backgroundForeground: null,
    supplementalRenderService: null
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
  const pidStart = await lib.waitForPid(hdc, app.bundle, 12000);
  record.pidStart = pidStart || lib.UNAVAILABLE;
  if (!pidStart) {
    record.status = 'launch_process_missing';
    record.finishedAt = new Date().toISOString();
    return record;
  }
  const screen = await lib.getDisplaySize(hdc);
  record.screen = screen;
  const faultsBefore = await lib.snapshotFaultlogs(hdc);
  const memorySamples = [];
  const startMemory = await lib.sampleMemory(hdc, pidStart);
  memorySamples.push(startMemory);
  const frameBefore = await lib.sampleFrameMetrics(hdc, app.bundle, { pid: pidStart, windowHint: app.windowHint });

  const inspect = async () => lib.conversationSurface((await lib.safeDumpLayout(hdc, app.bundle)).root);
  let layout = await inspect();
  for (let attempt = 0; attempt < 4 && layout.surface.state !== 'scrollable-web'; attempt++) {
    await lib.wait(2000);
    layout = await inspect();
  }
  const surface = layout.surface;
  record.pageState = surface.state;
  if (surface.state !== 'scrollable-web') {
    record.nativeCollectionValid = false;
    record.businessLoadValid = false;
    record.stressValid = false;
    record.status = surface.state === 'proxy-gate' ? 'blocked_proxy_gate' : 'blocked_page_unverified';
    record.frameMetrics = emptyFrameMetrics(surface.state);
    const endPid = await lib.pidFor(hdc, app.bundle);
    record.pidEnd = endPid || lib.UNAVAILABLE;
    record.processSurvived = Boolean(pidStart && endPid && pidStart === endPid);
    memorySamples.push(await lib.sampleMemory(hdc, endPid));
    record.memoryKb = summarizeMemory(memorySamples);
    const faultsAfter = await lib.snapshotFaultlogs(hdc);
    record.faults = { before: faultsBefore, after: faultsAfter };
    record.newFaultlogs = lib.newFaultlogs(faultsBefore, faultsAfter, app.bundle);
    record.finishedAt = new Date().toISOString();
    log('[' + MODULE_ID + '] ' + app.id + ' ' + record.status + ': ' + surface.state);
    return record;
  }

  let tracing = false;
  const traceName = 'muse-audit-scroll-' + app.id + '-' + randomUUID() + '.trace';
  const traceRemote = '/data/local/tmp/' + traceName;
  try {
    const began = await hdc.tryShell('hitrace --trace_begin -b 8192 graphic ace app', { timeout: 30000 });
    tracing = began.ok && /OpenRecording done/i.test(began.text);
    if (!tracing) {
      record.frameMetrics = emptyFrameMetrics('hitrace-start-failed');
    }
    const startedAt = Date.now();
    const deadline = startedAt + activeSeconds * 1000;
    let nextMemoryAt = startedAt + 3000;
    let cycle = 0;
    const evidence = record.businessEvidence;
    const first = layout;
    evidence.sameSession = true;
    evidence.mixedContent = first.mixedContent;
    const observe = async direction => {
      const next = await inspect();
      if (next.surface.state !== 'scrollable-web' || next.session !== first.session || next.limit !== first.limit ||
          JSON.stringify(next.surface) !== JSON.stringify(first.surface)) {
        record.pageState = next.surface.state === 'scrollable-web' ? 'conversation-changed' : next.surface.state;
        evidence.sameSession = false;
        return false;
      }
      evidence.mixedContent &&= next.mixedContent;
      const delta = next.position - layout.position;
      if (direction === 'down' && delta > 8) {
        evidence.downDisplacement = true;
        evidence.bottomReached ||= next.limit - next.position <= 1;
      }
      if (direction === 'up' && delta < -8) {
        evidence.upDisplacement = true;
        evidence.topReached ||= next.position <= 1;
      }
      layout = next;
      return true;
    };
    while (Date.now() < deadline) {
      const traversal = ++cycle % 3 === 0;
      for (const direction of ['down', 'up']) {
        await scrollBurst(hdc, surface, direction, traversal ? 7 : 1, traversal ? 6000 : 5000, record.scrollActions);
        if (traversal) record.scrollActions[direction === 'down' ? 'bottomCycles' : 'topCycles']++;
        if (!await observe(direction)) break;
      }
      if (!evidence.sameSession) break;
      if (Date.now() >= nextMemoryAt) {
        const pidNow = await lib.pidFor(hdc, app.bundle);
        if (pidNow !== pidStart) {
          if (!pidNow) record.unexpectedProcessExit = true;
          else record.unexpectedProcessChange = true;
          break;
        }
        memorySamples.push(await lib.sampleMemory(hdc, pidStart));
        nextMemoryAt = Date.now() + 3000;
      }
    }
    record.activeScrollMs = Date.now() - startedAt;
    if (tracing) {
      const finished = await hdc.tryShell('hitrace --trace_finish -o ' + traceRemote, { timeout: 60000 });
      tracing = false;
      if (!finished.ok) {
        record.frameMetrics = emptyFrameMetrics('hitrace-finish-failed');
      } else {
        const localTraceDir = path.join(outputDir, '.traces');
        lib.assertExternalOutput(localTraceDir);
        const localTrace = path.join(lib.ensureDir(localTraceDir), traceName);
        try {
          await hdc.receive(traceRemote, localTrace, { timeout: 180000 });
          const summary = lib.parseFrameTraceFile(localTrace, pidStart);
          record.frameMetrics = {
            source: summary.source,
            medianFps: summary.medianFps,
            p95FrameMs: summary.p95FrameMs,
            p99FrameMs: summary.p99FrameMs,
            maxFrameMs: summary.maxFrameMs,
            longFrameCountOver50ms: summary.longFrameCountOver50ms,
            droppedFrames: summary.droppedFrames,
            frames: summary.frames,
            durationMs: summary.durationMs === undefined ? lib.UNAVAILABLE : summary.durationMs,
            overallFps: summary.overallFps === undefined ? lib.UNAVAILABLE : summary.overallFps,
            longFrameCountOver33ms: summary.longFrameCountOver33ms === undefined ? lib.UNAVAILABLE : summary.longFrameCountOver33ms,
            rendererFps: lib.UNAVAILABLE
          };
          if (!summary.available) {
            record.frameMetrics.reason = 'no NativeWindowFlushBuffer events for app pid';
          }
          record.frameMetrics.capturedWindowMs = summary.durationMs === undefined ? lib.UNAVAILABLE : summary.durationMs;
          record.frameMetrics.activeScrollMs = record.activeScrollMs;
          if (typeof record.frameMetrics.capturedWindowMs === 'number' && record.activeScrollMs > 0 &&
              record.frameMetrics.capturedWindowMs < record.activeScrollMs * 0.5) {
            record.frameMetrics.traceWindowNote = 'hitrace ring buffer retained only the tail of the active scroll window; frame statistics describe that captured window.';
          }
        } catch (error) {
          record.frameMetrics = emptyFrameMetrics(error && error.code ? error.code : 'trace-receive-failed');
        } finally {
          fs.rmSync(localTrace, { force: true });
        }
      }
    }
  } catch (error) {
    record.stressValid = false;
    record.frameMetrics = emptyFrameMetrics(error && error.code ? error.code : 'trace-stage-failed');
    if (tracing) await hdc.tryShell('hitrace --trace_finish -o ' + traceRemote);
  } finally {
    if (!(await hdc.tryShell('rm -f ' + traceRemote)).ok) throw new lib.AuditError('REMOTE_TRACE_CLEANUP_FAILED');
  }

  record.businessLoadValid = record.activeScrollMs >= activeSeconds * 1000 &&
    Object.values(record.businessEvidence).every(value => value === true);

  // One background/foreground round-trip.
  try {
    const beforePid = await lib.pidFor(hdc, app.bundle);
    if (beforePid !== pidStart || record.businessLoadValid !== true || record.unexpectedProcessExit || record.unexpectedProcessChange) {
      throw new lib.AuditError('ROUND_TRIP_SKIPPED', 'No stable scroll target');
    }
    await lib.inputKey(hdc, 'Home');
    await lib.wait(2500);
    const backgroundPid = await lib.pidFor(hdc, app.bundle);
    const relaunch = await lib.startApp(hdc, app.bundle, app.ability);
    await lib.wait(3500);
    const afterPid = await lib.pidFor(hdc, app.bundle);
    const resumed = await inspect();
    record.businessEvidence.sameSession &&= resumed.session === layout.session && resumed.surface.state === 'scrollable-web';
    record.businessLoadValid &&= record.businessEvidence.sameSession;
    const survived = Boolean(beforePid && beforePid === backgroundPid && beforePid === afterPid);
    const roundTrips = survived && relaunch.timingValid === true && relaunch.mode === 'Hot' ? 1 : 0;
    record.backgroundForeground = {
      pidBefore: beforePid || lib.UNAVAILABLE,
      pidWhileBackground: backgroundPid || lib.UNAVAILABLE,
      pidAfter: afterPid || lib.UNAVAILABLE,
      relaunchStatus: relaunch.ok ? 'launched' : relaunch.status,
      relaunch, processSurvivedBackground: survived, roundTrips
    };
    record.scrollActions.backgroundForegroundRoundTrips = roundTrips;
  } catch (error) {
    record.backgroundForeground = { status: 'failed', reason: error && error.code ? error.code : 'BACKGROUND_ROUNDTRIP_FAILED' };
  }

  const endPid = await lib.pidFor(hdc, app.bundle);
  record.pidEnd = endPid || lib.UNAVAILABLE;
  memorySamples.push(await lib.sampleMemory(hdc, endPid));
  record.memoryKb = summarizeMemory(memorySamples);
  record.processSurvived = pidStart === endPid && !record.unexpectedProcessExit && !record.unexpectedProcessChange;
  const frameAfter = await lib.sampleFrameMetrics(hdc, app.bundle, {
    pid: endPid || pidStart,
    windowHint: app.windowHint,
    previousDisplayCounts: Array.isArray(frameBefore.displayRefreshDistribution)
      ? { rates: frameBefore.displayRefreshDistribution }
      : null,
    previousDisplayAtMs: Date.parse(frameBefore.sampledAt)
  });
  record.supplementalRenderService = {
    before: frameBefore,
    after: frameAfter,
    hitchDelta: frameBefore.hitchCounts !== lib.UNAVAILABLE && frameAfter.hitchCounts !== lib.UNAVAILABLE
      ? {
        over16_67Ms: Math.max(0, (frameAfter.hitchCounts.over16_67Ms || 0) - (frameBefore.hitchCounts.over16_67Ms || 0)),
        over33Ms: Math.max(0, (frameAfter.hitchCounts.over33Ms || 0) - (frameBefore.hitchCounts.over33Ms || 0)),
        over66Ms: Math.max(0, (frameAfter.hitchCounts.over66Ms || 0) - (frameBefore.hitchCounts.over66Ms || 0))
      }
      : lib.UNAVAILABLE,
    note: 'RenderService hitch counters are per-window cumulative counts; deltas cover the whole app slice, including load/home transitions.'
  };
  record.frameMetrics.displayCompositionFps = frameAfter.displayCompositionFps;
  record.frameMetrics.displayCompositionFpsSource = 'system-wide RenderService fpsCount delta; not app FPS';
  const faultsAfter = await lib.snapshotFaultlogs(hdc);
  record.faults = { before: faultsBefore, after: faultsAfter };
  record.newFaultlogs = lib.newFaultlogs(faultsBefore, faultsAfter, app.bundle);
  record.nativeCollectionValid = Boolean(record.processSurvived && !record.frameMetrics.traceWindowNote &&
    Number.isFinite(record.frameMetrics.medianFps) && Number.isFinite(record.memoryKb.rssDelta) &&
    record.memoryKb.rssSamples >= 2 && record.activeScrollMs >= activeSeconds * 1000);
  record.stressValid = record.nativeCollectionValid && record.businessLoadValid && !record.newFaultlogs.length;
  record.status = record.newFaultlogs.length > 0 || !record.processSurvived
    ? 'completed-with-findings'
    : (record.stressValid === true && !record.frameMetrics.traceWindowNote && Number.isFinite(record.frameMetrics.medianFps) && launch.timingValid === true &&
       record.backgroundForeground.roundTrips && record.backgroundForeground.relaunch.timingValid === true &&
       Number.isFinite(record.memoryKb.rssDelta) ? 'completed' : 'completed-with-gaps');
  record.finishedAt = new Date().toISOString();
  log('[' + MODULE_ID + '] ' + app.id + ' ' + record.status + ' pid=' + record.pidStart + '->' + record.pidEnd + ' rssPeak=' + record.memoryKb.rssPeak);
  return record;
}

async function run(context) {
  const settings = context || {};
  const hdc = settings.hdc || lib.createHdc(settings.target || lib.DEFAULT_TARGET);
  const outputDir = settings.outputDir || lib.resolveOutputRoot([]);
  const results = [];
  const moduleResult = {
    module: MODULE_ID,
    target: hdc.target,
    startedAt: new Date().toISOString(),
    status: 'running',
    activeSecondsPerApp: settings.activeSeconds || 30,
    apps: results,
    privacy: { webTextRecorded: false, rawTracesRetained: false, screenshotsTaken: false },
    limitations: [
      'medianFps/p95/p99/max are main-app-process buffer submission intervals during scripted scroll; they are not display or renderer FPS.',
      'droppedFrames is unavailable because the device does not expose a reliable vsync-to-app-buffer drop mapping.',
      'A scrollable Web surface does not prove mixed content or movement. Top/bottom cycles are attempts. rAF requires a separate authorized page probe.',
      'Screenshots are intentionally not captured in this module; the loaded conversation may contain private content.'
    ]
  };
  for (const appId of lib.APP_ORDER) {
    try {
      const appResult = await runOneApp(lib.APPS[appId], {
        hdc: hdc,
        outputDir: outputDir,
        activeSeconds: settings.activeSeconds || 30,
        log: settings.log
      });
      results.push(appResult);
      if (appResult.status === 'blocked_screen_locked') {
        // No later app can launch while the screen stays locked.
        for (const remaining of lib.APP_ORDER.slice(lib.APP_ORDER.indexOf(appId) + 1)) {
          results.push({
            app: remaining,
            bundle: lib.APPS[remaining].bundle,
            status: 'skipped',
            reason: 'blocked_screen_locked',
            frameMetrics: emptyFrameMetrics('blocked-screen-locked'),
            memoryKb: { rssStart: lib.UNAVAILABLE, rssPeak: lib.UNAVAILABLE, rssEnd: lib.UNAVAILABLE, pssKb: lib.UNAVAILABLE },
            newFaultlogs: []
          });
        }
        moduleResult.status = 'blocked_screen_locked';
        break;
      }
    } catch (error) {
      results.push({
        app: appId,
        bundle: lib.APPS[appId].bundle,
        status: 'failed',
        errorCode: error && error.code ? error.code : 'UNEXPECTED_ERROR',
        frameMetrics: emptyFrameMetrics('module-stage-failed'),
        memoryKb: { rssStart: lib.UNAVAILABLE, rssPeak: lib.UNAVAILABLE, rssEnd: lib.UNAVAILABLE, pssKb: lib.UNAVAILABLE },
        newFaultlogs: []
      });
    }
  }
  if (moduleResult.status === 'running') {
    const finished = results.filter(item => ['completed', 'completed-with-findings', 'completed-with-gaps'].includes(item.status)).length;
    const gated = results.filter(item => item.status === 'blocked_proxy_gate' || item.status === 'blocked_page_unverified').length;
    const withGaps = results.filter(item => item.status === 'completed-with-gaps' || item.status === 'completed-with-findings').length;
    if (gated === results.length) {
      moduleResult.status = results.every(item => item.status === 'blocked_proxy_gate') ? 'blocked_proxy_gate' : 'blocked_page_unverified';
    } else if (finished + gated === results.length) {
      moduleResult.status = (gated > 0 || withGaps > 0) ? 'completed-with-gaps' : 'completed';
    } else {
      moduleResult.status = finished > 0 ? 'partial' : 'failed';
    }
  }
  moduleResult.finishedAt = new Date().toISOString();
  moduleResult.summary = {
    appsRequested: lib.APP_ORDER.length,
    appsCompleted: results.filter(item => ['completed', 'completed-with-findings', 'completed-with-gaps'].includes(item.status)).length,
    appsWithNewFaultlogs: results.filter(item => (item.newFaultlogs || []).length > 0).length,
    appsSurvived: results.filter(item => item.processSurvived === true).length,
    appsProxyGated: results.filter(item => item.status === 'blocked_proxy_gate').length,
    frameMetricsAvailable: results.filter(item => typeof item.frameMetrics.medianFps === 'number').length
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
  const activeSeconds = Number(lib.option(args, 'active-seconds', '30'));
  const power = { setmode602: false, wakeup: false, restored600: false, errors: [] };
  let result;
  let thrown = null;
  try {
    const wrapped = await lib.withStayAwake(target, async () => run({
      target: target,
      hdc: hdc,
      outputDir: outputDir,
      activeSeconds: Number.isFinite(activeSeconds) && activeSeconds >= 10 ? activeSeconds : 30,
      log: message => console.error(message)
    }), { hdc: hdc, power: power });
    result = wrapped.result;
  } catch (error) {
    thrown = error;
    result = { module: MODULE_ID, target: target, status: 'failed', errorCode: error && error.code ? error.code : 'UNEXPECTED_ERROR', apps: [] };
  }
  result.power = power;
  const file = path.join(outputDir, '02_scroll_stress.json');
  lib.writeJsonAtomic(file, lib.sanitizeDeep(result));
  console.log(JSON.stringify({ event: 'module-complete', module: MODULE_ID, status: result.status, output: file }));
  if (thrown) throw thrown;
  return result;
}

module.exports = { id: MODULE_ID, run, runOneApp, summarizeMemory };

if (require.main === module) {
  main(process.argv.slice(2)).then(result => {
    if (result.status === 'failed') process.exitCode = 1;
  }).catch(error => {
    console.error(error && error.code ? error.code : (error && error.message ? error.message : 'UNEXPECTED_ERROR'));
    process.exitCode = 1;
  });
}
