/*
 * audit_lib.cjs — Shared HDC / privacy / telemetry helpers for the
 * HarmonyOS real-device ArkWeb audit suite.
 *
 * Safety rules baked in:
 *   - The emulator target 127.0.0.1:5555 is ALWAYS rejected.
 *   - No private Web text, node names, URLs, IPs or credentials are serialized.
 *     ArkUI Web subtrees are reduced to structural geometry/counts only.
 *   - Telemetry fields that the device does not expose are the string
 *     "unavailable", never fabricated numbers.
 *
 * This module is side-effect free on require; it may be exercised by the
 * orchestrator's --dry-run without touching a device.
 */
'use strict';

const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');
const { execFile } = require('node:child_process');
const { promisify } = require('node:util');

const execFileAsync = promisify(execFile);

const DEFAULT_TARGET = '4VF0225729025337';
const FORBIDDEN_TARGETS = Object.freeze(['127.0.0.1:5555']);
const OUTPUT_ROOT = 'C:\\Users\\jxy\\.gemini\\antigravity\\brain\\6277c6ca-2a1e-4be6-8bc3-664eb3d4f2e9\\scratch\\device-audit-output';
const REPO_ROOT = path.resolve(__dirname, '../..');

const APPS = Object.freeze({
  muse: Object.freeze({ id: 'muse', bundle: 'com.muse.arkweb', ability: 'EntryAbility', windowHint: 'arkweb0', label: 'Muse' }),
  chatgpt: Object.freeze({ id: 'chatgpt', bundle: 'com.bowen.chatgpt', ability: 'EntryAbility', windowHint: 'chatgpt0', label: 'ChatGPT' }),
  gemini: Object.freeze({ id: 'gemini', bundle: 'com.arkweb.gemini', ability: 'EntryAbility', windowHint: 'gemini0', label: 'Gemini' })
});
const APP_ORDER = Object.freeze(['muse', 'chatgpt', 'gemini']);
const MUSE_DRAWERS = Object.freeze({
  diagnostics: { id: 'diagnostics', label: '本地诊断日志', open: /^查看本地诊断日志$/, close: /^收起本地诊断日志$/ },
  network: { id: 'network-switch', label: '网络切换', open: /^展开网络自动切换规则$/, close: /^收起网络自动切换设置$/ },
  schedule: { id: 'auto-schedule', label: '自动切换', open: /^自动切换，.*，调整$/, close: /^自动切换，.*，收起$/ },
  nodes: { id: 'node-list', label: '节点列表', open: /^展开节点列表，共\d+个节点$/, close: /^收起节点列表，共\d+个节点$/ }
});

const UNAVAILABLE = 'unavailable';

function runtimeAlias(target, runId) {
  if (!target || !/^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i.test(runId)) throw new AuditError('INVALID_RUN_ID');
  return 'device-' + crypto.createHmac('sha256', runId).update(String(target)).digest('hex').slice(0, 16);
}

class AuditError extends Error {
  constructor(code, message, details) {
    super(message);
    this.name = 'AuditError';
    this.code = code;
    if (details !== undefined) {
      this.details = details;
    }
  }
}

function wait(ms) {
  return new Promise(resolve => setTimeout(resolve, Math.max(0, ms)));
}

function option(args, name, fallback) {
  const key = '--' + name;
  const index = args.indexOf(key);
  if (index < 0) {
    return fallback;
  }
  return args[index + 1] !== undefined ? args[index + 1] : fallback;
}

function hasFlag(args, name) {
  return args.includes('--' + name);
}

function percentile(values, proportion) {
  if (!Array.isArray(values) || values.length === 0) {
    return null;
  }
  const sorted = values.slice().sort((a, b) => a - b);
  const index = Math.min(sorted.length - 1, Math.max(0, Math.ceil(sorted.length * proportion) - 1));
  return sorted[index];
}

function numericValues(values) {
  return values.filter(value => typeof value === 'number' && Number.isFinite(value));
}

function median(values) {
  return percentile(values, 0.5);
}

/* ------------------------------------------------------------------ */
/* Target safety                                                       */
/* ------------------------------------------------------------------ */

function assertSafeTarget(target) {
  const raw = String(target === undefined || target === null ? '' : target).trim();
  if (!raw) {
    throw new AuditError('TARGET_REQUIRED', 'A target device id is required (--target <id>)');
  }
  const normalized = raw.toLowerCase();
  if (FORBIDDEN_TARGETS.includes(normalized)) {
    throw new AuditError('FORBIDDEN_TARGET', 'Refusing to touch the emulator target ' + raw);
  }
  if (!/^[A-Za-z0-9][A-Za-z0-9.:\-_]*$/.test(raw)) {
    throw new AuditError('INVALID_TARGET', 'Target id contains unsupported characters');
  }
  return raw;
}

function resolveTarget(args) {
  return assertSafeTarget(option(args, 'target', DEFAULT_TARGET));
}

function assertExternalOutput(root) {
  let existing = path.resolve(root);
  while (!fs.existsSync(existing)) {
    const parent = path.dirname(existing);
    if (parent === existing) throw new AuditError('INVALID_OUTPUT', 'Output volume is unavailable');
    existing = parent;
  }
  let current = fs.realpathSync(existing);
  for (;;) {
    if (path.relative(REPO_ROOT, current) === '' || fs.existsSync(path.join(current, '.git'))) {
      throw new AuditError('OUTPUT_INSIDE_REPO', 'Runtime outputs must stay outside Git worktrees');
    }
    const parent = path.dirname(current);
    if (parent === current) break;
    current = parent;
  }
}

function resolveOutputRoot(args) {
  const root = path.resolve(option(args, 'output', OUTPUT_ROOT));
  assertExternalOutput(root);
  fs.mkdirSync(root, { recursive: true });
  return root;
}

function ensureDir(dir) {
  fs.mkdirSync(dir, { recursive: true });
  return dir;
}

function writeJsonAtomic(file, value) {
  const temporary = file + '.tmp';
  fs.writeFileSync(temporary, JSON.stringify(value, null, 2), 'utf8');
  fs.renameSync(temporary, file);
  return file;
}

function writeTextAtomic(file, text) {
  const temporary = file + '.tmp';
  fs.writeFileSync(temporary, text, 'utf8');
  fs.renameSync(temporary, file);
  return file;
}

/* ------------------------------------------------------------------ */
/* Privacy sanitization                                                */
/* ------------------------------------------------------------------ */

const PRIVACY_PATTERNS = Object.freeze([
  { name: 'url', regex: /\b(?:https?|wss?|ftp|file|resource|vless|vmess|ss|trojan):\/\/[^\s"'<>]+/gi },
  { name: 'ipv4', regex: /\b(?:\d{1,3}\.){3}\d{1,3}(?::\d{1,5})?\b/g },
  // Full 5-8 group IPv6, or a compressed form with a mandatory `::`.
  // This deliberately does not match clock times such as 12:34:56.
  { name: 'ipv6', regex: /\b(?:[0-9a-f]{1,4}:){4,7}[0-9a-f]{1,4}\b|\b(?:[0-9a-f]{1,4}:){1,6}:(?:[0-9a-f]{1,4})?\b/gi },
  { name: 'email', regex: /[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/g },
  { name: 'bearer-token', regex: /\bBearer\s+[A-Za-z0-9._~+/=-]{8,}/gi },
  { name: 'credential-assignment', regex: /\b(?:password|passwd|token|api[_-]?key|secret|uuid)\s*[:=]\s*[^\s,;]+/gi },
  { name: 'phone', regex: /\b1[3-9]\d{9}\b/g },
  { name: 'hostname', regex: /\b(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+(?:com|cn|net|org|io|ai|dev|app|me|xyz|top|info|cc|tv|co|uk|jp|hk|tw|sg|us|de)\b/gi },
  { name: 'long-hex-secret', regex: /\b[0-9a-f]{32,}\b/gi }
]);

const FORBIDDEN_KEYS = Object.freeze([
  'text', 'description', 'accessibilityText', 'originalText', 'url', 'urls', 'uri',
  'host', 'ip', 'server', 'username', 'password', 'token', 'uuid', 'credential',
  'credentials', 'cookie', 'cookies', 'ssid', 'nodeName', 'profileName',
  'accountName', 'email', 'phone', 'secret'
]);

function sanitizeText(value) {
  let text = String(value === undefined || value === null ? '' : value);
  if (!text) {
    return text;
  }
  // Order matters: schemes first, then addresses, then secrets/hostnames.
  text = text.replace(PRIVACY_PATTERNS[0].regex, '<url>');
  text = text.replace(PRIVACY_PATTERNS[1].regex, '<ip>');
  text = text.replace(PRIVACY_PATTERNS[2].regex, '<ip>');
  text = text.replace(PRIVACY_PATTERNS[3].regex, '<email>');
  text = text.replace(PRIVACY_PATTERNS[4].regex, 'Bearer <secret>');
  text = text.replace(PRIVACY_PATTERNS[5].regex, match => match.replace(/\s*[:=]\s*[^\s,;]+$/, '=<secret>'));
  text = text.replace(PRIVACY_PATTERNS[6].regex, '<phone>');
  text = text.replace(PRIVACY_PATTERNS[7].regex, '<host>');
  text = text.replace(PRIVACY_PATTERNS[8].regex, '<secret>');
  return text;
}

function sanitizeDeep(value, keyHint) {
  if (value === null || value === undefined) {
    return value;
  }
  if (typeof value === 'string') {
    return sanitizeText(value);
  }
  if (typeof value === 'number' || typeof value === 'boolean') {
    return value;
  }
  if (Array.isArray(value)) {
    return value.map(item => sanitizeDeep(item, keyHint));
  }
  if (typeof value === 'object') {
    const output = {};
    for (const key of Object.keys(value)) {
      if (FORBIDDEN_KEYS.includes(key)) {
        output[key] = '<redacted>';
      } else {
        output[key] = sanitizeDeep(value[key], key);
      }
    }
    return output;
  }
  return value;
}

function findPrivacyViolations(text) {
  const haystack = String(text === undefined || text === null ? '' : text);
  const findings = [];
  for (const pattern of PRIVACY_PATTERNS) {
    pattern.regex.lastIndex = 0;
    if (pattern.regex.test(haystack)) {
      findings.push(pattern.name);
    }
  }
  return findings;
}

function assertSanitized(value, label) {
  const text = typeof value === 'string' ? value : JSON.stringify(value);
  const findings = findPrivacyViolations(text);
  if (findings.length > 0) {
    throw new AuditError('PRIVACY_VIOLATION', 'Unsanitized ' + (label || 'payload') + ': ' + findings.join(','), {
      patterns: findings
    });
  }
  return value;
}

/* ------------------------------------------------------------------ */
/* Safe label whitelist                                                */
/* ------------------------------------------------------------------ */

const SAFE_LABELS_EXACT = Object.freeze(new Set([
  // Shell / hub chrome
  '控制中枢分区切换', '多开账号', '代理网络', '高级代理',
  '关闭控制中枢', '当前账号徽标', '新建独立美区账号', '打开无痕会话', '打开通用设置',
  '打开指纹自检', '暂无账号',
  // Native general settings
  '通用设置', '返回多开账号', 'Muse SDK 令牌', '已保存', 'Muse 账号授权',
  '后台推送', '显示回复预览',
  // Proxy main card
  '代理主控卡片', '开启代理', '关闭代理', '自动选优', '选优中', '测速', '测速中',
  '订阅', '刷新', '直连', '普通代理', '链式代理', '链式出口', '链式待启',
  '普通 · Clash', '未选择链式出口', '未选择节点', '已连接', '运行中', '已停止',
  '未连接', '连接中', '验证中', '切换中', '待验证', '未测速',
  '正在测速或切换中', '无法确认代理配置', '正在测速…', '正在自动选优…',
  // Network automation
  '网络切换', '规则', '调整', '查看', '展开', '收起', '规则 ▾', '收起 ▴', '展开 ▾', '已手动覆盖', '手动操作优先',
  '蜂窝网络', 'Wi-Fi', '离线', 'Wi-Fi 规则', '+ 自定义规则', '暂无 Wi-Fi 规则',
  // Auto schedule / diagnostics
  '自动优选巡检', '自动切换', '自动测速间隔', '切换冷却时间',
  '本地诊断日志', '暂无记录', '查看 ▾', '仅本地记录脱敏事件与耗时，不含节点/地址/聊天',
  '复制', '已复制', '清空', '暂无代理诊断事件',
  // Node explorer
  '节点列表', '仅看可用', '搜索节点', '清空搜索', '显示全部节点',
  '按延迟排序', '当前', '当前出口', '评分',
  // Advanced proxy
  '智能筛选', '筛选', '开始智能筛选', '停止', '停止筛选', '筛选偏好', '高级设置', '链式出口设置卡片', '落地代理设置卡片', '自动优选', '指定节点',
  '修改落地代理配置', '收起落地代理编辑', '保存并启用链式出口', '保存链式代理配置',
  '链路检测', '高级设置 ▾', '高级设置 ▴', '严格协议门控', '跳过证书验证',
  '拒绝海外 QUIC', '机场域名直连', '容灾池大小', '连续故障阈值',
  // Generic safe chrome
  '设置', 'Settings', '偏好设置', '通用', '账户', '账号', '外观', '显示', '通知',
  '隐私', '安全', '关于', 'General', 'Account', 'Appearance', 'Notifications',
  'Privacy', 'About', '返回', 'Back', '关闭', 'Close', '完成', 'Done', '保存',
  'Save', '取消', 'Cancel', '编辑', '展开', '收起',
  // Destructive labels are only ever detected, never tapped.
  '退出登录', '删除账号', '清空数据', '重置', '清空会话', '删除'
]));

const SAFE_LABEL_PATTERNS = Object.freeze([
  /^控制悬浮条/,
  /^当前账号徽标/,
  /^隔离防护状态，/,
  /^切换进度 /,
  /^代理主控卡片/,
  /^代理状态 /,
  /^代理开关，/,
  /^订阅栏，/,
  /^网络切换状态 /,
  /^网络自动切换总开关/,
  /^(展开|收起)网络自动切换(规则|设置)$/,
  /^自动优选巡检，/,
  /^\d+ 条记录$/,
  /^节点列表 · \d+$/,
  /^(展开|收起)节点列表，共\d+个节点$/,
  /^地区筛选 /,
  /^展开更多节点，已显示 /,
  /^展开更多超时节点，已显示 /,
  /^后台推送 /,
  /^高级设置 [▴▾]$/,
  /^链式出口总开关/,
  /^落地代理设置卡片$/,
  /^链式出口设置卡片$/,
  /^Muse SDK 令牌$/
]);

const GLOBAL_CHROME_LABELS = Object.freeze(new Set([
  '控制中枢分区切换', '多开账号', '代理网络', '高级代理', '关闭控制中枢',
  '设置', 'Settings', '返回', 'Back', '关闭', 'Close', '完成', 'Done',
  '保存', 'Save', '取消', 'Cancel'
]));

const DESTRUCTIVE_LABELS = Object.freeze([
  '退出登录', '删除账号', '清空数据', '重置', '清空会话', '删除'
]);

const PROXY_STATUS_TOKENS = Object.freeze([
  '已连接', '运行中', '已停止', '未连接', '连接中', '验证中', '切换中', '直连',
  '普通代理', '链式代理', '链式出口', '链式待启', '普通 · Clash', '未选择链式出口',
  '未选择节点', '正在测速或切换中', '无法确认代理配置', '正在测速…', '正在自动选优…',
  '待验证', '未测速'
]);

/**
 * Dynamic chrome strings can embed subscription names, Wi-Fi SSIDs, landing
 * hostnames or account labels. Collapse them to a fixed vocabulary; only
 * known status tokens survive.
 */
function canonicalSafeLabel(text) {
  const value = String(text || '');
  if (/^控制悬浮条/.test(value)) return '控制悬浮条';
  if (/^当前账号徽标/.test(value)) return '当前账号徽标';
  if (/^隔离防护状态，/.test(value)) return '隔离防护状态';
  if (/^代理开关，/.test(value)) return '代理开关';
  if (/^订阅栏，/.test(value)) return '订阅栏';
  if (/^网络切换状态 /.test(value)) return '网络切换状态';
  if (/^网络自动切换总开关/.test(value)) {
    return '网络自动切换总开关' + (/当前开启/.test(value) ? ' 开启' : (/当前关闭/.test(value) ? ' 关闭' : ''));
  }
  if (/^自动优选巡检，/.test(value)) return '自动优选巡检';
  if (/^后台推送 /.test(value)) return '后台推送';
  if (/^代理主控卡片/.test(value)) {
    const tokens = [];
    const status = PROXY_STATUS_TOKENS.find(token => new RegExp('状态[^，]*' + token).test(value));
    if (status) tokens.push('状态' + status);
    if (/模式[^，]*链式/.test(value)) tokens.push('模式链式');
    else if (/模式[^，]*普通/.test(value)) tokens.push('模式普通');
    else if (/模式[^，]*直连/.test(value)) tokens.push('模式直连');
    return tokens.length > 0 ? '代理主控卡片 ' + tokens.join(' ') : '代理主控卡片';
  }
  if (/^代理状态 /.test(value)) {
    const statuses = PROXY_STATUS_TOKENS.filter(token => value.indexOf(token) >= 0);
    return statuses.length > 0 ? '代理状态 ' + statuses.join(' ') : '代理状态';
  }
  if (/^节点列表 · \d+$/.test(value)) return '节点列表';
  return null;
}

function safeLabel(value) {
  const text = String(value === undefined || value === null ? '' : value).trim();
  if (!text || text.length > 120 || /[\r\n]/.test(text)) {
    return null;
  }
  const canonical = canonicalSafeLabel(text);
  if (canonical) {
    return canonical;
  }
  const sanitized = sanitizeText(text);
  if (sanitized !== text) {
    return null;
  }
  if (SAFE_LABELS_EXACT.has(text)) {
    return text;
  }
  for (const pattern of SAFE_LABEL_PATTERNS) {
    if (pattern.test(text)) {
      return text;
    }
  }
  return null;
}

/* ------------------------------------------------------------------ */
/* HDC client                                                          */
/* ------------------------------------------------------------------ */

function createHdc(target, dependencies) {
  const safeTarget = assertSafeTarget(target);
  const execute = (dependencies && dependencies.execute) || execFileAsync;

  async function run(args, options) {
    const settings = Object.assign({
      windowsHide: true,
      timeout: 30000,
      maxBuffer: 64 * 1024 * 1024,
      encoding: 'utf8'
    }, options || {});
    try {
      const result = await execute('hdc', ['-t', safeTarget].concat(args), settings);
      return {
        stdout: result.stdout || '',
        stderr: result.stderr || '',
        exitCode: 0,
        failed: false
      };
    } catch (error) {
      if (error && error.code === 'ENOENT') {
        throw new AuditError('HDC_NOT_FOUND', 'hdc executable was not found on PATH');
      }
      const stdout = error && typeof error.stdout === 'string' ? error.stdout : '';
      const stderr = error && typeof error.stderr === 'string' ? error.stderr : '';
      return {
        stdout,
        stderr,
        exitCode: typeof error.code === 'number' ? error.code : 1,
        failed: true,
        timedOut: Boolean(error && error.killed)
      };
    }
  }

  async function shell(command, options) {
    const settings = Object.assign({ timeout: 30000 }, options || {});
    const result = await run(['shell', command], settings);
    const text = (result.stdout || '') + (result.stderr ? '\n' + result.stderr : '');
    if (result.timedOut) {
      throw new AuditError('HDC_TIMEOUT', 'Device shell command timed out');
    }
    if (settings.allowFailure && parseLockError(text)) return text;
    if (result.failed || (command.startsWith('rm -f ') && !/^(?:OK)?$/i.test(text.trim())) ||
        (!settings.allowFailure && /\[Fail\]|^\s*(?:error:|fail(?:ed|ure)?\b)|Error opening file|inaccessible or not found|command not found|Permission denied|No such file or directory/im.test(text))) {
      throw new AuditError('HDC_SHELL_FAILED', 'Device shell command failed');
    }
    return text;
  }

  async function tryShell(command, options) {
    try {
      const text = await shell(command, options);
      return { ok: true, text, errorCode: null };
    } catch (error) {
      return { ok: false, text: '', errorCode: error && error.code ? error.code : 'SHELL_ERROR' };
    }
  }

  async function receive(remote, localFile, options) {
    if (path.basename(localFile) !== localFile && !path.isAbsolute(localFile)) {
      throw new AuditError('UNSAFE_LOCAL_PATH', 'Local artifact path must be absolute');
    }
    const fileName = path.basename(localFile);
    if (!/^[A-Za-z0-9_.-]+$/.test(fileName)) {
      throw new AuditError('UNSAFE_LOCAL_FILE', 'Unsafe local artifact filename');
    }
    ensureDir(path.dirname(localFile));
    const result = await run(['file', 'recv', remote, fileName], Object.assign({
      cwd: path.dirname(localFile),
      timeout: 180000
    }, options || {}));
    const text = (result.stdout || '') + (result.stderr ? '\n' + result.stderr : '');
    if (result.failed || /\[Fail\]|error: failed|No such file or directory/i.test(text)) {
      throw new AuditError('HDC_RECV_FAILED', 'Failed to receive device file');
    }
    if (!fs.existsSync(localFile)) {
      throw new AuditError('HDC_RECV_MISSING', 'Received file is missing locally');
    }
    return localFile;
  }

  return { target: safeTarget, run, shell, tryShell, receive };
}

/* ------------------------------------------------------------------ */
/* Device info / launch / stay-awake                                   */
/* ------------------------------------------------------------------ */

function parseOsVersion(fullName) {
  const match = String(fullName || '').match(/OpenHarmony-(\d+)\.(\d+)\.(\d+)\.(\d+)/i);
  if (!match) {
    return { osName: String(fullName || '').trim().split('-')[0] || 'unknown', osMajor: UNAVAILABLE, osMinor: UNAVAILABLE, osPatch: UNAVAILABLE, buildNumber: UNAVAILABLE };
  }
  return {
    osName: 'OpenHarmony',
    osMajor: Number(match[1]),
    osMinor: Number(match[2]),
    osPatch: Number(match[3]),
    buildNumber: Number(match[4])
  };
}

async function getDeviceInfo(hdc, options) {
  const info = { target: hdc.target, capturedAt: new Date().toISOString() };
  const full = await hdc.tryShell('param get const.ohos.fullname');
  info.os = full.ok ? parseOsVersion(full.text.trim()) : { osName: UNAVAILABLE };
  const arch = await hdc.tryShell('uname -m');
  info.arch = arch.ok && arch.text.trim() ? arch.text.trim() : UNAVAILABLE;
  const model = await hdc.tryShell('param get const.product.model');
  info.model = model.ok && model.text.trim() ? sanitizeText(model.text.trim()) : UNAVAILABLE;
  info.screen = options && options.screen ? options.screen : await getDisplaySize(hdc);
  return info;
}

async function getDisplaySize(hdc) {
  const layout = await safeDumpLayout(hdc, null);
  if (!layout || !layout.root) {
    return { width: UNAVAILABLE, height: UNAVAILABLE };
  }
  const bounds = boundsOf(layout.root.attributes || {});
  if (!bounds) {
    return { width: UNAVAILABLE, height: UNAVAILABLE };
  }
  return { width: bounds[2] - bounds[0], height: bounds[3] - bounds[1] };
}

function combinedStatus(results) {
  const statuses = results.map(item => item?.status);
  for (const block of ['blocked-cleanup', 'blocked-power', 'blocked-privacy']) {
    if (statuses.includes(block)) return block;
  }
  if (statuses.some(value => /^blocked[_-]/.test(value))) return statuses.find(value => /^blocked[_-]/.test(value));
  if (statuses.some(value => ['failed', 'completed-with-failures', 'completed-with-findings', 'launch_failed', 'ambiguous_launch',
    'launch_process_missing', 'layout_unavailable', 'hub-not-opened'].includes(value))) return 'completed-with-failures';
  return statuses.length && statuses.every(value => value === 'completed') ? 'completed' : 'completed-with-gaps';
}

function finalStatus(result) {
  const children = [...(result.results || result.apps || []), ...Object.values(result.modules || {})];
  const nested = children.filter(item => item && typeof item === 'object').map(item => ({ status: finalStatus(item) }));
  if (result.cleanup?.failures?.length || /CLEANUP_FAILED/.test(result.errorCode) ||
      result.failures?.some(item => /CLEANUP_FAILED/.test(item?.code ?? item)) || nested.some(item => item.status === 'blocked-cleanup')) return 'blocked-cleanup';
  if (result.power && result.power.restored600 !== true) return 'blocked-power';
  if (result.privacyAudit?.clean === false || result.privacy?.violations?.length) return 'blocked-privacy';
  const statuses = [{ status: result.status }, ...nested];
  if (result.power && (!result.power.setmode602 || !result.power.wakeup || result.power.errors?.length)) statuses.push({ status: 'completed-with-gaps' });
  const faults = faultCount(result);
  if (result.failures?.length || result.newFaultlogs?.length || result.faults?.newFaultlogs?.length || faults > 0 ||
      result.diagnostics?.zeroPii === false || (result.status === 'completed' && result.errorCode)) statuses.push({ status: 'failed' });
  const incomplete = (result.apps || result.results || result.modules) && (!nested.length || nested.length !== children.length);
  if ((result.faults && faults === UNAVAILABLE) || (result.status === 'completed' && incomplete)) statuses.push({ status: 'completed-with-gaps' });
  if (result.gaps?.length || result.stressValid === false) statuses.push({ status: 'completed-with-gaps' });
  return combinedStatus(statuses);
}

function exitCodeFor(result) {
  if (result.mode === 'dry-run') return result.passed ? 0 : 1;
  const status = finalStatus(result);
  if (status.startsWith('blocked')) return 3;
  if (status === 'completed-with-failures') return 1;
  if (result.status === 'interrupted') return 130;
  return status === 'completed' ? 0 : 2;
}

async function withStayAwake(target, fn, options) {
  const settings = options || {};
  const hdc = settings.hdc || createHdc(target);
  const power = settings.power || { setmode602: false, wakeup: false, restored600: false, errors: [] };
  try {
    const setMode = await hdc.tryShell('power-shell setmode 602');
    power.setmode602 = setMode.ok;
    if (!setMode.ok) {
      power.errors.push({ step: 'setmode602', errorCode: setMode.errorCode });
    }
    const wake = await hdc.tryShell('power-shell wakeup');
    power.wakeup = wake.ok;
    if (!wake.ok) {
      power.errors.push({ step: 'wakeup', errorCode: wake.errorCode });
    }
    const result = await fn({ hdc: hdc, power: power });
    return { result: result, power: power };
  } finally {
    const restore = await hdc.tryShell('power-shell setmode 600').catch(() => ({ ok: false, errorCode: 'RESTORE_COMMAND_FAILED' }));
    power.restored600 = restore.ok === true;
    if (!restore.ok) {
      power.errors.push({ step: 'restore600', errorCode: restore.errorCode });
    }
  }
}

function parseLockError(text) {
  const source = String(text || '');
  if (/10106102/.test(source) || /screen is locked/i.test(source)) {
    return { status: 'blocked_screen_locked', errorCode: 10106102 };
  }
  return null;
}

function parseLaunch(text, bundle, ability) {
  const source = String(text || '');
  const rejected = { ok: false, commandOk: false, timingValid: false, mode: UNAVAILABLE, totalTimeMs: UNAVAILABLE, waitTimeMs: UNAVAILABLE };
  const locked = parseLockError(text);
  if (locked) {
    return { ...rejected, ...locked };
  }
  const fields = new Map();
  for (const line of source.split(/\r?\n/)) {
    const match = line.trim().match(/^(StartMode|BundleName|AbilityName|TotalTime|WaitTime)\s*:\s*(.*)$/);
    if (!match) continue;
    if (fields.has(match[1])) return { ...rejected, status: 'ambiguous_launch' };
    fields.set(match[1], match[2]);
  }
  const mode = fields.get('StartMode');
  const known = mode === 'Cold' || mode === 'Hot';
  const acknowledged = /^\s*start ability successfully\.?\s*$/im.test(source);
  if (/error\s*(?:code)?\s*:|\[fail\]|\bfail(?:ed|ure)?\b|does not support/i.test(source) ||
      (!known && !acknowledged) ||
      (fields.has('BundleName') && fields.get('BundleName') !== bundle) ||
      (fields.has('AbilityName') && fields.get('AbilityName') !== ability)) {
    const code = source.match(/Error Code:\s*(\d+)/i);
    return { ...rejected, status: 'launch_failed', errorCode: code ? Number(code[1]) : null };
  }
  function duration(key) {
    const match = fields.get(key)?.match(/^(\d+)\s*(?:ms)?$/i);
    return match && Number.isSafeInteger(Number(match[1])) ? Number(match[1]) : UNAVAILABLE;
  }
  const identified = Boolean(bundle && ability && fields.get('BundleName') === bundle && fields.get('AbilityName') === ability);
  const totalTimeMs = duration('TotalTime');
  if (!identified || !known || !Number.isFinite(totalTimeMs)) {
    return { ...rejected, commandOk: acknowledged || (identified && known), status: 'launch_unverified' };
  }
  return { ok: true, commandOk: true, timingValid: true, status: 'launched', bundle, ability, mode, totalTimeMs, waitTimeMs: duration('WaitTime') };
}

function validLaunch(receipt, app) {
  return Boolean(app?.bundle && app.ability && receipt?.ok === true && receipt.commandOk === true &&
    receipt.status === 'launched' && receipt.errorCode == null && receipt.timingValid === true && receipt.bundle === app.bundle &&
    receipt.ability === app.ability && ['Cold', 'Hot'].includes(receipt.mode) &&
    (receipt.waitTimeMs === UNAVAILABLE || (Number.isSafeInteger(receipt.waitTimeMs) && receipt.waitTimeMs >= 0)) &&
    Number.isSafeInteger(receipt.totalTimeMs) && receipt.totalTimeMs >= 0);
}

async function startApp(hdc, bundle, ability) {
  const text = await hdc.shell('aa start -b ' + bundle + ' -a ' + ability + ' -W', { allowFailure: true });
  return parseLaunch(text, bundle, ability);
}

async function pidFor(hdc, bundle) {
  const text = await hdc.tryShell('pidof ' + bundle);
  if (!text.ok) {
    return '';
  }
  const pid = text.text.trim();
  return /^[1-9]\d*$/.test(pid) ? pid : '';
}

async function waitForPid(hdc, bundle, timeoutMs) {
  const deadline = Date.now() + (timeoutMs || 10000);
  while (Date.now() < deadline) {
    const pid = await pidFor(hdc, bundle);
    if (pid) {
      return pid;
    }
    await wait(500);
  }
  return '';
}

async function detectLockState(hdc) {
  const dump = await hdc.tryShell('hidumper -s WindowManagerService -a -a', { timeout: 30000 });
  if (!dump.ok) {
    return { locked: 'unknown', evidence: 'window-dump-unavailable' };
  }
  const lines = dump.text.split(/\r?\n/);
  const focusLine = lines.find(line => /^Focus window:\s*\d+/.test(line.trim()));
  const focusId = focusLine ? Number(focusLine.trim().replace(/^Focus window:\s*/, '').trim()) : null;
  for (const line of lines) {
    const match = line.trim().match(/^(SCBScreenLock\d*)\s+(\d+)\s+(\d+)\s+(\d+)\s+/);
    if (match && Number(match[4]) === focusId) {
      return { locked: true, evidence: 'screen-lock-window-focused' };
    }
  }
  return { locked: false, evidence: focusId === null ? 'focus-window-unknown' : 'screen-lock-window-not-focused' };
}

/* ------------------------------------------------------------------ */
/* Memory telemetry                                                    */
/* ------------------------------------------------------------------ */

function parseProcStatus(text) {
  const source = String(text || '');
  const number = pattern => {
    const match = source.match(pattern);
    return match && Number.isSafeInteger(Number(match[1])) ? Number(match[1]) : null;
  };
  return {
    rssKb: number(/^VmRSS:[ \t]*(\d+)[ \t]*kB[ \t]*$/m),
    hwmKb: number(/^VmHWM:[ \t]*(\d+)[ \t]*kB[ \t]*$/m),
    vmSwapKb: number(/^VmSwap:[ \t]*(\d+)[ \t]*kB[ \t]*$/m),
    threads: number(/^Threads:[ \t]*(\d+)[ \t]*$/m)
  };
}

function parseHidumperMem(text) {
  const source = String(text || '');
  // The summary row begins with "Total" and contains ten kB columns.
  const match = source.match(/^\s*Total\s+(\d+(?:\s+\d+){9})\s*$/m);
  if (!match) {
    return null;
  }
  const columns = match[1].trim().split(/\s+/).map(Number);
  return {
    pssTotalKb: columns[0],
    sharedCleanKb: columns[1],
    sharedDirtyKb: columns[2],
    privateCleanKb: columns[3],
    privateDirtyKb: columns[4],
    swapTotalKb: columns[5]
  };
}

async function sampleMemory(targetOrHdc, pid) {
  const hdc = typeof targetOrHdc === 'string' ? createHdc(targetOrHdc) : targetOrHdc;
  const numericPid = String(pid === undefined || pid === null ? '' : pid).trim();
  const result = {
    pid: /^[1-9]\d*$/.test(numericPid) ? Number(numericPid) : UNAVAILABLE,
    sampledAt: new Date().toISOString(),
    rssKb: UNAVAILABLE,
    hwmKb: UNAVAILABLE,
    vmSwapKb: UNAVAILABLE,
    threads: UNAVAILABLE,
    pssTotalKb: UNAVAILABLE,
    source: 'hidumper --mem <pid> and /proc/<pid>/status'
  };
  if (result.pid === UNAVAILABLE) {
    result.reason = 'invalid-pid';
    return result;
  }
  const status = await hdc.tryShell('cat /proc/' + numericPid + '/status');
  if (status.ok) {
    const parsed = parseProcStatus(status.text);
    if (parsed.rssKb !== null) result.rssKb = parsed.rssKb;
    if (parsed.hwmKb !== null) result.hwmKb = parsed.hwmKb;
    if (parsed.vmSwapKb !== null) result.vmSwapKb = parsed.vmSwapKb;
    if (parsed.threads !== null) result.threads = parsed.threads;
  }
  const memory = await hdc.tryShell('hidumper --mem ' + numericPid, { timeout: 30000 });
  if (memory.ok) {
    const parsed = parseHidumperMem(memory.text);
    if (parsed) {
      result.pssTotalKb = parsed.pssTotalKb;
      result.pssDetailKb = {
        sharedCleanKb: parsed.sharedCleanKb,
        sharedDirtyKb: parsed.sharedDirtyKb,
        privateCleanKb: parsed.privateCleanKb,
        privateDirtyKb: parsed.privateDirtyKb,
        swapTotalKb: parsed.swapTotalKb
      };
    }
  }
  if (result.rssKb === UNAVAILABLE && result.pssTotalKb === UNAVAILABLE) {
    result.reason = 'process-metrics-unavailable';
  }
  return result;
}

/* ------------------------------------------------------------------ */
/* Frame telemetry                                                     */
/* ------------------------------------------------------------------ */

function parseHitchCounters(text) {
  const source = String(text || '');
  const counters = {};
  const regex = /more than\s+([\d.]+)\s*ms\s+(\d+)/gi;
  let match = regex.exec(source);
  while (match) {
    const threshold = String(match[1]);
    if (threshold === '16.67' || threshold === '16.7') counters.over16_67Ms = Number(match[2]);
    else if (threshold === '33') counters.over33Ms = Number(match[2]);
    else if (threshold === '66') counters.over66Ms = Number(match[2]);
    else counters['over' + threshold.replace('.', '_') + 'Ms'] = Number(match[2]);
    match = regex.exec(source);
  }
  return Object.keys(counters).length > 0 ? counters : null;
}

function parseDisplayFpsCounts(text) {
  const source = String(text || '');
  const rates = [];
  const regex = /Refresh Rate:\s*(\d+)\s*,\s*Count:\s*(\d+)/gi;
  let match = regex.exec(source);
  while (match) {
    rates.push({ refreshHz: Number(match[1]), count: Number(match[2]) });
    match = regex.exec(source);
  }
  return rates.length > 0 ? rates : null;
}

function computeDisplayCompositionFps(previous, current, elapsedMs) {
  if (!previous || !current || !Array.isArray(previous.rates) || !Array.isArray(current.rates) || !(elapsedMs > 0)) {
    return UNAVAILABLE;
  }
  const previousByRate = new Map(previous.rates.map(item => [item.refreshHz, item.count]));
  let delta = 0;
  for (const item of current.rates) {
    const before = previousByRate.get(item.refreshHz);
    if (typeof before === 'number' && item.count >= before) {
      delta += item.count - before;
    }
  }
  return Math.round((delta * 1000 / elapsedMs) * 100) / 100;
}

async function findWindowName(hdc, pid, windowHint) {
  const dump = await hdc.tryShell('hidumper -s WindowManagerService -a -a', { timeout: 30000 });
  if (!dump.ok) {
    return UNAVAILABLE;
  }
  const targetPid = String(pid);
  const candidates = [];
  for (const line of dump.text.split(/\r?\n/)) {
    const fields = line.trim().split(/\s+/);
    if (fields.length < 5) continue;
    const name = fields[0];
    const pidField = fields[2];
    if (pidField !== targetPid) continue;
    if (!/^[A-Za-z0-9_.-]+$/.test(name)) continue;
    if (name.startsWith('SCB') || name.startsWith('__')) continue;
    candidates.push(name);
  }
  if (candidates.length === 0) {
    return UNAVAILABLE;
  }
  if (windowHint && candidates.includes(windowHint)) {
    return windowHint;
  }
  return candidates[0];
}

async function sampleFrameMetrics(targetOrHdc, bundle, options) {
  const hdc = typeof targetOrHdc === 'string' ? createHdc(targetOrHdc) : targetOrHdc;
  const settings = options || {};
  const pid = settings.pid || await pidFor(hdc, bundle);
  const windowName = settings.windowName || await findWindowName(hdc, pid, settings.windowHint);
  const result = {
    sampledAt: new Date().toISOString(),
    source: 'RenderService per-window hitch counters + system display refresh distribution; not app renderer FPS',
    pid: pid ? Number(pid) : UNAVAILABLE,
    windowName: windowName,
    hitchCounts: UNAVAILABLE,
    perWindowFps: UNAVAILABLE,
    displayRefreshDistribution: UNAVAILABLE,
    displayCompositionFps: UNAVAILABLE,
    mainProcessBufferCommit: UNAVAILABLE,
    rendererFps: UNAVAILABLE,
    rendererAttribution: 'unavailable; no reliable app-to-renderer process mapping'
  };
  if (windowName !== UNAVAILABLE && /^[A-Za-z0-9_.-]+$/.test(windowName)) {
    const hitch = await hdc.tryShell('hidumper -s RenderService -a "hitchs ' + windowName + '"');
    if (hitch.ok) {
      const counters = parseHitchCounters(hitch.text);
      if (counters) result.hitchCounts = counters;
    }
    const fps = await hdc.tryShell('hidumper -s RenderService -a "fps ' + windowName + '"');
    if (fps.ok) {
      const numbers = [];
      const regex = /(?:fps|FPS)\s*[:=]?\s*([\d.]+)/g;
      let match = regex.exec(fps.text);
      while (match) {
        const value = Number(match[1]);
        if (Number.isFinite(value) && value >= 0 && value <= 240) numbers.push(value);
        match = regex.exec(fps.text);
      }
      if (numbers.length > 0) {
        result.perWindowFps = { samples: numbers, median: median(numbers), max: Math.max(...numbers) };
      }
    }
  }
  const counts = await hdc.tryShell('hidumper -s RenderService -a fpsCount');
  if (counts.ok) {
    const rates = parseDisplayFpsCounts(counts.text);
    if (rates) {
      result.displayRefreshDistribution = rates;
      if (settings.previousDisplayCounts && settings.previousDisplayAtMs) {
        const elapsed = Date.now() - settings.previousDisplayAtMs;
        result.displayCompositionFps = computeDisplayCompositionFps(settings.previousDisplayCounts, { rates: rates }, elapsed);
      }
    }
  }
  if (settings.traceSummary) {
    result.mainProcessBufferCommit = settings.traceSummary;
  }
  return result;
}

function traceClosed(text, remote) {
  if (typeof text !== 'string' || /\b(?:fail(?:ed|ure)?|errors?|denied|unable|invalid)\b/i.test(text)) return false;
  const lines = text.split(/\r?\n/).map(line => line.trim().replace(/^\d{4}\/\d\d\/\d\d \d\d:\d\d:\d\d\s+/, ''));
  const outputs = lines.filter(line => /\boutput\s*:/i.test(line));
  return lines.filter(line => /^Trace Closed\.?$/i.test(line)).length === 1 &&
    (!outputs.length || (outputs.length === 1 && outputs[0].replace(/^trace read done,\s*output:\s*/i, '') === remote));
}

function bufferTimestampUs(line, targetPid) {
  if (!line.includes('H:NativeWindowFlushBuffer')) return null;
  const match = line.match(/(?:^|\s)(\d+)\.(\d{1,6}):\s+(?:tracing_mark_write|print):\s*B\|([1-9]\d*)\|H:NativeWindowFlushBuffer[ \t]*$/);
  if (!match || match[3] !== targetPid) return null;
  const stamp = Number(match[1]) * 1000000 + Number(match[2].padEnd(6, '0'));
  return Number.isSafeInteger(stamp) ? stamp : null;
}

function bufferTimestamp(line, targetPid) {
  const stamp = bufferTimestampUs(line, targetPid);
  return stamp === null ? null : stamp / 1000000;
}

function frameSeries(stampsUs) {
  const unique = [...new Set(stampsUs.filter(value => Number.isSafeInteger(value) && value >= 0))].sort((left, right) => left - right);
  const intervals = unique.slice(1).map((value, index) => (value - unique[index]) / 1000);
  const durationUs = unique.length > 1 ? unique.at(-1) - unique[0] : 0;
  const rate = durationUs >= 1000 ? intervals.length * 1000000 / durationUs : null;
  return { unique, intervals, durationUs, rate };
}

function summarizeIntervals(stampsMs, sourceDescription) {
  return summarizeMicroseconds(numericValues(stampsMs).map(value => Math.round(value * 1000)), sourceDescription);
}

function summarizeMicroseconds(stampsUs, sourceDescription) {
  const { unique, intervals, durationUs, rate } = frameSeries(stampsUs);
  if (unique.length < 2 || intervals.length === 0) {
    return {
      available: false,
      source: sourceDescription,
      frames: unique.length,
      medianFps: UNAVAILABLE,
      p95FrameMs: UNAVAILABLE,
      p99FrameMs: UNAVAILABLE,
      maxFrameMs: UNAVAILABLE,
      longFrameCountOver50ms: UNAVAILABLE,
      droppedFrames: UNAVAILABLE
    };
  }
  const start = unique[0];
  // One-second buckets give a genuine median FPS rather than a single average.
  const buckets = new Map();
  for (const stamp of unique) {
    const bucket = Math.floor((stamp - start) / 1000000);
    buckets.set(bucket, (buckets.get(bucket) || 0) + 1);
  }
  const fullBucketCount = Math.floor(durationUs / 1000000);
  const bucketFps = [];
  if (fullBucketCount <= 86400) {
    for (let index = 0; index < fullBucketCount; index++) bucketFps.push(buckets.get(index) || 0);
  }
  return {
    available: true,
    source: sourceDescription,
    frames: unique.length,
    durationMs: durationUs / 1000,
    fullBucketCount,
    medianFps: bucketFps.length > 0 ? median(bucketFps) : UNAVAILABLE,
    overallFps: rate === null ? UNAVAILABLE : Math.round(rate * 100) / 100,
    p95FrameMs: Math.round(percentile(intervals, 0.95) * 100) / 100,
    p99FrameMs: Math.round(percentile(intervals, 0.99) * 100) / 100,
    maxFrameMs: Math.round(intervals.reduce((peak, value) => Math.max(peak, value), 0) * 100) / 100,
    longFrameCountOver50ms: intervals.filter(value => value > 50).length,
    longFrameCountOver33ms: intervals.filter(value => value > 33.34).length,
    droppedFrames: UNAVAILABLE,
    droppedFramesReason: 'no reliable display-vsync-to-app-buffer mapping'
  };
}

function parseFrameTraceText(text, pid, sourceDescription) {
  const targetPid = String(pid);
  if (!/^\d+$/.test(targetPid)) {
    return summarizeIntervals([], sourceDescription || 'hitrace NativeWindowFlushBuffer');
  }
  const stamps = [];
  for (const line of String(text || '').split(/\r?\n/)) {
    const stamp = bufferTimestampUs(line, targetPid);
    if (stamp !== null) stamps.push(stamp);
  }
  return summarizeMicroseconds(stamps, sourceDescription || 'main app process NativeWindowFlushBuffer submissions during scripted motion; not display FPS');
}

function parseFrameTraceFile(file, pid) {
  const text = fs.readFileSync(file, 'utf8');
  return parseFrameTraceText(text, pid, 'main app process NativeWindowFlushBuffer submissions during scripted motion; not display FPS');
}

/* ------------------------------------------------------------------ */
/* Fault logs                                                          */
/* ------------------------------------------------------------------ */

const FAULT_TYPES = ['cppcrash', 'jscrash', 'sysfreeze', 'appfreeze', 'fdsan', 'hisysevent', 'processfreeze'];

function parseFaultList(text) {
  const entries = [];
  for (const raw of String(text || '').split(/\r?\n/)) {
    const name = raw.trim();
    if (!/^[a-z]+-[A-Za-z0-9_.]+-\d+-\d{8,}\.log$/i.test(name)) continue;
    const type = FAULT_TYPES.find(item => name.startsWith(item + '-'));
    if (!type) continue;
    const bundle = Object.values(APPS).find(app => app.bundle === name.split('-')[1])?.bundle;
    entries.push({ name: 'fault-' + crypto.createHash('sha256').update(name).digest('hex').slice(0, 16), type, bundle: bundle || 'other' });
  }
  return entries;
}

async function snapshotFaultlogs(targetOrHdc) {
  const hdc = typeof targetOrHdc === 'string' ? createHdc(targetOrHdc) : targetOrHdc;
  const result = {
    capturedAt: new Date().toISOString(),
    supported: false,
    source: 'hidumper -s 1201 -a "-p Faultlogger -LogSuffixWithMs"',
    directPathAccess: 'unknown',
    totalEntries: UNAVAILABLE,
    entries: []
  };
  // Try the literal faultlog directory first; many retail builds deny the
  // shell user, in which case the Hiview faultlogger plugin is the fallback.
  const direct = await hdc.tryShell('ls /data/log/faultlog/faultlogger');
  if (direct.ok && direct.text.trim()) {
    result.directPathAccess = 'available';
    const names = direct.text.trim().split(/\s+/);
    const entries = parseFaultList(names.join('\n'));
    if (entries.length === names.length) {
      result.source = 'faultlogger-directory';
      result.supported = true;
      result.totalEntries = names.length;
      result.entries = entries.filter(entry => entry.bundle !== 'other');
      return result;
    }
  } else {
    result.directPathAccess = direct.ok ? 'empty' : 'permission-denied';
  }
  const dump = await hdc.tryShell('hidumper -s 1201 -a "-p Faultlogger -LogSuffixWithMs"', { timeout: 30000 });
  if (!dump.ok) {
    result.reason = 'faultlogger-unavailable';
    return result;
  }
  const entries = parseFaultList(dump.text);
  const allNames = String(dump.text || '').split(/\r?\n/).filter(line => /\.log\s*$/.test(line.trim()));
  result.supported = entries.length > 0 && entries.length === allNames.length;
  if (!result.supported) {
    result.reason = 'faultlogger-list-unverified';
    return result;
  }
  result.totalEntries = entries.length;
  result.entries = entries.filter(entry => entry.bundle !== 'other');
  return result;
}

function newFaultlogs(before, after, bundle) {
  if (!before?.source || before.source !== after?.source || ![before, after].every(snapshot =>
    snapshot.supported === true && Array.isArray(snapshot.entries) && Number.isSafeInteger(snapshot.totalEntries) &&
    snapshot.totalEntries >= snapshot.entries.length && snapshot.entries.every(entry => entry?.name && entry.bundle))) return null;
  const known = new Set(before.entries.map(entry => entry.name));
  return after.entries.filter(entry => entry.bundle === bundle && !known.has(entry.name));
}

function faultCount(record) {
  if (!record.faults || !record.bundle) return UNAVAILABLE;
  return newFaultlogs(record.faults.before, record.faults.after, record.bundle)?.length ?? UNAVAILABLE;
}

/* ------------------------------------------------------------------ */
/* ArkUI layout dump / structural extraction                           */
/* ------------------------------------------------------------------ */

function boundsOf(attributes) {
  const raw = String((attributes && attributes.bounds) || '');
  const match = raw.match(/^\[(-?\d+),(-?\d+)\]\[(-?\d+),(-?\d+)\]$/);
  if (!match) return null;
  const values = match.slice(1).map(Number);
  if (!values.every(Number.isSafeInteger) || values[2] <= values[0] || values[3] <= values[1]) return null;
  return values;
}

function centerOf(attributes) {
  const bounds = boundsOf(attributes);
  if (!bounds) return null;
  return [Math.round((bounds[0] + bounds[2]) / 2), Math.round((bounds[1] + bounds[3]) / 2)];
}

function isVisible(attributes) {
  return String(attributes?.visible) !== 'false' && String(attributes?.enabled) !== 'false';
}

function textOf(attributes) {
  const values = [];
  for (const key of ['text', 'accessibilityText', 'description', 'originalText']) {
    const value = String((attributes && attributes[key]) || '').trim();
    if (value && !values.includes(value)) values.push(value);
  }
  return values;
}

async function removeRemote(hdc, remote, code) {
  try {
    const response = await hdc.tryShell('rm -f ' + remote);
    if (response?.ok === true && /^(?:OK)?$/i.test((response.text ?? '').trim())) return;
  } catch {
    throw new AuditError(code);
  }
  throw new AuditError(code);
}

async function safeDumpLayout(hdc, bundle) {
  const remote = '/data/local/tmp/muse-audit-' + crypto.randomUUID() + '.json';
  const command = bundle && /^[A-Za-z0-9_.]+$/.test(bundle)
    ? 'uitest dumpLayout -b ' + bundle + ' -p ' + remote
    : 'uitest dumpLayout -p ' + remote;
  try {
    const dump = await hdc.tryShell(command, { timeout: 45000 });
    if (!dump.ok) return { root: null, errorCode: 'DUMP_LAYOUT_FAILED' };
    const raw = await hdc.tryShell('cat ' + remote, { timeout: 30000 });
    if (!raw.ok || !raw.text.trim()) return { root: null, errorCode: 'DUMP_LAYOUT_EMPTY' };
    return { root: JSON.parse(raw.text), errorCode: null };
  } catch (error) {
    return { root: null, errorCode: 'DUMP_LAYOUT_PARSE_FAILED' };
  } finally {
    await removeRemote(hdc, remote, 'REMOTE_LAYOUT_CLEANUP_FAILED');
  }
}

function walkLayout(root) {
  const entries = [];
  function visit(node, depth, inWeb, parentVisible) {
    if (!node || typeof node !== 'object') return;
    const attributes = node.attributes || {};
    const type = String(attributes.type || '');
    const isWebRoot = !inWeb && (type.toLowerCase() === 'web' || type.toLowerCase() === 'webview');
    const entry = {
      node: node,
      attributes: attributes,
      depth: depth,
      inWeb: inWeb || isWebRoot,
      isWebRoot: isWebRoot,
      visible: parentVisible && isVisible(attributes)
    };
    entries.push(entry);
    for (const child of node.children || []) {
      visit(child, depth + 1, entry.inWeb, entry.visible);
    }
  }
  visit(root, 0, false, true);
  return entries;
}

function scrollSurface(root) {
  if (!root) return { state: 'layout-unavailable' };
  const visible = findNodes(root, () => true);
  const native = visible.filter(entry => !entry.inWeb);
  const hasLabel = pattern => native.some(entry => textOf(entry.attributes).some(label => pattern.test(label)));
  if (hasLabel(/^(正在连接代理|代理不可用|重试连接代理|打开代理设置|代理设置)/)) return { state: 'proxy-gate' };
  if (hasLabel(/^(正在加载网页|网页加载失败|多开账号|代理网络|高级代理|返回多开账号)/)) return { state: 'native-overlay' };
  const surfaces = visible.filter(entry => entry.isWebRoot);
  if (surfaces.length !== 1) return { state: 'web-surface-unconfirmed' };
  const web = visible.filter(entry => entry.inWeb);
  if (web.some(entry => textOf(entry.attributes).some(value => /^(登录|忘记密码[？?]?|注册|sign in|log in|forgot\s+pass(?:word)[?]?)$/i.test(value)))) {
    return { state: 'authentication-page' };
  }
  if (!web.some(entry => String(entry.attributes.scrollable) === 'true') ||
      web.filter(entry => !entry.isWebRoot && textOf(entry.attributes).length).length < 2) return { state: 'scrollability-unconfirmed' };
  const [left, top, right, bottom] = boundsOf(surfaces[0].attributes);
  const viewport = boundsOf(root.attributes);
  if (!viewport || left < 0 || top < 0 || left < viewport[0] || top < viewport[1] ||
      right > viewport[2] || bottom > viewport[3] || bottom - top < 320) return { state: 'web-bounds-invalid' };
  return { state: 'scrollable-web', centerX: (left + right) / 2, top, height: bottom - top };
}

function conversationSurface(root) {
  const surface = scrollSurface(root);
  if (surface.state !== 'scrollable-web') return { surface };
  const logs = findNodes(root, entry => entry.inWeb && entry.attributes.role === 'log');
  const rejected = { surface: { state: 'conversation-unverified' } };
  if (logs.length !== 1 || String(logs[0].attributes.scrollable) !== 'true') return rejected;
  const { node, attributes } = logs[0];
  const session = attributes.conversationId ?? attributes['data-conversation-id'];
  if (typeof session !== 'string' || !session.trim()) return rejected;
  const [left, top, right, bottom] = boundsOf(attributes);
  const web = findNodes(root, entry => entry.isWebRoot)[0];
  const webBounds = boundsOf(web.attributes);
  if (top < surface.top || bottom > surface.top + surface.height || bottom - top < 320 || left < webBounds[0] ||
      right > webBounds[2]) return rejected;
  const entries = walkLayout(node).filter(entry => entry.visible && entry.node !== node);
  const turns = entries.filter(entry => /^(user|assistant)$/.test(entry.attributes.messageRole ?? entry.attributes['data-message-role']));
  if (!turns.length) return rejected;
  const kinds = new Set(entries.map(entry => String(entry.attributes.tag || entry.attributes.type || '').toLowerCase()));
  const count = pattern => entries.filter(entry => pattern.test(entry.attributes.tag || entry.attributes.type)).length;
  const mixedContent = turns.length >= 20 && count(/^(p|pre|text)$/i) >= 20 && count(/^(image|img)$/i) >= 4 &&
    (kinds.has('video') || kinds.has('gif')) && count(/^(li|listitem)$/i) >= 10;
  const metric = value => /^\d+(?:\.\d+)?$/.test(String(value)) && Number.isFinite(Number(value)) ? Number(value) : NaN;
  const position = metric(attributes.scrollTop);
  const height = metric(attributes.clientHeight);
  const limit = metric(attributes.scrollHeight) - height;
  if (!(height > 0 && limit >= 5 * height && position >= 0 && position <= limit)) return rejected;
  return { surface: { state: surface.state, centerX: (left + right) / 2, top, height: bottom - top }, session, mixedContent, position, limit };
}

function webSubtreeStats(node) {
  let nodes = 0;
  let clickable = 0;
  let textNodes = 0;
  let scrollable = 0;
  function visit(current) {
    if (!current || typeof current !== 'object') return;
    nodes += 1;
    const attributes = current.attributes || {};
    if (String(attributes.clickable || '') === 'true') clickable += 1;
    if (textOf(attributes).length > 0) textNodes += 1;
    if (String(attributes.scrollable || '') === 'true') scrollable += 1;
    for (const child of current.children || []) visit(child);
  }
  visit(node);
  return {
    bounds: boundsOf(node.attributes || {}),
    nodeCount: nodes,
    clickableCount: clickable,
    textNodeCount: textNodes,
    scrollableCount: scrollable
  };
}

function summarizeLayout(root, options) {
  const settings = options || {};
  const entries = walkLayout(root);
  const webSubtrees = [];
  const nativeEntries = [];
  for (let index = 0; index < entries.length; index += 1) {
    const entry = entries[index];
    if (!entry.visible) continue;
    if (entry.isWebRoot) {
      webSubtrees.push(webSubtreeStats(entry.node));
    } else if (!entry.inWeb) {
      nativeEntries.push(entry);
    }
  }
  const safeLabels = [];
  const seenLabels = new Set();
  for (const entry of nativeEntries) {
    if (!isVisible(entry.attributes)) continue;
    if (!boundsOf(entry.attributes)) continue;
    for (const candidate of textOf(entry.attributes)) {
      const safe = safeLabel(candidate);
      if (!safe) continue;
      const key = safe + '|' + JSON.stringify(boundsOf(entry.attributes)) + '|' + String(entry.attributes.type || '');
      if (seenLabels.has(key)) continue;
      seenLabels.add(key);
      safeLabels.push({
        label: safe,
        type: String(entry.attributes.type || ''),
        bounds: boundsOf(entry.attributes),
        clickable: String(entry.attributes.clickable || '') === 'true'
      });
    }
  }
  const rootBounds = boundsOf((root && root.attributes) || {}) || [0, 0, 0, 0];
  const geometry = nativeEntries
    .filter(entry => boundsOf(entry.attributes))
    .map(entry => [String(entry.attributes.type || ''), boundsOf(entry.attributes), String(entry.attributes.clickable || '')])
    .sort((a, b) => JSON.stringify(a).localeCompare(JSON.stringify(b)));
  const digestSource = JSON.stringify({
    root: rootBounds,
    native: geometry,
    web: webSubtrees.map(item => [item.bounds, item.nodeCount, item.clickableCount, item.textNodeCount, item.scrollableCount])
  });
  return {
    capturedAt: new Date().toISOString(),
    bundle: settings.bundle || null,
    nodeCount: entries.length,
    nativeNodeCount: nativeEntries.length,
    webViewCount: webSubtrees.length,
    webSubtrees: webSubtrees,
    native: {
      nodeCount: nativeEntries.length,
      clickableCount: nativeEntries.filter(entry => String(entry.attributes.clickable || '') === 'true').length,
      safeLabels: safeLabels
    },
    screen: { width: rootBounds[2] - rootBounds[0], height: rootBounds[3] - rootBounds[1] },
    geometryDigest: crypto.createHash('sha256').update(digestSource).digest('hex').slice(0, 16)
  };
}

function layoutContainsLabel(summary, label) {
  return ((summary && summary.native && summary.native.safeLabels) || []).some(item => item.label === label);
}

function countLabelsMatching(summary, predicate) {
  return ((summary && summary.native && summary.native.safeLabels) || []).filter(item => predicate(item.label)).length;
}

function detectLayoutOverlap(before, after) {
  if (!before || !after) {
    return { value: UNAVAILABLE, reason: 'layout-unavailable' };
  }
  const hasWebOnly = before.webViewCount > 0 && after.webViewCount > 0 &&
    before.nativeNodeCount <= 8 && after.nativeNodeCount <= 8;
  if (hasWebOnly) {
    return {
      value: UNAVAILABLE,
      reason: 'arkui-exposes-one-web-surface; web DOM pane overlap cannot be proven from layout dump',
      evidence: 'web-single-surface'
    };
  }
  const height = (before.screen && before.screen.height) || 0;
  const beforeLabels = (before.native.safeLabels || []).filter(item => {
    if (GLOBAL_CHROME_LABELS.has(item.label)) return false;
    if (!height) return true;
    const mid = (item.bounds[1] + item.bounds[3]) / 2;
    return mid > height * 0.08 && mid < height * 0.95;
  });
  if (beforeLabels.length === 0) {
    return { value: UNAVAILABLE, reason: 'no-whitelisted-content-labels' };
  }
  const afterKeys = new Set((after.native.safeLabels || []).map(item => item.label + '|' + item.bounds.join(',')));
  const survivors = beforeLabels.filter(item => afterKeys.has(item.label + '|' + item.bounds.join(',')));
  const ratio = survivors.length / beforeLabels.length;
  return {
    value: survivors.length >= 3 && ratio >= 0.35,
    survivorCount: survivors.length,
    beforeContentLabelCount: beforeLabels.length,
    survivorRatio: Math.round(ratio * 1000) / 1000,
    evidence: 'whitelisted-native-content-labels-still-visible-after-settle'
  };
}

function countBoundsJumps(first, second) {
  if (!first || !second) {
    return { count: UNAVAILABLE, reason: 'layout-unavailable' };
  }
  const key = item => item.label + '|' + item.type;
  const firstMap = new Map((first.native.safeLabels || []).map(item => [key(item), item.bounds]));
  let count = 0;
  const details = [];
  for (const item of second.native.safeLabels || []) {
    const prior = firstMap.get(key(item));
    if (!prior) continue;
    const dx = Math.abs(item.bounds[0] - prior[0]);
    const dy = Math.abs(item.bounds[1] - prior[1]);
    const dw = Math.abs((item.bounds[2] - item.bounds[0]) - (prior[2] - prior[0]));
    const dh = Math.abs((item.bounds[3] - item.bounds[1]) - (prior[3] - prior[1]));
    if (dx > 16 || dy > 16 || dw > 16 || dh > 16) {
      count += 1;
      if (details.length < 12) details.push({ label: item.label, dx: dx, dy: dy, dw: dw, dh: dh });
    }
  }
  return { count: count, details: details };
}

function findNodes(rootOrSummary, predicate) {
  if (rootOrSummary && rootOrSummary.native && rootOrSummary.webViewCount !== undefined) {
    throw new AuditError('RAW_LAYOUT_REQUIRED', 'findNodes needs the raw layout root, not a summary');
  }
  const entries = walkLayout(rootOrSummary);
  const viewport = boundsOf(rootOrSummary?.attributes);
  return entries.filter(entry => {
    if (!entry.visible) return false;
    const center = centerOf(entry.attributes);
    if (!center || center[0] < 0 || center[1] < 0) return false;
    if (viewport && (center[0] < viewport[0] || center[1] < viewport[1] ||
        center[0] >= viewport[2] || center[1] >= viewport[3])) return false;
    return predicate(entry);
  });
}

function findNodeByText(root, matcher) {
  const test = typeof matcher === 'function' ? matcher : value => matcher instanceof RegExp ? matcher.test(value) : value === matcher;
  const entries = findNodes(root, entry => !entry.inWeb && textOf(entry.attributes).some(test));
  // Prefer the smallest visible box: the text leaf keeps the tap inside a row.
  entries.sort((a, b) => {
    const areaA = (boundsOf(a.attributes)[2] - boundsOf(a.attributes)[0]) * (boundsOf(a.attributes)[3] - boundsOf(a.attributes)[1]);
    const areaB = (boundsOf(b.attributes)[2] - boundsOf(b.attributes)[0]) * (boundsOf(b.attributes)[3] - boundsOf(b.attributes)[1]);
    return areaA - areaB;
  });
  return entries.length > 0 ? entries[0] : null;
}

async function checkDrawer(header, node, root, toggle) {
  const result = { id: header.id, label: header.label, status: 'header-not-found', stateChanged: false };
  if (!node) return result;
  const find = matcher => findNodeByText(root(), matcher);
  const wasOpen = Boolean(find(header.close));
  const next = wasOpen ? header.open : header.close;
  const original = wasOpen ? header.close : header.open;
  result.status = 'state-not-confirmed';
  if (find(next) || !find(original)) return result;
  const first = await toggle(node, !wasOpen);
  result.tapToSettleMs = first.tapToSettleMs;
  result.initiallyExpanded = wasOpen;
  const inverse = find(next);
  if (!inverse || find(original)) return result;
  const second = await toggle(inverse, wasOpen);
  result.stateChanged = Boolean(first.status === 'settled' && second.status === 'settled' && find(original) && !find(next));
  if (result.stateChanged) result.status = 'exercised';
  return result;
}

function findAllNodesByText(root, matcher) {
  const test = typeof matcher === 'function' ? matcher : value => matcher instanceof RegExp ? matcher.test(value) : value === matcher;
  return findNodes(root, entry => !entry.inWeb && textOf(entry.attributes).some(test));
}

/** Find the floating capsule. Some builds expose only the badge glyph. */
function findCapsuleNode(root) {
  const nativeEntries = findNodes(root, entry => !entry.inWeb);
  const sorted = nativeEntries.slice().sort((a, b) => {
    const areaA = (boundsOf(a.attributes)[2] - boundsOf(a.attributes)[0]) * (boundsOf(a.attributes)[3] - boundsOf(a.attributes)[1]);
    const areaB = (boundsOf(b.attributes)[2] - boundsOf(b.attributes)[0]) * (boundsOf(b.attributes)[3] - boundsOf(b.attributes)[1]);
    return areaA - areaB;
  });
  return sorted.find(entry => textOf(entry.attributes).some(value => /控制悬浮条|当前账号徽标|打开控制中枢|打开控制中心/.test(value))) ||
    sorted.find(entry => textOf(entry.attributes).some(value => /^[A-Z][0-9]{1,3}$/.test(value.trim()))) ||
    null;
}

/**
 * Expanded pills auto-collapse quickly. Tap the collapsed capsule, then tap
 * the same screen point again after 320 ms — the expanded pill still covers
 * that point — to open the Control Hub without a slow intermediate dump.
 */
async function doubleTapCapsule(hdc, capsule) {
  const center = centerOf(capsule.attributes || {});
  if (!center) return { ok: false, reason: 'no-bounds' };
  const tapAt = Date.now();
  await clickNode(hdc, capsule);
  await wait(320);
  await hdc.shell('uitest uiInput click ' + center[0] + ' ' + center[1]);
  return { ok: true, center: center, tapAt: tapAt };
}

/** Find a chevron/action leaf on the same visual row as an anchor label. */
function findRowAction(root, anchorMatcher, actionMatcher, rowTolerancePx) {
  const anchor = findNodeByText(root, anchorMatcher);
  if (!anchor) return null;
  const anchorCenter = centerOf(anchor.attributes);
  if (!anchorCenter) return null;
  const tolerance = rowTolerancePx || 120;
  const candidates = findAllNodesByText(root, actionMatcher).filter(entry => {
    const center = centerOf(entry.attributes);
    return center && Math.abs(center[1] - anchorCenter[1]) <= tolerance;
  });
  candidates.sort((a, b) => {
    const areaA = (boundsOf(a.attributes)[2] - boundsOf(a.attributes)[0]) * (boundsOf(a.attributes)[3] - boundsOf(a.attributes)[1]);
    const areaB = (boundsOf(b.attributes)[2] - boundsOf(b.attributes)[0]) * (boundsOf(b.attributes)[3] - boundsOf(b.attributes)[1]);
    return areaA - areaB;
  });
  return candidates.length > 0 ? candidates[0] : null;
}

async function clickNode(hdc, entry) {
  const center = centerOf(entry.attributes || {});
  if (!center) return false;
  await hdc.shell('uitest uiInput click ' + center[0] + ' ' + center[1]);
  return true;
}

async function inputKey(hdc, key) {
  await hdc.shell('uitest uiInput keyEvent ' + key);
}

async function swipe(hdc, fromX, fromY, toX, toY, velocity) {
  const speed = velocity || 1200;
  await hdc.shell('uitest uiInput swipe ' + Math.round(fromX) + ' ' + Math.round(fromY) + ' ' +
    Math.round(toX) + ' ' + Math.round(toY) + ' ' + Math.round(speed));
}

async function fling(hdc, fromX, fromY, toX, toY, velocity, stepLength) {
  const speed = velocity || 3000;
  const step = stepLength || 120;
  await hdc.shell('uitest uiInput fling ' + Math.round(fromX) + ' ' + Math.round(fromY) + ' ' +
    Math.round(toX) + ' ' + Math.round(toY) + ' ' + Math.round(speed) + ' ' + Math.round(step));
}

async function captureSnapshot(hdc, remoteName, localFile) {
  if (!/^[a-zA-Z0-9_-]+\.jpeg$/.test(remoteName)) throw new AuditError('INVALID_SNAPSHOT_NAME');
  const remote = '/data/local/tmp/' + remoteName;
  try {
    const shot = await hdc.tryShell('snapshot_display -f ' + remote, { timeout: 30000 });
    if (!shot.ok) return { ok: false, errorCode: 'SNAPSHOT_DISPLAY_FAILED' };
    await hdc.receive(remote, localFile, { timeout: 60000 });
    return { ok: true, file: localFile };
  } catch (error) {
    return { ok: false, errorCode: error && error.code ? error.code : 'SNAPSHOT_RECV_FAILED' };
  } finally {
    await removeRemote(hdc, remote, 'REMOTE_FRAME_CLEANUP_FAILED');
  }
}

const IMAGE_ANALYZER = [
  'import json, sys',
  'try:',
  '    from PIL import Image',
  'except Exception:',
  '    print(json.dumps({"available": False, "reason": "pillow-unavailable"}))',
  '    sys.exit(0)',
  'frames = []',
  'previous = None',
  'for file_path in sys.argv[1:]:',
  '    try:',
  '        image = Image.open(file_path).convert("L")',
  '        width, height = image.size',
  '        image = image.resize((max(1, width // 12), max(1, height // 12)))',
  '        pixels = list(image.getdata())',
  '        count = len(pixels)',
  '        mean = sum(pixels) / count',
  '        variance = sum((value - mean) * (value - mean) for value in pixels) / count',
  '        near_white = sum(1 for value in pixels if value >= 245) / count',
  '        near_black = sum(1 for value in pixels if value <= 10) / count',
  '        item = {"width": width, "height": height, "meanLuma": round(mean, 2), "lumaStd": round(variance ** 0.5, 2), "nearWhiteRatio": round(near_white, 4), "nearBlackRatio": round(near_black, 4)}',
  '        if previous is not None:',
  '            item["diffFromPrev"] = round(sum(abs(a - b) for a, b in zip(pixels, previous)) / count, 2)',
  '        previous = pixels',
  '        frames.append(item)',
  '    except Exception as error:',
  '        frames.append({"error": type(error).__name__})',
  'print(json.dumps({"available": True, "frames": frames}))'
].join('\n');

async function analyzeImages(files) {
  if (!Array.isArray(files) || files.length === 0) {
    return { available: false, reason: 'no-frames' };
  }
  try {
    const result = await execFileAsync('python', ['-I', '-c', IMAGE_ANALYZER].concat(files), {
      windowsHide: true,
      timeout: 60000,
      maxBuffer: 16 * 1024 * 1024,
      encoding: 'utf8'
    });
    const parsed = JSON.parse(String(result.stdout || '{}').trim());
    if (!parsed.available) {
      return { available: false, reason: parsed.reason || 'image-analyzer-unavailable' };
    }
    return parsed;
  } catch (error) {
    return { available: false, reason: error && error.code === 'ENOENT' ? 'python-unavailable' : 'image-analysis-failed' };
  }
}

function plausibleLuma(item) {
  if (!item) return false;
  const { nearWhiteRatio: white, nearBlackRatio: black, meanLuma: mean, lumaStd: deviation } = item;
  if (![white, black, mean, deviation].every(Number.isFinite) || white < 0 || white > 1 || black < 0 || black > 1 ||
      white + black > 1.0001 || mean < 0 || mean > 255 || deviation < 0 || deviation > 127.5) return false;
  const middle = Math.max(0, 1 - white - black);
  const roundingAllowance = 0.02;
  return mean + roundingAllowance >= 245 * white + 11 * middle &&
    mean - roundingAllowance <= 255 * white + 244 * middle + 10 * black;
}

function evaluateTransitionFrames(frames, analysis) {
  const output = {
    available: Boolean(analysis && analysis.available),
    frameCount: frames.length,
    blankOrWhiteFlashFrames: UNAVAILABLE,
    blankFrames: [],
    visualSettleMs: UNAVAILABLE,
    frameSamples: []
  };
  if (analysis?.available !== true || !frames.length || !Array.isArray(analysis.frames) || analysis.frames.length !== frames.length ||
      frames.some((frame, index) => !Number.isSafeInteger(frame?.atMs) || frame.atMs < 0 || (index && frame.atMs <= frames[index - 1].atMs)) ||
      !analysis.frames.every(plausibleLuma)) {
    output.available = false;
    output.reason = (analysis && analysis.reason) || 'image-analysis-unavailable';
    return output;
  }
  let blankCount = 0;
  const pixels = analysis.frames || [];
  for (let index = 0; index < frames.length; index += 1) {
    const stats = pixels[index] || {};
    const isWhite = typeof stats.nearWhiteRatio === 'number' && stats.nearWhiteRatio >= 0.97 && stats.lumaStd < 10;
    const isBlack = typeof stats.nearBlackRatio === 'number' && stats.nearBlackRatio >= 0.98 && stats.lumaStd < 8;
    if (isWhite || isBlack) {
      blankCount += 1;
      output.blankFrames.push({ index: index, atMs: frames[index].atMs, kind: isWhite ? 'white' : 'black' });
    }
    output.frameSamples.push({
      index: index,
      atMs: frames[index].atMs,
      meanLuma: typeof stats.meanLuma === 'number' ? stats.meanLuma : UNAVAILABLE,
      lumaStd: typeof stats.lumaStd === 'number' ? stats.lumaStd : UNAVAILABLE,
      nearWhiteRatio: typeof stats.nearWhiteRatio === 'number' ? stats.nearWhiteRatio : UNAVAILABLE,
      nearBlackRatio: typeof stats.nearBlackRatio === 'number' ? stats.nearBlackRatio : UNAVAILABLE,
      diffFromPrev: typeof stats.diffFromPrev === 'number' ? stats.diffFromPrev : UNAVAILABLE
    });
  }
  output.blankOrWhiteFlashFrames = blankCount;
  let lastChangeIndex = 0;
  for (let index = 1; index < frames.length; index += 1) {
    const stats = pixels[index] || {};
    const diff = typeof stats.diffFromPrev === 'number' ? stats.diffFromPrev : null;
    if (diff !== null && diff > 1.8) {
      lastChangeIndex = index;
    }
  }
  // Settled at the frame where the last observable visual change occurred,
  // provided every later sampled frame stayed below the change threshold.
  let settledAfterChange = lastChangeIndex < frames.length - 1;
  for (let index = lastChangeIndex + 1; index < frames.length; index += 1) {
    const stats = pixels[index] || {};
    if (typeof stats.diffFromPrev === 'number' && stats.diffFromPrev > 1.8) {
      settledAfterChange = false;
      break;
    }
  }
  output.visualSettleMs = settledAfterChange && lastChangeIndex > 0 ? frames[lastChangeIndex].atMs : UNAVAILABLE;
  output.visualChangeFrameCount = lastChangeIndex;
  return output;
}

function cleanupFrames(files) {
  let failed = false;
  for (const file of files || []) {
    try { fs.rmSync(file, { force: true }); } catch { failed = true; }
  }
  if (failed) throw new AuditError('LOCAL_FRAME_CLEANUP_FAILED');
}

/* ------------------------------------------------------------------ */
/* Transition capture                                                  */
/* ------------------------------------------------------------------ */

const FRAME_TIMES = Object.freeze([120, 340, 700, 1300]);

async function captureVisualTransition(hdc, options) {
  const settings = options || {};
  const targetTimes = settings.sampleTimesMs || FRAME_TIMES;
  assertExternalOutput(settings.tmpDir);
  const tmpDir = ensureDir(settings.tmpDir);
  const prefix = 'muse-audit-' + crypto.randomUUID();
  const frameRecords = [];
  const files = [];
  try {
    for (let index = 0; index < targetTimes.length; index += 1) {
      const elapsed = Date.now() - settings.tapAtMs;
      if (elapsed < targetTimes[index]) await wait(targetTimes[index] - elapsed);
      const name = prefix + '-' + index + '.jpeg';
      const file = path.join(tmpDir, name);
      files.push(file);
      const captured = await captureSnapshot(hdc, name, file);
      if (!captured.ok) return evaluateTransitionFrames(frameRecords, { available: false, reason: captured.errorCode });
      frameRecords.push({ file: file, atMs: Date.now() - settings.tapAtMs });
    }
    return evaluateTransitionFrames(frameRecords, await analyzeImages(files));
  } finally {
    if (!settings.keepFrames) cleanupFrames(files);
  }
}

module.exports = {
  DEFAULT_TARGET,
  FORBIDDEN_TARGETS,
  OUTPUT_ROOT,
  REPO_ROOT,
  APPS,
  APP_ORDER,
  MUSE_DRAWERS,
  FRAME_TIMES,
  UNAVAILABLE,
  runtimeAlias,
  AuditError,
  wait,
  option,
  hasFlag,
  percentile,
  median,
  numericValues,
  assertSafeTarget,
  resolveTarget,
  assertExternalOutput,
  resolveOutputRoot,
  ensureDir,
  writeJsonAtomic,
  writeTextAtomic,
  sanitizeText,
  sanitizeDeep,
  findPrivacyViolations,
  assertSanitized,
  safeLabel,
  DESTRUCTIVE_LABELS,
  GLOBAL_CHROME_LABELS,
  createHdc,
  parseOsVersion,
  getDeviceInfo,
  getDisplaySize,
  withStayAwake,
  combinedStatus,
  finalStatus,
  exitCodeFor,
  parseLockError,
  parseLaunch,
  validLaunch,
  startApp,
  pidFor,
  waitForPid,
  detectLockState,
  parseProcStatus,
  parseHidumperMem,
  sampleMemory,
  parseHitchCounters,
  parseDisplayFpsCounts,
  computeDisplayCompositionFps,
  findWindowName,
  sampleFrameMetrics,
  parseFrameTraceText,
  bufferTimestamp,
  bufferTimestampUs,
  traceClosed,
  frameSeries,
  parseFrameTraceFile,
  summarizeIntervals,
  snapshotFaultlogs,
  newFaultlogs,
  faultCount,
  boundsOf,
  centerOf,
  isVisible,
  textOf,
  safeDumpLayout,
  removeRemote,
  scrollSurface,
  conversationSurface,
  walkLayout,
  summarizeLayout,
  layoutContainsLabel,
  countLabelsMatching,
  detectLayoutOverlap,
  countBoundsJumps,
  findNodes,
  findNodeByText,
  findAllNodesByText,
  checkDrawer,
  findCapsuleNode,
  doubleTapCapsule,
  findRowAction,
  clickNode,
  inputKey,
  swipe,
  fling,
  captureSnapshot,
  analyzeImages,
  evaluateTransitionFrames,
  captureVisualTransition
};
