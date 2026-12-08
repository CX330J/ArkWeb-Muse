/**
 * ChainBuilder.ets — emits mihomo `dialer-proxy` two-hop YAML.
 *
 * Ports (analysis-openwrt.md):
 * - §2.1.3 `harmony_front` mobile normalisation: strip `ech-opts`, strip
 *   `support-x25519mlkem768` inside `reality-opts`, strip `alterId`/`cipher`/
 *   empty `flow` on VLESS, drop nil values — and NEVER emit YAML anchors
 *   (strings are built, never serialised from shared objects).
 * - §2.1.3 `harmony_chain`: the landing chain is rebuilt with exactly six
 *   keys + `dialer-proxy` (verified shape in `harmony-ai.yaml.redacted:1952`).
 * - §2.7 group topology: `Muse · 链式出口` (select) → `自动容灾优选`
 *   (SELECT, disable-udp) + `邻近优选池` (select) + `远端备用池` (select).
 *   The fallback group is a plain `select` on purpose: `StickyHealthController`
 *   drives it through `PUT /proxies/自动容灾优选` (HTTP 200). A mihomo
 *   `fallback` group rejects that call with HTTP 400 `Must be a Selector`,
 *   which silently broke both auto-select and sticky failover.
 * - NO `DIRECT` member is ever emitted in `Muse · 链式出口` or
 *   `自动容灾优选`: an empty pool fails closed through `REJECT` so traffic can
 *   never bypass the proxy chain.
 * - EVERY string scalar this builder SYNTHESIZES (renamed transit/chain
 *   names, landing server/username/password/uuid/sni/servername/dialer-proxy)
 *   and every inline group member is quoted through `ConfigBuilder.q()`:
 *   airport labels containing `, # : [ ] "` can neither corrupt the YAML nor
 *   split an inline member. Provider-owned transit lines stay verbatim
 *   (they were already valid YAML from the normalizer).
 * - §2.5: unique transit server hostnames → airportBypassDomains.
 */

import {
  ChainAdvancedConfig,
  LandingExitConfig,
  LandingProtocol,
  ProxyNode
} from '../../contracts/ProxyContracts';
import {
  ChainBuildOutput,
  ChainPair,
  ChainValidationIssue,
  formatLandingChainName,
  formatTransitName,
  isNearRegionLabel,
  LANDING_ROLE,
  NAME_DELIMITER,
  parseStructuredName
} from './ChainModel';
import { composeFallbackOrder, FallbackRow } from './FallbackComposer';
import { validateChainPool } from './ChainValidator';
import { filterRealProxyNodes, q } from '../config/ConfigBuilder';
import { DEFAULT_CANDIDATE_POOL_SIZE, DEFAULT_MAX_SLOTS_PER_HOST } from '../core/ProxyConstants';

/** Primary select group users pick from. */
export const GROUP_PRIMARY = 'Muse · 链式出口';
/** Sticky-controller-driven disaster-recovery group (type: select). */
export const GROUP_FALLBACK = '自动容灾优选';
/** Near-region pool. */
export const GROUP_NEAR = '邻近优选池';
/** Remote backup pool. */
export const GROUP_REMOTE = '远端备用池';

/** Alternate landing-role prefix used by some imported chain names. */
export const CHAIN_PREFIX: string = '落地';

/**
 * Map a landing chain name back to its 1:1 transit (front) name:
 *   `Webshare | <airport> | <label>` -> `前置 | <airport> | <label>`
 *   `落地 | <airport> | <label>`     -> `前置 | <airport> | <label>`
 * Returns '' when the input is not a landing-chain name. The label may
 * itself contain the ` | ` delimiter, so the split is done left-to-right
 * (role, airport, rest-of-label) instead of a naive exact 3-way split.
 */
export function resolveTransitNameForChain(chainName: string): string {
  const parsed = parseStructuredName(chainName);
  if (parsed.role === 'landing') {
    return formatTransitName(parsed.airport, parsed.label);
  }
  const firstDelim: number = chainName.indexOf(NAME_DELIMITER);
  if (firstDelim > 0) {
    const role: string = chainName.substring(0, firstDelim);
    if (role === LANDING_ROLE || role === CHAIN_PREFIX) {
      const rest: string = chainName.substring(firstDelim + NAME_DELIMITER.length);
      const secondDelim: number = rest.indexOf(NAME_DELIMITER);
      if (secondDelim > 0) {
        const airport: string = rest.substring(0, secondDelim);
        const label: string = rest.substring(secondDelim + NAME_DELIMITER.length);
        if (label.length > 0) {
          return formatTransitName(airport, label);
        }
      }
    }
  }
  return '';
}

/**
 * Sanitise transit lines for the mobile core (port of `harmony_front`):
 * - rename the `name:` scalar to `newName`;
 * - strip the whole `ech-opts` block (top-level key with nested lines);
 * - strip `support-x25519mlkem768` inside `reality-opts`;
 * - for VLESS strip `alterId`, `cipher`, and empty `flow`;
 * - drop nil/empty-value lines;
 * - emit ZERO YAML anchors (also rejects incoming anchor aliases).
 */
export function sanitizeTransitLinesForMobile(lines: Array<string>, newName: string): Array<string> {
  const out: Array<string> = [];
  let inEchOpts = 0;
  const type = scalarOf(lines, 'type').toLowerCase();
  const isVless = type === 'vless';
  for (const line of lines) {
    // Reject YAML anchors/aliases outright — never propagate them.
    if (line.includes(': &') || line.includes(': *') || line.trim().startsWith('- &')
      || line.trim().startsWith('*')) {
      continue;
    }
    const trimmed = line.trim();
    // ech-opts block: skip key line and any deeper-indented children.
    if (inEchOpts > 0) {
      if (trimmed.length === 0) {
        continue;
      }
      const indent = line.length - line.trimStart().length;
      if (indent > inEchOpts) {
        continue;
      }
      inEchOpts = 0; // fell back to the parent level
    }
    if (trimmed.startsWith('ech-opts:')) {
      const indent = line.length - line.trimStart().length;
      inEchOpts = indent;
      continue;
    }
    // VLESS mobile-hostile keys.
    if (isVless) {
      if (trimmed.startsWith('alterId:')) {
        continue;
      }
      if (trimmed.startsWith('cipher:')) {
        continue;
      }
      if (trimmed.startsWith('flow:')) {
        const flowVal = trimmed.substring('flow:'.length).trim();
        if (flowVal.length === 0 || flowVal === '""' || flowVal === "''") {
          continue;
        }
      }
    }
    // reality-opts legacy post-quantum flag.
    if (trimmed.startsWith('support-x25519mlkem768:')) {
      continue;
    }
    // Rename the name scalar (list-style `- name:` or map-style `name:`).
    // ALWAYS quoted: airport labels routinely contain `,`, `#`, `:`, `[`,
    // `]` or `"`, which would corrupt the YAML (or split an inline member)
    // if emitted bare.
    if (trimmed.startsWith('- name:')) {
      out.push('- name: ' + q(newName));
      continue;
    }
    if (trimmed.startsWith('name:')) {
      out.push('  name: ' + q(newName));
      continue;
    }
    // Drop nil values.
    if (/^[A-Za-z-]+:\s*(~|null|Null|NULL)\s*$/.test(trimmed)) {
      continue;
    }
    out.push(line);
  }
  return out;
}

function scalarOf(lines: Array<string>, key: string): string {
  for (const line of lines) {
    const trimmed = line.trim();
    if (trimmed.startsWith(key + ':')) {
      let v = trimmed.substring(key.length + 1).trim();
      if (v.startsWith('"') && v.endsWith('"') && v.length >= 2) {
        v = v.substring(1, v.length - 1);
      }
      return v;
    }
  }
  return '';
}

/**
 * Build landing proxy lines. HTTP is the EXACT 6-key + dialer-proxy shape
 * verified in `harmony-ai.yaml`; SOCKS5/VLESS/TROJAN follow mihomo schema.
 *
 * EVERY string scalar is quoted through the shared ConfigBuilder `q()`:
 * landing passwords and SNI/host values may contain `#`, `:`, `"` or spaces,
 * and an unquoted `#` would truncate the value as a YAML comment.
 */
export function buildLandingProxyLines(chainName: string, transitName: string,
  landing: LandingExitConfig, decryptedSecret: string): Array<string> {
  const lines: Array<string> = [];
  lines.push('- name: ' + q(chainName));
  if (landing.protocol === LandingProtocol.HTTP) {
    lines.push('  type: http');
    lines.push('  server: ' + q(landing.server));
    lines.push('  port: ' + landing.port);
    lines.push('  username: ' + q(landing.username));
    lines.push('  password: ' + q(decryptedSecret));
    lines.push('  dialer-proxy: ' + q(transitName));
    return lines;
  }
  if (landing.protocol === LandingProtocol.SOCKS5) {
    lines.push('  type: socks5');
    lines.push('  server: ' + q(landing.server));
    lines.push('  port: ' + landing.port);
    if (landing.username.length > 0) {
      lines.push('  username: ' + q(landing.username));
      lines.push('  password: ' + q(decryptedSecret));
    }
    lines.push('  dialer-proxy: ' + q(transitName));
    return lines;
  }
  if (landing.protocol === LandingProtocol.VLESS) {
    lines.push('  type: vless');
    lines.push('  server: ' + q(landing.server));
    lines.push('  port: ' + landing.port);
    lines.push('  uuid: ' + q(decryptedSecret));
    lines.push('  udp: true');
    lines.push('  tls: true');
    if (landing.sni.length > 0) {
      lines.push('  servername: ' + q(landing.sni));
    }
    if (landing.skipCertVerify) {
      lines.push('  skip-cert-verify: true');
    }
    lines.push('  dialer-proxy: ' + q(transitName));
    return lines;
  }
  // TROJAN.
  lines.push('  type: trojan');
  lines.push('  server: ' + q(landing.server));
  lines.push('  port: ' + landing.port);
  lines.push('  password: ' + q(decryptedSecret));
  if (landing.sni.length > 0) {
    lines.push('  sni: ' + q(landing.sni));
  }
  if (landing.skipCertVerify) {
    lines.push('  skip-cert-verify: true');
  }
  lines.push('  dialer-proxy: ' + q(transitName));
  return lines;
}

/** Join group members as a quoted inline YAML flow list body. */
function quotedMembers(members: Array<string>): string {
  const quoted: Array<string> = [];
  for (let i = 0; i < members.length; i++) {
    quoted.push(q(members[i]));
  }
  return quoted.join(', ');
}

interface CandidateRow {
  node: ProxyNode;
  transitName: string;
  chainName: string;
  healthScore: number;
  degraded: boolean;
}

/**
 * Build the validated chained pool.
 *
 * @param candidates admissible transit nodes (already static-filtered)
 * @param chainConfig chained-mode advanced config
 * @param decryptedLandingSecret plaintext secret (decrypted via ISecureVault
 *        by the caller; never persisted, never logged)
 * @param healthScores node name → chain health score (lower is better)
 * @param degradedHosts hostnames currently degraded (demoted to tail)
 * @param championName the live active chain to pin at #1
 */
export function buildChainedPool(candidates: Array<ProxyNode>, chainConfig: ChainAdvancedConfig,
  decryptedLandingSecret: string, healthScores: Map<string, number>, degradedHosts: Set<string>,
  championName: string): ChainBuildOutput {
  const issues: Array<ChainValidationIssue> = [];
  const pairs: Array<ChainPair> = [];
  const airportBypass: Array<string> = [];
  const bypassSeen: Set<string> = new Set<string>();
  const emittedNames: Array<string> = [];

  const poolSize = chainConfig.fallbackPoolSize > 0
    ? chainConfig.fallbackPoolSize : DEFAULT_CANDIDATE_POOL_SIZE;
  const maxShared = chainConfig.maxSlotsPerSharedHost > 0
    ? chainConfig.maxSlotsPerSharedHost : DEFAULT_MAX_SLOTS_PER_HOST;

  // 0. Automatic info/banner filtering: dummy nodes must never become a
  //    transit hop (a "剩余流量" pseudo-node in the relay pool would blackhole
  //    the whole chain). The helper keeps the original list when every node
  //    would be dropped, so a tiny hand-written pool still works.
  const realCandidates: Array<ProxyNode> = filterRealProxyNodes(candidates);

  // 1. Mint one transit+chain pair per candidate (implicit 1:1 pairing).
  //    Every node carries its airport (subscription) tag, so the composer can
  //    alternate ALL imported providers for true multi-provider failover.
  const rows: Array<CandidateRow> = [];
  for (const node of realCandidates) {
    const parsed = parseStructuredName(node.name);
    const airport = parsed.role === 'plain' ? (node.airport.length > 0 ? node.airport : 'airport')
      : parsed.airport;
    const label = parsed.role === 'plain' ? node.name : parsed.label;
    const transitName = formatTransitName(airport, label);
    const chainName = formatLandingChainName(airport, label);
    const transitLines = sanitizeTransitLinesForMobile(node.lines, transitName);
    const landingLines = buildLandingProxyLines(chainName, transitName,
      chainConfig.landing, decryptedLandingSecret);
    const hs = healthScores.has(node.name) ? healthScores.get(node.name)! : Number.MAX_SAFE_INTEGER;
    rows.push({
      node: node,
      transitName: transitName,
      chainName: chainName,
      healthScore: hs,
      degraded: degradedHosts.has(node.server)
    });
    if (!bypassSeen.has(node.server)) {
      bypassSeen.add(node.server);
      airportBypass.push(node.server);
    }
  }

  // 2. Fallback order via the 4-pass host-aware composer.
  const composerRows: Array<FallbackRow> = rows.map((r: CandidateRow): FallbackRow => {
    const label = parseStructuredName(r.node.name).label;
    const fr: FallbackRow = {
      name: r.chainName,
      server: r.node.server,
      port: r.node.port,
      country: r.node.regionCode.length > 0 ? r.node.regionCode : 'ZZ',
      isNear: isNearRegionLabel(label),
      isTrojan: r.node.type === 'trojan',
      healthScore: r.healthScore,
      degraded: r.degraded,
      airport: r.node.airport
    };
    return fr;
  });
  const championChainName = championName.length > 0 ? championName : '';
  const ordered = composeFallbackOrder(composerRows, poolSize, maxShared, championChainName);

  // 3. Emit only the ordered subset as pairs (keeps output minimal).
  const orderedNames: Set<string> = new Set<string>();
  for (const row of ordered) {
    orderedNames.add(row.name);
  }
  const nameToRow: Map<string, CandidateRow> = new Map<string, CandidateRow>();
  for (const r of rows) {
    nameToRow.set(r.chainName, r);
  }
  for (const row of ordered) {
    const src = nameToRow.get(row.name);
    if (src === undefined) {
      continue;
    }
    const label = parseStructuredName(src.node.name).label;
    const pair: ChainPair = {
      transitName: src.transitName,
      chainName: src.chainName,
      transitServer: src.node.server,
      transitPort: src.node.port,
      regionCode: src.node.regionCode,
      airport: src.node.airport,
      isNear: isNearRegionLabel(label),
      transitYamlLines: sanitizeTransitLinesForMobile(src.node.lines, src.transitName),
      landingYamlLines: buildLandingProxyLines(src.chainName, src.transitName,
        chainConfig.landing, decryptedLandingSecret)
    };
    pairs.push(pair);
  }

  // 4. Group membership: fallback members, near pool, remote pool.
  const fallbackMembers: Array<string> = ordered.map((r: FallbackRow): string => r.name);
  const nearMembers: Array<string> = [];
  const remoteMembers: Array<string> = [];
  for (const pair of pairs) {
    if (pair.isNear) {
      nearMembers.push(pair.chainName);
    } else {
      remoteMembers.push(pair.chainName);
    }
  }
  for (const p of pairs) {
    emittedNames.push(p.transitName);
    emittedNames.push(p.chainName);
  }

  // 5. YAML emission — proxies then groups (strings, zero anchors).
  const extraProxiesYaml: Array<string> = [];
  for (const pair of pairs) {
    for (const line of pair.transitYamlLines) {
      extraProxiesYaml.push(line);
    }
    for (const line of pair.landingYamlLines) {
      extraProxiesYaml.push(line);
    }
  }

  const extraGroupsYaml: Array<string> = [];
  // NO `DIRECT` member: a leaked direct route would expose the raw device IP.
  // Every group name and every inline member is double-quoted: chain names
  // carry the ` | ` delimiter plus arbitrary airport labels (commas, `#`,
  // `[`, `]`, quotes), so bare emission would corrupt the YAML or split a
  // member inside `ConfigBuilder`'s inline-list parser.
  extraGroupsYaml.push('- name: ' + q(GROUP_PRIMARY));
  extraGroupsYaml.push('  type: select');
  extraGroupsYaml.push('  proxies: [' +
    quotedMembers([GROUP_FALLBACK, GROUP_NEAR, GROUP_REMOTE]) + ']');
  // `type: select` (NOT `fallback`): StickyHealthController switches this
  // group through `PUT /proxies/自动容灾优选`; mihomo rejects that REST call
  // on a fallback group with HTTP 400 `Must be a Selector`.
  extraGroupsYaml.push('- name: ' + q(GROUP_FALLBACK));
  extraGroupsYaml.push('  type: select');
  extraGroupsYaml.push('  disable-udp: true');
  if (fallbackMembers.length > 0) {
    extraGroupsYaml.push('  proxies: [' + quotedMembers(fallbackMembers) + ']');
  } else {
    // Fail closed — never silently fall back to DIRECT.
    extraGroupsYaml.push('  proxies: [' + q('REJECT') + ']');
  }
  extraGroupsYaml.push('- name: ' + q(GROUP_NEAR));
  extraGroupsYaml.push('  type: select');
  extraGroupsYaml.push('  disable-udp: true');
  if (nearMembers.length > 0) {
    extraGroupsYaml.push('  proxies: [' + quotedMembers(nearMembers) + ']');
  } else {
    extraGroupsYaml.push('  proxies: [' + q(GROUP_FALLBACK) + ']');
  }
  extraGroupsYaml.push('- name: ' + q(GROUP_REMOTE));
  extraGroupsYaml.push('  type: select');
  extraGroupsYaml.push('  disable-udp: true');
  if (remoteMembers.length > 0) {
    extraGroupsYaml.push('  proxies: [' + quotedMembers(remoteMembers) + ']');
  } else {
    extraGroupsYaml.push('  proxies: [' + q(GROUP_FALLBACK) + ']');
  }

  // 6. Validation.
  const validationIssues = validateChainPool({
    pairs: pairs,
    landingProtocol: chainConfig.landing.protocol,
    landingServer: chainConfig.landing.server,
    landingPort: chainConfig.landing.port,
    strictProtocolGate: chainConfig.strictProtocolGate,
    emittedProxyNames: emittedNames
  });
  for (const vi of validationIssues) {
    issues.push(vi);
  }

  const output: ChainBuildOutput = {
    pairs: pairs,
    fallbackMembers: fallbackMembers,
    extraProxiesYaml: extraProxiesYaml,
    extraGroupsYaml: extraGroupsYaml,
    primaryExitGroupName: GROUP_PRIMARY,
    airportBypassDomains: airportBypass,
    validationIssues: issues
  };
  return output;
}
