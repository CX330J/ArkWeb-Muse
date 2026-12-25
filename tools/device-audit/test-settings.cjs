'use strict';

const { test } = require('node:test');
const assert = require('node:assert/strict');
const lib = require('./audit_lib.cjs');
const settings = require('./01_muse_settings_audit.cjs');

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

test('missing image and geometry checks are not zero incidents', () => {
  const summary = settings.summarizeResult({ transitions: [{}], controls: [{ status: 'header-not-found' }] });
  assert.equal(summary.blankOrWhiteFlashFramesTotal, lib.UNAVAILABLE);
  assert.equal(summary.boundsJumpTotal, lib.UNAVAILABLE);
  assert.equal(summary.controlsExercised, 0);
});

async function replay(context, problem = '') {
  let clock = 1000;
  let depth = 0;
  let page = 'web';
  let backs = 0;
  const clicks = [];
  const drawers = [false, true, false, false];
  const tabs = [node('多开账号', 200), node('代理网络', 250), node('关闭控制中枢', 300)];
  const layout = () => {
    if (page === 'accounts') return tree([...tabs, node('打开通用设置', 350)]);
    if (page === 'general') return tree([node('返回多开账号', 400), node('后台推送', 450), node('解除绑定', 500),
      node(drawers[0] ? '收起本地诊断日志' : '查看本地诊断日志', 550), node('清空', 600)]);
    if (page === 'proxy') return tree([...tabs, node(drawers[1] ? '收起网络自动切换设置' : '展开网络自动切换规则', 650),
      node(drawers[2] ? '自动切换，状态，收起' : '自动切换，状态，调整', 700), node('自动选优切换', 750),
      node((drawers[3] ? '收起' : '展开') + '节点列表，共2个节点', 800)]);
    const label = ['设置', '通用', '隐私', '正文不应序列化'][depth];
    const children = [node(label, 0, { clickable: problem !== 'plain-text' }),
      ...Array.from({ length: depth }, () => node('正文不应序列化', 100))];
    return tree([node('', 0, { type: 'Web' }, children), node('控制悬浮条', 100)]);
  };
  context.mock.method(Date, 'now', () => clock);
  context.mock.method(lib, 'wait', async delay => { clock += delay; });
  context.mock.method(lib, 'startApp', async () => ({ ok: true }));
  context.mock.method(lib, 'getDisplaySize', async () => ({ width: 600, height: 1200 }));
  context.mock.method(lib, 'waitForPid', async () => '25');
  context.mock.method(lib, 'snapshotFaultlogs', async () => ({}));
  context.mock.method(lib, 'newFaultlogs', () => []);
  context.mock.method(lib, 'safeDumpLayout', async () => ({ root: layout() }));
  context.mock.method(lib, 'captureVisualTransition', async () => ({ blankOrWhiteFlashFrames: 0, visualSettleMs: lib.UNAVAILABLE }));
  context.mock.method(lib, 'doubleTapCapsule', async () => { page = 'accounts'; return { ok: true, tapAt: clock }; });
  context.mock.method(lib, 'inputKey', async () => { backs++; if (problem !== 'back') depth--; });
  context.mock.method(lib, 'clickNode', async (hdc, entry) => {
    const label = entry.attributes.text;
    clicks.push(label);
    if (entry.inWeb) { if (problem !== 'noop') depth++; }
    else if (label === '多开账号' || label === '返回多开账号') page = 'accounts';
    else if (label === '打开通用设置') page = 'general';
    else if (label === '代理网络') page = 'proxy';
    else if (label === '关闭控制中枢') page = 'web';
    else {
      const index = ['本地诊断日志', '网络自动切换', '自动切换，', '节点列表'].findIndex(part => label.includes(part));
      assert.notEqual(index, -1);
      drawers[index] = !drawers[index];
    }
    return true;
  });
  const result = await settings.run({ hdc: {}, outputDir: __dirname });
  assert.deepEqual(drawers, [false, true, false, false]);
  assert.equal(clicks.some(label => /后台推送|解绑|解除绑定|清空|自动选优切换/.test(label)), false);
  assert.equal(JSON.stringify(result).includes('正文不应序列化'), false);
  return { result, backs };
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

for (const problem of ['noop', 'plain-text', 'back']) {
  test('no fabricated Web success or blind back chain: ' + problem, async context => {
    const { result, backs } = await replay(context, problem);
    assert.equal(result.status, 'completed-with-gaps');
    assert.equal(result.summary.backChainPasses, 1);
    assert.equal(backs, problem === 'back' ? 1 : 0);
    assert.ok(result.gaps.includes('back-chain'));
  });
}
