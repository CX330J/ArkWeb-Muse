'use strict';

const { test } = require('node:test');
const assert = require('node:assert/strict');
const lib = require('./audit_lib.cjs');
const settings = require('./01_muse_settings_audit.cjs');
const sweep = require('./03_three_app_ui_sweep.cjs');

function node(text, top, extra = {}, children = []) {
  return { attributes: { text, type: 'Button', bounds: `[0,${top}][100,${top + 40}]`, clickable: true, ...extra }, children };
}

function tree(children) {
  return { attributes: { type: 'Root', bounds: '[0,0][600,1200]' }, children };
}

test('native targets never match chat text, hidden descendants, disabled or offscreen nodes', () => {
  const action = node('代理网络', 100);
  const root = tree([node('', 0, { type: 'Web' }, [action]), node('', 50, { visible: false }, [action]),
    node('代理网络', 100, { enabled: false }), node('代理网络', 1200), node('代理网络', -60)]);
  assert.equal(lib.findNodeByText(root, '代理网络'), null);
  root.children.push(action);
  assert.equal(lib.findNodeByText(root, '代理网络').node, action);
});

function measuredFrames() {
  return lib.FRAME_TIMES.map((atMs, index) => ({ index, atMs, meanLuma: 100, lumaStd: 30, nearWhiteRatio: 0.1, nearBlackRatio: 0.1 }));
}

test('missing image and geometry checks are not zero incidents', () => {
  const summary = settings.summarizeResult({ transitions: [{}], controls: [{ status: 'header-not-found' }] });
  assert.equal(summary.blankOrWhiteFlashFramesTotal, lib.UNAVAILABLE);
  assert.equal(summary.boundsJumpTotal, lib.UNAVAILABLE);
  assert.equal(summary.controlsExercised, 0);
  const measured = { visualFrameCount: 4, visualFrameSamples: measuredFrames(), blankOrWhiteFlashFrames: 0 };
  const partial = settings.summarizeResult({ transitions: [measured, { blankOrWhiteFlashFrames: 0 }] });
  assert.equal(partial.blankOrWhiteFlashFramesTotal, lib.UNAVAILABLE);
  assert.deepEqual([partial.analyzedFrames, partial.expectedFrames, partial.missingFrames, partial.visualChecksMissing], [4, 8, 4, 1]);
  assert.equal(settings.summarizeResult({ transitions: [measured] }).blankOrWhiteFlashFramesTotal, 0);
});

test('replay rejects placeholders, out-of-order samples, invalid ratios and understated white flashes', () => {
  const frames = measuredFrames();
  const count = (samples, blanks = 0) => settings.summarizeResult({ transitions: [{ visualFrameCount: 4,
    visualFrameSamples: samples, blankOrWhiteFlashFrames: blanks }] }).blankOrWhiteFlashFramesTotal;
  for (const invalid of [null, {}, frames[2], { ...frames[1], atMs: frames[0].atMs }, { ...frames[1], nearBlackRatio: -1 },
    { ...frames[1], nearWhiteRatio: 1.2 }, { ...frames[1], lumaStd: NaN }, { ...frames[1], atMs: 339 },
    { ...frames[1], meanLuma: 0, lumaStd: 0, nearWhiteRatio: 0, nearBlackRatio: 0 },
    { ...frames[1], meanLuma: 255, lumaStd: 0, nearWhiteRatio: 0, nearBlackRatio: 0 }]) {
    assert.equal(count(frames.with(1, invalid)), lib.UNAVAILABLE);
  }
  const dark = frames.with(1, { ...frames[1], meanLuma: 0, lumaStd: 0, nearWhiteRatio: 0, nearBlackRatio: 1 });
  assert.equal(count(dark, 1), 1);
  assert.equal(count(dark), lib.UNAVAILABLE);
  const flash = frames.with(1, { ...frames[1], meanLuma: 255, lumaStd: 0, nearWhiteRatio: 1, nearBlackRatio: 0 });
  assert.equal(count(flash), lib.UNAVAILABLE);
  assert.equal(count(flash, 1), 1);
});

async function replay(context, problem = '') {
  let clock = 1000;
  let depth = 0;
  let page = 'web';
  let backs = 0;
  const clicks = [];
  const drawers = [false, true, false, false];
  const tabs = [node('多开账号', 200), node('代理网络', 250), node('关闭控制中枢', 300), node('高级代理', 320)];
  const layout = () => {
    if (page === 'accounts') return tree([...tabs, node('新建独立美区账号', 350), node('无痕浏览', 390), node('打开通用设置', 430)]);
    if (page === 'general') return tree([node('返回多开账号', 400), node('后台推送', 450), node('解除绑定', 500),
      node(drawers[0] ? '收起本地诊断日志' : '查看本地诊断日志', 550), node('清空', 600),
      ...(drawers[0] ? [node('仅本地记录脱敏事件与耗时', 800), node('12-25 12:34:56 [OK] fixture', 870)] : [])]);
    if (page === 'advanced' || page === 'filter') return tree([...tabs, node('链式代理', 400), node('智能筛选', 450),
      ...(page === 'filter' ? [node('筛选偏好', 500)] : [])]);
    if (page === 'proxy') return tree([...tabs, node(drawers[1] ? '收起网络自动切换设置' : '展开网络自动切换规则', 650),
      node(drawers[2] ? '自动切换，状态，收起' : '自动切换，状态，调整', 700), node('自动选优切换', 750),
      node((drawers[3] ? '收起' : '展开') + '节点列表，共2个节点', 800),
      ...(drawers[3] ? [node('搜索节点', 850), node('仅看可用', 900)] : [])]);
    const label = ['设置', '通用', '隐私', '正文不应序列化'][depth];
    const heading = problem === 'wrong-return' && backs > 0 || problem === 'wrong-destination' && depth === 3 ? '关于' : ['', '设置', '通用', '隐私'][depth];
    const children = [node(label, 0, { clickable: problem !== 'plain-text' }),
      node(heading, 100, { role: 'heading', clickable: false }),
      ...Array.from({ length: problem === 'same-geometry' ? 1 : depth }, () => node('正文不应序列化', 100))];
    return tree([node('', 0, { type: 'Web' }, children), node('控制悬浮条', 100)]);
  };
  context.mock.method(Date, 'now', () => clock);
  context.mock.method(lib, 'wait', async delay => { clock += delay; });
  context.mock.method(lib, 'startApp', async () => ({ ok: true }));
  context.mock.method(lib, 'getDisplaySize', async () => ({ width: 600, height: 1200 }));
  context.mock.method(lib, 'waitForPid', async () => '25');
  context.mock.method(lib, 'snapshotFaultlogs', async () => ({ supported: true, source: 'fixture', totalEntries: 0, entries: [] }));
  context.mock.method(lib, 'safeDumpLayout', async () => ({ root: layout() }));
  context.mock.method(lib, 'captureVisualTransition', async () => ({ blankOrWhiteFlashFrames: 0, frameCount: 4,
    frameSamples: measuredFrames(), visualSettleMs: lib.UNAVAILABLE }));
  if (problem === 'cleanup') lib.captureVisualTransition.mock.mockImplementationOnce(async () => {
    throw new lib.AuditError('REMOTE_FRAME_CLEANUP_FAILED');
  });
  context.mock.method(lib, 'doubleTapCapsule', async () => { page = 'accounts'; return { ok: true, tapAt: clock }; });
  context.mock.method(lib, 'inputKey', async () => { backs++; if (problem !== 'back') depth--; });
  context.mock.method(lib, 'clickNode', async (hdc, entry) => {
    const label = entry.attributes.text;
    clicks.push(label);
    if (entry.inWeb) { if (problem !== 'noop') depth++; }
    else if (label === '多开账号' || label === '返回多开账号') page = 'accounts';
    else if (label === '打开通用设置') page = 'general';
    else if (label === '代理网络') page = 'proxy';
    else if (label === '高级代理') page = 'advanced';
    else if (label === '智能筛选') page = 'filter';
    else if (label === '关闭控制中枢') page = 'web';
    else {
      const index = ['本地诊断日志', '网络自动切换', '自动切换，', '节点列表'].findIndex(part => label.includes(part));
      assert.notEqual(index, -1);
      drawers[index] = !drawers[index];
    }
    return true;
  });
  const options = { hdc: {}, outputDir: __dirname };
  const result = problem === 'sweep' ? await sweep.runOneApp(lib.APPS.muse, options) : await settings.run(options);
  assert.deepEqual(drawers, [false, true, false, false]);
  assert.equal(clicks.some(label => /后台推送|解绑|解除绑定|清空|自动选优切换/.test(label)), false);
  assert.equal(JSON.stringify(result).includes('正文不应序列化'), false);
  return { result, backs };
}

test('frame cleanup failure stops settings before the next track', async context => {
  await assert.rejects(replay(context, 'cleanup'), { code: 'REMOTE_FRAME_CLEANUP_FAILED' });
  assert.equal(lib.doubleTapCapsule.mock.callCount(), 0);
});

test('the Muse slice of the three-app sweep shares safe selectors and restores drawers', async context => {
  const { result } = await replay(context, 'sweep');
  assert.equal(result.status, 'completed', result.errorCode);
  assert.equal(result.diagnostics.sanitizedCopyLinePresent, true);
  assert.equal(result.nodeList.toolbarComplete, true);
  assert.equal(result.controls.length, 4);
  assert.equal(result.hub.closed, true);
});

test('ambiguous open and close actions cannot initiate a drawer tap', async () => {
  const root = tree([node('查看本地诊断日志', 10), node('收起本地诊断日志', 80)]);
  const record = await lib.checkDrawer(lib.MUSE_DRAWERS.diagnostics, root.children[0], () => root, () => assert.fail('unsafe tap'));
  assert.equal(record.stateChanged, false);
});

for (const scenario of ['valid', 'noop-tab', 'noop-account', 'noop-drawer', 'stuck-nodes', 'only-settings', 'empty-account',
  'static-label', 'duplicate-action', 'empty-log', 'bad-timestamp', 'pii-log', 'no-filter', 'stale-filter', 'initial-open']) {
  test('non-Muse sweep requires independent action and restoration evidence: ' + scenario, async context => {
    let page = '多开账号';
    const tabs = ['多开账号', '代理网络', '高级代理', '关闭控制中枢'];
    const rows = ['网络切换', '自动优选巡检', '本地诊断日志', '节点列表'];
    const buttons = ['规则', '调整', '查看', '展开'];
    const open = rows.map(() => scenario === 'initial-open');
    const content = [['蜂窝网络'], ['自动测速间隔'], ['仅本地记录脱敏事件与耗时', '刷新',
      scenario === 'empty-log' ? '暂无代理诊断事件' : scenario === 'bad-timestamp' ? '29:99:99 [OK] sample' :
        scenario === 'pii-log' ? '12:34:56 [ERR] test@example.org' : '12:34:56 [OK] sample'], ['搜索节点', '仅看可用']];
    const layout = () => {
      if (page === '关闭控制中枢') return tree([node('控制悬浮条', 80)]);
      const children = tabs.map((value, index) => node(value, index * 45));
      if (page === '多开账号') {
        const actions = scenario === 'only-settings' ? ['通用设置'] : scenario === 'empty-account' ? ['暂无账号'] :
          ['新建账号', '无痕浏览', '通用设置', '暂无账号'];
        children.push(...actions.map((value, index) => node(value, 250 + index * 50, { clickable: scenario !== 'static-label' || index !== 0 })));
        if (scenario === 'duplicate-action') children.push(node('新建账号', 500));
      } else if (page === '代理网络') {
        rows.forEach((value, index) => {
          const top = 220 + index * 230;
          children.push(node(value, top), node(open[index] ? '收起' : buttons[index], top, { row: index }));
          if (open[index]) children.push(...content[index].map((label, offset) => node(label, top + 50 + offset * 45)));
        });
      } else {
        children.push(node('链式代理', 250), node('智能筛选', 300));
        if (page === '智能筛选' || scenario === 'stale-filter') children.push(node('筛选偏好', 350));
      }
      return tree(children);
    };
    const stub = (name, method) => context.mock.method(lib, name, method);
    stub('wait', async () => {});
    stub('swipe', async () => {});
    stub('getDisplaySize', async () => ({ width: 600, height: 1200 }));
    stub('startApp', async () => ({ ok: true }));
    stub('waitForPid', async () => '42');
    stub('snapshotFaultlogs', async () => ({ supported: true, source: 'fixture', totalEntries: 0, entries: [] }));
    stub('safeDumpLayout', async () => ({ root: layout() }));
    stub('clickNode', async (hdc, entry) => {
      const { text, row } = entry.attributes;
      if (tabs.includes(text)) {
        if (scenario === 'noop-account' && text === '多开账号') return true;
        if (scenario !== 'noop-tab' || text === '关闭控制中枢') page = text;
      } else if (text === '智能筛选') {
        if (scenario !== 'no-filter') page = text;
      } else {
        assert.ok(Number.isInteger(row));
        if (scenario !== 'noop-drawer' && !(scenario === 'stuck-nodes' && row === 3 && open[row])) open[row] = !open[row];
      }
      return true;
    });
    const result = await sweep.runOneApp(lib.APPS[scenario === 'initial-open' ? 'gemini' : 'chatgpt'], { hdc: {} });
    assert.equal(result.status, ['valid', 'initial-open'].includes(scenario) ? 'completed' :
      scenario === 'pii-log' ? 'completed-with-failures' : 'completed-with-gaps', JSON.stringify(result.controls));
    if (scenario === 'pii-log') {
      assert.equal(result.diagnostics.zeroPii, false);
      assert.ok(!JSON.stringify(result).includes('test@example.org'));
    }
    if (['empty-log', 'bad-timestamp'].includes(scenario)) {
      assert.equal(result.diagnostics.entriesVisible, 0);
      assert.equal(result.diagnostics.zeroPii, lib.UNAVAILABLE);
    }
    if (scenario === 'noop-drawer') assert.ok(result.controls.every(item => item.status !== 'settled'));
    if (scenario === 'noop-tab') assert.deepEqual(result.hub.tabsVisited, []);
    if (scenario === 'noop-account') assert.ok(!result.hub.tabsVisited.includes('多开账号'));
    if (['only-settings', 'empty-account', 'static-label', 'duplicate-action'].includes(scenario)) assert.equal(result.accounts.complete, false);
    if (scenario === 'initial-open') assert.ok(open.every(Boolean));
    assert.ok(!JSON.stringify(result).includes('[OK] sample'));
  });
}

test('three distinct Web levels and two native levels, four returns and four restored drawers', async context => {
  const { result, backs } = await replay(context);
  assert.equal(result.status, 'completed', JSON.stringify([result.failures, result.gaps]));
  assert.equal(backs, 3);
  assert.equal(result.settings.nativeTrack.levelsReached, 2);
  assert.equal(result.summary.backChainPasses, 4);
  assert.equal(result.summary.controlsStateChanged, 4);
  assert.equal(result.settings.nativeTrack.hubClosed, true);
});

test('different allowlisted pages can share identical geometry', async context => {
  const { result } = await replay(context, 'same-geometry');
  assert.equal(result.settings.webTrack.status, 'reached-3');
  assert.equal(result.summary.backChainPasses, 4);
});

for (const problem of ['noop', 'plain-text', 'back', 'wrong-destination', 'wrong-return']) {
  test('no fabricated Web success or blind back chain: ' + problem, async context => {
    const { result, backs } = await replay(context, problem);
    assert.equal(result.status, 'completed-with-gaps');
    assert.equal(result.summary.backChainPasses, 1);
    assert.notEqual(result.settings.webTrack.status, 'reached-3');
    assert.equal(backs, ['back', 'wrong-return'].includes(problem) ? 1 : 0);
    assert.ok(result.gaps.includes('back-chain'));
  });
}
