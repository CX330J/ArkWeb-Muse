/**
 * SubscriptionLoader.ets — subscription download + parse into strict models.
 *
 * Pipeline (mirrors the vetted ArkWeb-ChatGPT implementation, generalized):
 *  1. HTTP GET the subscription (User-Agent: clash-verge/v2.0.0,
 *     usingProxy: false — never route subscription fetches through ourselves).
 *  2. Hand the raw body to MihomoCore.normalizeSubscription, which accepts
 *     YAML, Base64 and V2Ray URI lists and returns mihomo YAML. Its response
 *     may list `proxy-providers` URLs that must be fetched separately —
 *     2-pass: fetch those, feed them back in, get the final YAML.
 *  3. Parse the final YAML into ParsedSubscriptionData: proxies (verbatim
 *     normalized `lines` preserved per node), groups, ruleProviders, rules.
 *
 * Also supports DIRECT PASTE input (parsePasted) — same normalization,
 * minus the network fetch.
 *
 * YAML indentation contract (the classic failure mode, already solved in the
 * reference): node/group blocks are normalized to base indent 0 preserving
 * INTERNAL relative indentation; ConfigBuilder re-indents with one prefix.
 */

import { http } from '@kit.NetworkKit';
import { MihomoCore } from '../core/MihomoCore';
import {
  ProxyNode,
  ProxyGroup,
  RegionTier
} from '../../contracts/ProxyContracts';

interface ProviderPayload {
  name: string;
  body: string;
}

interface ProviderRequest {
  name: string;
  url: string;
}

interface NormalizeInput {
  body: string;
  providers: Array<ProviderPayload>;
}

interface NormalizeResult {
  ok: boolean;
  yaml: string;
  error?: string;
  providers: Array<ProviderRequest>;
}

/** Hard cap on a subscription / proxy-provider HTTP body (8 MB). */
export const MAX_SUBSCRIPTION_BODY_BYTES: number = 8 * 1024 * 1024;
/** Hard cap on the number of proxy-providers a subscription may declare. */
export const MAX_PROXY_PROVIDERS: number = 16;

/** Host component of an http(s) URL ('' when unparseable). */
function hostOfHttpUrl(url: string): string {
  const marker: string = '://';
  const schemeEnd: number = url.indexOf(marker);
  if (schemeEnd < 0) {
    return '';
  }
  const rest: string = url.substring(schemeEnd + marker.length);
  let end: number = rest.length;
  for (let i = 0; i < rest.length; i++) {
    const ch: string = rest.charAt(i);
    if (ch === '/' || ch === '?' || ch === '#') {
      end = i;
      break;
    }
  }
  let authority: string = rest.substring(0, end);
  const at: number = authority.lastIndexOf('@');
  if (at >= 0) {
    authority = authority.substring(at + 1);
  }
  if (authority.startsWith('[')) {
    const close: number = authority.indexOf(']');
    return close > 0 ? authority.substring(1, close).toLowerCase() : '';
  }
  const colon: number = authority.lastIndexOf(':');
  return (colon >= 0 ? authority.substring(0, colon) : authority).toLowerCase();
}

/** True for loopback / RFC1918 / link-local IPv4 literals. */
function isPrivateIpv4Host(host: string): boolean {
  const parts: Array<string> = host.split('.');
  if (parts.length !== 4) {
    return false;
  }
  const octets: Array<number> = [];
  for (let i = 0; i < parts.length; i++) {
    if (parts[i].length === 0 || parts[i].length > 3) {
      return false;
    }
    const value: number = parseInt(parts[i], 10);
    if (isNaN(value) || value < 0 || value > 255) {
      return false;
    }
    octets.push(value);
  }
  const a: number = octets[0];
  const b: number = octets[1];
  if (a === 0 || a === 10 || a === 127) {
    return true;
  }
  if (a === 172 && b >= 16 && b <= 31) {
    return true;
  }
  if (a === 192 && b === 168) {
    return true;
  }
  if (a === 169 && b === 254) {
    return true;
  }
  return false;
}

/**
 * Validate a `proxy-providers` URL before it is fetched.
 *
 * Only `http://` / `https://` are allowed, and loopback / `localhost` /
 * `::1` / RFC1918 / link-local hosts are rejected so a malicious
 * subscription cannot make the device probe its own LAN or local services.
 */
export function isAllowedProviderUrl(raw: string): boolean {
  const url: string = raw.trim().toLowerCase();
  if (!url.startsWith('https://') && !url.startsWith('http://')) {
    return false;
  }
  const host: string = hostOfHttpUrl(url);
  if (host.length === 0) {
    return false;
  }
  if (host === 'localhost' || host === '::1' || host === '0.0.0.0') {
    return false;
  }
  if (isPrivateIpv4Host(host)) {
    return false;
  }
  // IPv6 unique-local / link-local literals (only for colon-bearing hosts —
  // a public hostname like `fcbarcelona.example.com` must stay allowed).
  if (host.indexOf(':') >= 0 &&
    (host.startsWith('fc') || host.startsWith('fd') || host.startsWith('fe80'))) {
    return false;
  }
  return true;
}

/** Parsed subscription content used by ConfigBuilder. */
export interface ParsedSubscriptionData {
  proxies: Array<ProxyNode>;
  groups: Array<ProxyGroup>;
  ruleProviders: Array<string>;
  rules: Array<string>;
}

export interface SubscriptionParseResult {
  ok: boolean;
  data: ParsedSubscriptionData;
  rawYaml: string;
  updateIntervalHours: number;
  error?: string;
}

/** Empty result factory (keeps call sites terse). */
function emptyData(): ParsedSubscriptionData {
  return {
    proxies: [],
    groups: [],
    ruleProviders: [],
    rules: []
  };
}

function emptyResult(): SubscriptionParseResult {
  return {
    ok: false,
    data: emptyData(),
    rawYaml: '',
    updateIntervalHours: 0
  };
}

/** Extract a scalar field value from a "- key: value" style line. */
function fieldOf(line: string, key: string): string {
  const idx: number = line.indexOf(key + ':');
  if (idx < 0) {
    return '';
  }
  let value: string = line.substring(idx + key.length + 1);
  value = value.trim();
  return yamlScalar(value);
}

function yamlScalar(value: string): string {
  if (value.startsWith('"') && value.endsWith('"')) {
    return decodeYamlString(value.substring(1, value.length - 1));
  }
  if (value.startsWith("'") && value.endsWith("'")) {
    return value.substring(1, value.length - 1);
  }
  // Strip trailing comments outside quotes (best effort, common case).
  const hashIdx: number = value.indexOf(' #');
  if (hashIdx >= 0) {
    return value.substring(0, hashIdx).trim();
  }
  return value;
}

/**
 * Decode YAML double-quoted escape sequences (\UXXXXXXXX, \uXXXX, \xXX and
 * common single-char escapes). Airport node names frequently carry flag
 * emoji as \U0001F1ED\U0001F1F0 which would otherwise display raw.
 */
function decodeYamlString(s: string): string {
  if (s.indexOf('\\') < 0) {
    return s;
  }
  let out: string = '';
  let i: number = 0;
  while (i < s.length) {
    const ch: string = s.charAt(i);
    if (ch !== '\\' || i + 1 >= s.length) {
      out += ch;
      i++;
      continue;
    }
    const esc: string = s.charAt(i + 1);
    if (esc === 'U' && i + 10 <= s.length) {
      const hex: string = s.substring(i + 2, i + 10);
      if (isHex8(hex)) {
        out += String.fromCodePoint(parseInt(hex, 16));
        i += 10;
        continue;
      }
    }
    if (esc === 'u' && i + 6 <= s.length) {
      const hex: string = s.substring(i + 2, i + 6);
      if (isHex4(hex)) {
        out += String.fromCharCode(parseInt(hex, 16));
        i += 6;
        continue;
      }
    }
    if (esc === 'x' && i + 4 <= s.length) {
      const hex: string = s.substring(i + 2, i + 4);
      if (isHexN(hex, 2)) {
        out += String.fromCharCode(parseInt(hex, 16));
        i += 4;
        continue;
      }
    }
    if (esc === 'n') {
      out += '\n';
      i += 2;
      continue;
    }
    if (esc === 't') {
      out += '\t';
      i += 2;
      continue;
    }
    if (esc === 'r') {
      out += '\r';
      i += 2;
      continue;
    }
    if (esc === '0') {
      out += '\0';
      i += 2;
      continue;
    }
    if (esc === '"' || esc === '\\' || esc === '/') {
      out += esc;
      i += 2;
      continue;
    }
    out += '\\' + esc;
    i += 2;
  }
  return out;
}

function isHexDigit(c: string): boolean {
  return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
}

function isHexN(s: string, n: number): boolean {
  if (s.length !== n) {
    return false;
  }
  for (let i = 0; i < s.length; i++) {
    if (!isHexDigit(s.charAt(i))) {
      return false;
    }
  }
  return true;
}

function isHex4(s: string): boolean {
  return isHexN(s, 4);
}

function isHex8(s: string): boolean {
  return isHexN(s, 8);
}

/** Count leading spaces of a line. */
function indentOf(line: string): number {
  let i: number = 0;
  while (i < line.length && line.charAt(i) === ' ') {
    i++;
  }
  return i;
}

/** Split a YAML list segment ("- ..." items) into blocks of raw lines. */
function splitYamlList(lines: Array<string>): Array<Array<string>> {
  const blocks: Array<Array<string>> = [];
  let cur: Array<string> = [];
  let itemIndent: number = -1;
  for (let i = 0; i < lines.length; i++) {
    const line: string = lines[i];
    if (line.trim().length === 0) {
      continue;
    }
    const ind: number = indentOf(line);
    const isItemStart: boolean = line.trim().startsWith('- ');
    if (isItemStart && (itemIndent < 0 || ind === itemIndent)) {
      if (itemIndent < 0) {
        itemIndent = ind;
      }
      if (cur.length > 0) {
        blocks.push(cur);
      }
      cur = [line];
    } else if (cur.length > 0) {
      cur.push(line);
    }
  }
  if (cur.length > 0) {
    blocks.push(cur);
  }
  return blocks;
}

/**
 * Shift a whole block left to base indent 0, PRESERVING internal relative
 * indentation (this is what keeps nested keys like reality-opts intact).
 */
function normalizeBlock(block: Array<string>): Array<string> {
  if (block.length === 0) {
    return [];
  }
  const base: number = indentOf(block[0]);
  const out: Array<string> = [];
  for (let i = 0; i < block.length; i++) {
    const line: string = block[i];
    if (line.length <= base) {
      out.push(line.trim());
    } else {
      out.push(line.substring(base));
    }
  }
  return out;
}

/** Slice all lines under a top-level key until the next top-level key. */
function sliceTopLevel(yaml: string, key: string): Array<string> {
  const lines: Array<string> = yaml.split('\n');
  const out: Array<string> = [];
  let inside: boolean = false;
  for (let i = 0; i < lines.length; i++) {
    const line: string = lines[i];
    const trimmed: string = line.trim();
    if (!inside) {
      if (trimmed === key + ':' || trimmed === key + ':') {
        inside = true;
      } else if (trimmed.startsWith(key + ':') &&
        (trimmed.length === key.length + 1 || trimmed.charAt(key.length + 1) === ' ')) {
        inside = true;
      }
      continue;
    }
    if (trimmed.length > 0 && !line.startsWith(' ') && !line.startsWith('-') && !line.startsWith('#')) {
      break;
    }
    out.push(line);
  }
  return out;
}

/** Fetch a URL as text with subscription-friendly headers. */
async function httpGetText(url: string, intervalOut: IntervalBox): Promise<string> {
  const req = http.createHttp();
  try {
    const resp = await req.request(url, {
      method: http.RequestMethod.GET,
      header: {
        'User-Agent': 'clash-verge/v2.0.0',
        'Accept': 'text/yaml,application/yaml,*/*'
      },
      connectTimeout: 15000,
      readTimeout: 20000,
      expectDataType: http.HttpDataType.STRING,
      usingProxy: false
    });
    if (resp.responseCode !== 200) {
      throw new Error('HTTP ' + resp.responseCode.toString());
    }
    intervalOut.hours = intervalFromHeaders(resp.header);
    const result: string | Object = resp.result;
    return typeof result === 'string' ? result : JSON.stringify(result);
  } finally {
    req.destroy();
  }
}

/**
 * profile-update-interval response header -> hours (0 = not declared).
 * Header names vary in casing across providers; compare lowercased.
 */
function intervalFromHeaders(header: Object): number {
  if (header === undefined || header === null) {
    return 0;
  }
  try {
    const map: Record<string, string> = header as Record<string, string>;
    const keys: Array<string> = Object.keys(map);
    for (let i = 0; i < keys.length; i++) {
      if (keys[i].toLowerCase() === 'profile-update-interval') {
        const hours: number = Number(map[keys[i]]);
        return !isNaN(hours) && hours > 0 ? hours : 0;
      }
    }
  } catch (err) {
    // Malformed header object: treat as "not declared".
  }
  return 0;
}

/** Map node type -> region tier placeholder (real classification is Phase 1D/1B work). */
function defaultTierForType(nodeType: string): RegionTier {
  return RegionTier.UNKNOWN;
}

/** Mutable box so httpGetText can report the interval header. */
class IntervalBox {
  hours: number = 0;
}

export class SubscriptionLoader {
  /** Fetch a subscription URL, normalize (2-pass providers), and parse. */
  static async fetchAndParse(url: string): Promise<SubscriptionParseResult> {
    const failed: SubscriptionParseResult = emptyResult();
    const trimmedUrl: string = url.trim();
    if (trimmedUrl.length === 0) {
      failed.error = 'subscription url is empty';
      return failed;
    }
    let body: string = '';
    const interval: IntervalBox = new IntervalBox();
    try {
      body = await httpGetText(trimmedUrl, interval);
    } catch (err) {
      failed.error = 'fetch failed: ' + (err instanceof Error ? err.message : JSON.stringify(err));
      return failed;
    }
    if (body.length === 0) {
      failed.error = 'subscription body is empty';
      return failed;
    }
    if (body.length > MAX_SUBSCRIPTION_BODY_BYTES) {
      failed.error = 'subscription body exceeds the 8 MB limit';
      return failed;
    }
    const result: SubscriptionParseResult =
      await SubscriptionLoader.normalizeAndParse(body);
    result.updateIntervalHours = interval.hours;
    return result;
  }

  /**
   * Parse DIRECTLY PASTED text (YAML, Base64, or URI list) — identical
   * normalization as remote fetch, no network involved.
   */
  static async parsePasted(text: string): Promise<SubscriptionParseResult> {
    const failed: SubscriptionParseResult = emptyResult();
    if (text.trim().length === 0) {
      failed.error = 'pasted content is empty';
      return failed;
    }
    return SubscriptionLoader.normalizeAndParse(text);
  }

  /** Shared normalize (incl. proxy-providers 2-pass) + parse pipeline. */
  private static async normalizeAndParse(body: string): Promise<SubscriptionParseResult> {
    const failed: SubscriptionParseResult = emptyResult();
    let yamlText: string = '';
    try {
      const input: NormalizeInput = { body: body, providers: [] };
      let normalized: NormalizeResult =
        JSON.parse(MihomoCore.normalizeSubscription(JSON.stringify(input))) as NormalizeResult;
      if (normalized === undefined || normalized === null) {
        failed.error = 'normalizer returned empty result';
        return failed;
      }
      if (!normalized.ok) {
        failed.error = normalized.error !== undefined ? normalized.error : 'subscription format invalid';
        return failed;
      }
      // 2-pass: the normalizer may report proxy-providers that need fetching.
      if (normalized.providers.length > MAX_PROXY_PROVIDERS) {
        failed.error = 'subscription declares more than 16 proxy-providers';
        return failed;
      }
      for (let i = 0; i < normalized.providers.length; i++) {
        const provider: ProviderRequest = normalized.providers[i];
        if (!isAllowedProviderUrl(provider.url)) {
          // SSRF guard: never fetch loopback / LAN / non-http provider URLs.
          failed.error = 'proxy-provider url rejected (must be public http/https)';
          return failed;
        }
        const providerInterval: IntervalBox = new IntervalBox();
        let providerBody: string = '';
        try {
          providerBody = await httpGetText(provider.url, providerInterval);
        } catch (err) {
          failed.error = 'proxy-provider fetch failed: ' +
            (err instanceof Error ? err.message : JSON.stringify(err));
          return failed;
        }
        if (providerBody.length > MAX_SUBSCRIPTION_BODY_BYTES) {
          failed.error = 'proxy-provider body exceeds the 8 MB limit';
          return failed;
        }
        input.providers.push({
          name: provider.name,
          body: providerBody
        });
      }
      if (input.providers.length > 0) {
        normalized =
          JSON.parse(MihomoCore.normalizeSubscription(JSON.stringify(input))) as NormalizeResult;
        if (!normalized.ok || normalized.yaml.length === 0 || normalized.providers.length > 0) {
          failed.error = normalized.error !== undefined ? normalized.error : 'proxy-providers incomplete';
          return failed;
        }
      }
      yamlText = normalized.yaml;
    } catch (err) {
      failed.error = 'normalize failed: ' +
        (err instanceof Error ? err.message : JSON.stringify(err));
      return failed;
    }
    const parsed: ParsedSubscriptionData = SubscriptionLoader.parseYaml(yamlText);
    if (parsed.proxies.length === 0) {
      failed.error = 'no nodes parsed from subscription';
      return failed;
    }
    return {
      ok: true,
      data: parsed,
      rawYaml: yamlText,
      updateIntervalHours: 0
    };
  }

  /** Parse final mihomo YAML into the strict ParsedSubscriptionData model. */
  static parseYaml(yaml: string): ParsedSubscriptionData {
    const proxies: Array<ProxyNode> = SubscriptionLoader.parseProxies(yaml);
    const groups: Array<ProxyGroup> = SubscriptionLoader.parseGroups(yaml);
    const ruleProviders: Array<string> = SubscriptionLoader.parseRuleProviders(yaml);
    const rules: Array<string> = SubscriptionLoader.parseRules(yaml);
    return {
      proxies: proxies,
      groups: groups,
      ruleProviders: ruleProviders,
      rules: rules
    };
  }

  /** Parse the `proxies:` section into strict ProxyNode models. */
  static parseProxies(yaml: string): Array<ProxyNode> {
    const seg: Array<string> = sliceTopLevel(yaml, 'proxies');
    const blocks: Array<Array<string>> = splitYamlList(seg);
    const nodes: Array<ProxyNode> = [];
    for (let i = 0; i < blocks.length; i++) {
      const norm: Array<string> = normalizeBlock(blocks[i]);
      let name: string = fieldOf(norm[0], 'name');
      let type: string = fieldOf(norm[0], 'type');
      let server: string = fieldOf(norm[0], 'server');
      let port: string = fieldOf(norm[0], 'port');
      for (let k = 1; k < norm.length; k++) {
        const ln: string = norm[k];
        if (indentOf(ln) !== 2) {
          continue;
        }
        if (name.length === 0) {
          const nm: string = fieldOf(ln, 'name');
          if (nm.length > 0) {
            name = nm;
          }
        }
        if (type.length === 0) {
          const tp: string = fieldOf(ln, 'type');
          if (tp.length > 0) {
            type = tp;
          }
        }
        if (server.length === 0) {
          const sv: string = fieldOf(ln, 'server');
          if (sv.length > 0) {
            server = sv;
          }
        }
        if (port.length === 0) {
          const pt: string = fieldOf(ln, 'port');
          if (pt.length > 0) {
            port = pt;
          }
        }
      }
      if (name.length === 0) {
        continue;
      }
      const portNum: number = parseInt(port, 10);
      const lines: Array<string> = norm;
      const node: ProxyNode = {
        name: name,
        type: type.length > 0 ? type : 'unknown',
        server: server,
        port: !isNaN(portNum) && portNum > 0 ? portNum : 0,
        lines: lines,
        airport: '',
        regionCode: '',
        regionLabel: '',
        regionTier: defaultTierForType(type),
        isNativeTag: false,
        delayMs: 0,
        alive: true
      };
      nodes.push(node);
    }
    return nodes;
  }

  /** Parse the `proxy-groups:` section into strict ProxyGroup models. */
  static parseGroups(yaml: string): Array<ProxyGroup> {
    const seg: Array<string> = sliceTopLevel(yaml, 'proxy-groups');
    const blocks: Array<Array<string>> = splitYamlList(seg);
    const groups: Array<ProxyGroup> = [];
    for (let i = 0; i < blocks.length; i++) {
      const norm: Array<string> = normalizeBlock(blocks[i]);
      let name: string = fieldOf(norm[0], 'name');
      let type: string = fieldOf(norm[0], 'type');
      const proxies: Array<string> = [];
      let proxiesKeyIndent: number = -1;
      let baseIndent: number = -1;
      for (let k = 0; k < norm.length; k++) {
        const ln: string = norm[k];
        const t: string = ln.trim();
        if (t.length === 0) {
          continue;
        }
        const ind: number = indentOf(ln);
        // Inside a `proxies:` list: accept items at OR deeper than the key.
        // Go yaml.v3 (MihomoNormalizeSubscription) emits zero-indent lists:
        //   proxies:
        //   - NodeA
        // so `ind === keyIndent` is a valid member, not the next key. Any
        // non-list line closes the list.
        if (proxiesKeyIndent >= 0) {
          if (t.startsWith('- ') || t === '-') {
            if (ind >= proxiesKeyIndent) {
              if (t.startsWith('- ')) {
                if (baseIndent < 0) {
                  baseIndent = ind;
                }
                if (ind === baseIndent) {
                  const v: string = yamlScalar(t.substring(2).trim());
                  if (v.length > 0) {
                    proxies.push(v);
                  }
                }
              }
              continue;
            }
          }
          proxiesKeyIndent = -1;
        }
        if (ind === 2) {
          if (name.length === 0) {
            const nm: string = fieldOf(ln, 'name');
            if (nm.length > 0) {
              name = nm;
            }
          }
          if (type.length === 0) {
            const tp: string = fieldOf(ln, 'type');
            if (tp.length > 0) {
              type = tp;
            }
          }
          if (t.startsWith('proxies:')) {
            proxiesKeyIndent = ind;
            continue;
          }
        }
      }
      if (name.length > 0) {
        const group: ProxyGroup = {
          name: name,
          type: type.length > 0 ? type : 'select',
          members: proxies,
          now: ''
        };
        groups.push(group);
      }
    }
    return groups;
  }

  /**
   * Parse the `rule-providers:` section as raw lines (normalized to base 0).
   * Raw preservation matters: rules referencing RULE-SET,<name> require the
   * provider definitions to reach the kernel verbatim.
   */
  static parseRuleProviders(yaml: string): Array<string> {
    const lines: Array<string> = yaml.split('\n');
    const out: Array<string> = [];
    let inside: boolean = false;
    let baseIndent: number = -1;
    for (let i = 0; i < lines.length; i++) {
      const line: string = lines[i];
      const t: string = line.trim();
      if (!inside) {
        if (t.startsWith('rule-providers:')) {
          inside = true;
        }
        continue;
      }
      if (t.length > 0 && !line.startsWith(' ') && !t.startsWith('#')) {
        break;
      }
      if (t.length === 0) {
        continue;
      }
      const ind: number = indentOf(line);
      if (baseIndent < 0) {
        baseIndent = ind;
      }
      out.push(ind >= baseIndent ? line.substring(baseIndent) : t);
    }
    return out;
  }

  /** Parse the `rules:` section into raw rule strings. */
  static parseRules(yaml: string): Array<string> {
    const seg: Array<string> = sliceTopLevel(yaml, 'rules');
    const rules: Array<string> = [];
    for (let i = 0; i < seg.length; i++) {
      const t: string = seg[i].trim();
      if (t.startsWith('- ')) {
        const v: string = yamlScalar(t.substring(2).trim());
        if (v.length > 0) {
          rules.push(v);
        }
      }
    }
    return rules;
  }
}
