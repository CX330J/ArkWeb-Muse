/**
 * ChainValidator.ets — structural invariants for the emitted chain pool.
 *
 * Ports the OpenWrt validity invariants (analysis-openwrt.md §2.1.5) plus
 * the dangling-reference defect the source project actually had
 * (§2.1.2 warning: the template referenced a landing-upstream proxy that
 * existed nowhere — the port MUST assert reference integrity instead of
 * copying it).
 *
 * Invariants:
 * 1. Landing server non-empty, port in 1..65535, protocol HTTP/SOCKS5/VLESS/TROJAN.
 * 2. Every chain's `dialer-proxy` resolves to an emitted transit proxy.
 * 3. A transit proxy must NOT itself contain `dialer-proxy:` (depth === 2).
 * 4. Optional strict protocol gate (VLESS+Reality / VLESS+WS+TLS / Trojan / VMess+WS).
 * 5. Unique proxy names (no duplicate transit or chain names).
 */

import { LandingProtocol } from '../../contracts/ProxyContracts';
import { ChainPair, ChainValidationIssue } from './ChainModel';

/** Issue codes (stable, unit-tested). */
export const ISSUE_LANDING_INVALID = 'landing_invalid';
export const ISSUE_DANGLING_DIALER_PROXY = 'dangling_dialer_proxy';
export const ISSUE_DEPTH_3 = 'depth_3';
export const ISSUE_PROTOCOL_GATE = 'protocol_gate';
export const ISSUE_DUPLICATE_NAME = 'duplicate_name';
export const ISSUE_DIALER_PROXY_CYCLE = 'dialer_proxy_cycle';

const SEVERITY_ERROR = 'error';

function issue(code: string, subject: string, message: string): ChainValidationIssue {
  const i: ChainValidationIssue = {
    code: code,
    severity: SEVERITY_ERROR,
    subject: subject,
    message: message
  };
  return i;
}

/**
 * Decode the body of a YAML double-quoted scalar.
 *
 * `ConfigBuilder.q()` emits `\\`, `\"`, `\n`, `\r`, `\t` and `\xXX` escapes,
 * so the validator MUST decode them before comparing a `dialer-proxy` target
 * with an emitted proxy name. Without this, a node label containing a quote,
 * a backslash or a control character produced a false
 * `dangling_dialer_proxy` issue.
 */
function unescapeDoubleQuoted(body: string): string {
  let out: string = '';
  let i: number = 0;
  while (i < body.length) {
    const ch: string = body.charAt(i);
    if (ch !== '\\' || i + 1 >= body.length) {
      out += ch;
      i++;
      continue;
    }
    const esc: string = body.charAt(i + 1);
    if (esc === 'n') {
      out += '\n';
      i += 2;
      continue;
    }
    if (esc === 'r') {
      out += '\r';
      i += 2;
      continue;
    }
    if (esc === 't') {
      out += '\t';
      i += 2;
      continue;
    }
    if (esc === '0') {
      out += '\0';
      i += 2;
      continue;
    }
    if (esc === 'x' && i + 4 <= body.length && isHexRun(body.substring(i + 2, i + 4))) {
      out += String.fromCharCode(parseInt(body.substring(i + 2, i + 4), 16));
      i += 4;
      continue;
    }
    // Airports ship flag emoji as `\U0001F1ED\U0001F1F0` or a `🇰`
    // surrogate pair; both MUST decode to the same rendered name as the raw
    // emoji so duplicate-name/reference comparisons see one string.
    if (esc === 'u' && i + 6 <= body.length && isHexRun(body.substring(i + 2, i + 6))) {
      out += String.fromCharCode(parseInt(body.substring(i + 2, i + 6), 16));
      i += 6;
      continue;
    }
    if (esc === 'U' && i + 10 <= body.length && isHexRun(body.substring(i + 2, i + 10))) {
      const codePoint: number = parseInt(body.substring(i + 2, i + 10), 16);
      if (codePoint >= 0 && codePoint <= 0x10FFFF) {
        out += String.fromCodePoint(codePoint);
        i += 10;
        continue;
      }
    }
    // `\\` -> `\`, `\"` -> `"`; unknown escapes decode to the escaped char
    // (identity), matching ConfigBuilder.unquoteYamlScalar().
    out += esc;
    i += 2;
  }
  return out;
}

/** True for a non-empty run of hex digits. */
function isHexRun(text: string): boolean {
  if (text.length === 0) {
    return false;
  }
  for (let i = 0; i < text.length; i++) {
    const c: number = text.charCodeAt(i);
    const digit: boolean = (c >= 48 && c <= 57) || (c >= 65 && c <= 70) || (c >= 97 && c <= 102);
    if (!digit) {
      return false;
    }
  }
  return true;
}

/**
 * Strip a trailing YAML comment from one scalar value (quote-aware).
 * Quotes only open a quoted scalar at the start of the value, matching YAML.
 */
function stripTrailingComment(value: string): string {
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

/** Extract a scalar `key: value` from YAML lines (empty when absent). */
export function yamlScalar(lines: Array<string>, key: string): string {
  let blockScalarColumn: number = -1;
  for (const line of lines) {
    const trimmed: string = line.trim();
    const indent: number = line.length - line.trimStart().length;
    if (blockScalarColumn >= 0) {
      if (trimmed.length === 0 || indent > blockScalarColumn) {
        continue;
      }
      blockScalarColumn = -1;
    }
    const scalarColumn: number = blockScalarKeyColumn(trimmed, indent);
    let entry: string = trimmed;
    // ChainBuilder transit/landing blocks are YAML list items (`- name: ...`);
    // strip the dash so the same scalar reader works for both styles.
    if (entry.startsWith('- ')) {
      entry = entry.substring(2).trim();
    }
    if (entry.startsWith(key + ':')) {
      const raw: string = stripTrailingComment(entry.substring(key.length + 1).trim()).trim();
      if (raw.startsWith('"') && raw.endsWith('"') && raw.length >= 2) {
        return unescapeDoubleQuoted(raw.substring(1, raw.length - 1));
      }
      if (raw.startsWith("'") && raw.endsWith("'") && raw.length >= 2) {
        // YAML single quotes escape an apostrophe by doubling it.
        return raw.substring(1, raw.length - 1).replace(/''/g, "'");
      }
      return raw;
    }
    if (scalarColumn >= 0) {
      blockScalarColumn = scalarColumn;
    }
  }
  return '';
}

export function hasBlockScalarField(lines: Array<string>, key: string): boolean {
  let blockScalarColumn: number = -1;
  for (const line of lines) {
    const trimmed: string = line.trim();
    const indent: number = line.length - line.trimStart().length;
    if (blockScalarColumn >= 0) {
      if (trimmed.length === 0 || indent > blockScalarColumn) {
        continue;
      }
      blockScalarColumn = -1;
    }
    let entry: string = trimmed;
    if (entry.startsWith('- ')) {
      entry = entry.substring(2).trim();
    }
    if (entry.startsWith(key + ':')) {
      const raw: string = stripTrailingComment(entry.substring(key.length + 1).trim()).trim();
      return YAML_BLOCK_SCALAR_HEADER_RE.test(raw);
    }
    const scalarColumn: number = blockScalarKeyColumn(trimmed, indent);
    if (scalarColumn >= 0) {
      blockScalarColumn = scalarColumn;
    }
  }
  return false;
}

const YAML_BLOCK_SCALAR_HEADER_RE: RegExp =
  /^(?:[!&][^ \t]*[ \t]+)*[|>](?:[1-9][+-]?|[+-][1-9]?)?(?:[ \t]+#.*)?$/;
const YAML_KEY_SEPARATOR_RE: RegExp = /:[ \t]/;

function blockScalarKeyColumn(trimmed: string, indent: number): number {
  let body: string = trimmed;
  let column: number = indent;
  while (body.startsWith('- ')) {
    const rest: string = body.substring(1);
    const entry: string = rest.trimStart();
    if (YAML_BLOCK_SCALAR_HEADER_RE.test(entry)) {
      return column;
    }
    column += 1 + rest.length - entry.length;
    body = entry;
  }
  if (body.startsWith('#')) {
    return -1;
  }
  const separator: RegExpExecArray | null = YAML_KEY_SEPARATOR_RE.exec(body);
  if (separator === null) {
    return -1;
  }
  return YAML_BLOCK_SCALAR_HEADER_RE.test(body.substring(separator.index + 1).trim()) ? column : -1;
}

/** Does the proxy have a non-empty `dialer-proxy:`? */
export function hasDialerProxy(lines: Array<string>): boolean {
  return yamlScalar(lines, 'dialer-proxy').length > 0;
}

/**
 * Strict transit protocol gate (port of `harmony_compatible?`, §2.1.4):
 * VLESS+Reality | VLESS+WS+TLS | VLESS+TCP+TLS | Trojan (bare or WS) |
 * VMess+WS | Hysteria2 (native TCP streams over QUIC).
 *
 * VLESS over plain TCP with TLS is a first-class chain-compatible transport
 * (an empty `network` key means TCP in mihomo). Only an unencrypted VLESS
 * transport is rejected.
 */
export function passesProtocolGate(lines: Array<string>): boolean {
  const type = yamlScalar(lines, 'type').toLowerCase();
  if (type.length === 0) {
    return false;
  }
  let hasReality = false;
  for (const line of lines) {
    const t = line.trim();
    if (t === 'reality-opts:' || t.startsWith('reality-opts: {')) {
      hasReality = true;
      break;
    }
  }
  const network = yamlScalar(lines, 'network').toLowerCase();
  const tls = yamlScalar(lines, 'tls').toLowerCase();
  const tlsOn = tls === 'true' || tls === 'yes';
  if (type === 'vless') {
    if (hasReality) {
      return true;
    }
    if (!tlsOn) {
      return false;
    }
    // Empty network = TCP (mihomo default); WS is the other supported shape.
    return network.length === 0 || network === 'tcp' || network === 'ws';
  }
  if (type === 'trojan') {
    return network.length === 0 || network === 'ws';
  }
  if (type === 'vmess') {
    return network === 'ws';
  }
  if (type === 'hysteria2') {
    return true;
  }
  return false;
}

export interface ChainValidationContext {
  pairs: Array<ChainPair>;
  /** Landing protocol/server/port to validate (once per pool). */
  landingProtocol: LandingProtocol;
  landingServer: string;
  landingPort: number;
  /** When true, run the strict transit protocol gate. */
  strictProtocolGate: boolean;
  /** All emitted proxy names (transit + chain + any extras). */
  emittedProxyNames: Array<string>;
}

// Walk the full known dialer graph iteratively, including malformed transits.
// A completed suffix is visited once; long chains cannot overflow the stack.
function validateDialerCycles(pairs: Array<ChainPair>, issues: Array<ChainValidationIssue>): void {
  const edges: Map<string, string> = new Map<string, string>();
  for (const pair of pairs) {
    edges.set(pair.transitName, yamlScalar(pair.transitYamlLines, 'dialer-proxy'));
    edges.set(pair.chainName, yamlScalar(pair.landingYamlLines, 'dialer-proxy'));
  }
  const done: Set<string> = new Set<string>();
  edges.forEach((_target: string, start: string): void => {
    if (done.has(start)) { return; }
    const path: Array<string> = [];
    const positions: Map<string, number> = new Map<string, number>();
    let current: string = start;
    while (current.length > 0 && edges.has(current) && !done.has(current)) {
      const cycleStart: number | undefined = positions.get(current);
      if (cycleStart !== undefined) {
        for (let i: number = cycleStart; i < path.length; i++) {
          issues.push(issue(ISSUE_DIALER_PROXY_CYCLE, path[i], 'dialer-proxy cycle detected'));
        }
        break;
      }
      positions.set(current, path.length);
      path.push(current);
      current = edges.get(current) ?? '';
    }
    for (const name of path) { done.add(name); }
  });
}

/**
 * Validate the whole build output. Returns all issues; an empty array means
 * the pool is structurally shippable.
 */
export function validateChainPool(ctx: ChainValidationContext): Array<ChainValidationIssue> {
  const issues: Array<ChainValidationIssue> = [];

  // 1. Landing endpoint sanity (once per pool).
  if (ctx.landingServer.trim().length === 0) {
    issues.push(issue(ISSUE_LANDING_INVALID, 'landing', 'landing server is empty'));
  }
  if (!Number.isFinite(ctx.landingPort) || Math.floor(ctx.landingPort) !== ctx.landingPort ||
    ctx.landingPort < 1 || ctx.landingPort > 65535) {
    issues.push(issue(ISSUE_LANDING_INVALID, 'landing', 'landing port out of range 1..65535'));
  }
  if (ctx.landingProtocol === LandingProtocol.HTTP || ctx.landingProtocol === LandingProtocol.SOCKS5
    || ctx.landingProtocol === LandingProtocol.VLESS || ctx.landingProtocol === LandingProtocol.TROJAN) {
    // allowed
  } else {
    issues.push(issue(ISSUE_LANDING_INVALID, 'landing', 'unsupported landing protocol'));
  }

  // 5. Unique proxy names across the whole emission set.
  const seen: Set<string> = new Set<string>();
  for (const name of ctx.emittedProxyNames) {
    if (seen.has(name)) {
      issues.push(issue(ISSUE_DUPLICATE_NAME, name, 'duplicate proxy name in output'));
    } else {
      seen.add(name);
    }
  }

  // Transit name index for reference resolution.
  const transitNames: Set<string> = new Set<string>();
  for (const pair of ctx.pairs) {
    transitNames.add(pair.transitName);
  }

  validateDialerCycles(ctx.pairs, issues);

  for (const pair of ctx.pairs) {
    // 2. dialer-proxy resolves to an emitted transit (dangling-ref check).
    const target = yamlScalar(pair.landingYamlLines, 'dialer-proxy');
    if (target.length === 0 || target === pair.chainName) {
      issues.push(issue(ISSUE_DANGLING_DIALER_PROXY, pair.chainName, 'chain is missing dialer-proxy'));
    } else if (!transitNames.has(target)) {
      issues.push(issue(ISSUE_DANGLING_DIALER_PROXY, pair.chainName,
        'dialer-proxy target not defined: ' + target));
    }
    // 3. Depth === 2: the transit must not itself be chained.
    if (hasDialerProxy(pair.transitYamlLines)) {
      issues.push(issue(ISSUE_DEPTH_3, pair.transitName, 'transit proxy is itself chained'));
    }
    const transitType: string = yamlScalar(pair.transitYamlLines, 'type').trim().toLowerCase();
    if (hasBlockScalarField(pair.transitYamlLines, 'type') ||
      transitType === 'direct' || transitType === 'relay' ||
      (ctx.strictProtocolGate && !passesProtocolGate(pair.transitYamlLines))) {
      issues.push(issue(ISSUE_PROTOCOL_GATE, pair.transitName, 'transit protocol not chain-compatible'));
    }
  }
  return issues;
}
