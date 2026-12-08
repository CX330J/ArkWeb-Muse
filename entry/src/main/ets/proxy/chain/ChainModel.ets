/**
 * ChainModel.ets — types + name model + landing quick-string parser for the
 * mihomo `dialer-proxy` two-hop engine.
 *
 * Ports the OpenWrt naming convention (analysis-openwrt.md §1.4):
 * `<role> | <airport> | <label>` with ` | ` as a LOAD-BEARING delimiter.
 * ArkWeb-Muse carries the `{role, airport, label}` struct explicitly and
 * formats it back with the same delimiter (the report's porting note).
 *
 * §2.1.1: per source node the pool mints exactly one transit
 * (`前置 | <airport> | <label>`) and one landing chain
 * (`Webshare | <airport> | <label>`), the chain's `dialer-proxy` naming its
 * own transit — pairing is implicit and 1:1.
 */

import { LandingProtocol, LandingExitConfig } from '../../contracts/ProxyContracts';

/**
 * One structural validation finding. `severity` is 'error' (pool must not
 * ship) or 'warning' (ship but surface). `code` is a stable identifier:
 * 'landing_invalid' | 'dangling_dialer_proxy' | 'depth_3' |
 * 'protocol_gate' | 'duplicate_name'.
 */
export interface ChainValidationIssue {
  code: string;
  severity: string;
  subject: string;
  message: string;
}

/** Transit role prefix (mihomo front hop). */
export const TRANSIT_ROLE = '前置';
/** Landing role prefix (mihomo chain exit). */
export const LANDING_ROLE = 'Webshare';
/** Load-bearing name delimiter. */
export const NAME_DELIMITER = ' | ';

/** Parsed three-field structured node name. */
export interface StructuredNodeName {
  role: 'transit' | 'landing' | 'plain';
  airport: string;
  label: string;
  raw: string;
}

/** One validated transit→chain pair ready for emission. */
export interface ChainPair {
  transitName: string;
  chainName: string;
  transitServer: string;
  transitPort: number;
  regionCode: string;
  airport: string;
  /** True when the transit label matches the near-region regex. */
  isNear: boolean;
  /** Sanitised transit YAML lines (verbatim keys, zero anchors). */
  transitYamlLines: Array<string>;
  /** Landing YAML lines (6 keys + dialer-proxy for HTTP). */
  landingYamlLines: Array<string>;
}

/** Full chain-pool build output. */
export interface ChainBuildOutput {
  pairs: Array<ChainPair>;
  /** Fallback group member order (champion first). */
  fallbackMembers: Array<string>;
  /** All emitted proxy lines (transit + landing). */
  extraProxiesYaml: Array<string>;
  /** All emitted proxy-group lines. */
  extraGroupsYaml: Array<string>;
  /** The `select` group users pick from. */
  primaryExitGroupName: string;
  /** Unique transit server hostnames (for the DIRECT bypass rules). */
  airportBypassDomains: Array<string>;
  validationIssues: Array<ChainValidationIssue>;
}

/** Parse result of a quick landing import string. */
export interface ParsedLandingInput {
  protocol: LandingProtocol;
  server: string;
  port: number;
  username: string;
  password: string;
}

/**
 * Parse a structured name. Anything that is not
 * `前置 | airport | label` / `Webshare | airport | label` (with the label
 * itself allowed to contain ` | `) is `plain`.
 *
 * Real airport labels carry their own qualifier segments
 * (`Webshare | ExampleAirport | 🇯🇵AWS-JP10 | ISP-Recommended`), so everything after
 * the airport slot is the label — never a 3-way-only split.
 */
export function parseStructuredName(raw: string): StructuredNodeName {
  const parts = raw.split(NAME_DELIMITER);
  if (parts.length >= 3) {
    const role = parts[0];
    const airport = parts[1];
    const label = parts.slice(2).join(NAME_DELIMITER);
    if (role === TRANSIT_ROLE) {
      return { role: 'transit', airport: airport, label: label, raw: raw };
    }
    if (role === LANDING_ROLE) {
      return { role: 'landing', airport: airport, label: label, raw: raw };
    }
  }
  return { role: 'plain', airport: '', label: raw, raw: raw };
}

/** Format a transit name: `前置 | <airport> | <label>`. */
export function formatTransitName(airport: string, label: string): string {
  return TRANSIT_ROLE + NAME_DELIMITER + airport + NAME_DELIMITER + label;
}

/** Format a landing chain name: `Webshare | <airport> | <label>`. */
export function formatLandingChainName(airport: string, label: string): string {
  return LANDING_ROLE + NAME_DELIMITER + airport + NAME_DELIMITER + label;
}

/**
 * NEAR-region regex port (`webshare-pool-sync.v2.rb:10`): HK/TW/JP/KR/SG in
 * their name variants. Used for the 邻近优选池 / 远端备用池 split.
 */
const NEAR_TOKENS: Array<string> = [
  '香港', '🇭🇰', 'hong kong', 'hongkong', 'hk', 'hkg',
  '台灣', '台湾', '台北', '🇹🇼', 'taiwan', 'taipei', 'tw', 'tpe',
  '日本', '東京', '东京', '大阪', '🇯🇵', 'japan', 'tokyo', 'osaka', 'jp',
  'nrt', 'kix',
  '韩国', '韓國', '首尔', '首爾', '🇰🇷', 'korea', 'seoul', 'kr', 'icn',
  '新加坡', '狮城', '獅城', '🇸🇬', 'singapore', 'sg', 'sgp', 'khh'
];

/**
 * Word-boundary aware near-region test on the node LABEL (not full name).
 *
 * ASCII 2- and 3-letter tokens (ISO-2 codes like `HK`/`JP`, IATA codes like
 * `HKG`/`NRT`) use a LETTER-ONLY boundary so `HK01`, `JP2` and `HK_03` all
 * match while `shop`/`skip`/`RUS` cannot. Digits and punctuation terminate a
 * token: an airport suffix (`HK01`) is still the Hong Kong node.
 */
export function isNearRegionLabel(label: string): boolean {
  const lower = label.toLowerCase();
  for (const token of NEAR_TOKENS) {
    if ((token.length === 2 || token.length === 3) && isAsciiWord(token)) {
      if (containsAsciiWord(lower, token)) {
        return true;
      }
    } else if (lower.indexOf(token) >= 0) {
      return true;
    }
  }
  return false;
}

function isAsciiWord(token: string): boolean {
  for (let i = 0; i < token.length; i++) {
    const c = token.charCodeAt(i);
    if (c < 97 || c > 122) {
      return false;
    }
  }
  return true;
}

/**
 * Letter-only boundary test.
 *
 * A token may be followed/preceded by DIGITS or punctuation (`HK01`, `JP2`,
 * `HK_03`, `hk-01`) — those are airport naming suffixes, not part of a
 * different word. Only an adjacent ASCII LETTER invalidates the match, so
 * `shop`/`skip`/`RUS` never masquerade as a near-region code.
 */
function containsAsciiWord(text: string, word: string): boolean {
  let from = 0;
  while (from <= text.length - word.length) {
    const idx = text.indexOf(word, from);
    if (idx < 0) {
      return false;
    }
    const beforeOk = idx === 0 || !isAsciiLetter(text.charAt(idx - 1));
    const end = idx + word.length;
    const afterOk = end >= text.length || !isAsciiLetter(text.charAt(end));
    if (beforeOk && afterOk) {
      return true;
    }
    from = idx + 1;
  }
  return false;
}

function isAsciiLetter(ch: string): boolean {
  const c = ch.charCodeAt(0);
  return (c >= 65 && c <= 90) || (c >= 97 && c <= 122);
}

/**
 * Parse a landing quick-import string (quick UX path):
 * - `host:port:user:pass` → HTTP
 * - `http://user:pass@host:port` → HTTP
 * - `socks5://user:pass@host:port` → SOCKS5
 * Returns null on malformed input (never throws).
 */
export function parseLandingQuickString(raw: string): ParsedLandingInput | null {
  const trimmed = raw.trim();
  if (trimmed.length === 0) {
    return null;
  }
  if (trimmed.startsWith('http://')) {
    return parseSchemeForm(trimmed.substring('http://'.length), LandingProtocol.HTTP);
  }
  if (trimmed.startsWith('socks5://')) {
    return parseSchemeForm(trimmed.substring('socks5://'.length), LandingProtocol.SOCKS5);
  }
  return parseHostColonForm(trimmed);
}

/** `user:pass@host:port` (scheme already stripped). */
function parseSchemeForm(rest: string, protocol: LandingProtocol): ParsedLandingInput | null {
  const at = rest.lastIndexOf('@');
  let userinfo = '';
  let hostport = rest;
  if (at >= 0) {
    userinfo = rest.substring(0, at);
    hostport = rest.substring(at + 1);
  }
  const colon = hostport.lastIndexOf(':');
  if (colon <= 0 || colon === hostport.length - 1) {
    return null;
  }
  const server = hostport.substring(0, colon);
  const portNum = parseInt(hostport.substring(colon + 1));
  if (isNaN(portNum) || portNum < 1 || portNum > 65535 || server.length === 0) {
    return null;
  }
  let username = '';
  let password = '';
  const uColon = userinfo.indexOf(':');
  if (uColon >= 0) {
    username = userinfo.substring(0, uColon);
    password = userinfo.substring(uColon + 1);
  } else if (userinfo.length > 0) {
    username = userinfo;
  }
  const out: ParsedLandingInput = {
    protocol: protocol,
    server: server,
    port: portNum,
    username: username,
    password: password
  };
  return out;
}

/** `host:port:user:pass` (2, 3 or 4 fields; 2 fields = no auth). */
function parseHostColonForm(s: string): ParsedLandingInput | null {
  const parts = s.split(':');
  if (parts.length < 2 || parts.length > 4) {
    return null;
  }
  const server = parts[0];
  const portNum = parseInt(parts[1]);
  if (server.length === 0 || isNaN(portNum) || portNum < 1 || portNum > 65535) {
    return null;
  }
  const out: ParsedLandingInput = {
    protocol: LandingProtocol.HTTP,
    server: server,
    port: portNum,
    username: parts.length >= 3 ? parts[2] : '',
    password: parts.length >= 4 ? parts[3] : ''
  };
  return out;
}

/**
 * Convert a parsed quick input to a LandingExitConfig skeleton (secrets
 * arrive as already-encrypted payloads via ISecureVault).
 */
export function landingConfigFromQuick(parsed: ParsedLandingInput, name: string,
  passwordEncrypted: string): LandingExitConfig {
  const cfg: LandingExitConfig = {
    enabled: true,
    name: name,
    protocol: parsed.protocol,
    server: parsed.server,
    port: parsed.port,
    username: parsed.username,
    passwordEncrypted: passwordEncrypted,
    uuidOrSecretEncrypted: '',
    sni: '',
    skipCertVerify: false
  };
  return cfg;
}
