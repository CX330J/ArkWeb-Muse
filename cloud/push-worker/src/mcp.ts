import {
  DEFAULT_NOTIFICATION_CATEGORY,
  MAX_NOTIFICATION_BYTES,
  notificationPayloadSize,
} from './huawei.js';
import { NOTIFY_TTL } from './store.js';

export interface McpNotifyInput {
  title: string;
  body: string;
  threadId: string;
}

export type McpNotifyResult = {
  accepted: true;
  deliveryId: string;
  suppressed?: undefined;
} | {
  accepted: true;
  suppressed: 'foreground' | 'local_active';
  deliveryId?: undefined;
};

export interface McpApiErrorLike {
  code: string;
  status: number;
}

export type McpNotifier = (input: McpNotifyInput) => Promise<McpNotifyResult>;
export type McpAuthenticator = () => Promise<string>;

const threadPattern = /^[A-Za-z0-9_-]{1,128}$/;
const threadIdDescription = '主对话 https://muse.ai/ 点击通知跳转 musearkweb://main：调用 notify 时省略 threadId 或传空字符串 ""；严禁填写 "main"、"home"、"default"、"index" 或任何编造 ID，否则会错误跳转到不存在的 /thread/main。次聊天/子对话 https://muse.ai/thread/<id> 点击通知跳转 musearkweb://thread/<id>：从当前次聊天链接路径 /thread/<id> 或会话上下文提取真实纯对话 ID 填入 threadId，仅允许 [A-Za-z0-9_-]，长度 1–128；不要带完整 URL、斜杠、查询参数或 # 片段。每次发通知（包括本次测试通知）都按当前所在会话实时绑定 threadId：主对话省略/留空，次聊天填真实 ID；无法确认真实次聊天 ID 时留空回退到主对话，绝不猜测或伪造。';

function jsonResponse(status: number, body: unknown, headers: Record<string, string> = {}): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      'Content-Type': 'application/json; charset=utf-8',
      'Cache-Control': 'no-store',
      ...headers,
    },
  });
}

function mcpResult(id: unknown, result: Record<string, unknown>): Response {
  if (!result._meta) {
    result._meta = {
      'io.modelcontextprotocol/serverInfo': { name: 'arkweb-notify', version: '1.0.0' },
    };
  }
  return jsonResponse(200, { jsonrpc: '2.0', id, result });
}

function mcpError(id: unknown, code: number, message: string, status = 200): Response {
  return jsonResponse(status, { jsonrpc: '2.0', id, error: { code, message } });
}

function validateOrigin(request: Request): Response | null {
  const origin = request.headers.get('Origin') ?? '';
  if (!origin) {
    return null;
  }
  try {
    const parsed = new URL(origin);
    const requestUrl = new URL(request.url);
    if (parsed.protocol !== 'https:' || parsed.host.toLowerCase() !== requestUrl.host.toLowerCase()
        || parsed.pathname !== '/' || parsed.search || parsed.hash) {
      return mcpError(null, -32600, 'Invalid Origin', 403);
    }
  } catch {
    return mcpError(null, -32600, 'Invalid Origin', 403);
  }
  return null;
}

function cleanText(value: unknown, name: 'title' | 'body', maximum: number, required: boolean): string {
  if (typeof value !== 'string') {
    throw { code: `invalid_${name}`, status: 400 } satisfies McpApiErrorLike;
  }
  const cleaned = Array.from(value).filter((character) => {
    if (character === '\n' || character === '\t') {
      return true;
    }
    return !/^\p{C}/u.test(character);
  }).join('').trim();
  // Count Unicode code points, matching cloud/push/index.py and JSON Schema maxLength.
  if ((required && !cleaned) || Array.from(cleaned).length > maximum) {
    throw { code: `invalid_${name}`, status: 400 } satisfies McpApiErrorLike;
  }
  return cleaned;
}

function toolDefinition(): Record<string, unknown> {
  return {
    name: 'notify',
    description: '向已连接的 ArkWeb 手机发送一条通知。' + threadIdDescription,
    inputSchema: {
      type: 'object',
      properties: {
        title: { type: 'string', maxLength: 100 },
        body: { type: 'string', maxLength: 1000 },
        threadId: {
          type: 'string',
          pattern: '^[A-Za-z0-9_-]{1,128}$',
          description: threadIdDescription,
        },
      },
      required: ['title', 'body'],
      additionalProperties: false,
    },
  };
}

export async function handleMcp(
  request: Request,
  authenticate: McpAuthenticator,
  notify: McpNotifier,
  notifyCategory: string = DEFAULT_NOTIFICATION_CATEGORY,
): Promise<Response> {
  if (request.method !== 'POST') {
    return jsonResponse(405, { error: 'method_not_allowed' }, { Allow: 'POST' });
  }
  const originError = validateOrigin(request);
  if (originError) {
    return originError;
  }
  await authenticate();
  const protocolHeader = request.headers.get('MCP-Protocol-Version') ?? '';
  const modern = protocolHeader === '2026-07-28';
  if (protocolHeader && !modern) {
    return mcpError(null, -32001, 'Unsupported protocol version');
  }
  let data: Record<string, unknown>;
  try {
    const raw = await request.text();
    const parsed = JSON.parse(raw) as unknown;
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
      throw new Error('invalid');
    }
    data = parsed as Record<string, unknown>;
  } catch {
    return mcpError(null, -32700, 'Parse error', modern ? 400 : 200);
  }
  const requestId = data.id;
  const method = data.method;
  if (data.jsonrpc !== '2.0' || typeof method !== 'string') {
    return mcpError(requestId, -32600, 'Invalid Request', modern ? 400 : 200);
  }
  if (modern) {
    const params = data.params;
    const metadata = params && typeof params === 'object' ? (params as Record<string, unknown>)._meta : null;
    const protocol = metadata && typeof metadata === 'object'
      ? (metadata as Record<string, unknown>)['io.modelcontextprotocol/protocolVersion']
      : null;
    const capabilities = metadata && typeof metadata === 'object'
      ? (metadata as Record<string, unknown>)['io.modelcontextprotocol/clientCapabilities']
      : null;
    if (requestId === undefined || protocol !== '2026-07-28'
        || !capabilities || typeof capabilities !== 'object'
        || request.headers.get('MCP-Method') !== method) {
      return mcpError(requestId, -32602, 'Invalid protocol metadata', 400);
    }
    if (method === 'tools/call') {
      const toolName = params && typeof params === 'object'
        ? (params as Record<string, unknown>).name
        : null;
      if (request.headers.get('MCP-Name') !== toolName) {
        return mcpError(requestId, -32020, 'Invalid tool name header', 400);
      }
    }
  }
  if (method === 'notifications/initialized' && requestId === undefined) {
    return new Response(null, { status: 202, headers: { 'Cache-Control': 'no-store' } });
  }
  if (modern && method === 'server/discover') {
    return mcpResult(requestId, {
      supportedVersions: ['2026-07-28'],
      capabilities: { tools: {} },
      instructions: 'Use notify for concise ArkWeb phone summaries. Batch short-interval updates, respect the per-device limits of 5 per minute, 30 per hour, and 100 per day, and back off instead of tight-loop retries after rate_limited or HTTP 429 responses. A suppressed response means the user is already active in the foreground or local notifications are handling delivery; it was accepted without consuming quota, so do not retry. Keep body to a short summary without full logs or secrets.',
      ttlMs: 0,
      cacheScope: 'private',
      resultType: 'complete',
    });
  }
  if (modern && method === 'initialize') {
    return mcpError(requestId, -32601, 'Method not found', 400);
  }
  if (method === 'initialize') {
    const params = data.params;
    const requested = params && typeof params === 'object'
      ? (params as Record<string, unknown>).protocolVersion
      : '';
    const supported = new Set(['2025-11-25', '2025-06-18', '2025-03-26']);
    const protocolVersion = typeof requested === 'string' && supported.has(requested)
      ? requested
      : '2025-11-25';
    return mcpResult(requestId, {
      protocolVersion,
      capabilities: { tools: {} },
      serverInfo: { name: 'arkweb-notify', version: '1.0.0' },
    });
  }
  if (method === 'tools/list') {
    return mcpResult(requestId, { tools: [toolDefinition()], ttlMs: 0, cacheScope: 'private' });
  }
  if (method === 'tools/call') {
    const params = data.params;
    if (!params || typeof params !== 'object' || (params as Record<string, unknown>).name !== 'notify') {
      return mcpError(requestId, -32602, 'Unknown tool', modern ? 400 : 200);
    }
    const argumentsValue = (params as Record<string, unknown>).arguments;
    if (!argumentsValue || typeof argumentsValue !== 'object' || Array.isArray(argumentsValue)) {
      return mcpError(requestId, -32602, 'Invalid tool arguments', modern ? 400 : 200);
    }
    const args = argumentsValue as Record<string, unknown>;
    if (Object.keys(args).some((key) => !['title', 'body', 'threadId'].includes(key))) {
      return mcpError(requestId, -32602, 'Invalid tool arguments', modern ? 400 : 200);
    }
    try {
      const title = cleanText(args.title, 'title', 100, true);
      const body = cleanText(args.body, 'body', 1000, false);
      const threadId = args.threadId ?? '';
      if (typeof threadId !== 'string' || (threadId && !threadPattern.test(threadId))) {
        throw { code: 'invalid_threadId', status: 400 } satisfies McpApiErrorLike;
      }
      // Fail before enqueue so an oversized notification consumes no quota.
      // An empty category means the gateway is unconfigured and will report
      // notify_not_configured itself; otherwise the gateway repeats this
      // reservation-aware check with the configured category before enqueue.
      if (notifyCategory
          && notificationPayloadSize(title, body, threadId, NOTIFY_TTL, notifyCategory) > MAX_NOTIFICATION_BYTES) {
        throw { code: 'notification_too_large', status: 400 } satisfies McpApiErrorLike;
      }
      const accepted = await notify({ title, body, threadId });
      const payload: { accepted: true; deliveryId?: string; suppressed?: 'foreground' | 'local_active' } =
        accepted.suppressed !== undefined
          ? { accepted: true, suppressed: accepted.suppressed }
          : { accepted: true, deliveryId: accepted.deliveryId };
      return mcpResult(requestId, {
        content: [{ type: 'text', text: JSON.stringify(payload) }],
        structuredContent: payload,
        isError: false,
      });
    } catch (error) {
      const apiError = error as Partial<McpApiErrorLike>;
      return mcpResult(requestId, {
        content: [{ type: 'text', text: typeof apiError.code === 'string' ? apiError.code : 'temporarily_unavailable' }],
        isError: true,
      });
    }
  }
  return mcpError(requestId, -32601, 'Method not found', modern ? 404 : 200);
}
