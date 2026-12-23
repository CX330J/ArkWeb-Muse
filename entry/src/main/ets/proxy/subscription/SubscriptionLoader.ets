/**
 * SubscriptionLoader.ets — subscription download + parse into strict models.
 *
 * Pipeline (mirrors the vetted ArkWeb-ChatGPT implementation, generalized):
 *  1. HTTP GET the subscription (User-Agent: clash-verge/v2.0.0,
 *     routed through the validated process-owned egress barrier).
 *  2. Hand the raw body to MihomoCore.normalizeSubscriptionAsync, which accepts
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
import type { MihomoNativeApi } from 'libmihomo.so';
import { MihomoCore } from '../core/MihomoCore';
import {
  ProxyNode,
  ProxyGroup,
  RegionMatch
} from '../../contracts/ProxyContracts';
import { classifyNodeRegion } from '../filter/RegionDict';
import {
  isNativeOrResidentialTag,
  parseIspTag,
  parseMultiplier
} from '../filter/FilterEngine';
import { isInfoOrJunkText, q } from '../config/ConfigBuilder';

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
const MAX_SUBSCRIPTION_REDIRECTS: number = 5;

/** Parser ceilings prevent hostile YAML from creating unbounded model arrays. */
export const MAX_PARSED_PROXY_NODES: number = 5000;
export const MAX_PARSED_PROXY_GROUPS: number = 1000;

function utf8ByteLength(value: string): number {
  if (value.length > MAX_SUBSCRIPTION_BODY_BYTES) { return MAX_SUBSCRIPTION_BODY_BYTES + 1; }
  let bytes: number = 0;
  for (let i = 0; i < value.length; i++) {
    const code: number = value.charCodeAt(i);
    if (code < 0x80) {
      bytes++;
    } else if (code < 0x800) {
      bytes += 2;
    } else if (code >= 0xD800 && code <= 0xDBFF && i + 1 < value.length &&
      value.charCodeAt(i + 1) >= 0xDC00 && value.charCodeAt(i + 1) <= 0xDFFF) {
      bytes += 4;
      i++;
    } else {
      bytes += 3;
    }
    if (bytes > MAX_SUBSCRIPTION_BODY_BYTES) {
      return bytes;
    }
  }
  return bytes;
}

// UTF-8 needs at most three bytes per UTF-16 code unit. Normal small
// subscriptions can skip a full byte-count scan at each public entry point.
function exceedsSubscriptionLimit(value: string): boolean {
  return value.length > Math.floor(MAX_SUBSCRIPTION_BODY_BYTES / 3) &&
    utf8ByteLength(value) > MAX_SUBSCRIPTION_BODY_BYTES;
}

/** Shared ingress cleanup for native, fallback and cached YAML parsing. */
function normalizeSubscriptionBody(body: string): string {
  return body.replace(/^\uFEFF/, '').replace(/\r\n?/g, '\n');
}

/** Stable diagnostics without including remote body text or credentials. */
function subscriptionBodyError(body: string): string {
  if (body.trim().length === 0) { return 'subscription body is empty'; }
  const prefix: string = body.trimStart().substring(0, 1024).toLowerCase();
  if (prefix.startsWith('<') && /<(?:!doctype\s+html|html\b|head\b|body\b)/.test(prefix)) {
    return 'subscription response is HTML (login or block page)';
  }
  return '';
}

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
  // Some HTTP parsers treat a backslash before userinfo as a path separator.
  if (/[\\\x00-\x20\x7f]/.test(authority)) { return ''; }
  const at: number = authority.lastIndexOf('@');
  if (at >= 0) {
    authority = authority.substring(at + 1);
  }
  const bracketed: boolean = authority.startsWith('[');
  const close: number = bracketed ? authority.indexOf(']') : -1;
  if (bracketed && close < 2) { return ''; }
  const endHost: number = bracketed ? close + 1 : authority.indexOf(':');
  if (endHost >= 0 && endHost < authority.length) {
    const suffix: string = authority.substring(endHost);
    if (!/^:\d+$/.test(suffix) || Number(suffix.substring(1)) > 65535) { return ''; }
  }
  if (bracketed) {
    const literal: string = authority.substring(1, close);
    return literal.includes(':') ? literal : '';
  }
  const host: string = endHost < 0 ? authority : authority.substring(0, endHost);
  const decoded: string = decodeUriText(host).normalize('NFKC').toLowerCase();
  if (/[\s\x00-\x1f\x7f%:@/\\?#\[\]]/.test(decoded)) { return ''; }
  return decoded.replace(/[\u3002\uff61]/g, '.').replace(/\.+$/, '');
}

/** Strict decimal octets, shared with the IPv6 dotted tail. */
function parseIpv4Literal(host: string): Array<number> | null {
  const parts: Array<string> = host.split('.');
  if (parts.length !== 4) {
    return null;
  }
  const octets: Array<number> = [];
  for (let i = 0; i < parts.length; i++) {
    if (!/^(0|[1-9]\d{0,2})$/.test(parts[i])) {
      return null;
    }
    const value: number = Number(parts[i]);
    if (value > 255) { return null; }
    octets.push(value);
  }
  return octets;
}

function isPrivateIpv4Prefix(a: number, b: number): boolean {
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

/** Expand one optional :: and convert a dotted tail before checking prefixes. */
function isAllowedProviderIpv6(host: string): boolean {
  if (host.length > 45) { return false; }
  let literal: string = host;
  if (host.includes('.')) {
    const start: number = host.lastIndexOf(':') + 1;
    const bytes: Array<number> | null = parseIpv4Literal(host.substring(start));
    if (bytes === null) { return false; }
    literal = host.substring(0, start) + (bytes[0] * 256 + bytes[1]).toString(16) + ':' +
      (bytes[2] * 256 + bytes[3]).toString(16);
  }
  const sides: Array<string> = literal.split('::');
  if (sides.length > 2) { return false; }
  const parts: Array<string> = sides[0].length > 0 ? sides[0].split(':') : [];
  if (sides.length === 2) {
    const tail: Array<string> = sides[1].length > 0 ? sides[1].split(':') : [];
    if (parts.length + tail.length >= 8) { return false; }
    while (parts.length + tail.length < 8) { parts.push('0'); }
    for (const part of tail) { parts.push(part); }
  }
  if (parts.length !== 8) { return false; }
  const words: Array<number> = [];
  for (const part of parts) {
    if (!/^[0-9a-f]{1,4}$/.test(part)) { return false; }
    words.push(parseInt(part, 16));
  }
  // fc00::/7 and fe80::/10, including all link-local first-word variants.
  if ((words[0] & 0xfe00) === 0xfc00 || (words[0] & 0xffc0) === 0xfe80) { return false; }
  for (let i = 0; i < 5; i++) {
    if (words[i] !== 0) { return true; }
  }
  // ::/96 includes unspecified and loopback. For mapped addresses use the
  // same policy as the plain IPv4 form, regardless of the tail spelling.
  if (words[5] === 0) { return false; }
  return words[5] !== 0xffff || !isPrivateIpv4Prefix(words[6] >> 8, words[6] & 255);
}

/**
 * Validate a `proxy-providers` URL before it is fetched.
 *
 * Only `http://` / `https://` are allowed, and loopback / `localhost` /
 * `::1` / RFC1918 / link-local hosts are rejected so a malicious
 * subscription cannot make the device probe its own LAN or local services.
 * Non-canonical numeric hosts (integer / hex / short / octal IPv4) and
 * private IPv4-mapped IPv6 literals are rejected too.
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
  if (host === 'localhost' || host.endsWith('.localhost')) {
    return false;
  }
  if (host.includes(':')) { return isAllowedProviderIpv6(host); }
  // Reject ambiguous numeric forms (integer, hex, octal and short IPv4).
  if (/^(?:0x[0-9a-f]+|\d+)(?:\.(?:0x[0-9a-f]+|\d+))*$/.test(host)) {
    const bytes: Array<number> | null = parseIpv4Literal(host);
    return bytes !== null && !isPrivateIpv4Prefix(bytes[0], bytes[1]);
  }
  return !host.startsWith('.') && !host.includes('..');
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

// ---------------------------------------------------------------------------
// Pure-TS subscription normalization fallback
//
// The native Go normalizer (MihomoCore.normalizeSubscriptionAsync) is the primary
// path, but it is unavailable when libmihomo.so failed to load (x86_64
// emulator, stripped HAP, temporary NAPI fault). This fallback keeps standard
// Clash subscriptions importable in that state:
//   * Clash / mihomo YAML (`proxies:` key) passes through untouched;
//   * Base64-wrapped YAML or URI lists are decoded (RFC 4648, URL-safe too)
//     with a PURE-ARKTS decoder — util.Base64Helper is a no-op stub in the
//     local unit-test runtime and cannot be relied on;
//   * V2Ray URI lists (`ss://`, `vmess://`, `vless://`, `trojan://`) are
//     synthesized into canonical mihomo `proxies:` blocks.
// The returned YAML is always parsed by the same strict `parseYaml` pipeline,
// so the 8 MB cap, reserved-builtin block, structural junk filter and group
// sanitation apply identically to native and fallback output.
// ---------------------------------------------------------------------------

/** Result of the pure-TS normalization fallback. */
export interface FallbackNormalizationResult {
  ok: boolean;
  yaml: string;
  error: string;
}

/** Mutable cursor-free flag pair for the quote-aware flow parsers. */
interface FlowSplitState {
  inDouble: boolean;
  inSingle: boolean;
}

/** Parsed V2Ray-style URI (scheme already stripped). */
interface ParsedProxyUri {
  ok: boolean;
  userInfo: string;
  host: string;
  port: number;
  query: string;
  name: string;
}

/** Flattened query string (`k=v&k2=v2`, values percent-decoded). */
interface UriQuery {
  keys: Array<string>;
  values: Array<string>;
}

type VmessJsonValue = string | number | boolean | null;

/** Subset of the v2rayN `vmess://` JSON payload used by the emitter. */
interface VmessJson {
  v?: VmessJsonValue;
  ps?: VmessJsonValue;
  add?: VmessJsonValue;
  port?: VmessJsonValue;
  id?: VmessJsonValue;
  aid?: VmessJsonValue;
  net?: VmessJsonValue;
  host?: VmessJsonValue;
  path?: VmessJsonValue;
  tls?: VmessJsonValue;
  scy?: VmessJsonValue;
  sni?: VmessJsonValue;
  alpn?: VmessJsonValue;
  type?: VmessJsonValue;
  serviceName?: VmessJsonValue;
  pbk?: VmessJsonValue;
  sid?: VmessJsonValue;
  fp?: VmessJsonValue;
  spx?: VmessJsonValue;
}

function vmessJsonString(value: VmessJsonValue | undefined): string {
  if (value === undefined || value === null) { return ''; }
  if (typeof value === 'string') { return value; }
  if (typeof value === 'number' || typeof value === 'boolean') { return value.toString(); }
  return '';
}

const SAFE_PROXY_TYPES: Array<string> = [
  'ss', 'ssr', 'vmess', 'vless', 'trojan', 'hysteria', 'hysteria2', 'tuic', 'wireguard',
  'anytls', 'snell', 'mieru', 'socks5', 'http', 'ssh'
];

function isSafeProxyType(type: string): boolean {
  return SAFE_PROXY_TYPES.indexOf(type.trim().toLowerCase()) >= 0;
}

/** Builtin outbound names that must never be imported as proxy nodes. */
function isReservedBuiltinNodeName(name: string): boolean {
  const upper: string = name.trim().toUpperCase();
  return upper === 'DIRECT' || upper === 'REJECT' || upper === 'REJECT-DROP' ||
    upper === 'PASS' || upper === 'COMPATIBLE' || upper === 'GLOBAL';
}

/**
 * Group members that would resolve to a real-IP or non-routing builtin.
 * REJECT / REJECT-DROP stay legal (fail-closed targets); DIRECT / PASS /
 * GLOBAL / COMPATIBLE never may (they can expose the device IP).
 */
function isBlockedGroupMember(name: string): boolean {
  const upper: string = name.trim().toUpperCase();
  return upper === 'DIRECT' || upper === 'PASS' || upper === 'COMPATIBLE' ||
    upper === 'GLOBAL';
}

/** Loopback / placeholder servers that can never carry a working proxy. */
function isPlaceholderServer(server: string): boolean {
  const lower: string = server.trim().toLowerCase();
  return lower === '127.0.0.1' || lower === 'localhost' || lower === '0.0.0.0' ||
    lower === '::1' || lower === 'example.com';
}

/** True when a parsed node has a usable TCP endpoint. */
function isRoutableNode(server: string, port: number): boolean {
  return server.trim().length > 0 && !isPlaceholderServer(server) &&
    port > 0 && port <= 65535;
}

/** Percent-decode a URI component (identity on malformed escapes). */
function decodeUriText(value: string): string {
  try {
    return decodeURIComponent(value);
  } catch (err) {
    return value;
  }
}

/** Base64 alphabet character value (-1 when not a base64 char). */
function base64Value(ch: string): number {
  return 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'.indexOf(ch);
}

/** Pure UTF-8 byte decode ('' on invalid sequences). */
function utf8DecodeBytes(bytes: Uint8Array, byteLength: number): string {
  let out: string = '';
  let i: number = 0;
  while (i < byteLength) {
    const b0: number = bytes[i];
    if (b0 < 0x80) {
      out += String.fromCharCode(b0);
      i++;
      continue;
    }
    let cp: number = -1;
    let extra: number = 0;
    if (b0 >= 0xC2 && b0 <= 0xDF) {
      cp = b0 & 0x1F;
      extra = 1;
    } else if (b0 >= 0xE0 && b0 <= 0xEF) {
      cp = b0 & 0x0F;
      extra = 2;
    } else if (b0 >= 0xF0 && b0 <= 0xF4) {
      cp = b0 & 0x07;
      extra = 3;
    } else {
      return '';
    }
    if (i + extra >= byteLength) {
      return '';
    }
    for (let k = 1; k <= extra; k++) {
      const b: number = bytes[i + k];
      if ((b & 0xC0) !== 0x80) {
        return '';
      }
      cp = (cp << 6) | (b & 0x3F);
    }
    if ((extra === 1 && cp < 0x80) || (extra === 2 && cp < 0x800) ||
      (extra === 3 && cp < 0x10000) || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF)) {
      return '';
    }
    out += String.fromCodePoint(cp);
    i += extra + 1;
  }
  return out;
}

/**
 * Decode a Base64 payload (standard or URL-safe, padding optional) into a
 * UTF-8 string. Returns '' whenever the input is not valid Base64 or the
 * decoded bytes are not valid UTF-8, so a plain YAML/URI body is never
 * mistaken for a base64 blob.
 */
function base64DecodeText(input: string): string {
  let text: string = '';
  for (let i = 0; i < input.length; i++) {
    const ch: string = input.charAt(i);
    if (ch === ' ' || ch === '\t' || ch === '\n' || ch === '\r') {
      continue;
    }
    if (ch === '-') {
      text += '+';
    } else if (ch === '_') {
      text += '/';
    } else {
      text += ch;
    }
  }
  if (text.length === 0 || text.length % 4 === 1 ||
    !/^[A-Za-z0-9+/]+={0,2}$/.test(text) || (text.includes('=') && text.length % 4 !== 0)) {
    return '';
  }
  while (text.length % 4 !== 0) {
    text += '=';
  }
  for (let i = 0; i < text.length; i++) {
    const ch: string = text.charAt(i);
    if (ch !== '=' && base64Value(ch) < 0) {
      return '';
    }
    // Padding is only legal in the final two quad positions.
    if (ch === '=' && i < text.length - 2) {
      return '';
    }
  }
  // Pre-sized byte buffer: at most 3 bytes per 4 base64 characters. A typed
  // array avoids the ~8x overhead of a boxed Array<number> on an 8 MB payload.
  const bytes: Uint8Array = new Uint8Array(Math.floor(text.length / 4) * 3);
  let byteLength: number = 0;
  for (let i = 0; i < text.length; i += 4) {
    const ch2: string = text.charAt(i + 2);
    const ch3: string = text.charAt(i + 3);
    const c0: number = base64Value(text.charAt(i));
    const c1: number = base64Value(text.charAt(i + 1));
    const c2: number = ch2 === '=' ? 0 : base64Value(ch2);
    const c3: number = ch3 === '=' ? 0 : base64Value(ch3);
    if (c0 < 0 || c1 < 0 || c2 < 0 || c3 < 0) {
      return '';
    }
    if ((ch2 === '=' && (c1 & 15) !== 0) || (ch3 === '=' && (c2 & 3) !== 0)) {
      return '';
    }
    bytes[byteLength] = ((c0 << 2) | (c1 >> 4)) & 0xFF;
    byteLength++;
    if (ch2 !== '=') {
      bytes[byteLength] = (((c1 & 15) << 4) | (c2 >> 2)) & 0xFF;
      byteLength++;
    }
    if (ch3 !== '=') {
      bytes[byteLength] = (((c2 & 3) << 6) | c3) & 0xFF;
      byteLength++;
    }
  }
  return utf8DecodeBytes(bytes, byteLength);
}

/**
 * Split a flow-style YAML body (`a, "b, c", d`) on TOP-LEVEL commas.
 * Preserve quoted scalars and nested collections. An invalid or incomplete
 * flow body must not become a partially usable proxy or group member list.
 */
function splitFlowTopLevel(body: string): Array<string> {
  const out: Array<string> = [];
  let current: string = '';
  const state: FlowSplitState = { inDouble: false, inSingle: false };
  const nesting: Array<string> = [];
  let canStartQuote: boolean = true;
  let i: number = 0;
  while (i < body.length) {
    const ch: string = body.charAt(i);
    if (state.inDouble) {
      if (ch === '\\' && i + 1 < body.length) {
        current += ch + body.charAt(i + 1);
        i += 2;
        continue;
      }
      if (ch === '"') {
        state.inDouble = false;
      }
      current += ch;
      i++;
      continue;
    }
    if (state.inSingle) {
      if (ch === '\'') {
        if (i + 1 < body.length && body.charAt(i + 1) === '\'') {
          current += '\'\'';
          i += 2;
          continue;
        }
        state.inSingle = false;
      }
      current += ch;
      i++;
      continue;
    }
    if (ch === '"' && canStartQuote) {
      state.inDouble = true;
      canStartQuote = false;
      current += ch;
      i++;
      continue;
    }
    if (ch === '\'' && canStartQuote) {
      state.inSingle = true;
      canStartQuote = false;
      current += ch;
      i++;
      continue;
    }
    if (ch === '[' || ch === '{') {
      nesting.push(ch);
      canStartQuote = true;
    } else if (ch === ']' || ch === '}') {
      const expected: string = ch === ']' ? '[' : '{';
      if (nesting.length === 0 || nesting[nesting.length - 1] !== expected) {
        return [];
      }
      nesting.pop();
      canStartQuote = false;
    } else if (ch === ',') {
      if (nesting.length === 0) {
        const entry: string = current.trim();
        if (entry.length === 0) {
          return [];
        }
        out.push(entry);
        current = '';
        canStartQuote = true;
        i++;
        continue;
      }
      canStartQuote = true;
    } else if (ch === ':') {
      const next: string = body.charAt(i + 1);
      canStartQuote = next === '' || next === ' ' || next === '\t' ||
        next === '"' || next === '\'' || next === '[' || next === '{';
    } else if (ch !== ' ' && ch !== '\t') {
      canStartQuote = false;
    }
    current += ch;
    i++;
  }
  if (state.inDouble || state.inSingle || nesting.length > 0) {
    return [];
  }
  if (current.trim().length > 0) {
    out.push(current.trim());
  }
  return out;
}

/** Index of the first `:` outside quotes (-1 when absent). */
function findFlowColon(entry: string): number {
  const state: FlowSplitState = { inDouble: false, inSingle: false };
  for (let i = 0; i < entry.length; i++) {
    const ch: string = entry.charAt(i);
    if (state.inDouble) {
      if (ch === '\\') {
        i++;
      } else if (ch === '"') {
        state.inDouble = false;
      }
      continue;
    }
    if (state.inSingle) {
      if (ch === '\'') {
        state.inSingle = false;
      }
      continue;
    }
    if (ch === '"') {
      state.inDouble = true;
      continue;
    }
    if (ch === '\'') {
      state.inSingle = true;
      continue;
    }
    if (ch === ':') {
      return i;
    }
  }
  return -1;
}

/**
 * Convert one inline flow mapping (`{name: A, type: ss, server: h, port: 443}`)
 * into a canonical block item so the same field extraction / re-emission
 * pipeline handles both YAML shapes. Returns null when the line is not a
 * single flow mapping.
 */
function flowMappingToBlock(line: string): Array<string> | null {
  const trimmed: string = line.trim();
  if (!trimmed.startsWith('- {') || !trimmed.endsWith('}')) {
    return null;
  }
  const body: string = trimmed.substring(3, trimmed.length - 1);
  const entries: Array<string> = splitFlowTopLevel(body);
  const out: Array<string> = [];
  for (let i = 0; i < entries.length; i++) {
    const entry: string = entries[i];
    const colon: number = findFlowColon(entry);
    if (colon <= 0) {
      return null;
    }
    const key: string = entry.substring(0, colon).trim();
    const value: string = entry.substring(colon + 1).trim();
    if (key.length === 0) {
      return null;
    }
    out.push((out.length === 0 ? '- ' : '  ') + key + ': ' + value);
  }
  return out.length > 0 ? out : null;
}

/** Parse `k=v&k2=v2` into parallel key/value arrays (values decoded). */
function parseUriQuery(query: string): UriQuery {
  const keys: Array<string> = [];
  const values: Array<string> = [];
  if (query.length > 0) {
    const parts: Array<string> = query.split('&');
    for (let i = 0; i < parts.length; i++) {
      const part: string = parts[i];
      if (part.length === 0) {
        continue;
      }
      const eq: number = part.indexOf('=');
      if (eq < 0) {
        keys.push(decodeUriText(part));
        values.push('');
      } else {
        keys.push(decodeUriText(part.substring(0, eq)));
        values.push(decodeUriText(part.substring(eq + 1)));
      }
    }
  }
  const result: UriQuery = { keys: keys, values: values };
  return result;
}

/** First query value for a key ('' when absent). */
function queryValue(query: UriQuery, key: string): string {
  for (let i = 0; i < query.keys.length; i++) {
    if (query.keys[i] === key) {
      return query.values[i];
    }
  }
  return '';
}

/** Parse `userinfo@host:port?query#name` (scheme already stripped). */
function parseProxyUri(rest: string): ParsedProxyUri {
  let name: string = '';
  let body: string = rest;
  const hash: number = body.indexOf('#');
  if (hash >= 0) {
    name = decodeUriText(body.substring(hash + 1)).trim();
    body = body.substring(0, hash);
  }
  let query: string = '';
  const queryIdx: number = body.indexOf('?');
  if (queryIdx >= 0) {
    query = body.substring(queryIdx + 1);
    body = body.substring(0, queryIdx);
  }
  const slash: number = body.indexOf('/');
  if (slash >= 0) {
    body = body.substring(0, slash);
  }
  let userInfo: string = '';
  const at: number = body.lastIndexOf('@');
  if (at >= 0) {
    userInfo = decodeUriText(body.substring(0, at));
    body = body.substring(at + 1);
  }
  let host: string = '';
  let portText: string = '';
  if (body.startsWith('[')) {
    const close: number = body.indexOf(']');
    if (close > 0) {
      host = body.substring(1, close);
      const tail: string = body.substring(close + 1);
      portText = tail.startsWith(':') ? tail.substring(1) : tail;
    }
  } else {
    const colon: number = body.lastIndexOf(':');
    if (colon > 0) {
      host = body.substring(0, colon);
      portText = body.substring(colon + 1);
    }
  }
  const port: number = parseInt(portText, 10);
  const ok: boolean = host.trim().length > 0 && !isNaN(port) && port > 0 && port <= 65535;
  const parsed: ParsedProxyUri = {
    ok: ok,
    userInfo: userInfo,
    host: host.trim(),
    port: ok ? port : 0,
    query: query,
    name: name
  };
  return parsed;
}

/** Display name fallback: the URI fragment, else `host:port`. */
function uriDisplayName(parsed: ParsedProxyUri): string {
  if (parsed.name.length > 0) {
    return parsed.name;
  }
  return parsed.host + ':' + parsed.port.toString();
}

/** Emit a `ws-opts` block for a WebSocket transport. */
function appendWsOpts(lines: Array<string>, path: string, host: string): void {
  lines.push('  network: ws');
  lines.push('  ws-opts:');
  if (path.length > 0) {
    lines.push('    path: ' + q(path));
  }
  if (host.length > 0) {
    lines.push('    headers:');
    lines.push('      Host: ' + q(host));
  }
}

/** True for boolean-true query flags (`1` / `true`). */
function queryFlag(query: UriQuery, key: string): boolean {
  const value: string = queryValue(query, key).toLowerCase();
  return value === '1' || value === 'true';
}

function isValidBase64Url(value: string): boolean {
  return value.length >= 16 && value.length <= 128 && /^[A-Za-z0-9_-]+$/.test(value);
}

function appendTransportOpts(lines: Array<string>, network: string, path: string,
  host: string, serviceName: string, mode: string = ''): boolean {
  if (network.length === 0 || network === 'tcp') { return true; }
  if (network === 'ws') { appendWsOpts(lines, path, host); return true; }
  if (network === 'httpupgrade') {
    appendWsOpts(lines, path, host);
    lines.push('    v2ray-http-upgrade: true');
    return true;
  }
  if (network === 'xhttp' || network === 'splithttp') {
    lines.push('  network: xhttp');
    lines.push('  xhttp-opts:');
    if (path.length > 0) { lines.push('    path: ' + q(path)); }
    if (host.length > 0) { lines.push('    host: ' + q(host)); }
    if (mode.length > 0) { lines.push('    mode: ' + q(mode)); }
    return true;
  }
  if (network === 'grpc') {
    lines.push('  network: grpc');
    lines.push('  grpc-opts:');
    const service: string = serviceName.length > 0 ? serviceName : path;
    if (service.length > 0) { lines.push('    grpc-service-name: ' + q(service)); }
    return true;
  }
  if (network === 'h2') {
    lines.push('  network: h2');
    lines.push('  h2-opts:');
    if (host.length > 0) { lines.push('    host: [' + q(host) + ']'); }
    if (path.length > 0) { lines.push('    path: ' + q(path)); }
    return true;
  }
  if (network === 'http') {
    lines.push('  network: http');
    lines.push('  http-opts:');
    if (path.length > 0) { lines.push('    path: [' + q(path) + ']'); }
    if (host.length > 0) { lines.push('    headers:\n      Host: [' + q(host) + ']'); }
    return true;
  }
  return false;
}

/** Build a Shadowsocks proxy block from an `ss://` URI. */
function buildSsProxy(uri: string): Array<string> {
  const lines: Array<string> = [];
  // Fragment name first (used by both SIP002 and legacy forms).
  let rest: string = uri;
  let name: string = '';
  const hash: number = rest.indexOf('#');
  if (hash >= 0) {
    name = decodeUriText(rest.substring(hash + 1)).trim();
    rest = rest.substring(0, hash);
  }
  let queryText: string = '';
  const queryIdx: number = rest.indexOf('?');
  if (queryIdx >= 0) {
    queryText = rest.substring(queryIdx + 1);
    rest = rest.substring(0, queryIdx);
  }
  let userInfo: string = '';
  let hostPort: string = rest;
  const at: number = rest.lastIndexOf('@');
  if (at >= 0) {
    userInfo = rest.substring(0, at);
    hostPort = rest.substring(at + 1);
  } else {
    // Legacy `ss://BASE64(method:password@host:port)`.
    const decoded: string = base64DecodeText(rest);
    if (decoded.length === 0) {
      return lines;
    }
    const legacyAt: number = decoded.lastIndexOf('@');
    if (legacyAt < 0) {
      return lines;
    }
    userInfo = decoded.substring(0, legacyAt);
    hostPort = decoded.substring(legacyAt + 1);
  }
  let credentials: string = userInfo;
  if (credentials.indexOf(':') < 0) {
    credentials = base64DecodeText(credentials);
  } else {
    credentials = decodeUriText(credentials);
  }
  const credColon: number = credentials.indexOf(':');
  if (credColon <= 0) {
    return lines;
  }
  const cipher: string = credentials.substring(0, credColon);
  const password: string = credentials.substring(credColon + 1);
  const parsed: ParsedProxyUri = parseProxyUri('@' + hostPort);
  if (!parsed.ok || !isRoutableNode(parsed.host, parsed.port)) {
    return lines;
  }
  lines.push('- name: ' + q(name.length > 0 ? name : uriDisplayName(parsed)));
  lines.push('  type: ss');
  lines.push('  server: ' + q(parsed.host));
  lines.push('  port: ' + parsed.port.toString());
  lines.push('  cipher: ' + q(cipher));
  lines.push('  password: ' + q(password));
  const query: UriQuery = parseUriQuery(queryText);
  const pluginRaw: string = queryValue(query, 'plugin');
  if (pluginRaw.length > 0) {
    const semicolon: number = pluginRaw.indexOf(';');
    const suppliedName: string = (semicolon >= 0 ? pluginRaw.substring(0, semicolon) : pluginRaw)
      .trim().toLowerCase();
    const isObfsAlias: boolean = suppliedName === 'obfs-local' || suppliedName === 'simple-obfs';
    if (suppliedName !== 'v2ray-plugin' && !isObfsAlias && suppliedName !== 'gost-plugin') {
      return [];
    }
    const pluginName: string = isObfsAlias ? 'obfs' : suppliedName;
    lines.push('  plugin: ' + q(pluginName));
    lines.push('  plugin-opts:');
    const options: Array<string> = semicolon >= 0 ? pluginRaw.substring(semicolon + 1).split(';') : [];
    const seenOptionKeys: Set<string> = new Set<string>();
    let hasMode: boolean = false;
    for (let i = 0; i < options.length; i++) {
      const option: string = options[i].trim();
      if (option.length === 0) { continue; }
      const eq: number = option.indexOf('=');
      const bareFlag: boolean = eq < 0;
      const rawKey: string = bareFlag ? option : option.substring(0, eq).trim();
      let key: string = rawKey.toLowerCase();
      let value: string = bareFlag ? 'true' : option.substring(eq + 1).trim();
      if (!/^[A-Za-z][A-Za-z0-9_-]{0,31}$/.test(rawKey) || value.length === 0 ||
        /[\r\n\u0085\u2028\u2029]/.test(rawKey) || /[\r\n\u0085\u2028\u2029]/.test(value)) {
        return [];
      }
      if (isObfsAlias && key === 'obfs') { key = 'mode'; }
      if (isObfsAlias && key === 'obfs-host') { key = 'host'; }
      if (key === 'mode') {
        hasMode = true;
        if (pluginName === 'obfs') {
          value = value.toLowerCase();
          if (value !== 'tls' && value !== 'http') { return []; }
        } else if (pluginName === 'v2ray-plugin' && value.toLowerCase() !== 'websocket') {
          return [];
        }
      }
      const normalizedKey: string = key;
      if (seenOptionKeys.has(normalizedKey)) { return []; }
      seenOptionKeys.add(normalizedKey);
      const boolValue: boolean = bareFlag ||
        ((key === 'tls' || key === 'mux' || key === 'skip-cert-verify') &&
          (value.toLowerCase() === 'true' || value.toLowerCase() === 'false'));
      lines.push('    ' + key + ': ' + (boolValue ? value.toLowerCase() : q(value)));
    }
    if (pluginName === 'obfs' && !hasMode) { return []; }
    if (pluginName === 'v2ray-plugin' && !hasMode) {
      lines.push('    mode: "websocket"');
    }
  }
  lines.push('  udp: true');
  return lines;
}

/** Build a VMess proxy block from a `vmess://BASE64(JSON)` URI. */
function buildVmessProxy(uri: string): Array<string> {
  const lines: Array<string> = [];
  let rest: string = uri;
  const hash: number = rest.indexOf('#');
  if (hash >= 0) {
    rest = rest.substring(0, hash);
  }
  const decoded: string = base64DecodeText(rest);
  if (decoded.length === 0) {
    return lines;
  }
  let json: VmessJson | null = null;
  try {
    json = JSON.parse(decoded) as VmessJson | null;
  } catch (err) {
    return lines;
  }
  if (json === null || json === undefined) {
    return lines;
  }
  const portText: string = vmessJsonString(json.port);
  const port: number = /^[0-9]+$/.test(portText) ? Number(portText) : 0;
  if (!Number.isFinite(port) || !Number.isInteger(port) || port < 1 || port > 65535) { return []; }
  const rawAid: string = vmessJsonString(json.aid);
  const aidText: string = rawAid.length > 0 ? rawAid : '0';
  const aid: number = /^[0-9]+$/.test(aidText) ? Number(aidText) : -1;
  if (!Number.isFinite(aid) || !Number.isInteger(aid) || aid < 0 || aid > 65535) { return []; }
  const server: string = vmessJsonString(json.add).trim();
  const uuid: string = vmessJsonString(json.id).trim();
  if (!isRoutableNode(server, port) || uuid.length === 0) {
    return lines;
  }
  const suppliedName: string = vmessJsonString(json.ps).trim();
  const name: string = suppliedName.length > 0 ? suppliedName : server + ':' + port.toString();
  const cipher: string = vmessJsonString(json.scy);
  lines.push('- name: ' + q(name));
  lines.push('  type: vmess');
  lines.push('  server: ' + q(server));
  lines.push('  port: ' + port.toString());
  lines.push('  uuid: ' + q(uuid));
  lines.push('  alterId: ' + aid.toString());
  lines.push('  cipher: ' + q(cipher.length > 0 ? cipher : 'auto'));
  lines.push('  udp: true');
  const network: string = vmessJsonString(json.net).toLowerCase();
  const host: string = vmessJsonString(json.host);
  const path: string = vmessJsonString(json.path);
  const serviceName: string = vmessJsonString(json.serviceName);
  const transportMode: string = vmessJsonString(json.type);
  if (!appendTransportOpts(lines, network, path, host, serviceName, transportMode)) { return []; }
  const tls: string = vmessJsonString(json.tls).toLowerCase();
  if (tls === 'tls' || tls === 'reality') {
    lines.push('  tls: true');
    const suppliedSni: string = vmessJsonString(json.sni);
    const sni: string = suppliedSni.length > 0 ? suppliedSni : host;
    if (sni.length > 0) {
      lines.push('  servername: ' + q(sni));
    }
    if (tls === 'reality') {
      const publicKey: string = vmessJsonString(json.pbk);
      const shortId: string = vmessJsonString(json.sid);
      if (!isValidBase64Url(publicKey)) { return []; }
      lines.push('  reality-opts:');
      lines.push('    public-key: ' + q(publicKey));
      if (shortId.length > 0) { lines.push('    short-id: ' + q(shortId)); }
    }
    const fp: string = vmessJsonString(json.fp);
    if (tls === 'reality') {
      lines.push('  client-fingerprint: ' + q(fp.length > 0 ? fp : 'chrome'));
    } else if (fp.length > 0) {
      lines.push('  client-fingerprint: ' + q(fp));
    }
    const spx: string = vmessJsonString(json.spx);
    if (spx.length > 0) { lines.push('  spider-x: ' + q(spx)); }
  }
  return lines;
}

/** Build a VLESS proxy block from a `vless://uuid@host:port?...` URI. */
function buildVlessProxy(uri: string): Array<string> {
  const lines: Array<string> = [];
  const parsed: ParsedProxyUri = parseProxyUri(uri);
  if (!parsed.ok || parsed.userInfo.length === 0 ||
    !isRoutableNode(parsed.host, parsed.port)) {
    return lines;
  }
  const query: UriQuery = parseUriQuery(parsed.query);
  const security: string = queryValue(query, 'security').toLowerCase();
  const network: string = queryValue(query, 'type').toLowerCase();
  lines.push('- name: ' + q(uriDisplayName(parsed)));
  lines.push('  type: vless');
  lines.push('  server: ' + q(parsed.host));
  lines.push('  port: ' + parsed.port.toString());
  lines.push('  uuid: ' + q(parsed.userInfo));
  lines.push('  udp: true');
  if (security === 'tls' || security === 'reality') {
    lines.push('  tls: true');
    const sni: string = queryValue(query, 'sni').length > 0
      ? queryValue(query, 'sni') : queryValue(query, 'host');
    if (sni.length > 0) {
      lines.push('  servername: ' + q(sni));
    }
    if (queryFlag(query, 'allowInsecure')) {
      lines.push('  skip-cert-verify: true');
    }
    const publicKey: string = queryValue(query, 'pbk');
    const shortId: string = queryValue(query, 'sid');
    if (security === 'reality') {
      if (!isValidBase64Url(publicKey)) { return []; }
      lines.push('  reality-opts:');
      lines.push('    public-key: ' + q(publicKey));
      if (shortId.length > 0) { lines.push('    short-id: ' + q(shortId)); }
    }
    const fp: string = queryValue(query, 'fp');
    if (security === 'reality') {
      lines.push('  client-fingerprint: ' + q(fp.length > 0 ? fp : 'chrome'));
    } else if (fp.length > 0) {
      lines.push('  client-fingerprint: ' + q(fp));
    }
    const spx: string = queryValue(query, 'spx');
    if (spx.length > 0) { lines.push('  spider-x: ' + q(spx)); }
  }
  const transportPath: string = queryValue(query, 'path');
  const transportHost: string = queryValue(query, 'host');
  const serviceName: string = queryValue(query, 'serviceName');
  const transportMode: string = queryValue(query, 'mode');
  if (!appendTransportOpts(lines, network, transportPath, transportHost, serviceName, transportMode)) {
    return [];
  }
  const flow: string = queryValue(query, 'flow').toLowerCase();
  if (flow.length > 0) {
    if (flow !== 'xtls-rprx-vision' && flow !== 'xtls-rprx-vision-udp443') { return []; }
    lines.push('  flow: ' + q(flow));
  }
  return lines;
}

/** Build a Trojan proxy block from a `trojan://password@host:port?...` URI. */
function buildTrojanProxy(uri: string): Array<string> {
  const lines: Array<string> = [];
  const parsed: ParsedProxyUri = parseProxyUri(uri);
  if (!parsed.ok || parsed.userInfo.length === 0 ||
    !isRoutableNode(parsed.host, parsed.port)) {
    return lines;
  }
  const query: UriQuery = parseUriQuery(parsed.query);
  const sni: string = queryValue(query, 'sni').length > 0
    ? queryValue(query, 'sni') : queryValue(query, 'peer');
  const network: string = queryValue(query, 'type').toLowerCase();
  lines.push('- name: ' + q(uriDisplayName(parsed)));
  lines.push('  type: trojan');
  lines.push('  server: ' + q(parsed.host));
  lines.push('  port: ' + parsed.port.toString());
  lines.push('  password: ' + q(parsed.userInfo));
  if (sni.length > 0) {
    lines.push('  sni: ' + q(sni));
  }
  if (queryFlag(query, 'allowInsecure')) {
    lines.push('  skip-cert-verify: true');
  }
  lines.push('  udp: true');
  if (!appendTransportOpts(lines, network, queryValue(query, 'path'), queryValue(query, 'host'),
    queryValue(query, 'serviceName'), queryValue(query, 'mode'))) { return []; }
  return lines;
}

/** Build a Hysteria2 proxy block from a `hysteria2://password@host:port?...` URI. */
function buildHysteria2Proxy(uri: string): Array<string> {
  const lines: Array<string> = [];
  const parsed: ParsedProxyUri = parseProxyUri(uri);
  if (!parsed.ok || !isRoutableNode(parsed.host, parsed.port)) {
    return lines;
  }
  const query: UriQuery = parseUriQuery(parsed.query);
  let password: string = parsed.userInfo;
  if (password.length === 0) {
    password = queryValue(query, 'auth');
  }
  if (password.length === 0) {
    password = queryValue(query, 'password');
  }
  if (password.length === 0) {
    return lines;
  }
  lines.push('- name: ' + q(uriDisplayName(parsed)));
  lines.push('  type: hysteria2');
  lines.push('  server: ' + q(parsed.host));
  lines.push('  port: ' + parsed.port.toString());
  lines.push('  password: ' + q(password));
  const sni: string = queryValue(query, 'sni').length > 0
    ? queryValue(query, 'sni') : queryValue(query, 'peer');
  if (sni.length > 0) {
    lines.push('  sni: ' + q(sni));
  }
  if (queryFlag(query, 'insecure') || queryFlag(query, 'allowInsecure')) {
    lines.push('  skip-cert-verify: true');
  }
  const obfs: string = queryValue(query, 'obfs');
  if (obfs.length > 0) {
    lines.push('  obfs: ' + q(obfs));
    const obfsPassword: string = queryValue(query, 'obfs-password').length > 0
      ? queryValue(query, 'obfs-password') : queryValue(query, 'obfsParam');
    if (obfsPassword.length > 0) {
      lines.push('  obfs-password: ' + q(obfsPassword));
    }
  }
  const alpn: string = queryValue(query, 'alpn');
  if (alpn.length > 0) { lines.push('  alpn: [' + q(alpn) + ']'); }
  const ports: string = queryValue(query, 'mport').length > 0 ? queryValue(query, 'mport') : queryValue(query, 'ports');
  if (ports.length > 0) { lines.push('  ports: ' + q(ports)); }
  const up: string = queryValue(query, 'up');
  const down: string = queryValue(query, 'down');
  if (up.length > 0) { lines.push('  up: ' + q(up)); }
  if (down.length > 0) { lines.push('  down: ' + q(down)); }
  if (queryFlag(query, 'salamander') || queryFlag(query, 'obfs-salamander')) { lines.push('  salamander: true'); }
  lines.push('  udp: true');
  return lines;
}

/** Build a TUIC proxy block from a `tuic://uuid:password@host:port?...` URI. */
function buildTuicProxy(uri: string): Array<string> {
  const lines: Array<string> = [];
  const parsed: ParsedProxyUri = parseProxyUri(uri);
  if (!parsed.ok || parsed.userInfo.length === 0 ||
    !isRoutableNode(parsed.host, parsed.port)) {
    return lines;
  }
  const query: UriQuery = parseUriQuery(parsed.query);
  const colon: number = parsed.userInfo.indexOf(':');
  const uuid: string = colon >= 0 ? parsed.userInfo.substring(0, colon) : '';
  const password: string = colon >= 0 ? parsed.userInfo.substring(colon + 1) : '';
  // Legacy TUIC v4 token form (`tuic://token@host:port`).
  const token: string = colon >= 0 ? '' : parsed.userInfo;
  if (uuid.length === 0 && token.length === 0) {
    return lines;
  }
  lines.push('- name: ' + q(uriDisplayName(parsed)));
  lines.push('  type: tuic');
  lines.push('  server: ' + q(parsed.host));
  lines.push('  port: ' + parsed.port.toString());
  if (uuid.length > 0) {
    lines.push('  uuid: ' + q(uuid));
  }
  if (password.length > 0) {
    lines.push('  password: ' + q(password));
  }
  if (token.length > 0) {
    lines.push('  token: ' + q(token));
  }
  const sni: string = queryValue(query, 'sni');
  if (sni.length > 0) {
    lines.push('  sni: ' + q(sni));
  }
  if (queryFlag(query, 'insecure') || queryFlag(query, 'allowInsecure')) {
    lines.push('  skip-cert-verify: true');
  }
  const congestion: string = queryValue(query, 'congestion_control').length > 0
    ? queryValue(query, 'congestion_control') : queryValue(query, 'congestion-controller');
  const relay: string = queryValue(query, 'udp_relay_mode').length > 0
    ? queryValue(query, 'udp_relay_mode') : queryValue(query, 'udp-relay-mode');
  const alpn: string = queryValue(query, 'alpn');
  if (congestion.length > 0) { lines.push('  congestion-controller: ' + q(congestion)); }
  if (relay.length > 0) { lines.push('  udp-relay-mode: ' + q(relay)); }
  if (alpn.length > 0) { lines.push('  alpn: [' + q(alpn) + ']'); }
  lines.push('  udp: true');
  return lines;
}

/** Build a SOCKS5 proxy block from a `socks5://[user:pass@]host:port` URI. */
function buildSocksProxy(uri: string): Array<string> {
  const lines: Array<string> = [];
  const parsed: ParsedProxyUri = parseProxyUri(uri);
  if (!parsed.ok || !isRoutableNode(parsed.host, parsed.port)) {
    return lines;
  }
  const colon: number = parsed.userInfo.indexOf(':');
  const username: string = colon >= 0 ? parsed.userInfo.substring(0, colon) : parsed.userInfo;
  const password: string = colon >= 0 ? parsed.userInfo.substring(colon + 1) : '';
  lines.push('- name: ' + q(uriDisplayName(parsed)));
  lines.push('  type: socks5');
  lines.push('  server: ' + q(parsed.host));
  lines.push('  port: ' + parsed.port.toString());
  if (username.length > 0) {
    lines.push('  username: ' + q(username));
    if (password.length > 0) {
      lines.push('  password: ' + q(password));
    }
  }
  lines.push('  udp: true');
  return lines;
}

/** Build an HTTP(S) proxy block from a `http(s)://[user:pass@]host:port` URI. */
function buildHttpProxy(uri: string, tls: boolean): Array<string> {
  const lines: Array<string> = [];
  const parsed: ParsedProxyUri = parseProxyUri(uri);
  if (!parsed.ok || !isRoutableNode(parsed.host, parsed.port)) {
    return lines;
  }
  const colon: number = parsed.userInfo.indexOf(':');
  const username: string = colon >= 0 ? parsed.userInfo.substring(0, colon) : parsed.userInfo;
  const password: string = colon >= 0 ? parsed.userInfo.substring(colon + 1) : '';
  lines.push('- name: ' + q(uriDisplayName(parsed)));
  lines.push('  type: http');
  lines.push('  server: ' + q(parsed.host));
  lines.push('  port: ' + parsed.port.toString());
  if (username.length > 0) {
    lines.push('  username: ' + q(username));
    if (password.length > 0) {
      lines.push('  password: ' + q(password));
    }
  }
  if (tls) {
    lines.push('  tls: true');
    const query: UriQuery = parseUriQuery(parsed.query);
    const sni: string = queryValue(query, 'sni');
    if (sni.length > 0) {
      lines.push('  sni: ' + q(sni));
    }
    if (queryFlag(query, 'insecure') || queryFlag(query, 'allowInsecure')) {
      lines.push('  skip-cert-verify: true');
    }
  }
  lines.push('  udp: false');
  return lines;
}

/**
 * True only when an `http(s)://` line is shaped like a PROXY URI rather than
 * a subscription URL. A subscription URL carries a path (`/api/v1/...`);
 * proxy list entries are authority-only (`http://user:pass@host:8080#name`).
 * Without this distinction, pasting a plain subscription URL into the paste
 * box would be imported as a bogus HTTP proxy instead of being rejected.
 */
function isHttpProxyUriLine(line: string): boolean {
  const lower: string = line.toLowerCase();
  let rest: string = '';
  if (lower.startsWith('https://')) {
    rest = line.substring('https://'.length);
  } else if (lower.startsWith('http://')) {
    rest = line.substring('http://'.length);
  } else {
    return false;
  }
  let body: string = rest;
  const hash: number = body.indexOf('#');
  if (hash >= 0) {
    body = body.substring(0, hash);
  }
  if (body.length === 0 || body.indexOf('/') >= 0) {
    return false;
  }
  const queryIdx: number = body.indexOf('?');
  const authority: string = queryIdx >= 0 ? body.substring(0, queryIdx) : body;
  return authority.length > 0;
}

/** True when the text carries at least one supported proxy URI line. */
function hasProxyUriLineInLines(lines: Array<string>): boolean {
  for (let i = 0; i < lines.length; i++) {
    const line: string = lines[i].trim();
    const lower: string = line.toLowerCase();
    if (lower.startsWith('ss://') || lower.startsWith('vmess://') ||
      lower.startsWith('vless://') || lower.startsWith('trojan://') ||
      lower.startsWith('hysteria2://') || lower.startsWith('hy2://') ||
      lower.startsWith('tuic://') || lower.startsWith('socks5://') ||
      lower.startsWith('socks5h://') || lower.startsWith('socks://')) {
      return true;
    }
    if ((lower.startsWith('http://') || lower.startsWith('https://')) &&
      isHttpProxyUriLine(line)) {
      return true;
    }
  }
  return false;
}

/** True when a top-level `proxies:` key exists (Clash / mihomo YAML). */
function hasTopLevelProxiesKeyInLines(lines: Array<string>): boolean {
  for (let i = 0; i < lines.length; i++) {
    const line: string = lines[i];
    if (line.length > 0 && line.charAt(0) !== ' ' &&
      line.trim().startsWith('proxies:')) {
      return true;
    }
  }
  return false;
}

/** Synthesize canonical mihomo YAML from a V2Ray URI list ('' when none). */
function buildYamlFromUriListLines(lines: Array<string>): string {
  const out: Array<string> = ['proxies:'];
  let nodeCount: number = 0;
  let yamlBytes: number = 8;
  for (let i = 0; i < lines.length && nodeCount < MAX_PARSED_PROXY_NODES; i++) {
    const line: string = lines[i].trim();
    if (line.length === 0 || line.startsWith('#')) {
      continue;
    }
    const lower: string = line.toLowerCase();
    let block: Array<string> = [];
    try {
      if (lower.startsWith('ss://')) {
        block = buildSsProxy(line.substring('ss://'.length));
      } else if (lower.startsWith('vmess://')) {
        block = buildVmessProxy(line.substring('vmess://'.length));
      } else if (lower.startsWith('vless://')) {
        block = buildVlessProxy(line.substring('vless://'.length));
      } else if (lower.startsWith('trojan://')) {
        block = buildTrojanProxy(line.substring('trojan://'.length));
      } else if (lower.startsWith('hysteria2://')) {
        block = buildHysteria2Proxy(line.substring('hysteria2://'.length));
      } else if (lower.startsWith('hy2://')) {
        block = buildHysteria2Proxy(line.substring('hy2://'.length));
      } else if (lower.startsWith('tuic://')) {
        block = buildTuicProxy(line.substring('tuic://'.length));
      } else if (lower.startsWith('socks5h://')) {
        block = buildSocksProxy(line.substring('socks5h://'.length));
      } else if (lower.startsWith('socks5://')) {
        block = buildSocksProxy(line.substring('socks5://'.length));
      } else if (lower.startsWith('socks://')) {
        block = buildSocksProxy(line.substring('socks://'.length));
      } else if (lower.startsWith('https://') && isHttpProxyUriLine(line)) {
        block = buildHttpProxy(line.substring('https://'.length), true);
      } else if (lower.startsWith('http://') && isHttpProxyUriLine(line)) {
        block = buildHttpProxy(line.substring('http://'.length), false);
      }
    } catch (err) {
      continue;
    }
    if (block.length === 0) {
      continue;
    }
    for (let k = 0; k < block.length; k++) {
      yamlBytes += utf8ByteLength(block[k]) + 1;
      if (yamlBytes > MAX_SUBSCRIPTION_BODY_BYTES) { return ''; }
      out.push(block[k]);
    }
    nodeCount++;
  }
  return nodeCount > 0 ? out.join('\n') : '';
}

/** Recursive dispatcher backing `normalizeSubscriptionFallback`. */
function normalizeFallbackText(text: string, depth: number): FallbackNormalizationResult {
  if (exceedsSubscriptionLimit(text)) {
    return { ok: false, yaml: '', error: 'subscription body exceeds the 8 MB limit' };
  }
  const body: string = normalizeSubscriptionBody(text);
  const bodyError: string = subscriptionBodyError(body);
  if (bodyError.length > 0) { return { ok: false, yaml: '', error: bodyError }; }
  // Split ONCE per dispatch: the YAML-key probe, URI probe and URI emitter all
  // scan the same line array (previously each call re-split the full body).
  const lines: Array<string> = body.split('\n');
  if (hasTopLevelProxiesKeyInLines(lines)) {
    const yaml: FallbackNormalizationResult = { ok: true, yaml: body, error: '' };
    return yaml;
  }
  if (hasProxyUriLineInLines(lines)) {
    const synthesized: string = buildYamlFromUriListLines(lines);
    if (synthesized.length > 0) {
      const ok: FallbackNormalizationResult = { ok: true, yaml: synthesized, error: '' };
      return ok;
    }
    const oversized: FallbackNormalizationResult = {
      ok: false, yaml: '', error: 'URI subscription normalization exceeds the 8 MB limit'
    };
    return oversized;
  }
  if (depth < 2) {
    // Only attempt Base64 when the body carries no YAML / URI structure: a
    // decoded Clash subscription (YAML or a URI list) is re-dispatched, while
    // an arbitrary text body decodes to garbage and is rejected below.
    const decoded: string = base64DecodeText(body);
    if (decoded.length > 0 && decoded.trim().length > 0 && decoded !== body) {
      const nested: FallbackNormalizationResult = normalizeFallbackText(decoded, depth + 1);
      return nested;
    }
  }
  const invalid: FallbackNormalizationResult = {
    ok: false,
    yaml: '',
    error: 'unrecognized subscription format (expected Clash YAML, Base64 or a URI list)'
  };
  return invalid;
}

/**
 * Pure-TS normalization fallback: turns raw subscription text (Clash YAML,
 * Base64-wrapped YAML / URI list, or a plain URI list) into mihomo YAML.
 * Exported for the deterministic unit tests that exercise the no-native path.
 */
export function normalizeSubscriptionFallback(body: string): FallbackNormalizationResult {
  return normalizeFallbackText(body, 0);
}

/**
 * Parse raw subscription text through the PURE-TS pipeline only.
 * Applies the same 8 MB cap and strict parse/validation as the native path,
 * and returns the normalized YAML ready for cache persistence.
 */
export function parseSubscriptionTextFallback(text: string): SubscriptionParseResult {
  const failed: SubscriptionParseResult = emptyResult();
  if (exceedsSubscriptionLimit(text)) {
    failed.error = 'subscription body exceeds the 8 MB limit';
    return failed;
  }
  if (text.trim().length === 0) {
    failed.error = 'subscription body is empty';
    return failed;
  }
  const normalized: FallbackNormalizationResult = normalizeSubscriptionFallback(text);
  if (!normalized.ok) {
    failed.error = normalized.error;
    return failed;
  }
  const parsed: ParsedSubscriptionData = SubscriptionLoader.parseYaml(normalized.yaml);
  if (parsed.proxies.length === 0) {
    failed.error = 'no nodes parsed from subscription (empty proxies or invalid node fields)';
    return failed;
  }
  const result: SubscriptionParseResult = {
    ok: true,
    data: parsed,
    rawYaml: normalized.yaml,
    updateIntervalHours: 0
  };
  return result;
}

/** Extract a scalar field value from a "- key: value" style line. */
function fieldOf(line: string, key: string): string {
  let trimmed: string = line.trim();
  if (trimmed.startsWith('- ')) {
    trimmed = trimmed.substring(2).trim();
  }
  if (!trimmed.startsWith(key + ':')) {
    return '';
  }
  // YAML requires a space (or line end) after the `:`; otherwise the text is
  // a plain scalar, not this key. The old substring search also matched
  // `servername:` for `name:` — a node without a `name:` then inherited its
  // SNI as a fake name and was emitted name-less (mihomo boot failure).
  if (trimmed.length > key.length + 1) {
    const next: string = trimmed.charAt(key.length + 1);
    if (next !== ' ' && next !== '\t') {
      return '';
    }
  }
  const value: string = trimmed.substring(key.length + 1).trim();
  return yamlScalar(value);
}

/**
 * Strip a trailing YAML comment from one scalar value.
 *
 * QUOTE-AWARE: a `#` inside a double/single-quoted scalar is data. Quotes
 * only OPEN a quoted scalar at the start of the value (YAML semantics), so an
 * apostrophe inside a bare name (`Node's`) never starts quote mode.
 */
function stripYamlComment(value: string): string {
  if (value.length === 0) {
    return value;
  }
  const first: string = value.charAt(0);
  if (first === '"' || first === '\'') {
    let i: number = 1;
    while (i < value.length) {
      const ch: string = value.charAt(i);
      if (first === '"') {
        if (ch === '\\') {
          i += 2;
          continue;
        }
        if (ch === '"') {
          i++;
          break;
        }
        i++;
      } else {
        if (ch === '\'') {
          if (i + 1 < value.length && value.charAt(i + 1) === '\'') {
            i += 2;
            continue;
          }
          i++;
          break;
        }
        i++;
      }
    }
    return value.substring(0, i);
  }
  for (let i = 0; i < value.length; i++) {
    if (value.charAt(i) === '#' &&
      (i === 0 || value.charAt(i - 1) === ' ' || value.charAt(i - 1) === '\t')) {
      return value.substring(0, i);
    }
  }
  return value;
}

function yamlScalar(value: string): string {
  // Comments are stripped BEFORE unquoting: `"HK 01" # 香港` used to keep the
  // literal quote characters in the parsed name, which then never matched the
  // kernel-visible proxy name and produced dangling group references.
  const stripped: string = stripYamlComment(value).trim();
  if (stripped.length >= 2 && stripped.startsWith('"') && stripped.endsWith('"')) {
    return decodeYamlString(stripped.substring(1, stripped.length - 1));
  }
  if (stripped.length >= 2 && stripped.startsWith("'") && stripped.endsWith("'")) {
    // YAML single quotes escape an apostrophe by doubling it.
    return stripped.substring(1, stripped.length - 1).replace(/''/g, "'");
  }
  return stripped;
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
function splitYamlList(lines: Array<string>, maxItems: number): Array<Array<string>> {
  const blocks: Array<Array<string>> = [];
  let cur: Array<string> = [];
  let itemIndent: number = -1;
  for (let i = 0; i < lines.length; i++) {
    const line: string = lines[i];
    if (line.trim().length === 0) {
      if (cur.length > 0) {
        cur.push(line);
      }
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
        if (blocks.length >= maxItems) { return blocks; }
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

interface BlockScalarHeader {
  style: string;
  indent: number;
  chomping: string;
}

interface BlockScalarValue {
  value: string;
  nextIndex: number;
}

interface ProxyNameNormalization {
  lines: Array<string>;
  name: string;
  hasBlockScalarName: boolean;
}

/** Parse the YAML literal/folded header used by a proxy's name field. */
function blockScalarHeader(value: string): BlockScalarHeader | null {
  const match: RegExpMatchArray | null =
    value.trim().match(/^([|>])(?:(?:([1-9])([+-]?))|(?:([+-])([1-9]?)))?$/);
  if (match === null) {
    return null;
  }
  const indentText: string = match[2] !== undefined ? match[2]
    : (match[5] !== undefined ? match[5] : '');
  const chomping: string = match[3] !== undefined && match[3].length > 0
    ? match[3] : (match[4] !== undefined ? match[4] : '');
  return {
    style: match[1],
    indent: indentText.length > 0 ? parseInt(indentText, 10) : 0,
    chomping: chomping
  };
}

/**
 * Read a block scalar from a normalized proxy block. Blank lines remain in
 * `splitYamlList` so YAML's literal/folded line breaks and chomping survive.
 */
function readProxyNameBlockScalar(
  lines: Array<string>,
  startIndex: number,
  keyIndent: number,
  header: BlockScalarHeader
): BlockScalarValue {
  let contentIndent: number = header.indent > 0 ? keyIndent + header.indent : -1;
  if (contentIndent < 0) {
    for (let i = startIndex; i < lines.length; i++) {
      const line: string = lines[i];
      if (line.trim().length === 0) {
        continue;
      }
      const indent: number = indentOf(line);
      if (indent <= keyIndent) {
        break;
      }
      contentIndent = indent;
      break;
    }
  }
  if (contentIndent < 0) {
    return { value: '', nextIndex: startIndex };
  }

  const content: Array<string> = [];
  let nextIndex: number = startIndex;
  for (let i = startIndex; i < lines.length; i++) {
    const line: string = lines[i];
    if (line.trim().length === 0) {
      content.push('');
      nextIndex = i + 1;
      continue;
    }
    if (indentOf(line) < contentIndent) {
      break;
    }
    content.push(line.substring(contentIndent));
    nextIndex = i + 1;
  }
  if (content.length === 0) {
    return { value: '', nextIndex: startIndex };
  }

  let value: string = '';
  if (header.style === '|') {
    value = content.join('\n') + '\n';
  } else {
    for (let i = 0; i < content.length; i++) {
      value += content[i];
      if (i + 1 < content.length) {
        const current: string = content[i];
        const next: string = content[i + 1];
        const moreIndented: boolean = current.startsWith(' ') || next.startsWith(' ');
        value += current.length === 0 || next.length === 0 || moreIndented ? '\n' : ' ';
      }
    }
    value += '\n';
  }
  if (header.chomping === '-') {
    value = value.replace(/\n+$/, '');
  } else if (header.chomping !== '+') {
    value = value.replace(/\n+$/, '\n');
  }
  return { value: value, nextIndex: nextIndex };
}

/**
 * Replace a proxy's block-scalar name with an equivalent quoted scalar. This
 * gives the UI a real node name and keeps generated/renamed proxy YAML valid.
 */
function normalizeProxyNameBlockScalar(lines: Array<string>): ProxyNameNormalization {
  const normalized: Array<string> = [];
  let name: string = '';
  let hasBlockScalarName: boolean = false;
  for (let i = 0; i < lines.length; i++) {
    const line: string = lines[i];
    const value: string = fieldOf(line, 'name');
    const header: BlockScalarHeader | null = blockScalarHeader(value);
    if (!hasBlockScalarName && header !== null) {
      const trimmed: string = line.trimStart();
      const item: boolean = trimmed.startsWith('- ');
      const keyIndent: number = indentOf(line) + (item ? 2 : 0);
      const scalar: BlockScalarValue =
        readProxyNameBlockScalar(lines, i + 1, keyIndent, header);
      const prefix: string = line.substring(0, indentOf(line)) +
        (item ? '- name: ' : 'name: ');
      normalized.push(prefix + q(scalar.value));
      name = scalar.value;
      hasBlockScalarName = true;
      i = scalar.nextIndex - 1;
      continue;
    }
    normalized.push(line);
  }
  return { lines: normalized, name: name, hasBlockScalarName: hasBlockScalarName };
}

/**
 * Slice all lines under a TOP-LEVEL key until the next top-level key.
 * Takes the ALREADY-SPLIT line array so a full subscription YAML is split
 * exactly once (P1-6) instead of once per parsed section.
 *
 * A key only starts a section at column 0: a nested field that happens to be
 * named `rules:` / `proxies:` (for example inside a node or a provider block)
 * must never shadow the real top-level section that follows it.
 */
function sliceTopLevel(lines: Array<string>, key: string): Array<string> {
  const out: Array<string> = [];
  let inside: boolean = false;
  for (let i = 0; i < lines.length; i++) {
    const line: string = lines[i];
    const trimmed: string = line.trim();
    const atTopLevel: boolean = line.length > 0 && line.charAt(0) !== ' ' &&
      line.charAt(0) !== '\t';
    if (!inside) {
      if (atTopLevel && isSectionKeyLine(trimmed, key)) {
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

/** True for `key:` / `key: value` at the start of an already-trimmed line. */
function isSectionKeyLine(trimmed: string, key: string): boolean {
  if (!trimmed.startsWith(key + ':')) {
    return false;
  }
  if (trimmed.length === key.length + 1) {
    return true;
  }
  const next: string = trimmed.charAt(key.length + 1);
  return next === ' ' || next === '\t';
}

/** Large inputs leave the UI thread; small inputs retain the allocation-light path. */
export const SUBSCRIPTION_PARSE_OFFLOAD_CHARS: number = 64 * 1024;

export function parseSubscriptionYaml(yaml: string): ParsedSubscriptionData {
  return SubscriptionLoader.parseYaml(yaml);
}

export async function parseSubscriptionYamlAsync(yaml: string): Promise<ParsedSubscriptionData> {
  if (yaml.length < SUBSCRIPTION_PARSE_OFFLOAD_CHARS) { return parseSubscriptionYaml(yaml); }
  return (await import('./ProxyParserTask')).parseLargeYaml(yaml);
}

// The native ingress routes protected and explicitly authorized DIRECT modes.
// Subscription and provider requests must never bypass the barrier.
interface SubscriptionProxyRoute {
  proxy: http.HttpProxy;
  generation: number;
}

interface SubscriptionFetchContext {
  generation: number;
  isCurrent: () => boolean;
}

async function subscriptionProxy(): Promise<SubscriptionProxyRoute> {
  const gate = await import('../core/WebEgressGate');
  const native: MihomoNativeApi = (await import('libmihomo.so')).default;
  if (!gate.WebEgressGate.isProtected() || !gate.WebEgressGate.isOpen() ||
    gate.WebEgressGate.isWaitingForRoute()) {
    throw new Error('subscription egress unavailable');
  }
  const generation: number = gate.WebEgressGate.generation();
  const port: number = native.webEgressPort();
  if (!Number.isInteger(port) || port <= 0 || port > 65535) {
    throw new Error('subscription egress unavailable');
  }
  if (!gate.WebEgressGate.isProtected() || !gate.WebEgressGate.isOpen() ||
    gate.WebEgressGate.isWaitingForRoute() ||
    gate.WebEgressGate.generation() !== generation) {
    throw new Error('subscription egress unavailable');
  }
  const proxy: http.HttpProxy = { host: '127.0.0.1', port: port, exclusionList: [] };
  return { proxy: proxy, generation: generation };
}

function responseHeaderValue(header: Object, name: string): string {
  if (header === undefined || header === null) { return ''; }
  try {
    const map: Record<string, string> = header as Record<string, string>;
    const keys: Array<string> = Object.keys(map);
    for (let i = 0; i < keys.length; i++) {
      if (keys[i].toLowerCase() === name.toLowerCase()) {
        const value: string = map[keys[i]];
        return typeof value === 'string' ? value : '';
      }
    }
  } catch (err) {
    return '';
  }
  return '';
}

function resolveHttpRedirect(currentUrl: string, location: string): string {
  const target: string = location.trim();
  if (target.length === 0 || /[\u0000-\u0020\u007f]/.test(target)) { return ''; }
  if (/^https?:\/\//i.test(target)) { return target; }
  const schemeEnd: number = currentUrl.indexOf('://');
  if (schemeEnd <= 0) { return ''; }
  const scheme: string = currentUrl.substring(0, schemeEnd);
  if (target.startsWith('//')) { return scheme + ':' + target; }
  if (/^[A-Za-z][A-Za-z0-9+.-]*:/.test(target) || target.startsWith('#')) { return ''; }
  const authorityStart: number = schemeEnd + 3;
  let authorityEnd: number = currentUrl.length;
  for (let i = authorityStart; i < currentUrl.length; i++) {
    const ch: string = currentUrl.charAt(i);
    if (ch === '/' || ch === '?' || ch === '#') {
      authorityEnd = i;
      break;
    }
  }
  const origin: string = currentUrl.substring(0, authorityEnd);
  const suffix: string = currentUrl.substring(authorityEnd);
  let pathEnd: number = suffix.length;
  for (let i = 0; i < suffix.length; i++) {
    const ch: string = suffix.charAt(i);
    if (ch === '?' || ch === '#') {
      pathEnd = i;
      break;
    }
  }
  const currentPath: string = pathEnd > 0 && suffix.startsWith('/') ? suffix.substring(0, pathEnd) : '/';
  if (target.startsWith('/')) { return origin + target; }
  if (target.startsWith('?')) { return origin + currentPath + target; }
  const lastSlash: number = currentPath.lastIndexOf('/');
  const directory: string = lastSlash >= 0 ? currentPath.substring(0, lastSlash + 1) : '/';
  return origin + directory + target;
}

/** Active subscription/provider HTTP fetches that must die on an egress handoff. */
const activeSubscriptionRequests: Set<() => void> = new Set<() => void>();

/** Destroy every in-flight subscription/provider client immediately. */
export function cancelActiveSubscriptionRequests(): number {
  const count: number = activeSubscriptionRequests.size;
  if (count === 0) { return 0; }
  const cancellations: Array<() => void> = [];
  activeSubscriptionRequests.forEach((cancel: () => void): void => {
    cancellations.push(cancel);
  });
  activeSubscriptionRequests.clear();
  for (let i = 0; i < cancellations.length; i++) {
    try {
      cancellations[i]();
    } catch (err) {
      // Best-effort cancellation: cleanup continues for every client.
    }
  }
  return count;
}

/**
 * Race one HTTP operation against the handoff cancellation signal. Native
 * destroy() may not settle the request promise promptly, so the losing
 * operation is still observed and consumed to avoid an unhandled rejection.
 */
function waitForSubscriptionResponse(operation: Promise<http.HttpResponse>,
  waiters: Set<() => void>, isCanceled: () => boolean): Promise<http.HttpResponse | null> {
  return new Promise<http.HttpResponse | null>((resolve, reject): void => {
    let settled: boolean = false;
    const onCancel = (): void => {
      if (settled) { return; }
      settled = true;
      waiters.delete(onCancel);
      resolve(null);
    };
    waiters.add(onCancel);
    if (isCanceled()) { onCancel(); }
    operation.then((response: http.HttpResponse): void => {
      if (settled) { return; }
      settled = true;
      waiters.delete(onCancel);
      resolve(response);
    }, (err: Object): void => {
      if (settled) { return; }
      settled = true;
      waiters.delete(onCancel);
      reject(err);
    });
  });
}

/** Fetch a URL as text with subscription-friendly headers. */
async function httpGetText(url: string, intervalOut: IntervalBox,
  context?: SubscriptionFetchContext): Promise<string> {
  let currentUrl: string = url.trim();
  if (!isAllowedProviderUrl(currentUrl)) {
    throw new Error('subscription url rejected (must be public http/https)');
  }
  const route: SubscriptionProxyRoute = await subscriptionProxy();
  const gate = await import('../core/WebEgressGate');
  if (context !== undefined && (!context.isCurrent() || route.generation !== context.generation)) {
    throw new Error('subscription request canceled by network handoff');
  }
  if (!gate.WebEgressGate.isProtected() || !gate.WebEgressGate.isOpen() ||
    gate.WebEgressGate.isWaitingForRoute() || gate.WebEgressGate.generation() !== route.generation) {
    throw new Error('subscription egress unavailable');
  }
  let activeRequest: http.HttpRequest | null = null;
  let canceled: boolean = false;
  const waiters: Set<() => void> = new Set<() => void>();
  const destroyRequest = (): void => {
    const request: http.HttpRequest | null = activeRequest;
    if (request === null) { return; }
    // Release ownership BEFORE destroy, including reentrant handoff callbacks.
    activeRequest = null;
    try {
      request.destroy();
    } catch (err) {
      // Cleanup must not mask the original HTTP/cancellation outcome.
    }
  };
  const cancelRequest = (): void => {
    if (canceled) { return; }
    canceled = true;
    destroyRequest();
    const pending: Array<() => void> = [];
    waiters.forEach((waiter: () => void): void => {
      pending.push(waiter);
    });
    waiters.clear();
    for (let i = 0; i < pending.length; i++) {
      try {
        pending[i]();
      } catch (err) {
        // A waiter only settles its own race; keep notifying the rest.
      }
    }
  };
  activeSubscriptionRequests.add(cancelRequest);
  let detachEpoch: (() => void) | null = null;
  try {
    if (typeof gate.WebEgressGate.onEpochChange === 'function') {
      detachEpoch = gate.WebEgressGate.onEpochChange((): void => { cancelRequest(); });
    }
    if (canceled || gate.WebEgressGate.generation() !== route.generation) {
      throw new Error('subscription egress unavailable');
    }
    let redirectCount: number = 0;
    while (true) {
      if (canceled || !gate.WebEgressGate.isProtected() || !gate.WebEgressGate.isOpen() ||
        gate.WebEgressGate.isWaitingForRoute() || gate.WebEgressGate.generation() !== route.generation) {
        throw new Error('subscription egress unavailable');
      }
      // A platform HttpRequest owns one task; redirects need fresh clients.
      const req: http.HttpRequest = http.createHttp();
      activeRequest = req;
      if (canceled || gate.WebEgressGate.generation() !== route.generation) {
        throw new Error('subscription request canceled by network handoff');
      }
      const operation: Promise<http.HttpResponse> = req.request(currentUrl, {
        method: http.RequestMethod.GET,
        header: {
          'User-Agent': 'clash-verge/v2.0.0',
          'Accept': 'text/yaml,application/yaml,*/*'
        },
        connectTimeout: 15000,
        readTimeout: 20000,
        expectDataType: http.HttpDataType.STRING,
        maxLimit: MAX_SUBSCRIPTION_BODY_BYTES,
        maxRedirects: 0,
        usingProxy: route.proxy
      });
      const resp: http.HttpResponse | null = await waitForSubscriptionResponse(
        operation, waiters, (): boolean => canceled);
      if (resp === null || canceled) {
        throw new Error('subscription egress unavailable');
      }
      if (!gate.WebEgressGate.isProtected() || !gate.WebEgressGate.isOpen() ||
        gate.WebEgressGate.isWaitingForRoute() || gate.WebEgressGate.generation() !== route.generation) {
        throw new Error('subscription egress unavailable');
      }
      destroyRequest();
      if (resp.responseCode === 301 || resp.responseCode === 302 || resp.responseCode === 303 ||
        resp.responseCode === 307 || resp.responseCode === 308) {
        if (redirectCount >= MAX_SUBSCRIPTION_REDIRECTS) {
          throw new Error('too many subscription redirects');
        }
        const location: string = responseHeaderValue(resp.header, 'location');
        const nextUrl: string = resolveHttpRedirect(currentUrl, location);
        if (!isAllowedProviderUrl(nextUrl)) {
          throw new Error('subscription redirect rejected');
        }
        if (currentUrl.toLowerCase().startsWith('https://') &&
          !nextUrl.toLowerCase().startsWith('https://')) {
          throw new Error('subscription redirect downgrade rejected');
        }
        currentUrl = nextUrl;
        redirectCount++;
        continue;
      }
      if (resp.responseCode !== 200) {
        throw new Error('HTTP ' + resp.responseCode.toString());
      }
      intervalOut.hours = intervalFromHeaders(resp.header);
      const result: string | Object = resp.result;
      if (typeof result !== 'string') {
        throw new Error('subscription response body is not text');
      }
      const body: string = normalizeSubscriptionBody(result);
      const bodyError: string = subscriptionBodyError(body);
      if (bodyError.length > 0) { throw new Error(bodyError); }
      return body;
    }
  } catch (err) {
    if (canceled) {
      throw new Error('subscription request canceled by network handoff');
    }
    // Preserve only fixed local diagnostics or a numeric HTTP status. Raw
    // platform errors may embed subscription credentials and are not exposed.
    if (err instanceof Error && /^(?:HTTP \d{3}|too many subscription redirects|subscription redirect (?:rejected|downgrade rejected)|subscription egress unavailable|subscription response body is not text|subscription body is empty|subscription response is HTML \(login or block page\))$/.test(err.message)) {
      throw err;
    }
    throw new Error('http request failed');
  } finally {
    activeSubscriptionRequests.delete(cancelRequest);
    try {
      if (detachEpoch !== null) { detachEpoch(); }
    } finally {
      destroyRequest();
    }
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
    const gate = await import('../core/WebEgressGate');
    const generation: number = gate.WebEgressGate.generation();
    const isCurrent = (): boolean => gate.WebEgressGate.generation() === generation &&
      gate.WebEgressGate.isProtected() && gate.WebEgressGate.isOpen() &&
      !gate.WebEgressGate.isWaitingForRoute();
    const context: SubscriptionFetchContext = { generation: generation, isCurrent: isCurrent };
    try {
      body = await httpGetText(trimmedUrl, interval, context);
    } catch (err) {
      failed.error = 'fetch failed: ' + (err instanceof Error ? err.message : JSON.stringify(err));
      return failed;
    }
    if (body.length === 0) {
      failed.error = 'subscription body is empty';
      return failed;
    }
    if (exceedsSubscriptionLimit(body)) {
      failed.error = 'subscription body exceeds the 8 MB limit';
      return failed;
    }
    const result: SubscriptionParseResult =
      await SubscriptionLoader.normalizeAndParse(body, context);
    if (!isCurrent()) {
      failed.error = 'subscription request canceled by network handoff';
      return failed;
    }
    result.updateIntervalHours = interval.hours;
    return result;
  }

  /**
   * Parse DIRECTLY PASTED text (YAML, Base64, or URI list) — identical
   * normalization as remote fetch, no network involved.
   */
  static async parsePasted(text: string): Promise<SubscriptionParseResult> {
    const failed: SubscriptionParseResult = emptyResult();
    if (exceedsSubscriptionLimit(text)) {
      failed.error = 'subscription body exceeds the 8 MB limit';
      return failed;
    }
    if (text.trim().length === 0) {
      failed.error = 'pasted content is empty';
      return failed;
    }
    return SubscriptionLoader.normalizeAndParse(text);
  }

  private static async normalize(input: NormalizeInput): Promise<NormalizeResult> {
    const payload: string = JSON.stringify(input);
    // Some tests replace the entire facade with a sync-only stub.
    const output: string = typeof MihomoCore.normalizeSubscriptionAsync === 'function'
      ? await MihomoCore.normalizeSubscriptionAsync(payload)
      : MihomoCore.normalizeSubscription(payload);
    return JSON.parse(output);
  }

  /** Shared normalize (incl. proxy-providers 2-pass) + parse pipeline. */
  private static async normalizeAndParse(body: string,
    context?: SubscriptionFetchContext): Promise<SubscriptionParseResult> {
    const failed: SubscriptionParseResult = emptyResult();
    // Hard body cap applies to BOTH the network fetch and direct paste paths,
    // before any parsing / decoding work can allocate on a hostile payload.
    if (exceedsSubscriptionLimit(body)) {
      failed.error = 'subscription body exceeds the 8 MB limit';
      return failed;
    }
    body = normalizeSubscriptionBody(body);
    const bodyError: string = subscriptionBodyError(body);
    if (bodyError.length > 0) { failed.error = bodyError; return failed; }
    if (context !== undefined && !context.isCurrent()) {
      failed.error = 'subscription request canceled by network handoff';
      return failed;
    }
    let yamlText: string = '';
    let nativeError: string = '';
    let nativeFallbackAllowed: boolean = false;
    let nativeCallCompleted: boolean = false;
    const input: NormalizeInput = { body: body, providers: [] };
    try {
      let normalized: NormalizeResult = await SubscriptionLoader.normalize(input);
      nativeCallCompleted = true;
      if (normalized === undefined || normalized === null) {
        nativeError = 'normalizer returned empty result';
      } else if (!normalized.ok) {
        nativeError = normalized.error !== undefined ? normalized.error : 'subscription format invalid';
      } else {
        // 2-pass: the normalizer may report proxy-providers that need fetching.
        if (normalized.providers.length > MAX_PROXY_PROVIDERS) {
          failed.error = 'subscription declares more than 16 proxy-providers';
          return failed;
        }
        let providerBytes: number = 0;
        for (let i = 0; i < normalized.providers.length; i++) {
          if (context !== undefined && !context.isCurrent()) {
            failed.error = 'subscription request canceled by network handoff';
            return failed;
          }
          const provider: ProviderRequest = normalized.providers[i];
          if (!isAllowedProviderUrl(provider.url)) {
            // SSRF guard: never fetch loopback / LAN / non-http provider URLs.
            failed.error = 'proxy-provider url rejected (must be public http/https)';
            return failed;
          }
          const providerInterval: IntervalBox = new IntervalBox();
          let providerBody: string = '';
          try {
            providerBody = await httpGetText(provider.url, providerInterval, context);
          } catch (err) {
            failed.error = 'proxy-provider fetch failed: ' +
              (err instanceof Error ? err.message : JSON.stringify(err));
            return failed;
          }
          const currentBytes: number = utf8ByteLength(providerBody);
          if (currentBytes > MAX_SUBSCRIPTION_BODY_BYTES) {
            failed.error = 'proxy-provider body exceeds the 8 MB limit';
            return failed;
          }
          providerBytes += currentBytes;
          if (providerBytes > MAX_SUBSCRIPTION_BODY_BYTES * 2) {
            failed.error = 'proxy-provider bodies exceed the 16 MB aggregate limit';
            return failed;
          }
          input.providers.push({
            name: provider.name,
            body: providerBody
          });
        }
        if (input.providers.length > 0) {
          if (context !== undefined && !context.isCurrent()) {
            failed.error = 'subscription request canceled by network handoff';
            return failed;
          }
          normalized = await SubscriptionLoader.normalize(input);
          if (!normalized.ok || normalized.yaml.length === 0 || normalized.providers.length > 0) {
            failed.error = normalized.error !== undefined ? normalized.error : 'proxy-providers incomplete';
            return failed;
          }
        }
        yamlText = normalized.yaml.length > 0 ? normalized.yaml : '';
        if (yamlText.length === 0) {
          nativeError = 'normalizer returned empty yaml';
        }
      }
    } catch (err) {
      // Native bridge unavailable (x86_64 emulator, dlopen failure, NAPI
      // exception, local JSVM stub): the pure-TS fallback below takes over.
      nativeFallbackAllowed = !nativeCallCompleted;
      nativeError = 'normalize failed: ' +
        (err instanceof Error ? err.message : JSON.stringify(err));
    }
    // Provider bodies are no longer needed once normalization settled; drop
    // the up-to-16 buffered payloads before parsing/fallback allocates more.
    input.providers = [];
    input.body = '';
    if (yamlText.length === 0) {
      if (!nativeFallbackAllowed) {
        failed.error = nativeError.length > 0 ? nativeError : 'normalizer returned empty yaml';
        return failed;
      }
      let fallback: SubscriptionParseResult;
      try {
        fallback = body.length < SUBSCRIPTION_PARSE_OFFLOAD_CHARS
          ? parseSubscriptionTextFallback(body)
          : await (await import('./ProxyParserTask')).parseLargeFallback(body);
      } catch (err) {
        failed.error = 'pure-TS fallback failed: ' +
          (err instanceof Error ? err.message : 'invalid subscription data');
        return failed;
      }
      if (fallback.ok) {
        return fallback;
      }
      const fallbackError: string = fallback.error !== undefined ? fallback.error : 'parse failed';
      failed.error = nativeError.length > 0
        ? nativeError + '; pure-TS fallback: ' + fallbackError
        : fallbackError;
      return failed;
    }
    if (exceedsSubscriptionLimit(yamlText)) {
      failed.error = 'normalized subscription exceeds the 8 MB limit';
      return failed;
    }
    const parsed: ParsedSubscriptionData = await parseSubscriptionYamlAsync(yamlText);
    if (parsed.proxies.length === 0) {
      failed.error = 'no nodes parsed from subscription (empty proxies or invalid node fields)';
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
    if (exceedsSubscriptionLimit(yaml)) { return emptyData(); }
    // P1-6: split the (200–500 KB) subscription YAML exactly ONCE and feed
    // the SAME line array to every section parser — previously each of the
    // four public parsers re-split the whole body on every cold start.
    const lines: Array<string> = normalizeSubscriptionBody(yaml).split('\n');
    return {
      proxies: SubscriptionLoader.parseProxiesFromLines(lines),
      groups: SubscriptionLoader.parseGroupsFromLines(lines),
      ruleProviders: SubscriptionLoader.parseRuleProvidersFromLines(lines),
      rules: SubscriptionLoader.parseRulesFromLines(lines)
    };
  }

  /** Parse the `proxies:` section into strict ProxyNode models. */
  static parseProxies(yaml: string): Array<ProxyNode> {
    if (exceedsSubscriptionLimit(yaml)) { return []; }
    return SubscriptionLoader.parseProxiesFromLines(normalizeSubscriptionBody(yaml).split('\n'));
  }

  private static parseProxiesFromLines(lines: Array<string>): Array<ProxyNode> {
    const seg: Array<string> = sliceTopLevel(lines, 'proxies');
    const blocks: Array<Array<string>> = splitYamlList(seg, MAX_PARSED_PROXY_NODES);
    const nodes: Array<ProxyNode> = [];
    for (let i = 0; i < blocks.length; i++) {
      // Inline flow mappings (`- {name: A, type: ss, ...}`) are canonicalized
      // into a block item first so the field extraction / line preservation
      // below works identically for both YAML shapes.
      const flowBlock: Array<string> | null = flowMappingToBlock(blocks[i][0]);
      const normalized: Array<string> = normalizeBlock(flowBlock !== null ? flowBlock : blocks[i]);
      const named: ProxyNameNormalization = normalizeProxyNameBlockScalar(normalized);
      const norm: Array<string> = named.lines;
      let name: string = named.hasBlockScalarName ? named.name : fieldOf(norm[0], 'name');
      let type: string = fieldOf(norm[0], 'type');
      let server: string = fieldOf(norm[0], 'server');
      let port: string = fieldOf(norm[0], 'port');
      for (let k = 1; k < norm.length; k++) {
        const ln: string = norm[k];
        if (indentOf(ln) !== 2) {
          continue;
        }
        if (name.length === 0 && !named.hasBlockScalarName) {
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
      if (isInfoOrJunkText(name) || isInfoOrJunkText(server)) {
        continue;
      }
      // A node without a `type:` can never be a working mihomo outbound and
      // would make the kernel reject the WHOLE config (`proxy type is
      // required`), so it is dropped at parse time like other structural junk.
      if (type.length === 0) {
        continue;
      }
      if (!isSafeProxyType(type)) {
        continue;
      }
      // A node named after a mihomo builtin (DIRECT / GLOBAL / COMPATIBLE /
      // PASS / REJECT) would shadow that outbound — DIRECT means a raw IP
      // leak. Structural junk (no server, loopback / placeholder server or an
      // invalid TCP port) can never become a working proxy either. Both are
      // dropped at PARSE time so no downstream stage can resurrect them.
      if (isReservedBuiltinNodeName(name)) {
        continue;
      }
      const portNum: number = parseInt(port, 10);
      if (!isRoutableNode(server, portNum)) {
        continue;
      }
      const lines: Array<string> = norm;
      // Classify at PARSE time so no loaded node ever keeps an empty region
      // code (the node explorer, filter pills and alias search all depend on
      // a real code long before the screening pipeline runs).
      const region: RegionMatch = classifyNodeRegion(name, server);
      const node: ProxyNode = {
        name: name,
        type: type,
        server: server,
        port: !isNaN(portNum) && portNum > 0 ? portNum : 0,
        lines: lines,
        airport: '',
        regionCode: region.code,
        regionLabel: region.label,
        regionTier: region.tier,
        isNativeTag: isNativeOrResidentialTag(name),
        // Freshly parsed, never probed = 未测速 (-1), NOT timeout (0).
        delayMs: -1,
        alive: false
      };
      const multiplier: number | undefined = parseMultiplier(name);
      if (multiplier !== undefined) {
        node.multiplier = multiplier;
      }
      const ispTag: string | undefined = parseIspTag(name);
      if (ispTag !== undefined) {
        node.ispTag = ispTag;
      }
      nodes.push(node);
    }
    return nodes;
  }

  /** Parse the `proxy-groups:` section into strict ProxyGroup models. */
  static parseGroups(yaml: string): Array<ProxyGroup> {
    if (exceedsSubscriptionLimit(yaml)) { return []; }
    return SubscriptionLoader.parseGroupsFromLines(normalizeSubscriptionBody(yaml).split('\n'));
  }

  private static parseGroupsFromLines(lines: Array<string>): Array<ProxyGroup> {
    const seg: Array<string> = sliceTopLevel(lines, 'proxy-groups');
    const blocks: Array<Array<string>> = splitYamlList(seg, MAX_PARSED_PROXY_GROUPS);
    const groups: Array<ProxyGroup> = [];
    for (let i = 0; i < blocks.length; i++) {
      const norm: Array<string> = normalizeBlock(blocks[i]);
      let name: string = fieldOf(norm[0], 'name');
      let type: string = fieldOf(norm[0], 'type');
      const proxies: Array<string> = [];
      const seenProxies: Set<string> = new Set<string>();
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
                  if (v.length > 0 && !isBlockedGroupMember(v) && !seenProxies.has(v)) {
                    proxies.push(v);
                    seenProxies.add(v);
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
            // Inline flow list (`proxies: [A, "B, C", D]`) — quote-aware so a
            // comma inside a node name never splits a member.
            const inlineBody: string = t.substring('proxies:'.length).trim();
            if (inlineBody.startsWith('[')) {
              const close: number = inlineBody.lastIndexOf(']');
              const body: string = close > 0
                ? inlineBody.substring(1, close) : inlineBody.substring(1);
              const entries: Array<string> = splitFlowTopLevel(body);
              for (let e = 0; e < entries.length; e++) {
                const member: string = yamlScalar(entries[e].trim());
                if (member.length > 0 && !isBlockedGroupMember(member) &&
                  !seenProxies.has(member)) {
                  proxies.push(member);
                  seenProxies.add(member);
                }
              }
              continue;
            }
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
    if (exceedsSubscriptionLimit(yaml)) { return []; }
    return SubscriptionLoader.parseRuleProvidersFromLines(normalizeSubscriptionBody(yaml).split('\n'));
  }

  private static parseRuleProvidersFromLines(lines: Array<string>): Array<string> {
    const out: Array<string> = [];
    let inside: boolean = false;
    let baseIndent: number = -1;
    for (let i = 0; i < lines.length; i++) {
      const line: string = lines[i];
      const t: string = line.trim();
      if (!inside) {
        // Top-level only: a nested key named `rule-providers:` must never
        // shadow the real section (same guard as sliceTopLevel).
        if (t.startsWith('rule-providers:') && line.length > 0 &&
          line.charAt(0) !== ' ' && line.charAt(0) !== '\t') {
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
    if (exceedsSubscriptionLimit(yaml)) { return []; }
    return SubscriptionLoader.parseRulesFromLines(normalizeSubscriptionBody(yaml).split('\n'));
  }

  private static parseRulesFromLines(lines: Array<string>): Array<string> {
    const seg: Array<string> = sliceTopLevel(lines, 'rules');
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
