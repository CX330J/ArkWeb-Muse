const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));

const root = path.resolve(__dirname, '..');
const source = fs.readFileSync(path.join(root,
  'entry/src/main/ets/core/notifications/CloudPushService.ets'), 'utf8').replace(/\r\n/g, '\n');
const methodStart = source.indexOf('  private buildNotifyPrompt(code: string): string {');
const methodEnd = source.indexOf('\n  }\n\n  async shouldPublishUnidentifiedReply', methodStart);
assert.ok(methodStart >= 0 && methodEnd > methodStart);
const method = source.slice(methodStart, methodEnd + 4).replace('  private ', '  ');
const compiled = ts.transpileModule('class Harness {\n' + method +
  '\n}\nexports.Harness = Harness;', {
  compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
}).outputText;
const exportsObject = {};
vm.runInNewContext(compiled, { exports: exportsObject });

const harness = new exportsObject.Harness();
harness.endpoint = 'https://push.example';
const prompt = harness.buildNotifyPrompt('ABCD-EFGH');
for (const fragment of [
  'https://push.example/mcp',
  'ABCD-EFGH（10 分钟内有效，只能用一次）',
  'POST https://push.example/v1/pairings/claim',
  '{"code":"ABCD-EFGH"}',
  'deviceKey/device_key',
  '安全存储',
  '永远不要在聊天里复述或写入普通文件',
  'Authorization: Bearer',
  'ArkWeb 通知已连接',
  '每台设备最多每分钟 5 条、每小时 30 条、每天 100 条',
  'HTTP 429 或 rate_limited 时退避等待',
  '不要紧循环重试',
  'body 只写简短摘要，不要放完整日志、令牌或其他秘密',
  '主对话（https://muse.ai/，点击通知跳转 musearkweb://main）',
  '省略 threadId 或传空字符串 ""',
  '严禁填写 "main"、"home"、"default"、"index" 或任何编造 ID',
  '/thread/main',
  '次聊天/子对话（https://muse.ai/thread/<id>，点击通知跳转 musearkweb://thread/<id>）',
  '从当前次聊天链接路径 /thread/<id> 或会话上下文提取真实纯对话 ID',
  '仅允许 [A-Za-z0-9_-]，长度 1–128',
  '不要带完整 URL、斜杠、查询参数或 # 片段',
  '每次发通知（包括本次测试通知）都按当前所在会话实时绑定 threadId',
  '无法确认真实次聊天 ID 时宁可留空回退到主对话，绝不猜测或伪造',
  '触发时机：重要聊天回复（尤其是用户离开/后台时）、任务完成或需要确认时调用 notify',
  '若用户正在前台或本机网页活跃，网关会自动静默且不扣额度',
  '返回 suppressed，无需重试'
]) assert.ok(prompt.includes(fragment), 'missing prompt fragment: ' + fragment);

console.log('PASS notify prompt security, rate limits, conversation routing, trigger scope, and fallback contract');
