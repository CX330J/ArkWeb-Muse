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

/** True only for finite, non-negative integer network epochs. */
export function isValidRecoveryEpoch(epoch: number): boolean {
  return Number.isFinite(epoch) && Number.isInteger(epoch) && epoch >= 0 &&
    epoch <= Number.MAX_SAFE_INTEGER;
}

/**
 * A retained page gets ONE page-side online/reconnect signal per gate-open
 * epoch so [GatewayWS] reconnects immediately instead of waiting out backoff.
 */
export function shouldSignalRetainedPageRecovery(retainedDocument: boolean, gateOpen: boolean,
  epoch: number, lastSignaledEpoch: number): boolean {
  return retainedDocument && gateOpen && isValidRecoveryEpoch(epoch) &&
    epoch !== lastSignaledEpoch;
}

/**
 * Controlled reload decision for a retained page that logged a fatal chunk /
 * network error while the gate was cut. Requires a safe GET Muse document,
 * zero unsaved text input, no active stream and one attempt per epoch.
 */
export function shouldControlledReloadRetainedPage(retainedDocument: boolean, gateOpen: boolean,
  fatalPageError: boolean, safeGetUrl: boolean, unsavedInput: boolean, activeStream: boolean,
  epoch: number, lastReloadEpoch: number): boolean {
  if (!retainedDocument || !gateOpen || !fatalPageError || !safeGetUrl) {
    return false;
  }
  if (unsavedInput || activeStream) {
    return false;
  }
  return isValidRecoveryEpoch(epoch) && epoch !== lastReloadEpoch;
}

export const HANDOFF_RECOVERY_PROBE_NONE: string = '0';
export const HANDOFF_RECOVERY_PROBE_BLOCKED: string = '1';
export const HANDOFF_RECOVERY_PROBE_RELOAD: string = '2';

/**
 * Safe page recovery signal dispatched after the gate reopens on a retained
 * document: browser `online` events plus a namespaced epoch hint. Never
 * touches navigation state, forms or network requests directly.
 */
export function buildRetainedPageRecoverySignalScript(epoch: number): string {
  if (!isValidRecoveryEpoch(epoch)) {
    return '(function(){return "0";})();';
  }
  return [
    '(function(){try{',
    'var e=' + epoch.toString() + ';',
    'if(window.__museHandoffRecoveryEpoch===e){return "0";}',
    'window.__museHandoffRecoveryEpoch=e;',
    'try{if(typeof Event==="function"){window.dispatchEvent(new Event("online"));}}catch(err){}',
    'try{if(document&&document.dispatchEvent&&typeof Event==="function"){document.dispatchEvent(new Event("online"));}}catch(err){}',
    'try{if(typeof CustomEvent==="function"){window.dispatchEvent(new CustomEvent("muse:gate-open",{detail:{epoch:e}}));}}catch(err){}',
    'try{var hint=window.__museReconnectHint;if(typeof hint==="function"){hint(e);}}catch(err){}',
    'return "1";',
    '}catch(err){return "0";}})();'
  ].join('');
}

/**
 * Read-only page probe. Returns:
 *   "0" — no fatal chunk/network marker recorded by HANDOFF_PAGE_WATCH_JS
 *   "1" — fatal marker present, but the document is unsafe to reload
 *         (non-Muse, auth/oauth/api/token URL, unsaved input, active stream)
 *   "2" — fatal marker present and a controlled GET reload is safe
 */
export function buildRetainedPageRecoveryProbeScript(): string {
  return [
    '(function(){try{',
    'if(!window||window.__museHandoffFatal!==1){return "0";}',
    'var loc=window.location||location||{};',
    'var proto=String(loc.protocol||"").toLowerCase();',
    'var host=String(loc.hostname||"").toLowerCase();',
    'var port=String(loc.port||"");',
    'if(proto!=="https:"||!/(^|\\.)muse\\.ai$/.test(host)||(port!==""&&port!=="443")){return "1";}',
    'var path=String(loc.pathname||"/");',
    'var search=String(loc.search||"");',
    'var hash=String(loc.hash||"");',
    'var full=(path+search+hash).toLowerCase();',
    'if(/(^|\\/)(auth|oauth|oauth2|callback|logout|signin|signout|login|api)(\\/|\\?|#|$)/i.test(full)){return "1";}',
    'if(/[?&#](code|token|access_token|id_token|refresh_token|ticket|assertion)=/i.test(search+hash)){return "1";}',
    'var any=function(sel){try{if(document.querySelector){return !!document.querySelector(sel);}var l=document.querySelectorAll?document.querySelectorAll(sel):[];return !!(l&&l.length);}catch(e){return false;}};',
    'var stream="[aria-busy=true],[data-is-streaming=true],[data-streaming=true],[data-status=streaming],[data-message-status=streaming],button[aria-label*=stop i],button[title*=stop i],button[data-testid*=stop i],[role=button][aria-label*=stop i]";',
    'if(any(stream)){return "1";}',
    'var unsaved=false;',
    'var inputs=document.querySelectorAll?document.querySelectorAll("textarea,input,[contenteditable=true],[role=textbox]"):[];',
    'for(var i=0;i<inputs.length;i++){',
    'var el=inputs[i];if(!el){continue;}',
    'if(el.disabled===true||el.readOnly===true){continue;}',
    'var tag=String(el.tagName||"").toUpperCase();',
    'var type=String(el.type||"").toLowerCase();',
    'if(tag==="INPUT"){',
    'if(type==="hidden"||type==="button"||type==="submit"||type==="reset"||type==="checkbox"||type==="radio"||type==="file"||type==="range"||type==="color"||type==="image"){continue;}',
    'if(String(el.value||"").trim().length>0){unsaved=true;break;}',
    '}else if(tag==="TEXTAREA"){',
    'if(String(el.value||"").trim().length>0){unsaved=true;break;}',
    '}else{',
    'if(String(el.textContent||el.value||"").trim().length>0){unsaved=true;break;}',
    '}',
    '}',
    'if(unsaved){return "1";}',
    'return "2";',
    '}catch(e){return "1";}})();'
  ].join('');
}
