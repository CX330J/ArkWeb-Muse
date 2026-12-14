/**
 * HandoffGatePolicy.ets — pure document-retention decisions for the
 * fail-closed ArkWeb proxy gate.
 *
 * Kept free of any HarmonyOS Kit / ArkUI import so the local JSVM unit tests
 * (tools/test-network-handoff.cjs) can execute the EXACT policy the host uses
 * during a Wi-Fi <-> cellular bearer handoff.
 */

/**
 * Retain the DOM only when a visible document exists AND the native transport
 * owns (and can terminate) every socket. Without the protected ingress the
 * host must fall back to the destructive stop/about:blank path: a document
 * whose sockets bypass the loopback barrier could keep talking directly to
 * the old network.
 */
export function shouldPreserveDocumentAcrossHandoff(hasVisibleDocument: boolean,
  protectedIngress: boolean): boolean {
  return hasVisibleDocument && protectedIngress;
}

/**
 * Gate-reopen decision: reload the target document, or resume in place?
 *
 * A document retained across the handoff ALWAYS resumes in place — zero
 * `loadGateTarget()` / `reload()` / `refresh()`, even when the first-load
 * bookkeeping was reset by a remount or an aborted navigation. Only a
 * cold/unretained document follows the old first-load / needs-reload rules.
 */
export function shouldReloadOnGateReopen(retainedDocument: boolean, firstLoadDone: boolean,
  needsReloadOnGateOpen: boolean): boolean {
  if (retainedDocument) {
    return false;
  }
  return !firstLoadDone || needsReloadOnGateOpen;
}
