/**
 * WebEnhancementScripts.ets — clean, site-agnostic mobile web enhancements.
 *
 * Zero coupling to ChatGPT/OpenAI/Qwen selectors: every snippet below only
 * relies on standard Web platform APIs. The document-start scripts are
 * injected through `runJavaScriptOnDocumentStart` (array-ordered, since API
 * 15) with `ScriptItem.scriptRules` limiting them to the Muse web origins.
 * The one-shot `[MUSE_PERF]` probe is injected later through
 * `runJavaScriptOnDocumentEnd` (Iteration 24D, `buildDeferredEnhancementScripts`)
 * so its ~4 KB never sit on the pre-FCP critical path.
 *
 * ICON-BOOST AUDIT (Iteration 40A, live-proven in iter38a): the bottom 6-tab
 * icon blink is page-owned — Next.js hydration tears the 6 SSR `<svg>` icons
 * out of the fixed bottom `<nav>` for ~1.3–1.8 s (`navsvg 6 → 0 → 6`, while
 * `navy/navh` stay fixed). ICON_BOOST therefore runs ZERO SVG repair passes
 * and performs ZERO writes on page-owned nodes:
 *  - ONE document-start `<style id="__museSvgSafeRaster">` rule
 *    (`nav svg{filter:opacity(0.999);}`, specificity 0,0,2, no `!important`)
 *    keeps only bottom-nav SVGs on Skia's safe offscreen raster path; a direct-childList
 *    guard on `<head>` / `<html>` re-appends the sheet if hydration removes
 *    it.
 *  - ONE non-mutating `#__museNavGlyphHold` overlay may be mounted during a
 *    <= 20 s cold-start window: when the bottom `<nav>` (`rect.top >
 *    innerHeight*0.55`, `rect.width > innerWidth*0.65`) shows `>= 5` visible
 *    (`>= 12 px`, not CSS-hidden, computed opacity `>= 0.5`) `<svg>` icons,
 *    their deep clones plus exact viewport rectangles are snapshotted; if
 *    hydration drops ANY slot (`n < shots.length`, including a PARTIAL
 *    dropout like 6 → 2), only the clones whose saved center has no live
 *    full-opacity icon nearby are placed over the empty/faded circles, so
 *    surviving glyphs are never double-drawn (Iteration 44A). The layer is
 *    hidden as soon as every live icon is back (Iteration 42A: HIDE the layer
 *    but STAY ARMED, so a second collapse is still covered) or after a
 *    3,500 ms per-mount failsafe. Only the 20 s deadline or
 *    `document.hidden` permanently disarms and disconnects the observer.
 *    Cloned SVGs keep their internal `<defs>`/`<mask>`/`<clipPath>` ids
 *    (rewritten to unique `__mgh_<idx>_<id>` names, never stripped) and
 *    `<defs>`/`<mask>`/`<clipPath>` descendants are never repainted, so
 *    masked/clipped icons survive the clone. Iteration 46A renders each
 *    prepared clone into a pre-decoded `data:image/svg+xml;charset=utf-8,`
 *    `<img>` bitmap (inline-clone fallback when `XMLSerializer` is absent),
 *    so the continuity layer is also immune to Skia's inline-SVG
 *    path-tessellation drop. Each clone/image also carries
 *    `filter: opacity(0.999)` and the private overlay performs one
 *    synchronous display-list record on itself (never on live page nodes).
 *  - Iteration 46A adds ONE laser-scoped display-list reset for the OTHER
 *    live-sweep signature: React hydration replacing the 6 bottom-`<nav>`
 *    `<svg>` nodes IN PLACE (`n === 6`, all still mounted) leaves Skia's
 *    first paint of the long paths blank for 1–3 frames. The same cold-start
 *    `MutationObserver` scans only the ADDED subtrees, and for a newly
 *    inserted `<svg>` inside the bottom `<nav>` (JS expando
 *    `!svg.__museNavSvgFixed`, no `data-*` writes) with a `>= 80` char
 *    `path@d` and `rect.width/height >= 12 px` it marks the expando and
 *    queues the node for ONE batched `requestAnimationFrame`
 *    `display:none → offsetHeight → restore` reset (at most 6 nodes). A
 *    zero-layout insertion (`rect.width === 0`) gets ONE 80 ms follow-up
 *    re-check, still at most one reset per node. No full-document scan and
 *    no reset ever runs twice on the same node.
 *  - Iteration 50 closes the LAST residual ghost frames (iter49a §A.2–A.7:
 *    7/54 with zero navigations). The pill fade is page-owned and the live
 *    DOM keeps `n = 6` / opacity 1, so the childList observer and
 *    `checkHold()` are structurally blind to the raster-only loss of the 4
 *    long-path glyphs. As soon as `snap()` produces a snapshot, every shot
 *    carries `long: hasLongPath(svg)` and its `<img>` bitmap is explicitly
 *    pre-decoded (`img.decode()` warm, rejection swallowed), then a
 *    PROACTIVE `#__museNavGlyphHold` mount covers ONLY the `long === true`
 *    slots (Feed/Ideas/Goals/Library — never Chat/More) with those textures
 *    while the live `<svg>` nodes are left completely untouched. D10/D14
 *    live proof: an `<img>` that loads while its ancestor is DETACHED never
 *    paints when that subtree is appended later in ArkWeb, so the overlay
 *    div is connected to the document FIRST and every held glyph is a
 *    FRESH `<img>` appended to it BEFORE its data-URL `src` is assigned
 *    (cache hit; load starts on a connected element) — `mountMissing()`
 *    gets the same treatment. The layer is promoted into the CSS top layer
 *    (guarded `showPopover()`) and forces exactly ONE synchronous
 *    display-list record on ITSELF via `offsetWidth` (the pinned
 *    two-`offsetHeight`-site contract stays intact). Held bitmaps carry no
 *    filter. Teardown:
 *    one hard cap at NAV_HYDRATION_HOLD_MAX_MS (10,000 ms from mount) and,
 *    once `load` fires, NAV_HYDRATION_HOLD_AFTER_LOAD_MS (4,500 ms after
 *    load — whichever deadline is sooner), plus an INSTANT user-intent
 *    cancel: a capture-phase passive `pointerdown`/`touchstart` on the
 *    bottom nav ends the hold before the tap's active-state paints, so a
 *    tab switch in the first seconds is never masked. The DCL+300 snapshot
 *    can predate the settled layout (viewport meta + hydration move the
 *    fixed nav down without any `resize` event — Iter 50 D1 live proof), so
 *    the four `prime()` samples still refresh the snapshot, and every
 *    `checkHold()` while the hold is mounted re-syncs the mounted `<img>`
 *    rects IN PLACE from the LIVE icons by horizontal slot index
 *    (`snap()`/`findIcons()` order). A > 2 px l/t/w/h shift rewrites only
 *    the style (the decoded texture stays mounted, so no destroy/remount
 *    flicker), and the stored shot rect follows so a later `mountMissing()`
 *    takeover uses the same fresh geometry. While the hold is active,
 *    `checkHold()` keeps the layer when `n >= shots.length` and lets
 *    `mountMissing()` take over cleanly on a real `n < shots.length` DOM
 *    removal. `scanNavSvg()` also queues
 *    a newly inserted vector child's enclosing nav `<svg>` (path-level
 *    hydration replacement), and `navProbe()` treats a vector node under a
 *    `<nav>` as strong so the observer reaches that scan. Still ZERO
 *    `attributeFilter` / attribute observation.
 *  - Meta CDN preconnects are deferred to `load + 1000 ms` (iter38a §2.2:
 *    zero `static` / `scontent` requests are needed for first paint), and
 *    the regional `scontent-*.fbcdn.net` learner starts in the same pass.
 *  - Broken `<img>` one-shot retry, offscreen `decoding="async"` and the
 *    bounded idle Next.js chunk prewarm are unchanged.
 *
 * SCROLL-PERF AUDIT (Iteration 3, extended in 24D/40A): no snippet below
 * registers a `scroll` / `mousemove` listener, and no MutationObserver
 * watches `document.body` or `characterData`. The document-start observers
 * are exactly: the style-restoration guard (direct `childList` on
 * `<head>`/`<html>` only, O(1) `getElementById` guard per callback) and the
 * cold-start nav-glyph observer (`childList` + `subtree` on
 * `document.documentElement`, active <= 20 s and disconnected on the first
 * hydration recovery / failsafe / resize / hidden transition). Streaming
 * text nodes are rejected with one O(1) `nodeType` check before any DOM
 * query. Iteration 49D narrows the observer further: only a mutation whose
 * target or changed subtree touches `<nav>` queues a coalesced frame
 * check. Stylesheet changes coalesce into a trailing check. Ordinary chat
 * mutations schedule no layout reads. The perf probe is callback-only and
 * disconnects inside its single
 * post-load report — it never polls. Only scroll listeners default to
 * passive on root targets (SCROLL_PERF_JS), and the tap/hover fix is pure
 * injected CSS: zero JS runs on touchstart/touchend, so the tap path never
 * pays a DOM walk, a style recalc or a click-retargeting attribute write.
 */

import {
  SESSION_COOLDOWN_MS,
  TAG_COOLDOWN_MS,
  TITLE_STARTUP_GRACE_MS
} from '../core/notifications/NotificationModels';
import { FB_CONTENT_CDN_ORIGIN, FB_STATIC_CDN_ORIGIN, MUSE_PERF_LOG_PREFIX } from './WebLifecycle';
import { NOTIFICATION_KEYBOARD_INTENT_JS } from './WebNotificationKeyboard';
import { WEB_BACKGROUND_REPLY_OBSERVER, WEB_NOTIFICATION_CONTENT_HELPERS, WEB_UNREAD_REPLY_HELPERS } from './WebNotificationContent';

/** Scope DOM tasks to the document, suspending them across BFCache visits. */
function withDomLifetime(script: string, key: string): string {
  const owned: string = script
    .replace(/((?:window|document)(?:\.visualViewport)?)\.addEventListener\(/g, 'listen($1,')
    .replace(/window\.requestIdleCallback/g, 'requestIdleCallback');
  return [
    '(function(){',
    'var g=globalThis,w=window,key="__museLifetime_' + key + '";',
    'if(w[key])return;w[key]=true;',
    'var stopped=false,suspended=false,seq=0,tasks=new Map(),observers=new Set(),listeners=[];',
    'function arm(j){var r=function(t){tasks.delete(j.t);if(!stopped&&!suspended)j.f(t);};if(j.k===1&&g.requestAnimationFrame)j.i=g.requestAnimationFrame(r);else if(j.k===2&&w.requestIdleCallback)j.i=w.requestIdleCallback(r,{timeout:j.m});else j.i=g.setTimeout(r,j.m);}',
    'function task(f,m,k){if(stopped)return 0;var j={t:++seq,f:f,m:m||0,k:k,i:0};tasks.set(j.t,j);if(!suspended)arm(j);return j.t;}',
    'function cancel(j){if(j.k===1&&g.cancelAnimationFrame)g.cancelAnimationFrame(j.i);else if(j.k===2&&w.cancelIdleCallback)w.cancelIdleCallback(j.i);else g.clearTimeout(j.i);}',
    'function setTimeout(f,m){return task(f,m,0);}function clearTimeout(i){var j=tasks.get(i);if(j){cancel(j);tasks.delete(i);}}',
    'function requestAnimationFrame(f){return task(f,16,1);}function cancelAnimationFrame(i){clearTimeout(i);}',
    'function requestIdleCallback(f,o){return task(f,o&&o.timeout||16,2);}',
    'function listen(target,type,fn,opts){if(stopped||!target||!target.addEventListener)return;target.addEventListener(type,fn,opts);listeners.push([target,type,fn,opts]);}',
    'function ownedObserver(Native){if(!Native)return undefined;return function(fn,opts){var o=new Native(function(a,b){if(!stopped&&!suspended)fn(a,b);},opts),s=new Map(),ob=o.observe,dc=o.disconnect,un=o.unobserve;',
    'var r={o:o,s:s,ob:ob,dc:dc};o.observe=function(t,p){s.set(t,p);observers.add(r);if(!suspended)ob.call(o,t,p);};o.disconnect=function(){s.clear();observers.delete(r);dc.call(o);};if(un)o.unobserve=function(t){s.delete(t);un.call(o,t);};return o;};}',
    'var MutationObserver=ownedObserver(g.MutationObserver),PerformanceObserver=ownedObserver(g.PerformanceObserver),IntersectionObserver=ownedObserver(g.IntersectionObserver);',
    'function cleanup(event){if(stopped)return;suspended=true;tasks.forEach(cancel);observers.forEach(function(r){r.dc.call(r.o);});if(event&&event.persisted)return;',
    // Defer teardown until the browser finishes dispatching pagehide listeners.
    'stopped=true;g.setTimeout(function(){listeners.forEach(function(v){if(v[0].removeEventListener)v[0].removeEventListener(v[1],v[2],v[3]);});tasks.forEach(cancel);tasks.clear();observers.clear();listeners=[];if(w.removeEventListener){w.removeEventListener("pagehide",cleanup);w.removeEventListener("pageshow",restore);}},0);',
    '}',
    'function restore(event){if(stopped||!suspended||!event.persisted)return;suspended=false;observers.forEach(function(r){r.s.forEach(function(p,t){r.ob.call(r.o,t,p);});});tasks.forEach(arm);}',
    'w.addEventListener("pagehide",cleanup);w.addEventListener("pageshow",restore);',
    owned,
    '})();'
  ].join('');
}

/** Default script rule list — Muse web origins only. */
export const DEFAULT_SCRIPT_RULES: Array<string> = ['https://muse.ai', 'https://*.muse.ai'];

/** Compatibility alias used by the theme report script on Muse pages. */
export const THEME_BRIDGE_NAME: string = 'museThemeBridge';

const THEME_REPORT_TEMPLATE: string =
  '(function(){try{var BRIDGE=\'__MUSE_BRIDGE__\';' +
  'if(window.__museThemeReportInstalled){return;}' +
  'window.__museThemeReportInstalled=true;' +
  'var epoch=0;' +
  'var media=window.matchMedia(\'(prefers-color-scheme: dark)\');' +
  'var report=function(){try{var bridge=window[BRIDGE]||window.museNotifyBridge;' +
  'if(!bridge||typeof bridge.report!==\'function\')return;' +
  'if(!window[BRIDGE])window[BRIDGE]=bridge;' +
  'var root=document.documentElement,body=document.body,theme=(root&&root.getAttribute(\'data-theme\'))||' +
  '(body&&body.getAttribute(\'data-theme\'))||\'\',dark,source,bg=\'\';' +
  'if(/^(dark|night)$/i.test(theme)){dark=true;source=\'attribute\';}' +
  'else if(/^(light|day)$/i.test(theme)){dark=false;source=\'attribute\';}' +
  'else{try{var el=body||root;bg=el?window.getComputedStyle(el).backgroundColor:\'\';' +
  'if((!bg||bg===\'transparent\'||/rgba\\([^)]*,\\s*0\\s*\\)$/.test(bg))&&root&&body)bg=window.getComputedStyle(root).backgroundColor||bg;' +
  'var m=bg.match(/rgba?\\(([^)]+)\\)/),parts=m?m[1].split(\',\'):[];' +
  'if(parts.length>=3&&parts[3]!==\'0\'){dark=(Number(parts[0])*299+Number(parts[1])*587+Number(parts[2])*114)<128000;source=\'background\';}' +
  '}catch(e){}}if(typeof dark!==\'boolean\'){dark=media.matches;source=\'system\';}' +
  'bridge.report(JSON.stringify({dark:dark,source:source,epoch:Date.now()*1000+(++epoch)}));}catch(e){}};' +
  'if(typeof media.addEventListener===\'function\'){media.addEventListener(\'change\',report);}' +
  'else if(typeof media.addListener===\'function\'){media.addListener(report);}' +
  // Theme attributes live on <html>/<body>. Avoid observing chat descendants.
  'if(window.MutationObserver&&document.documentElement){var themeBody=null,themeObserver=new window.MutationObserver(function(records){try{' +
  'var changed=observeThemeBody();for(var i=0;i<records.length&&!changed;i++){if(records[i].type===\'attributes\'&&records[i].attributeName===\'data-theme\')changed=true;}' +
  'if(changed)report();}catch(e){}});' +
  'var observeThemeBody=function(){var body=document.body;if(body&&body!==themeBody){themeBody=body;themeObserver.observe(body,{attributes:true,attributeFilter:[\'data-theme\']});return true;}return false;};' +
  'themeObserver.observe(document.documentElement,{attributes:true,attributeFilter:[\'data-theme\'],childList:true});observeThemeBody();' +
  'document.addEventListener(\'DOMContentLoaded\',observeThemeBody,{once:true});}' +
  'document.addEventListener(\'DOMContentLoaded\',report,{once:true});' +
  'window.addEventListener(\'load\',report,{once:true});' +
  'report();}catch(e){}})();';

/**
 * Instant-tap CSS (Iteration 12D, blueprint findings #10; broadened for
 * tap-latency parity).
 *
 * The previous revision ran an O(DOM depth) `matches(':hover')` walk on EVERY
 * `touchend` and set `pointer-events: none` on the tap chain for 120 ms —
 * forcing style recalcs exactly on the click path and risking swallowed or
 * retargeted synthetic clicks on buttons. This revision is pure injected
 * CSS, so zero JS runs on a tap:
 *
 *  - `touch-action: manipulation` on interactive elements removes the
 *    browser's double-tap-to-zoom 300 ms delay (0 ms instant tap) without
 *    disabling page-owned pan/pinch gestures (`*` is deliberately NOT used,
 *    so canvas/gesture surfaces keep their own `touch-action`; images and
 *    video are also excluded so pinch-zoom stays available).
 *  - `-webkit-tap-highlight-color: transparent` removes the native tap
 *    highlight overlay.
 *  - Inside `@media (hover: none)` the hover transitions on those elements
 *    are zeroed, so a post-tap sticky `:hover` state snaps instead of
 *    animating. The hover list deliberately omits `[tabindex]` so a focusable
 *    sheet container (`data-slot="sheet-content"`) never gets its
 *    SHEET_MOTION_CSS transition duration overridden while hovered. This is
 *    strictly CSS-only: NO `pointer-events: none`, no attribute mutation, no
 *    listener and no layout write on the click chain — reply/review
 *    notification controls (buttons, textareas, contenteditable editors)
 *    keep their pointerdown behavior untouched.
 *  - Iteration 16A/20C folds the `html,body{overscroll-behavior-y:contain}`
 *    containment into this document-start sheet, so vertical overscroll
 *    never chains into HarmonyOS edge gestures from frame 0 — with no
 *    per-page `runJavaScript` IPC round trip on Muse origins.
 *    `WebLifecycle.buildScrollSmoothnessScript()` stays exported for the
 *    third-party OAuth popup origins (`WebOAuthSheet.ets`), which do not
 *    receive this document-start sheet.
 *
 * The `<style id>` guard makes repeated document-start injections harmless.
 */
const SHEET_MOTION_CSS: string =
  '@media (prefers-reduced-motion:no-preference){' +
  // Keep text, colors and filters out of the site's broad 500 ms transition.
  '[data-slot="sheet-content"]{transition-property:transform,translate!important;' +
  'transition-duration:140ms!important}' +
  '[data-slot="sheet-content"][data-state="open"],[data-slot="sheet-overlay"][data-state="open"]' +
  '{animation-duration:140ms!important;animation-delay:0ms!important}' +
  '[data-slot="sheet-content"][data-state="closed"],[data-slot="sheet-overlay"][data-state="closed"]' +
  '{animation-duration:100ms!important;animation-delay:0ms!important}' +
  'body > [data-slot="sheet-content"]:has(> nav)' +
  '{transition-property:transform,translate!important;transition-duration:140ms!important;' +
  'filter:none!important;will-change:transform}' +
  // Start partway into the site's slide so the first rendered frame already shows the sidebar.
  'body > [data-slot="sheet-content"][data-state="open"]:has(> nav)' +
  '{animation-duration:120ms!important;animation-delay:-24ms!important}' +
  '[data-slot="sheet-overlay"]{transition-property:opacity!important}' +
  '[data-slot="sheet-content"][data-state="open"][data-muse-sheet-replacement],' +
  '[data-slot="sheet-content"][data-state="open"]:has([data-slot="sheet-header"] ' +
  ':is([aria-label="Back" i],[aria-label^="返回"],[title="Back" i]))' +
  '{opacity:1!important;animation:none!important;transition-duration:0s!important}' +
  '[data-slot="sheet-overlay"][data-state="open"][data-muse-sheet-replacement]' +
  '{animation:none!important;transition-duration:0s!important}' +
  // Keep the exit animation name so the site's presence handler still unmounts the old sheet.
  'body > [data-state="closed"][data-muse-sheet-retiring]' +
  '{opacity:0!important;animation-duration:1ms!important;transition:none!important}}' +
  // Settings route panes keep the departing page mounted for 300 ms; shorten
  // only those nested panes so old labels cannot slide over the new page.
  '[data-slot="sheet-content"] .w-full.transition-transform.duration-300' +
  '{transition-duration:1ms!important;transition-delay:0ms!important}' +
  // The departing pane can outlive its route while the parent sheet remains
  // visible. Hide both off-screen directions to prevent stale text painting
  // over the newly active settings page.
  '[data-slot="sheet-content"] .w-full.transition-transform.duration-300.translate-x-full,' +
  '[data-slot="sheet-content"] .w-full.transition-transform.duration-300.-translate-x-full' +
  '{visibility:hidden!important}';

/** Keep the native update callback and promises; skip mobile chat snapshots
 * that overlap live text during ArkWeb composition. */
export const CHAT_ROUTE_TRANSITION_JS: string = [
  '(function(){',
  'if(window.__museChatTransitionInstalled||typeof document.startViewTransition!=="function"){return;}',
  'window.__museChatTransitionInstalled=true;',
  'var original=document.startViewTransition;',
  'document.startViewTransition=function(){',
  'var kind=document.documentElement.getAttribute("data-hatch-view-transition");',
  'var transition=Reflect.apply(original,this,arguments);',
  'if(kind==="hatch-mobile-push"||kind==="hatch-mobile-pop"){',
  'transition.skipTransition();',
  // Skipping rejects ready; updateCallbackDone and finished remain native.
  'transition.ready.catch(function(){});',
  '}',
  'return transition;',
  '};',
  '})();'
].join('');

// A whole-sheet replacement such as More → Settings should land in its final
// position. A still-mounted closing sheet can be replaced across DOM commits.
// Keep the incoming marker until it closes and let stacked sheets enter normally.
const SHEET_REPLACEMENT_JS: string = [
  '(function(){',
  '  if (window.__museSheetReplacementObserved) return;',
  '  window.__museSheetReplacementObserved = true;',
  '  const panel = \'[data-slot="sheet-content"]\';',
  '  const overlay = \'[data-slot="sheet-overlay"]\';',
  '  const marker = "data-muse-sheet-replacement";',
  '  const retiring = "data-muse-sheet-retiring";',
  '  const isPortalSlot = node => node.nodeType === 1 && (node.matches(panel) || node.matches(overlay));',
  '  const isOpen = node => node.getAttribute("data-state") === "open";',
  '  const start = () => {',
  '    const body = document.body;',
  '    if (!body) return;',
  '    let previous = [];',
  '    let exiting = null;',
  '    let reportedOpen = null;',
  '    const markPair = (sheet, attribute, state) => {',
  '      if (sheet.parentNode !== body || sheet.getAttribute("data-state") !== state) return;',
  '      sheet.setAttribute(attribute, "");',
  '      const backdrop = sheet.previousElementSibling;',
  '      if (backdrop && backdrop.matches(overlay) && backdrop.getAttribute("data-state") === state) {',
  '        backdrop.setAttribute(attribute, "");',
  '      }',
  '    };',
  '    const observeSheets = () => {',
  '      const slots = Array.from(body.children).filter(isPortalSlot);',
  '      const open = slots.filter(node => node.matches(panel) && isOpen(node));',
  '      const departing = previous[previous.length - 1];',
  '      const arriving = open[open.length - 1];',
  '      for (const slot of slots) slot.removeAttribute(isOpen(slot) ? retiring : marker);',
  '      if (departing && !open.includes(departing)) exiting = departing;',
  '      if (arriving && exiting && arriving !== exiting && !previous.includes(arriving)) {',
  '        markPair(arriving, marker, "open");',
  '        markPair(exiting, retiring, "closed");',
  '      }',
  '      if (arriving || (exiting && !slots.includes(exiting))) exiting = null;',
  '      previous = open;',
  // Reuse this direct-body observer; streaming content never reaches native.
  '      const bridge = window.museNotifyBridge;',
  '      if (bridge && typeof bridge.setSheetOpen === "function" && reportedOpen !== (open.length > 0)) {',
  '        try { bridge.setSheetOpen(open.length > 0); reportedOpen = open.length > 0; } catch (error) {}',
  '      }',
  '      observer.disconnect();',
  '      observer.observe(body, { childList: true });',
  '      for (const slot of slots) {',
  '        observer.observe(slot, { attributes: true, attributeFilter: ["data-state"] });',
  '      }',
  '    };',
  '    const observer = new MutationObserver(changes => {',
  '      for (let i = 0; i < changes.length; i++) {',
  '        const change = changes[i];',
  '        if (change.type === "attributes") { observeSheets(); return; }',
  '        const added = change.addedNodes;',
  '        for (let j = 0; j < added.length; j++) {',
  '          if (isPortalSlot(added[j])) { observeSheets(); return; }',
  '        }',
  '        const removed = change.removedNodes;',
  '        for (let j = 0; j < removed.length; j++) {',
  '          if (isPortalSlot(removed[j])) { observeSheets(); return; }',
  '        }',
  '      }',
  '    });',
  '    observeSheets();',
  '  };',
  '  if (document.body) start();',
  '  else document.addEventListener("DOMContentLoaded", start, { once: true });',
  '})();'
].join('');

const TOUCH_RESPONSE_CONTROL_SELECTOR: string =
  'a,button,[role="button"],[role="menuitem"],[role="menuitemradio"],' +
  '[role="menuitemcheckbox"],[role="option"],[role="tab"],[role="switch"],' +
  '[role="checkbox"],[role="radio"],[role="combobox"],[aria-haspopup],' +
  '[data-radix-collection-item],[tabindex],' +
  'input,textarea,select,summary,label,[contenteditable="true"]';

/**
 * Coarse-pointer hover neutralizer. Mirrors the interactive control list
 * WITHOUT `[tabindex]`: a focusable sheet container must keep its
 * SHEET_MOTION_CSS transition duration while hovered by a touch tap.
 */
const TOUCH_RESPONSE_HOVER_SELECTOR: string =
  'a:hover,button:hover,[role="button"]:hover,[role="menuitem"]:hover,' +
  '[role="menuitemradio"]:hover,[role="menuitemcheckbox"]:hover,' +
  '[role="option"]:hover,[role="tab"]:hover,[role="switch"]:hover,' +
  '[role="checkbox"]:hover,[role="radio"]:hover,[role="combobox"]:hover,' +
  '[aria-haspopup]:hover,[data-radix-collection-item]:hover,' +
  'input:hover,textarea:hover,select:hover,summary:hover,label:hover,' +
  '[contenteditable="true"]:hover';

/**
 * Touch-response CSS exported so the policy is unit-testable without a live
 * page. Every interactive control gets `manipulation` (zero double-tap wait)
 * while page pan/pinch, sheet motion and reply/review notification flows stay
 * untouched.
 */
export const TOUCH_RESPONSE_CSS: string =
  'html,body{overscroll-behavior-y:contain;-webkit-tap-highlight-color:transparent}' +
  TOUCH_RESPONSE_CONTROL_SELECTOR + '{' +
  'touch-action:manipulation;-webkit-tap-highlight-color:transparent}' +
  '@media (hover:none){' +
  TOUCH_RESPONSE_HOVER_SELECTOR + '{' +
  'transition-duration:0s!important;transition-delay:0s!important}' +
  '}' +
  '@media (prefers-reduced-motion:reduce){html{scroll-behavior:auto}}';

const HOVER_FIX_JS_BODY: string =
  '(function(){try{' +
  'var STYLE_ID=\'muse-tap-css\';' +
  'var CSS=' + JSON.stringify(TOUCH_RESPONSE_CSS + SHEET_MOTION_CSS) + ';' +
  'var inject=function(){try{' +
  'var head=document.head||document.documentElement;' +
  'if(!head){return;}' +
  'if(document.getElementById&&document.getElementById(STYLE_ID)){return;}' +
  'var style=document.createElement(\'style\');style.id=STYLE_ID;' +
  'style.textContent=CSS;head.appendChild(style);' +
  '}catch(e){}};' +
  'if(document.head||document.documentElement){inject();}' +
  'else{document.addEventListener(\'DOMContentLoaded\',inject,{once:true});}' +
  '}catch(e){}})();';

/**
 * Upper bound on the notification body forwarded through the bridge. The
 * native side renders `NOTIFICATION_CONTENT_LONG_TEXT`, so a real 280-char
 * reply preview fits without being truncated to a stub.
 */
export const WEB_NOTIFICATION_MAX_BODY_CHARS: number = 300;
/** Upper bound on one extracted preview (payload field, stream, or DOM text). */
export const WEB_NOTIFICATION_MAX_PREVIEW_CHARS: number = 280;
/** Upper bound on the buffered background streaming reply per stream key. */
export const WEB_NOTIFICATION_DELTA_BUFFER_CHARS: number = 320;
/**
 * Max concurrently buffered background streams. A multi-hour session can
 * open many chats; the oldest buffer is evicted FIFO so memory stays tiny.
 */
export const WEB_NOTIFICATION_MAX_ACTIVE_STREAMS: number = 4;
/** Max DOM elements inspected backwards by the background preview fallback. */
export const WEB_NOTIFICATION_DOM_PREVIEW_WALK: number = 12;
/** Max chars of a thread/approval title embedded in a notification title. */
export const WEB_NOTIFICATION_TITLE_MAX_CHARS: number = 48;
/** Max chars of a task name embedded in a notification title. */
export const WEB_NOTIFICATION_TASK_TITLE_MAX_CHARS: number = 36;
/**
 * Upper bound of the in-page `window.__museNotifyBridgeErrors` counter.
 * Only a bounded number is kept; notification content/PII is never logged.
 */
export const WEB_NOTIFICATION_BRIDGE_ERROR_LIMIT: number = 1000;

/**
 * `window.Notification` → native HarmonyOS notification bridge.
 *
 * STRICT ORIGIN SCOPE: injected only on `https://muse.ai` / `https://*.muse.ai`
 * (scriptRules + a hostname guard inside the IIFE). Third-party OAuth / SSO
 * pages must never see a replaced `window.Notification`.
 *
 * Behaviour:
 *  - `new Notification(title, opts)` forwards a structured payload through
 *    `bridge.notifyPayload(JSON)` (falling back to the legacy
 *    `bridge.notify(title, body, tag)` while MuseWebHost still exposes only
 *    the 3-arg form). `opts.onclick` is stored but NEVER invoked at
 *    construction time — the page did not receive a user click. An empty
 *    body falls back to the bounded background DOM preview, and every body
 *    is clamped to WEB_NOTIFICATION_MAX_BODY_CHARS so the native
 *    NOTIFICATION_CONTENT_LONG_TEXT preview receives the full text.
 *  - `Notification.permission` queries the real native permission through
 *    `bridge.isEnabled()` (no unconditional 'granted' lie).
 *  - `close()` asks the native side to cancel the matching tag.
 *  - A targeted `<title>` observer records a baseline, ignores the first
 *    TITLE_STARTUP_GRACE_MS after load, only reports while backgrounded
 *    (`!isForeground()` or `document.hidden`), and throttles
 *    TAG_COOLDOWN_MS/tag + SESSION_COOLDOWN_MS/session. Those three values
 *    are imported from NotificationModels so the JS shim and the native
 *    NotificationThrottle can never drift apart.
 *    Iteration 31F: a title transition is only forwarded when it carries an
 *    unread count ("(3) Muse" / "[2] Muse" / "Muse (4)") or an unread marker
 *    (bullet characters, a literal asterisk, unread/新消息/new message);
 *    bare "Muse" and page navigation churn are dropped in JS before
 *    crossing the bridge. The parsed unread count and the latest bounded
 *    background DOM preview ride the payload
 *    with `source: "title"`, so the native brand-only guard can suppress
 *    empty title events without losing real unread transitions.
 *    The observer is bound directly to the `<title>` element (childList +
 *    characterData + subtree) instead of the whole `<head>` subtree, so
 *    `<style>`/`<link>`/`<meta>` churn never schedules a title check. A
 *    minimal non-subtree `{childList:true}` observer on `<head>` only
 *    rebinds the title observer when a `<title>` is added/replaced.
 *  - A read-only `window.WebSocket` Proxy observes `message` events and
 *    reports terminal/alert metadata (`message.assistant`,
 *    `delta.message_done`, `approval_request`).
 *    Streaming deltas reuse the page's parse when available. A bounded
 *    backlog covers unparsed frames without per-token native IPC or timers.
 *    Iteration 49D takes ONE visibility snapshot per frame and computes the
 *    suppression probe once, after the marker gate: a backgrounded document
 *    never calls `isForeground()` at all. Foreground completion frames parse
 *    routing ids for cloud receipts; text extraction and DOM work stay off.
 *    Across foreground/background and conversation switches, up to
 *    WEB_NOTIFICATION_MAX_ACTIVE_STREAMS streams buffer
 *    WEB_NOTIFICATION_DELTA_BUFFER_CHARS chars of `delta.text_append` text
 *    keyed by session/message, and the terminal frame emits that real
 *    assembled reply (payload text → stream buffer → bounded DOM preview →
 *    neutral fallback). Task events carry the real task name/summary and
 *    approval events the real tool/description instead of fixed stubs. No
 *    message text, prompt or token is ever logged. Foreground receipts carry
 *    completion ids; reply text is neither extracted nor forwarded.
 */
const WEB_NOTIFICATION_BRIDGE_JS_BODY: string =
  '(function(){try{' +
  'var host=String(location.hostname||"").toLowerCase();' +
  'if(!/(^|\\.)muse\\.ai$/.test(host)){return;}' +
  'var bridge=window.museNotifyBridge;' +
  'if(!bridge){return;}' +
  'if(window.__museNotifyBridgeInstalled){return;}' +
  'window.__museNotifyBridgeInstalled=true;' +
  'var hasFn=function(name){try{return typeof bridge[name]==="function";}catch(e){return false;}};' +
  'var safeText=function(v){return(v===undefined||v===null)?"":String(v);};' +
  'var isEnabled=function(){try{return hasFn("isEnabled")?bridge.isEnabled()===true:true;}catch(e){return true;}};' +
  'var isForeground=function(){try{return hasFn("isForeground")?bridge.isForeground()===true:false;}catch(e){return false;}};' +
  'var permission=function(){return isEnabled()?"granted":"denied";};' +
  'var eventSeq=0;' +
  // ---- Iteration 31F: real message/task/approval preview extraction ----
  // All bounds are embedded from the exported ArkTS constants so the shim
  // and the mirrored Hypium tests can never drift apart.
  'var MAX_BODY_CHARS=' + WEB_NOTIFICATION_MAX_BODY_CHARS.toString() + ';' +
  'var PREVIEW_MAX=' + WEB_NOTIFICATION_MAX_PREVIEW_CHARS.toString() + ';' +
  'var DELTA_BUFFER_CHARS=' + WEB_NOTIFICATION_DELTA_BUFFER_CHARS.toString() + ';' +
  'var MAX_ACTIVE_STREAMS=' + WEB_NOTIFICATION_MAX_ACTIVE_STREAMS.toString() + ';' +
  'var DOM_PREVIEW_WALK=' + WEB_NOTIFICATION_DOM_PREVIEW_WALK.toString() + ';' +
  'var TITLE_MAX_CHARS=' + WEB_NOTIFICATION_TITLE_MAX_CHARS.toString() + ';' +
  'var TASK_TITLE_MAX_CHARS=' + WEB_NOTIFICATION_TASK_TITLE_MAX_CHARS.toString() + ';' +
  'var MAX_BRIDGE_ERRORS=' + WEB_NOTIFICATION_BRIDGE_ERROR_LIMIT.toString() + ';' +
  // Readable text only: strings are whitespace-collapsed and clamped; arrays
  // of content blocks ([{type:"text",text:"..."}]) are joined; nested objects
  // are probed in a fixed priority order. Numbers/booleans are never treated
  // as text (raw ids/status must not leak into a preview).
  'var collapseText=function(v){try{' +
  'return safeText(v).replace(/\\s+/g," ").replace(/^\\s+|\\s+$/g,"");' +
  '}catch(e){return "";}};' +
  'var clampText=function(v,max){try{' +
  'var t=collapseText(v);' +
  'if(max>0&&t.length>max){t=t.slice(0,max);}' +
  'return t;}catch(e){return "";}};' +
  'var clampRaw=function(v,max){try{' +
  'var t=safeText(v).replace(/^\\s+|\\s+$/g,"");' +
  'if(max>0&&t.length>max){t=t.slice(0,max);}' +
  'return t;}catch(e){return "";}};' +
  WEB_NOTIFICATION_CONTENT_HELPERS +
  'var TEXT_FIELDS=["text","content","body","message","summary","description",' +
  '"prompt","preview","title","name","task_title","action","tool_name","reason","error",' +
  '"delta","text_append"];' +
  'var extractText=function(v,depth){try{' +
  'if(v===undefined||v===null){return "";}' +
  'var d=depth||0;' +
  'if(d>3){return "";}' +
  'if(typeof v==="string"){return clampText(v,PREVIEW_MAX);}' +
  'if(typeof v!=="object"){return "";}' +
  'if(Array.isArray(v)){' +
  'var parts=[];var count=v.length<8?v.length:8;' +
  'for(var i=0;i<count;i++){' +
  'var part=extractText(v[i],d+1);' +
  'if(part.length>0){parts.push(part);}' +
  '}' +
  'return clampText(parts.join(" "),PREVIEW_MAX);' +
  '}' +
  'for(var f=0;f<TEXT_FIELDS.length;f++){' +
  'var field=TEXT_FIELDS[f];' +
  'if(v[field]===undefined||v[field]===null){continue;}' +
  'var text=extractText(v[field],d+1);' +
  'if(text.length>0){return text;}' +
  '}' +
  'return "";' +
  '}catch(e){return "";}};' +
  // Streaming variant: preserves leading/trailing whitespace inside each
  // delta chunk so "Hel" + "lo " + "world" assembles to "Hello world".
  // The terminal frame collapses the assembled text once, before posting.
  'var extractStreamText=function(v,depth){try{' +
  'if(v===undefined||v===null){return "";}' +
  'var d=depth||0;' +
  'if(d>3){return "";}' +
  'if(typeof v==="string"){' +
  'return v.length>DELTA_BUFFER_CHARS?v.slice(0,DELTA_BUFFER_CHARS):v;}' +
  'if(typeof v!=="object"){return "";}' +
  'if(Array.isArray(v)){' +
  'var parts=[];var count=v.length<8?v.length:8;' +
  'for(var i=0;i<count;i++){' +
  'var part=extractStreamText(v[i],d+1);' +
  'if(part.length>0){parts.push(part);}' +
  '}' +
  'return parts.join("");' +
  '}' +
  'for(var f=0;f<TEXT_FIELDS.length;f++){' +
  'var field=TEXT_FIELDS[f];' +
  'if(v[field]===undefined||v[field]===null){continue;}' +
  'var text=extractStreamText(v[field],d+1);' +
  'if(text.length>0){return text;}' +
  '}' +
  'return "";' +
  '}catch(e){return "";}};' +
  // "(3) Muse" / "[2] Muse" / "3 Muse" / "Muse (4)" → 3 / 2 / 3 / 4.
  'var parseUnreadCount=function(title){try{' +
  'var t=safeText(title).replace(/^\\s+|\\s+$/g,"");' +
  'if(t.length===0){return 0;}' +
  'var match=/^\\(\\s*(\\d{1,4})\\s*\\)/.exec(t)||/^\\[\\s*(\\d{1,4})\\s*\\]/.exec(t)' +
  '||/^(\\d{1,4})[\\s\\u00b7|\\-]/.exec(t)' +
  '||/\\(\\s*(\\d{1,4})\\s*\\)\\s*$/.exec(t)||/\\[\\s*(\\d{1,4})\\s*\\]\\s*$/.exec(t);' +
  'if(!match){return 0;}' +
  'var n=Number(match[1]);' +
  'if(!isFinite(n)||n<=0){return 0;}' +
  'return Math.floor(n);' +
  '}catch(e){return 0;}};' +
  'var hasUnreadMarker=function(title){try{' +
  'var t=safeText(title);' +
  'if(t.length===0){return false;}' +
  'if(/^[\\s]*[\\u2022\\u25cf\\u00b7*]/.test(t)){return true;}' +
  'var lower=t.toLowerCase();' +
  'return lower.indexOf("unread")>=0||t.indexOf("新消息")>=0' +
  '||lower.indexOf("new message")>=0;' +
  '}catch(e){return false;}};' +
  // Bounded background-only DOM fallback: the last few assistant/message
  // elements, walking backwards at most DOM_PREVIEW_WALK nodes per selector.
  // The reader refuses to touch the DOM while the page is visible, so
  // foreground browsing pays exactly zero.
  'var DOM_SELECTORS=["[data-message-role=\\"assistant\\"] [data-hatch-assistant-message-body]",' +
  '"[data-message-role=\\"assistant\\"]","[data-message-author-role=\\"assistant\\"]",' +
  '"[data-role=\\"assistant\\"]"];' +
  'var DOM_CHROME_SELECTOR="nav,header,footer,textarea,input,button,form,' +
  '[role=\\"navigation\\"],[role=\\"banner\\"],[role=\\"contentinfo\\"]";' +
  'var isTimestampLike=function(t){try{' +
  'if(t.length===0){return true;}' +
  'if(/^[.\\u2026\\u00b7*\\s-]+$/.test(t)){return true;}' +
  'if(/^\\d{1,2}:\\d{2}(\\s*[AaPp]\\.?[Mm]\\.?)?$/.test(t)){return true;}' +
  'if(/^(just now|刚刚|\\d+\\s*(s|m|h|d|sec|secs|min|mins|hour|hours|day|days|' +
  '秒|分钟|小时|天)\\s*(ago|前)?)$/i.test(t)){return true;}' +
  'return false;}catch(e){return false;}};' +
  'var readDomNodeText=function(el){try{' +
  'if(!el||el.isConnected===false){return "";}' +
  'if(el.closest&&el.closest(DOM_CHROME_SELECTOR)){return "";}' +
  'var raw=typeof el.innerText==="string"?el.innerText:el.textContent;' +
  'var text=clampText(raw,PREVIEW_MAX);' +
  // A backgrounded document can expose an empty innerText while textContent
  // still carries the rendered reply; fall back instead of losing the preview.
  'if(text.length===0&&typeof el.textContent==="string"){' +
  'text=clampText(el.textContent,PREVIEW_MAX);}' +
  'if(text.length===0||isTimestampLike(text)){return "";}' +
  'return text;' +
  '}catch(e){return "";}};' +
  // A DOM preview must belong to the requested message. Broad article/main
  // fallbacks could expose an old reply or the user's own input.
  'var extractLatestDomPreview=function(messageId){try{' +
  'if(!messageId){return "";}' +
  'if(!contentBackground()){return "";}' +
  'if(!document.querySelectorAll){return "";}' +
  'for(var s=0;s<DOM_SELECTORS.length;s++){' +
  'var nodes=document.querySelectorAll(DOM_SELECTORS[s]);' +
  'if(!nodes||nodes.length===0){continue;}' +
  'var last=nodes.length-1;var stop=last-DOM_PREVIEW_WALK+1;' +
  'if(stop<0){stop=0;}' +
  'for(var i=last;i>=stop;i--){' +
  'var el=nodes[i];var owner=el.closest?el.closest("[data-message-id]"):null;' +
  'var id=el.getAttribute?el.getAttribute("data-message-id"):"";' +
  'if(!id&&owner){id=owner.getAttribute("data-message-id");}' +
  'if(id!==messageId){continue;}' +
  'var text=readDomNodeText(nodes[i]);' +
  'if(text.length>0){return text;}' +
  '}' +
  '}' +
  'return "";' +
  '}catch(e){return "";}};' +
  WEB_UNREAD_REPLY_HELPERS +
  // Bounded numeric bridge-error counter: failures are observable without
  // ever logging notification titles/bodies or any other page content.
  'var recordBridgeError=function(){try{' +
  'var count=Number(window.__museNotifyBridgeErrors);' +
  'if(!isFinite(count)||count<0){count=0;}' +
  'count=Math.floor(count)+1;' +
  'window.__museNotifyBridgeErrors=count>MAX_BRIDGE_ERRORS?MAX_BRIDGE_ERRORS:count;' +
  '}catch(e){}};' +
  'var post=function(payload){try{' +
  'if(payload.kind==="chat"&&!payload.replyPending){payload.conversationTitle=replyTopic(payload)||payload.conversationTitle||"";}' +
  'if(hasFn("notifyPayload")){try{bridge.notifyPayload(JSON.stringify(payload));return;}catch(e){recordBridgeError();}}' +
  'if(hasFn("notify")){try{bridge.notify(safeText(payload.title),safeText(payload.body),safeText(payload.tag));}catch(e){recordBridgeError();}}' +
  '}catch(e){recordBridgeError();}};' +
  'var inferWebNotificationKind=function(rawKind,data,title,tag){' +
  'if(rawKind==="chat"||rawKind==="task"||rawKind==="approval"||rawKind==="system"){return rawKind;}' +
  'if(rawKind==="review"||rawKind==="permission"){return "approval";}' +
  'var meta=(safeText(data.type)+" "+safeText(data.event)+" "+safeText(data.category)+" "+safeText(tag)).toLowerCase();' +
  'if(meta.indexOf("approval")>=0||meta.indexOf("review")>=0||meta.indexOf("permission")>=0){return "approval";}' +
  'var titleText=safeText(title);var titleLower=titleText.toLowerCase();' +
  'if(titleText.indexOf("审核")>=0||titleText.indexOf("审批")>=0||titleText.indexOf("待确认")>=0' +
  '||titleLower.indexOf("approval")>=0||titleLower.indexOf("needs review")>=0' +
  '||titleLower.indexOf("review required")>=0||titleLower.indexOf("pending review")>=0){return "approval";}' +
  'return "chat";};' +
  'var buildPayload=function(title,body,tag,options){' +
  'var opts=options||{};' +
  'var data=(opts.data&&typeof opts.data==="object")?opts.data:{};' +
  'var sessionId=safeText(data.sessionId||data.session_id||data.thread_id||tag);' +
  'var messageId=safeText(data.messageId||data.message_id||data.reviewId||data.review_id||data.approvalId||data.approval_id);' +
  'var url=notificationTargetUrl(data.url,sessionId);' +
  'var kind=inferWebNotificationKind(safeText(data.kind),data,title,tag);' +
  // Iteration 31F: title-fallback events carry source:"title" so the native
  // brand-only empty-title guard can distinguish them from page notifications.
  'var source=safeText(opts.source);' +
  'if(source!=="title"&&source!=="websocket"&&source!=="dom"&&source!=="local-task"){' +
  'source="web-notification";}' +
  'var unread=Number(data.unreadCount||data.unread_count||0);' +
  'if(!isFinite(unread)||unread<0){unread=0;}' +
  'eventSeq++;' +
  'var now=Date.now();' +
  'return{eventId:"web:"+sessionId+":"+messageId+":"+now.toString(36)+":"+eventSeq,' +
  'source:source,profileId:"",sessionId:sessionId,messageId:messageId,' +
  'agentName:kind==="chat"?resolveAgentName(data):"",' +
  'contentStage:body?"final":"pending",' +
  'title:safeText(title||"Muse"),body:clampRaw(body,kind==="chat"?CHAT_PREVIEW_CHARS:MAX_BODY_CHARS),url:url,kind:kind,' +
  'silent:opts.silent===true,unreadCount:unread,timestamp:now,tag:safeText(tag)};' +
  '};' +
  'var MuseNotification=function(title,options){' +
  'var opts=options||{};' +
  'var data0=(opts.data&&typeof opts.data==="object")?opts.data:{};' +
  'this.title=safeText(title||"Muse");' +
  'this.body=safeText(opts.body);' +
  // Iteration 31F: an empty body (the "Muse" stub case) falls back to the
  // bounded background DOM preview; foreground pages never pay a DOM read.
  'if(this.body.length===0){this.body=extractChatText(data0,safeText(data0.message_id||data0.messageId));}' +
  'if(this.body.length===0){this.body=extractLatestDomPreview(safeText(data0.message_id||data0.messageId));}' +
  'this.tag=safeText(opts.tag);' +
  // Same session key buildPayload() uses: tag || data.sessionId. The native
  // side hashes the PUBLISHED sessionId, so close() must cancel that exact
  // id even when `tag` is empty (P2-APP-22).
  'this.__museSessionId=safeText(data0.sessionId||data0.session_id||data0.thread_id||opts.tag);' +
  'this.data=opts.data;' +
  'this.silent=opts.silent===true;' +
  'this.onclick=(typeof opts.onclick==="function")?opts.onclick:null;' +
  'this.onclose=null;this.onerror=null;this.__museClosed=false;' +
  'var notificationPayload=buildPayload(this.title,this.body,this.tag,opts);' +
  'post(notificationPayload);retryPreview(notificationPayload);' +
  '};' +
  'MuseNotification.prototype.close=function(){' +
  'this.__museClosed=true;' +
  'try{if(hasFn("cancel")){bridge.cancel(this.__museSessionId||this.tag);}}catch(e){}' +
  '};' +
  'MuseNotification.prototype.addEventListener=function(){};' +
  'MuseNotification.prototype.removeEventListener=function(){};' +
  'MuseNotification.prototype.dispatchEvent=function(){return false;};' +
  'try{Object.defineProperty(MuseNotification,"permission",{configurable:true,' +
  'get:function(){return permission();}});}' +
  'catch(e){MuseNotification.permission="granted";}' +
  'MuseNotification.maxActions=0;' +
  'MuseNotification.requestPermission=function(callback){' +
  'try{if(typeof callback==="function"){callback(permission());}}catch(e){}' +
  'try{return Promise.resolve(permission());}catch(e){return null;}' +
  '};' +
  'try{Object.defineProperty(window,"Notification",{' +
  'configurable:true,writable:true,value:MuseNotification});}' +
  'catch(e){window.Notification=MuseNotification;}' +
  // Retry only explicit message ids, bounded to four pending notifications.
  // This handles a native Notification arriving just before React commits
  // that same reply, without polling or observing the whole document.
  'var pendingPreviews=[];' +
  'var retryPreview=function(payload){try{' +
  'if(payload.kind!=="chat"||!payload.messageId||pendingPreviews.length>=4){return;}' +
  'if(payload.body&&payload.conversationTitle){return;}' +
  'var item={payload:payload,href:String(location.href||""),attempt:0};' +
  'pendingPreviews.push(item);' +
  'var remove=function(){var index=pendingPreviews.indexOf(item);if(index>=0){pendingPreviews.splice(index,1);}};' +
  'var retry=function(){try{' +
  'if(String(location.href||"")!==item.href||(!document.hidden&&isForeground())){remove();return;}' +
  'var beforeBody=payload.body;var beforeName=payload.agentName;var beforeTitle=payload.conversationTitle;' +
  'payload.conversationTitle=replyTopic(payload)||beforeTitle||"";' +
  'if(!payload.body){payload.body=extractLatestDomPreview(payload.messageId);}' +
  'payload.agentName=resolveAgentName({})||payload.agentName;' +
  'if(payload.body!==beforeBody||payload.agentName!==beforeName||payload.conversationTitle!==beforeTitle){' +
  'var update=Object.assign({},payload);update.silent=true;post(update);}' +
  'item.attempt++;if(item.attempt>=4||(payload.body&&payload.conversationTitle)){remove();return;}' +
  'setTimeout(retry,1000);' +
  '}catch(e){remove();}};setTimeout(retry,250);' +
  '}catch(e){}};' +
  'var titleTag="page-title";' +
  'var lastTitle="";var graceUntil=0;var titleTimer=0;' +
  'var lastTagNotifyAt=0;var lastSessionNotifyAt=0;' +
  'var checkTitle=function(){try{' +
  'var now=Date.now();' +
  'var title=safeText(document.title).replace(/^\\s+|\\s+$/g,"");' +
  'if(title.length===0||title===lastTitle){return;}' +
  'var beforeTitle=lastTitle;' +
  'lastTitle=title;' +
  'if(now<graceUntil){return;}' +
  // Iteration 31F: bare "Muse" / page navigation churn never posts. Only an
  // unread count or an explicit unread marker is worth a notification.
  'var unread=parseUnreadCount(title);' +
  'if(unread===0&&!hasUnreadMarker(title)){return;}' +
  // Reading an older unread reply or renaming its chat is not a new reply.
  'var previousUnread=parseUnreadCount(beforeTitle);' +
  'if(unread>0&&previousUnread>0&&unread<=previousUnread){return;}' +
  'if(unread===0&&(previousUnread>0||hasUnreadMarker(beforeTitle))){return;}' +
  // Iteration 49D: cheap document-visibility check FIRST. A hidden page (the
  // normal background-title path that actually posts) never needs the native
  // isForeground() probe, so one JS->native IPC is skipped per title event.
  'if(document.hidden!==true&&isForeground()){return;}' +
  'if(now-lastTagNotifyAt<' + TAG_COOLDOWN_MS.toString() + '){return;}' +
  'if(now-lastSessionNotifyAt<' + SESSION_COOLDOWN_MS.toString() + '){return;}' +
  'lastTagNotifyAt=now;lastSessionNotifyAt=now;' +
  'var href=String(location.href);var delays=[350,900,1600];' +
  'var deliver=function(attempt){try{' +
  'if(!contentBackground()||String(location.href)!==href||document.title!==title){return;}' +
  'var preview=freshTitleReply();' +
  'if(deliveredHref===href&&deliveredBody&&(deliveredAt>=now||(preview===deliveredBody&&now-deliveredAt<3000))){return;}' +
  'if(!preview&&attempt<delays.length){setTimeout(function(){deliver(attempt+1);},delays[attempt]);return;}' +
  'var data={sessionId:titleTag,kind:"chat",unreadCount:unread,agent_name:titleAgentName(title)};' +
  // A fresh rendered reply has the same session/message identity as its
  // protocol event. Keep that identity so a later title updates one entry.
  'if(preview){data.url=href;var turn=replyCursor(chatLog());var session=currentReplySession();' +
  'if(turn&&turn.assistant&&session&&idOf(turn.node)){data.sessionId=session;data.messageId=idOf(turn.node);}}' +
  // A delayed count-only title can still belong to the completed protocol
  // reply when the background DOM has not mounted. Retain ids, never text.
  'var protocol=titleProtocolReply&&titleProtocolReply.href===href?titleProtocolReply:null;' +
  'if(!preview&&protocol){data.sessionId=protocol.sessionId;data.messageId=protocol.messageId;data.url=href;}' +
  'titleProtocolReply=null;' +
  'var titlePayload=buildPayload(title,preview,titleTag,{source:preview||protocol?"dom":"title",data:data});' +
  'if(preview||protocol){titlePayload.contentStage=preview?"preview":"pending";}' +
  'if(preview&&mainChatPage()&&mainReplySession&&data.sessionId===mainReplySession){titlePayload.mainConversation=true;titlePayload.url=new URL("/",href).href;}' +
  'if(!preview&&protocol&&protocol.mainConversation){titlePayload.mainConversation=true;titlePayload.url=new URL("/",href).href;}' +
  'post(titlePayload);' +
  '}catch(e){}};deliver(0);' +
  '}catch(e){}};' +
  'var scheduleTitleCheck=function(){try{' +
  // Observe the latest title once per window without timer churn or starvation.
  'if(titleTimer){return;}' +
  'titleTimer=setTimeout(function(){titleTimer=0;checkTitle();},800);' +
  '}catch(e){}};' +
  'var titleObserver=null;var headObserver=null;' +
  'var observedTitle=null;var observedHead=null;' +
  'var findTitle=function(){try{' +
  'if(document.querySelector){return document.querySelector("title");}' +
  'var list=document.getElementsByTagName?document.getElementsByTagName("title"):null;' +
  'return list&&list.length?list[0]:null;}catch(e){return null;}};' +
  'var bindTitleObserver=function(){try{' +
  'var title=findTitle();' +
  'if(title===observedTitle){return;}' +
  'if(titleObserver){try{titleObserver.disconnect();}catch(e){}titleObserver=null;}' +
  'observedTitle=title;' +
  'if(!title||typeof MutationObserver!=="function"){return;}' +
  'titleObserver=new MutationObserver(function(){scheduleTitleCheck();});' +
  'titleObserver.observe(title,{subtree:true,childList:true,characterData:true});' +
  '}catch(e){}};' +
  'var hasTitleNode=function(nodes){try{' +
  'if(!nodes){return false;}' +
  'for(var i=0;i<nodes.length;i++){var n=nodes[i];if(n&&n.nodeName==="TITLE"){return true;}}' +
  'return false;}catch(e){return false;}};' +
  'var bindHeadObserver=function(){try{' +
  'var head=document.head||document.documentElement;' +
  'if(!head||head===observedHead){return;}' +
  'if(headObserver){try{headObserver.disconnect();}catch(e){}headObserver=null;}' +
  'observedHead=head;' +
  'headObserver=new MutationObserver(function(records){try{' +
  'var head=document.head||document.documentElement;' +
  'if(head!==observedHead){bindTitleObserver();bindHeadObserver();scheduleTitleCheck();return;}' +
  'var relevant=false;records=records||[];' +
  'for(var i=0;i<records.length&&!relevant;i++){' +
  'var rec=records[i];' +
  'if(hasTitleNode(rec.addedNodes)||hasTitleNode(rec.removedNodes)){relevant=true;}}' +
  'if(!relevant){return;}' +
  'bindTitleObserver();bindHeadObserver();scheduleTitleCheck();' +
  '}catch(e){}});' +
  'headObserver.observe(head,{childList:true});' +
  'if(document.documentElement&&document.documentElement!==head){headObserver.observe(document.documentElement,{childList:true});}' +
  '}catch(e){}};' +
  'var installTitleObserver=function(){try{' +
  'lastTitle=safeText(document.title).replace(/^\\s+|\\s+$/g,"");' +
  'graceUntil=Date.now()+' + TITLE_STARTUP_GRACE_MS.toString() + ';' +
  'if(typeof MutationObserver!=="function"){return;}' +
  'bindTitleObserver();bindHeadObserver();' +
  '}catch(e){}};' +
  'if(document.readyState==="loading"){' +
  'document.addEventListener("DOMContentLoaded",installTitleObserver,{once:true});' +
  '}else{installTitleObserver();}' +
  'window.__museScheduleUnreadTitle=function(){scheduleTitleCheck();return 1;};' +
  WEB_BACKGROUND_REPLY_OBSERVER +
  'var installWebSocketObserver=function(){try{' +
  'var NativeWS=window.WebSocket;' +
  'if(!NativeWS||NativeWS.__museObserved){return;}' +
  // Retain only sockets that actually carry the chat protocol. Native polls
  // the live renderer; a dead/suspended renderer cannot extend its lease.
  'var chatSockets=[];var binaryPending=0,binaryDeadline=0;var nativeParse=JSON.parse;' +
  'var noteChatSocket=function(s){if(s&&chatSockets.indexOf(s)<0){chatSockets.push(s);if(chatSockets.length>8){chatSockets.shift();}}};' +
  'window.__musePushReceiverReady=function(){try{' +
  'for(var i=chatSockets.length-1;i>=0;i--){if(chatSockets[i].readyState!==1){chatSockets.splice(i,1);}}' +
  'return chatSockets.length>0?1:0;}catch(e){return 0;}};' +
  'var readId=function(v){return(typeof v==="string"||typeof v==="number")?String(v):"";};' +
  'var readText=function(v){return typeof v==="string"?v:"";};' +
  'var isApprovalEvent=function(n){' +
  'if(!n||typeof n!=="string"){return false;}' +
  'var l=n.toLowerCase();' +
  'if(l.indexOf("resolved")>=0||l.indexOf("completed")>=0||l.indexOf("approved")>=0' +
  '||l.indexOf("rejected")>=0||l.indexOf("denied")>=0||l.indexOf("cancel")>=0' +
  '||l.indexOf("dismiss")>=0||l.indexOf("expired")>=0){return false;}' +
  'return l==="approval_request"||l==="approval.request"||l==="approval.created"' +
  '||l==="approval.pending"||l==="approval_pending"||l==="tool_approval"||l==="tool.approval"' +
  '||l==="review_request"||l==="review.request"||l==="review.pending"||l==="review_pending"' +
  '||l==="review.required"||l==="review.created"||l==="permission_request"||l==="permission.request"' +
  '||l.indexOf("approval_request")>=0||l.indexOf("approval.request")>=0' +
  '||l.indexOf("review_request")>=0||l.indexOf("review.request")>=0' +
  '||l.indexOf("review_required")>=0||l.indexOf("review.required")>=0' +
  '||l.indexOf("permission_request")>=0||l.indexOf("permission.request")>=0;};' +
  'var replyComplete=function(name,value,status){' +
  'var role=readText(value.role)||readText(value.message&&value.message.role);' +
  'if((role&&role!=="assistant")||value.error||value.cancelled===true||value.canceled===true' +
  '||value.display_text_ready===false||value.displayTextReady===false){return false;}' +
  'if(status&&status!=="completed"){return false;}' +
  'return name==="message.assistant"||(name==="delta.message_done"&&status==="completed");};' +
  // Keep a bounded prefix even in foreground: a conversation/visibility
  // change can precede a textless completion. Reuse the page's parsed deltas
  // below instead of synchronously parsing every foreground token twice.
  'var streamBuffers={};var streamKeys=[],lastSession,lastMessage,lastKey;' +
  'var takeStreamBuffer=function(key){try{' +
  'var text=streamBuffers[key]||"";' +
  'if(streamBuffers[key]!==undefined){' +
  'delete streamBuffers[key];' +
  'for(var i=0;i<streamKeys.length;i++){' +
  'if(streamKeys[i]===key){streamKeys.splice(i,1);break;}' +
  '}' +
  '}' +
  'return text;' +
  '}catch(e){return "";}};' +
  'var bufferDeltaText=function(frame,parsed){try{' +
  'var obj=parsed||nativeParse(frame);' +
  'if(!obj||typeof obj!=="object"){return;}' +
  'var eventName=readText(obj.event)||readText(obj.type);' +
  'if(eventName!=="delta.text_append"){return;}' +
  'var payload=(obj.payload&&typeof obj.payload==="object")?obj.payload:obj;' +
  'var streamSession=readId(payload.session_id)||readId(payload.sessionId)' +
  '||readId(obj.session_id)||readId(obj.sessionId)' +
  '||readId(payload.thread_id)||"";' +
  'var streamMessage=readId(payload.message_id)||readId(payload.messageId)' +
  '||readId(obj.message_id)||readId(obj.messageId);' +
  'if(!streamMessage){return;}' +
  'if(streamSession!==lastSession||streamMessage!==lastMessage){' +
  'lastSession=streamSession;lastMessage=streamMessage;lastKey=JSON.stringify([streamSession,streamMessage]);}' +
  'var key=lastKey,prefix=streamBuffers[key]||"";if(prefix.length>=DELTA_BUFFER_CHARS){return;}' +
  'var text=extractStreamText(payload);if(!text){return;}' +
  'if(streamBuffers[key]===undefined){' +
  'if(streamKeys.length>=MAX_ACTIVE_STREAMS){' +
  'var oldest=streamKeys.shift();' +
  'if(oldest!==undefined){delete streamBuffers[oldest];}' +
  '}' +
  'streamKeys.push(key);' +
  '}' +
  'var merged=prefix+text;' +
  'if(merged.length>DELTA_BUFFER_CHARS){merged=merged.slice(0,DELTA_BUFFER_CHARS);}' +
  'streamBuffers[key]=merged;' +
  '}catch(e){}};' +
  // Keep references only. Flush in wire order before a decoded delta, a
  // completion, or eviction. Equal consecutive tokens remain separate frames.
  'var pendingDeltas=[],pendingChars=0;' +
  'var flushDeltas=function(count,parsed){while(count>0){' +
  'var raw=pendingDeltas.shift();pendingChars-=raw.length;count--;' +
  'bufferDeltaText(raw,count===0?parsed:null);}};' +
  'var queueDelta=function(raw){' +
  'while(pendingDeltas.length>=32||pendingChars+raw.length>131072){flushDeltas(1,null);}' +
  'pendingDeltas.push(raw);pendingChars+=raw.length;};' +
  // A binary message can be decoded after a text message on another socket.
  // Exclude observed text from Noise detection until its page parse arrives.
  'var plainFrames=[],plainChars=0;' +
  'var hasBinary=function(){if(binaryPending&&Date.now()>binaryDeadline){binaryPending=0;}' +
  'if(!binaryPending&&plainFrames.length){plainFrames.length=0;plainChars=0;}return binaryPending>0;};' +
  'var rememberPlain=function(raw){while(plainFrames.length>=32||plainChars+raw.length>131072){' +
  'plainChars-=plainFrames.shift().length;}plainFrames.push(raw);plainChars+=raw.length;};' +
  'var handleMessage=function(raw,socket,parsed){try{' +
  'if(typeof raw!=="string"||raw.length<12||(!parsed&&raw.length>65536)){return;}' +
  'if(!parsed&&hasBinary()){rememberPlain(raw);}' +
  // One marker scan before visibility, other marker scans and native IPC.
  'if(raw.indexOf("delta.text_append")>=0){' +
  'noteChatSocket(socket);' +
  'if(parsed){flushDeltas(pendingDeltas.length,null);bufferDeltaText(raw,parsed);}else{queueDelta(raw);}' +
  'return;' +
  '}' +
  'var chatFrame=raw.indexOf("message.assistant")>=0||raw.indexOf("delta.message_done")>=0;' +
  'if(chatFrame){noteChatSocket(socket);flushDeltas(pendingDeltas.length,null);}' +
  'if(raw.indexOf("approval")<0&&raw.indexOf("review")<0&&raw.indexOf("permission")<0' +
  '&&raw.indexOf("task.status")<0&&raw.indexOf("message.assistant")<0&&raw.indexOf("delta.message_done")<0){return;}' +
  // Iteration 49D: ONE visibility snapshot + ONE cached suppression probe per
  // surviving frame. A backgrounded document (hidden === true) skips the
  // native isForeground() IPC entirely. Foreground completions take the
  // ids-only receipt path; other-session approval/review events stay
  // deliverable; background preview extraction stays below.
  'var hidden=document.hidden===true;' +
  'var fg=(!hidden)&&isForeground();' +
  'var parsedObj=parsed||null;' +
  // Foreground completion receipts carry ids only. Deltas retain their
  // fast return above, and no response text or DOM extraction runs here.
  'if(fg){' +
  'if(!hasFn("notifyPayload")){return;}' +
  'parsedObj=parsedObj||nativeParse(raw);if(!parsedObj||typeof parsedObj!=="object"){return;}' +
  'var receiptEvent=readText(parsedObj.event)||readText(parsedObj.type);' +
  'if(chatFrame){' +
  'if(receiptEvent!=="delta.message_done"&&receiptEvent!=="message.assistant"){return;}' +
  'var receiptPayload=(parsedObj.payload&&typeof parsedObj.payload==="object")?parsedObj.payload:parsedObj;' +
  'rememberMainSession(receiptPayload);' +
  'var receiptSession=readId(receiptPayload.session_id)||readId(receiptPayload.sessionId)||readId(parsedObj.session_id)||readId(parsedObj.sessionId);' +
  'var receiptMessage=readId(receiptPayload.message_id)||readId(receiptPayload.messageId)||readId(parsedObj.message_id)||readId(parsedObj.messageId)||readId(receiptPayload.message&&receiptPayload.message.id);' +
  'var receiptStatus=readText(receiptPayload.status)||readText(parsedObj.status);' +
  'if(!receiptSession||!receiptMessage||!replyComplete(receiptEvent,receiptPayload,receiptStatus)){return;}' +
  'if(viewingSession(receiptSession,mainProtocolReply(receiptPayload))){bridge.notifyPayload(JSON.stringify({eventId:"ws:"+receiptEvent+":"+receiptSession+":"+receiptMessage+":"+receiptStatus,' +
  'source:"websocket",sessionId:receiptSession,messageId:receiptMessage,mainConversation:mainProtocolReply(receiptPayload),kind:"chat",contentStage:"final",cloudReceipt:true,replyComplete:true}));takeStreamBuffer(JSON.stringify([receiptSession,receiptMessage]));return;}' +
  '}else{' +
  'if(!isApprovalEvent(receiptEvent)){return;}' +
  'var fgApprovalPayload=(parsedObj.payload&&typeof parsedObj.payload==="object")?parsedObj.payload:parsedObj;' +
  'var fgApprovalSession=readId(fgApprovalPayload.session_id)||readId(fgApprovalPayload.sessionId)||readId(fgApprovalPayload.thread_id)||readId(fgApprovalPayload.conversation_id)||readId(parsedObj.session_id)||readId(parsedObj.sessionId);' +
  'if(!fgApprovalSession||viewingSession(fgApprovalSession,mainProtocolReply(fgApprovalPayload))){return;}' +
  '}' +
  '}' +
  'var obj=parsedObj||nativeParse(raw);' +
  'if(!obj||typeof obj!=="object"){return;}' +
  'var eventName=readText(obj.event)||readText(obj.type);' +
  'var payload=(obj.payload&&typeof obj.payload==="object")?obj.payload:obj;' +
  'var sessionId=readId(payload.session_id)||readId(payload.sessionId)' +
  '||readId(payload.thread_id)||readId(payload.conversation_id)||readId(obj.session_id)||readId(obj.sessionId);' +
  'var messageId=readId(payload.message_id)||readId(payload.messageId)' +
  '||readId(obj.message_id)||readId(obj.messageId)' +
  '||readId(payload.message&&payload.message.id)' +
  '||readId(payload.review_id)||readId(payload.reviewId)' +
  '||readId(payload.approval_id)||readId(payload.approvalId)' +
  '||readId(payload.request_id)||readId(payload.requestId);' +
  'var status=readText(payload.status)||readText(obj.status);' +
  'rememberMainSession(payload);' +
  'var kind="";var title="";var body="";' +
  'if(isApprovalEvent(eventName)){' +
  'kind="approval";' +
  'var isReview=eventName.toLowerCase().indexOf("review")>=0;' +
  'var approvalTitle=extractText(payload.title)||extractText(payload.review_title)||extractText(payload.subject);' +
  'var approvalDetail=extractText(payload.summary)||extractText(payload.description)' +
  '||extractText(payload.reason)||extractText(payload.prompt)||extractText(payload.tool_name)' +
  '||extractText(payload.action)||extractText(payload);' +
  'if(approvalDetail===approvalTitle){approvalDetail="";}' +
  'title=clampText(approvalTitle,TITLE_MAX_CHARS)||(isReview?"Muse · 待审核":"Muse · 待确认");' +
  'body=clampText(approvalDetail,MAX_BODY_CHARS)||(isReview?"有内容或操作等待你的审核":"有操作需要你的确认");' +
  '}else if(eventName==="task.status"){' +
  // JarvisProtocol.parseTaskStatus maps this event to SubAgentTaskStatus.
  // HatchChatNotificationManager accepts MessageDone/MessageAssistant only.
  // Explicit page Notification requests still handle user-facing task results.
  'return;' +
  '}else if(eventName==="message.assistant"||eventName==="delta.message_done"){' +
  'kind="chat";' +
  'var bufferKey=JSON.stringify([sessionId,messageId]);' +
  'var buffered=takeStreamBuffer(bufferKey);' +
  'if(eventName==="delta.message_done"&&status&&status!=="completed"){return;}' +
  'var replyText=extractChatText(payload,messageId);' +
  'var finalContent=payload.transcript||payload.transcript_json||payload.transcriptJson' +
  '||payload.override_source||payload.overrideSource;' +
  'if(replyText.length===0&&!finalContent){replyText=buffered;}' +
  'if(replyText.length===0&&!finalContent){replyText=extractLatestDomPreview(messageId);}' +
  'var isReplacement=payload.override_source==="static_response"||payload.overrideSource==="static_response";' +
  'if(finalContent&&!replyText&&!isReplacement){return;}' +
  'title=resolveAgentName(payload)||"Muse";' +
  'body=clampText(replyText,CHAT_PREVIEW_CHARS);' +
  '}else{return;}' +
  // Iteration 49D: `fg` was computed once above for this synchronous handler,
  // so any visible+foreground frame already returned via its receipt. No
  // second native isForeground() probe is needed on this path.
  'var url="";' +
  'try{url=mainProtocolReply(payload)?new URL("/",location.href).href:notificationTargetUrl(payload.url||payload.chat_url,sessionId);}catch(e){url="";}' +
  'var eventId="ws:"+eventName+":"+sessionId+":"+messageId+":"+status;' +
  'if(kind==="chat"&&sessionId&&messageId&&replyComplete(eventName,payload,status)' +
  '&&contentBackground()&&viewingSession(sessionId,mainProtocolReply(payload))){' +
  'titleProtocolReply={href:String(location.href),sessionId:sessionId,messageId:messageId,mainConversation:mainProtocolReply(payload)};}' +
  'var notificationPayload={eventId:eventId,source:"websocket",profileId:"",sessionId:sessionId,' +
  'messageId:messageId,mainConversation:kind==="chat"&&mainProtocolReply(payload),title:title,body:body,url:url,kind:kind,silent:false,' +
  'replyComplete:kind==="chat"?replyComplete(eventName,payload,status):false,' +
  'agentName:kind==="chat"?resolveAgentName(payload):"",' +
  'contentStage:kind==="chat"?(isReplacement?"replacement":(eventName==="delta.message_done"?"final":"preview")):"final",' +
  'unreadCount:0,timestamp:Date.now()};post(notificationPayload);retryPreview(notificationPayload);' +
  '}catch(e){}};' +
  // Muse Noise frames are binary. Observe only protocol records after the
  // page has decrypted and parsed them; preserve parser results, revivers and
  // exceptions and never parse a frame twice or inspect encrypted bytes.
  'var observingDecoded=false;' +
  'JSON.parse=function(){' +
  'var value=nativeParse.apply(this,arguments);' +
  'if(value&&typeof value==="object"&&!Array.isArray(value)&&(value.sessions||value.session||value.result||value.data||value.payload)){rememberTopics(value);}' +
  'try{var raw=arguments[0],at=pendingDeltas.length?pendingDeltas.indexOf(raw):-1;' +
  'if(at>=0){flushDeltas(at+1,typeof arguments[1]==="function"?null:value);}' +
  'if(!hasBinary()){return value;}' +
  'var plain=plainFrames.indexOf(raw);' +
  'if(plain>=0){plainFrames.splice(plain,1);plainChars-=raw.length;return value;}' +
  'if(at<0&&!observingDecoded&&value&&typeof value==="object"' +
  '&&!Array.isArray(value)&&value.type==="event"&&typeof value.event==="string"' +
  '&&value.payload&&typeof value.payload==="object"&&!Array.isArray(value.payload)' +
  '&&typeof value.seq==="number"&&typeof value.ts_ms==="number"){' +
  'binaryPending--;' +
  'var name=value.event;' +
  'rememberMainSession(value.payload);' +
  'if(name==="delta.text_append"||name==="delta.message_done"||name==="message.assistant"' +
  '||name==="task.status"||isApprovalEvent(name)){' +
  'try{observingDecoded=true;handleMessage(arguments[0],null,value);}' +
  'catch(e){}finally{observingDecoded=false;}}}}catch(e){}return value;};' +
  'var Wrapped=new Proxy(NativeWS,{' +
  'construct:function(target,args){' +
  'var ws=new target(...args);' +
  'try{ws.addEventListener("message",function(ev){var data=ev&&ev.data;' +
  'if(data&&typeof data!=="string"){hasBinary();binaryPending++;binaryDeadline=Date.now()+30000;return;}' +
  'handleMessage(data,ws);});}catch(e){}' +
  'return ws;' +
  '}' +
  '});' +
  'try{Wrapped.prototype=NativeWS.prototype;}catch(e){}' +
  'var statics=["CONNECTING","OPEN","CLOSING","CLOSED"];' +
  'for(var i=0;i<statics.length;i++){' +
  'try{if(Wrapped[statics[i]]===undefined){Wrapped[statics[i]]=NativeWS[statics[i]];}}catch(e){}' +
  '}' +
  'try{Object.defineProperty(Wrapped,"__museObserved",{value:true});}' +
  'catch(e){Wrapped.__museObserved=true;}' +
  'window.WebSocket=Wrapped;' +
  '}catch(e){}};' +
  'installWebSocketObserver();' +
  '}catch(e){}})();';

const SCROLL_PERF_JS_BODY: string =
  '(function(){try{' +
  'if(typeof EventTarget===\'undefined\'){return;}' +
  'var proto=EventTarget.prototype;' +
  // Idempotent: never stack a second wrapper on the prototype.
  'if(proto.__musePassivePatch){return;}' +
  'var isRootTarget=function(target){return target===window||target===document' +
  '||target===document.documentElement||target===document.body;};' +
  'var original=proto.addEventListener;' +
  // Iteration 49D: the cheapest, most common case runs first — an explicit
  // options object (React/Next attaches with options) exits after ONE null
  // check. Only non-cancelable scroll events may default to passive.
  // Touch and wheel listeners retain preventDefault for sheet scroll locks.
  'var patched=function(type,listener,options){try{' +
  'if((options===undefined||options===null)&&isRootTarget(this)&&' +
  'type==="scroll"){' +
  'return original.call(this,type,listener,{passive:true});}}catch(e){}' +
  'return original.call(this,type,listener,options);};' +
  'proto.addEventListener=patched;' +
  'proto.__musePassivePatch=true;}catch(e){}})();';

// ---------------------------------------------------------------------------
// Icon CDN preconnect + broken-icon single retry (Iteration 12C)
// ---------------------------------------------------------------------------

/** Idempotency flag guarding the icon-boost script (window property). */
export const ICON_BOOST_WINDOW_FLAG: string = '__museIconBoost';
/** `img.dataset` key marking an image that already consumed its one retry. */
export const ICON_RETRY_DATASET_KEY: string = '__museRetried';
/** Delay after the `load` event before the broken-image scan runs (ms). */
export const ICON_RETRY_SCAN_DELAY_MS: number = 1500;
/**
 * `<style>` id of the document-start CSS SVG raster shield (Iteration 33B,
 * the ONLY raster mechanism since Iteration 40A / iter38a Variant B).
 *
 * `nav svg{filter:opacity(0.999);}` lives in a real stylesheet instead of inline
 * `svg.style.filter` attributes: React hydration reconciles inline `style`
 * attributes (and may replace `<svg>` nodes) on muse.ai, which wiped the
 * inline filter and made ArkWeb API 26's Skia drop the 6 bottom-tab icons
 * until the next repair pass — the observed startup "appear → vanish →
 * reappear" blink. A stylesheet rule cannot be stripped by hydration.
 * Specificity stays (0,0,1) with NO `!important`, so any page-authored class
 * rule or inline `style="filter:…"` still wins.
 */
export const SVG_SAFE_RASTER_STYLE_ID: string = '__museSvgSafeRaster';
/**
 * Delay after `load` before the fixed Meta CDN preconnect hints are added
 * (Iteration 40A). iter38a §2.2 measured ZERO `static` / `scontent` requests
 * needed for first paint, so warming those sockets before load only steals
 * connect time from the main document on the 2-hop proxy.
 */
export const CDN_PRECONNECT_DELAY_MS: number = 1000;

// ---------------------------------------------------------------------------
// Inline-SVG first-paint repair (Iteration 19A, proven in the 18B lab)
// ---------------------------------------------------------------------------

/**
 * Minimum `path.d` attribute length that identifies a complex icon path.
 * 300 catches the microphone capsule, the smiley outer ring, the share arrow
 * AND all five bottom-tab icons (Feed 1910, Ideas 1169, Goals 1923,
 * Library 1472/1306) while staying above trivial ticks/dividers (~200).
 *
 * LEGACY PIN (Iteration 40A): production JS no longer reads this value — the
 * display-list repair pass was retired in favour of the CSS-only shield and
 * the `#__museNavGlyphHold` continuity layer. The export stays because the
 * mirrored Hypium suites pin the historical contract.
 */
export const SVG_NUDGE_MIN_PATH_LENGTH: number = 300;
/** Dataset key (with expando fallback) storing the per-SVG path signature. */
export const SVG_NUDGE_SIG_KEY: string = '__museSvgSig';
/** Total inline `<svg>` count published for the perf probe. */
export const SVG_TOTAL_WINDOW_KEY: string = '__museSvgTotal';
/** Cumulative repaired-SVG count published for the perf probe. */
export const SVG_NUDGED_WINDOW_KEY: string = '__museSvgNudgedCount';
/**
 * Delay after `DOMContentLoaded` for the cold-load SIG-GATED pass (ms).
 * Untouched icons carry no signature yet, so this pass repairs them
 * without ever forcing a layout for already-stamped icons.
 *
 * LEGACY PIN (Iteration 40A): no longer scheduled.
 */
export const SVG_NUDGE_LOAD_EARLY_MS: number = 250;
/**
 * Delay after `load` for the cold-load SAFETY FORCED pass (ms). This is
 * the ONLY forced pass of the cold-load schedule; hydration mutations
 * after it are repaired by the signature-gated observer instead of a
 * timer grid.
 *
 * LEGACY PIN (Iteration 40A): no longer scheduled.
 */
export const SVG_NUDGE_LOAD_LATE_MS: number = 1500;
/**
 * Legacy cold-load delay pins (ms). Iteration 24D reduced the cold-load
 * schedule to SVG_NUDGE_LOAD_EARLY_MS (sig-gated) +
 * SVG_NUDGE_LOAD_LATE_MS (safety forced); Iteration 40A retired every
 * scheduled repair pass. The values stay exported because the pinned
 * contract asserts them and they document the lab-proven timing history.
 */
export const SVG_NUDGE_LOAD_DELAY_MS: number = 500;
export const SVG_NUDGE_LOAD_LATEST_MS: number = 3000;
export const SVG_NUDGE_LOAD_5S_MS: number = 5000;
export const SVG_NUDGE_LOAD_8S_MS: number = 8000;
export const SVG_NUDGE_LOAD_12S_MS: number = 12000;
/** Delay after a history route change for the SIG-GATED pass (ms). */
export const SVG_NUDGE_ROUTE_DELAY_MS: number = 250;
/** Legacy route pass pin (ms); no longer scheduled (Iteration 24D). */
export const SVG_NUDGE_ROUTE_LATE_MS: number = 900;
/** Delay after a passive click for the SIG-GATED pass (ms). */
export const SVG_NUDGE_CLICK_DELAY_MS: number = 250;
/** Legacy click pass pin (ms); no longer scheduled (Iteration 24D). */
export const SVG_NUDGE_CLICK_LATE_MS: number = 800;
/**
 * Safety FORCED pass after a route change (ms). muse.ai replaces route
 * content 2–3 s after the tap, so ONE forced pass still guarantees a
 * repair after that re-render's first paint. Clicks never force.
 *
 * LEGACY PIN (Iteration 40A): no longer scheduled.
 */
export const SVG_NUDGE_SETTLE_DELAY_MS: number = 1800;
/** Legacy settle pass pins (ms); no longer scheduled (Iteration 24D). */
export const SVG_NUDGE_SETTLE_LATE_MS: number = 3000;
export const SVG_NUDGE_SETTLE_LAST_MS: number = 4500;
/** Coalescing debounce for the observer-driven display-list reset (ms). */
export const SVG_NUDGE_OBSERVER_DEBOUNCE_MS: number = 120;
/**
 * Minimum viewport-height delta (px) that counts as an IME open/close or an
 * orientation change (Iteration 26D). Scrolling, tapping and address-bar
 * micro-jitter never move `window.innerHeight` by this much, so the resize
 * repair stays completely off the tap/fling path.
 *
 * Iteration 40A reuses the same 40 px gate for the `#__museNavGlyphHold`
 * safety release: any real viewport change invalidates the saved glyph
 * rectangles, so the overlay is dropped immediately instead of drifting.
 */
export const SVG_RESIZE_MIN_DELTA_PX: number = 40;
/**
 * Debounce after the last qualifying viewport resize before ONE forced SVG
 * repair pass runs (ms). The IME slide-in produces a burst of resize events;
 * this coalesces them into a single display-list reset once the viewport
 * has settled.
 *
 * LEGACY PIN (Iteration 40A): no repair pass is scheduled any more.
 */
export const SVG_RESIZE_DEBOUNCE_MS: number = 220;
/**
 * Upper bound on the per-route dirty-SVG list (Iteration 31A P0-1). The
 * MutationObserver records changed/inserted SVGs so click/observer passes
 * repair only what changed; if a pathological page mutates more than this
 * many SVGs between passes, the next pass falls back to one full scan.
 *
 * LEGACY PIN (Iteration 40A): the dirty-set machinery was retired with the
 * repair passes.
 */
export const SVG_NUDGE_DIRTY_MAX: number = 128;
/**
 * `requestIdleCallback` timeout for the non-first-paint repair passes
 * (Iteration 31A P0-1). The callback yields to React's 300–700 ms click /
 * route longtasks but is guaranteed to run within 500 ms.
 *
 * Still used by the bounded idle Next.js chunk prewarm.
 */
export const SVG_NUDGE_IDLE_TIMEOUT_MS: number = 500;
/**
 * Max unique regional `scontent-*.fbcdn.net` origins learned per document
 * by the passive resource PerformanceObserver (Iteration 31A P0-2). The
 * learner now starts inside the deferred `load + 1000 ms` CDN pass.
 */
export const FB_LEARNED_PRENCONNECT_MAX: number = 4;
/**
 * Delay after `load` before the one-shot idle Next.js chunk prewarm (ms,
 * Iteration 31A P0-3). Runs after the icon retry and CDN preconnect pass.
 */
export const NEXT_CHUNK_PREWARM_DELAY_MS: number = 2500;
/** Max same-origin `/_next/static/chunks/*.js` URLs warmed per document. */
export const NEXT_CHUNK_PREWARM_MAX: number = 4;
/** Stagger between successive chunk warm requests (ms). */
export const NEXT_CHUNK_PREWARM_STAGGER_MS: number = 150;

// ---------------------------------------------------------------------------
// Non-mutating bottom-nav glyph continuity layer (Iteration 40A)
// ---------------------------------------------------------------------------

/**
 * Fixed overlay id carrying cloned bottom-nav glyphs across the page-owned
 * SSR → hydration icon teardown (iter38a: `navsvg 6 → 0 → 6` for ~1.3–1.8 s
 * while `navy/navh` stay fixed). Mounted ONLY during a cold load.
 */
export const NAV_GLYPH_HOLD_OVERLAY_ID: string = '__museNavGlyphHold';
/**
 * Strict per-mount failsafe (ms): the overlay is removed and the cold-start
 * observer disconnects after this many milliseconds even when the live icons
 * never come back.
 */
export const NAV_GLYPH_HOLD_MAX_MS: number = 3500;
/**
 * Cold-start arm window (ms from document-start). The observer disconnects
 * permanently on the first hydration recovery, a qualifying resize, a
 * backgrounded document or this deadline — normal browsing pays zero.
 */
export const NAV_GLYPH_HOLD_ARM_WINDOW_MS: number = 20000;
/**
 * Minimum visible bottom-nav `<svg>` icons: at `>= 5` the glyphs are
 * snapshotted, and at `<= 1` (the page-owned SSR → skeleton collapse) the
 * snapshot is mounted over the empty circles.
 */
export const NAV_GLYPH_HOLD_MIN_ICONS: number = 5;
/** Minimum `getBoundingClientRect` width/height of a visible glyph (px). */
export const NAV_GLYPH_MIN_ICON_PX: number = 12;
/**
 * Minimum `path@d` length identifying a bottom-nav vector icon whose first
 * Skia paint can drop its long paths (Iteration 46A). 80 catches every
 * bottom-nav vector (Feed outer box, Ideas lightbulb, Goals outer box,
 * Library 4-shape path) while staying above the short `=`/`✓` inner marks
 * that paint reliably on their own.
 */
export const NAV_SVG_MIN_PATH_LENGTH: number = 80;
/**
 * Numeric-only live-proof counters (Iteration 42A). The `[MUSE_PERF]`
 * sanitizer accepts only exact shapes, so these are published as clean
 * window numbers (readable by a live emulator probe / WebInspector) instead
 * of widening the console payload:
 *  - SHOTS: current stored clone count (6 when the layer is armed).
 *  - MOUNTS: how many times `#__museNavGlyphHold` mounted in this document.
 */
export const NAV_HOLD_SHOTS_WINDOW_KEY: string = '__museNavHoldShots';
export const NAV_HOLD_MOUNTS_WINDOW_KEY: string = '__museNavHoldMounts';
/**
 * Delay for coalescing stylesheet changes during cold start. Nav mutations
 * still run synchronously. Chat content changes do not schedule a check.
 */
export const NAV_HOLD_NONNAV_COALESCE_MS: number = 120;
/**
 * Proactive cold-start hydration bitmap hold, post-`load` lifetime
 * (Iteration 50, iter49a §A.2–A.7). Iter 49A proved the remaining 7/54 ghost
 * frames are a page-owned hydration window: between SSR first paint and
 * message-list mount muse.ai fades a #F3F4F6 pill behind the 6 bottom-nav
 * buttons and ArkWeb Skia drops the LONG-path icons (Feed, Ideas, Goals,
 * Library) to blank while the DOM keeps `n = 6` at opacity 1. The
 * pre-decoded `<img>` data-URL bitmaps are immune to that raster drop, so
 * they are mounted over ONLY the `long === true` slots as soon as the first
 * snapshot exists. Once `load` fires (or when it already fired) the hold is
 * released this many ms later — it covers the full ~1.1–2.5 s pill fade +
 * message-list mount that follows `load` in the measured cold starts.
 */
export const NAV_HYDRATION_HOLD_AFTER_LOAD_MS: number = 4500;
/**
 * Hard cap (ms from mount) for the hydration hold even when `load` is slow:
 * the hold can never outlive this deadline, so a page that never fires
 * `load` still gets its layer torn down. Live v21 R3/D3 runs measured pill
 * fades ending up to ~1 s AFTER `mount + 7,000 ms` (late `load`), so the
 * safety net is sized to the observed worst case.
 */
export const NAV_HYDRATION_HOLD_MAX_MS: number = 10000;

/**
 * Passive icon warm-up + broken-icon recovery + non-mutating nav-glyph
 * continuity for Muse pages (Iteration 40A: iter38a Variant B, live-proven).
 *
 * 1. Injects the document-start `<style id="__museSvgSafeRaster">` CSS
 *    raster shield (`nav svg{filter:opacity(0.999);}`, specificity 0,0,2, NO
 *    `!important`). A CSS rule survives React hydration, which reconciles
 *    inline `style` attributes and may replace `<svg>` nodes. A lightweight
 *    direct-`childList` guard on `<head>` / `<html>` re-appends the sheet if
 *    hydration removes the node (the getElementById guard makes the
 *    callback O(1)). This is the ONLY SVG raster mechanism: iter38a §3.2
 *    proved that zero inline filters, zero `__museSvgSig` writes and zero
 *    display-list resets are needed for crisp icons.
 * 2. Defers the two Meta CDN `<link rel="preconnect">` hints to
 *    `load + CDN_PRECONNECT_DELAY_MS`. iter38a §2.2 measured ZERO
 *    `static` / `scontent` requests before first paint, so pre-FCP socket
 *    warm-up only competes with the main document on the 2-hop proxy. The
 *    regional `scontent-*.fbcdn.net` PerformanceObserver learner starts in
 *    the same deferred pass (`buffered:true` recovers every earlier entry).
 * 3. Adds the non-mutating `#__museNavGlyphHold` continuity layer for the
 *    page-owned bottom-tab icon teardown (iter38a §3: Next.js hydration
 *    removes the 6 SSR `<svg>` icons from the fixed bottom `<nav>` for
 *    ~1.3–1.8 s, painting 6 empty circles before mounting the live icons):
 *    - Armed once per COLD document for at most
 *      NAV_GLYPH_HOLD_ARM_WINDOW_MS, and never while `document.hidden`.
 *    - On any structural childList churn during that window, the script
 *      looks for a bottom `<nav>` (`rect.top > innerHeight * 0.55 &&
 *      rect.width > innerWidth * 0.65`, iter38a: `navy=669 navh=81` on a
 *      1280×800 viewport) containing `>= NAV_GLYPH_HOLD_MIN_ICONS` visible
 *      `<svg>` icons (each `>= NAV_GLYPH_MIN_ICON_PX` square, computed
 *      `display` not `none`, `visibility` not `hidden` and computed
 *      `opacity >= 0.5`). Those icons are deep-cloned (`cloneNode(true)`),
 *      the clones copy the computed `color` / `fill` / `stroke` /
 *      `strokeWidth` / `strokeLinecap` / `strokeLinejoin` / `fillRule` /
 *      `clipRule` / `opacity` of the originals, every `on*` attribute is
 *      stripped from the clone subtree, and their exact viewport
 *      `(left, top, width, height)` rectangles are stored. Iteration 44A:
 *      internal SVG ids are NOT deleted any more — every `id="X"` inside
 *      clone `idx` is rewritten to `id="__mgh_<idx>_X"` and every matching
 *      `url(#X)` in `clip-path` / `mask` / `fill` / `stroke` / `filter` /
 *      `style` plus `#X` in `href` / `xlink:href` is rewritten too, keeping
 *      the DOM duplicate-id-free while masks/clips/gradients stay intact.
 *      Paint is never copied onto nodes inside `defs` / `mask` / `clipPath`
 *      / `pattern` / `symbol`. The LIVE page nodes are only READ
 *      (`getBoundingClientRect` / `getComputedStyle` / `cloneNode`).
 *    - Iteration 44A: whenever the live count DROPS below the saved clone
 *      count (`n < shots.length`, including the partial 6 → 2 dropout), the
 *      missing clones are mounted per slot: a saved clone is placed only
 *      when no currently-visible full-opacity live icon lies within
 *      `max(width, height) * 0.75` px of its saved center, so surviving
 *      glyphs are never double-drawn. ONE fixed non-interactive overlay
 *      (`position:fixed; left:0; top:0; width:100vw; height:100vh;
 *      overflow:hidden; pointer-events:none; z-index:2147483646;`,
 *      `aria-hidden="true"`) is appended to `document.documentElement` and
 *      the missing cloned glyphs are placed at their exact saved pixels over
 *      the empty/faded circles. Each private clone carries
 *      `filter: opacity(0.999)` and the overlay container performs exactly
 *      ONE synchronous display-list record (`display:none` →
 *      `offsetHeight` → `display:block`) immediately after it is appended;
 *      both actions touch ONLY our own overlay subtree.
 *    - Iteration 42A: when the live nav shows `>= 5` visible icons again the
 *      overlay is HIDDEN immediately but the window STAYS ARMED, so a second
 *      hydration collapse inside the cold window is covered too (live-proof
 *      runs 6/7 saw two collapses). Iteration 44A mounts only the missing
 *      slots when the count exceeds 1 but is still below the snapshot (e.g.
 *      5 of 6 live). Only the NAV_GLYPH_HOLD_ARM_WINDOW_MS
 *      deadline or `document.hidden` disarms permanently. A `>= 40 px`
 *      viewport height change (viewport meta / IME / orientation) hides the
 *      layer, drops the stale snapshot, and keeps the window armed so the
 *      next sighting re-snapshots at the new viewport. Normal browsing
 *      afterwards costs exactly zero.
 * 4. After `load + ICON_RETRY_SCAN_DELAY_MS`, scans `<img>` elements whose
 *    icon raced the proxy start or hit a transient TLS hiccup
 *    (`complete && naturalWidth === 0`) and reloads each ONE time; the
 *    `__museRetried` dataset flag makes the retry non-repeating, and a
 *    capture-phase `error` listener covers icons mounted later by sub-views
 *    (settings / tab panes) without polling.
 * 5. Marks offscreen images `decoding="async"` (only when the page did not
 *    choose a decoding hint) so decode work never blocks paint.
 * 6. After `load + NEXT_CHUNK_PREWARM_DELAY_MS`, in a foreground idle slice,
 *    warms up to NEXT_CHUNK_PREWARM_MAX unique same-origin
 *    `/_next/static/chunks/*.js` URLs that the page already advertises
 *    (link prefetch/preload/modulepreload or inline `__NEXT_DATA__` /
 *    `self.__next_f` payloads) but has NOT loaded yet. Every URL is
 *    re-validated against `location.origin` plus the strict
 *    `/_next/static/chunks/<name>.js` path. Requests are dispatched in order,
 *    NEXT_CHUNK_PREWARM_STAGGER_MS apart with `priority:"low"` and
 *    `credentials:"same-origin"`. A visibility change cancels the pending
 *    timer while retaining the remaining URLs, then resumes the queue when
 *    visible. Failures are swallowed, no DOM state is mutated and URL
 *    discovery runs at most once per document.
 *
 * `window.__museSvgTotal` is refreshed from the cold-load samples and
 * `window.__museSvgNudgedCount` stays 0 (zero repair passes exist), so
 * `WEB_PERF_PROBE_JS` keeps logging a clean numeric `[MUSE_PERF]` line.
 * The script never reads or logs text, labels, URLs or user content — only
 * geometry and cloned `<svg>` shapes. No request is duplicated beyond the
 * single broken-image retry. The scriptRules list limits injection to the
 * Muse origins and the IIFE re-checks `location.hostname`, so
 * `fp_selftest.html` (resource://) and third-party SSO pages never run it.
 */
const ICON_BOOST_JS_BODY: string =
  '(function(){try{' +
  'if(window.' + ICON_BOOST_WINDOW_FLAG + '){return "present";}' +
  'window.' + ICON_BOOST_WINDOW_FLAG + '=true;' +
  'var host=String(location.hostname||"").toLowerCase();' +
  'if(!/(^|\\.)muse\\.ai$/.test(host)){return "skip";}' +
  // ---- Iteration 40A: CSS-only SVG raster shield (iter38a Variant B) ----
  // A persistent stylesheet rule (NOT an inline svg.style.filter) keeps
  // every <svg> on Skia's offscreen image-filter raster path from pixel #0.
  // React hydration reconciles inline `style` attributes and can replace
  // <svg> nodes; a CSS rule cannot be stripped by hydration. Specificity is
  // the lowest possible (0,0,1) with NO !important, so page-authored class
  // rules and inline filters still override it. The <style> is appended to
  // document.documentElement (outside Next.js' reconciled <head>/<body>
  // trees; a <style> there is valid HTML5 and applies document-wide in
  // Chromium/Blink); head is the fallback when documentElement does not
  // exist yet. ensureSvgRasterStyle is idempotent (getElementById guard).
  'var SVG_STYLE_ID="' + SVG_SAFE_RASTER_STYLE_ID + '";' +
  'var SVG_RASTER_CSS="nav svg{filter:opacity(0.999);}";' +
  'var ensureSvgRasterStyle=function(){try{' +
  'if(document.getElementById&&document.getElementById(SVG_STYLE_ID)){return;}' +
  'var root=document.documentElement||document.head;' +
  'if(!root){return;}' +
  'var style=document.createElement("style");' +
  'style.id=SVG_STYLE_ID;' +
  'style.textContent=SVG_RASTER_CSS;' +
  'root.appendChild(style);' +
  '}catch(e){}};' +
  'ensureSvgRasterStyle();' +
  'document.addEventListener("DOMContentLoaded",ensureSvgRasterStyle,{once:true});' +
  // Lightweight restoration guard: direct childList of <head> and <html>
  // ONLY (no subtree, no attributes, no characterData). Hydration may
  // reconcile <head> children or replace <head> itself; either churn runs
  // the O(1) getElementById guard and re-appends the sheet if needed.
  'var styleGuard=null,styleGuardRoot=null,styleGuardHead=null;' +
  'var bindStyleGuard=function(){try{' +
  'var root=document.documentElement,head=document.head;' +
  'if(typeof MutationObserver!=="function"||(!root&&!head)){return;}' +
  'if(styleGuardRoot===root&&styleGuardHead===head){return;}' +
  'if(styleGuard){styleGuard.disconnect();}else{styleGuard=new MutationObserver(function(){try{ensureSvgRasterStyle();bindStyleGuard();}catch(e){}});}' +
  'styleGuardRoot=root;styleGuardHead=head;' +
  'if(root)styleGuard.observe(root,{childList:true});if(head&&head!==root)styleGuard.observe(head,{childList:true});' +
  '}catch(e){}};' +
  'var onStyleVisibility=function(){try{if(document.hidden){if(styleGuard)styleGuard.disconnect();styleGuardRoot=null;styleGuardHead=null;return;}' +
  'ensureSvgRasterStyle();bindStyleGuard();}catch(e){}};' +
  'document.addEventListener("visibilitychange",onStyleVisibility,{passive:true});bindStyleGuard();' +
  // ---- Iteration 40A: CDN preconnect hints deferred until load + 1000 ms ----
  // iter38a §2.2 proved ZERO static/scontent requests are needed for first
  // paint; warming those sockets before FCP only contends with the main
  // document on the 2-hop proxy. load + CDN_PRECONNECT_DELAY_MS keeps the
  // later media/emoji fetches warm without touching the critical path.
  'var CDN_PRECONNECT_DELAY_MS=' + CDN_PRECONNECT_DELAY_MS.toString() + ';' +
  'var preconnectOrigins=["' + FB_STATIC_CDN_ORIGIN + '","' + FB_CONTENT_CDN_ORIGIN + '"];' +
  'var addPreconnect=function(origin){try{' +
  'var head=document.head||document.documentElement;' +
  'if(!head){return;}' +
  'var links=document.querySelectorAll(\'link[rel="preconnect"]\');' +
  'for(var i=0;i<links.length;i++){' +
  'var href=String(links[i].href||"");' +
  'if(href===origin||href===origin+"/"){return;}' +
  '}' +
  'var link=document.createElement("link");' +
  'link.rel="preconnect";link.href=origin;' +
  'try{link.crossOrigin="anonymous";}catch(e){}' +
  'head.appendChild(link);' +
  '}catch(e){}};' +
  // ---- Iteration 31A P0-2, deferred by 40A: regional media learner ----
  // Muse images/videos are served from per-exit regional hosts (observed:
  // scontent-iad6-1.xx.fbcdn.net, 1,180.5 ms cold TCP+TLS). The fixed list
  // above only covers the generic names, so a passive buffered resource
  // PerformanceObserver learns up to FB_LEARNED_PRENCONNECT_MAX unique
  // `scontent-*.fbcdn.net` origins and injects ONE preconnect per origin
  // (addPreconnect dedupes). The credential-free origin capture plus the
  // strict /^https:\/\/[a-z0-9.-]+\.fbcdn\.net$/i check reject paths,
  // queries, ports, userinfo and lookalike suffixes. The observer starts
  // inside the deferred pass above (buffered:true recovers earlier entries)
  // and disconnects as soon as the cap is reached.
  'var FB_ORIGIN_RE=/^https:\\/\\/[a-z0-9.-]+\\.fbcdn\\.net$/i;' +
  'var FB_RESOURCE_RE=/^(https:\\/\\/[a-z0-9.-]+\\.fbcdn\\.net)(?:[\\/?#]|$)/i;' +
  'var learnedOrigins={};var learnedCount=0;var mediaObserver=null;' +
  'var learnFbOrigin=function(rawUrl){try{' +
  'if(learnedCount>=' + FB_LEARNED_PRENCONNECT_MAX.toString() + '){return;}' +
  'var match=FB_RESOURCE_RE.exec(String(rawUrl||""));' +
  'if(!match){return;}' +
  'var origin=String(match[1]||"").toLowerCase();' +
  'if(!FB_ORIGIN_RE.test(origin)){return;}' +
  'if(origin.indexOf("https://scontent-")!==0){return;}' +
  'if(learnedOrigins[origin]){return;}' +
  'learnedOrigins[origin]=true;learnedCount++;' +
  'addPreconnect(origin);' +
  'if(learnedCount>=' + FB_LEARNED_PRENCONNECT_MAX.toString() + '&&mediaObserver){' +
  'try{mediaObserver.disconnect();}catch(e){}mediaObserver=null;}' +
  '}catch(e){}};' +
  'var armCdnPreconnect=function(){try{' +
  'for(var i=0;i<preconnectOrigins.length;i++){addPreconnect(preconnectOrigins[i]);}' +
  'if(typeof PerformanceObserver!=="function"){return;}' +
  'mediaObserver=new PerformanceObserver(function(list){try{' +
  'var entries=list.getEntries();' +
  'for(var i=0;i<entries.length&&learnedCount<' + FB_LEARNED_PRENCONNECT_MAX.toString() + ';i++){' +
  'learnFbOrigin(entries[i].name);}' +
  '}catch(e){}});' +
  'mediaObserver.observe({type:"resource",buffered:true});' +
  '}catch(e){mediaObserver=null;}};' +
  'var scheduleCdnPreconnect=function(){try{' +
  'setTimeout(armCdnPreconnect,CDN_PRECONNECT_DELAY_MS);' +
  '}catch(e){}};' +
  'if(document.readyState==="complete"){scheduleCdnPreconnect();}' +
  'else{window.addEventListener("load",scheduleCdnPreconnect,{once:true});}' +
  // ---- [MUSE_PERF] counters: svgs = sampled total, nudged stays 0 ----
  // Iteration 40A: zero repair passes exist, so __museSvgNudgedCount stays
  // 0 and the probe keeps emitting a clean numeric extended payload.
  'window.' + SVG_TOTAL_WINDOW_KEY + '=0;' +
  'window.' + SVG_NUDGED_WINDOW_KEY + '=0;' +
  // Iteration 42A live-proof counters (numeric only; the strict
  // [MUSE_PERF] sanitizer stays untouched).
  'window.' + NAV_HOLD_SHOTS_WINDOW_KEY + '=0;' +
  'window.' + NAV_HOLD_MOUNTS_WINDOW_KEY + '=0;' +
  // ---- Iteration 40A: non-mutating #__museNavGlyphHold continuity layer ----
  // The live page DOM is only ever READ (rects / computed style / cloneNode).
  // No style, display or data-* write ever touches muse.ai's own <svg> or
  // <nav> nodes.
  'var HOLD_ID="' + NAV_GLYPH_HOLD_OVERLAY_ID + '";' +
  'var HMIN=' + NAV_GLYPH_HOLD_MIN_ICONS.toString() + ';' +
  'var HMAX=' + NAV_GLYPH_HOLD_MAX_MS.toString() + ';' +
  'var HWIN=' + NAV_GLYPH_HOLD_ARM_WINDOW_MS.toString() + ';' +
  'var GMIN=' + NAV_GLYPH_MIN_ICON_PX.toString() + ';' +
  'var armed=false,shots=null,ov=null,mo=null,ft=0,wt=0,rh=0,ovSlots=null,holdTimer=0,heavyPaused=false,pauseTimer=0,imeActive=false;' +
  // Iteration 50: proactive hydration bitmap hold state. HLOAD releases the
  // layer 4,500 ms after `load`; HCAP bounds it 10,000 ms from mount. The
  // hold owns `ov`/`ovSlots` only while `ovHydration` is true, so a later
  // mountMissing() layer is never torn down by the hold's timers.
  'var HLOAD=' + NAV_HYDRATION_HOLD_AFTER_LOAD_MS.toString() + ';' +
  'var HCAP=' + NAV_HYDRATION_HOLD_MAX_MS.toString() + ';' +
  'var hydrationHoldActive=false,hydrationHoldDone=false,ovHydration=false,ht=0,lt=0,hMountedAt=0,hNav=null,hSlots=null,hImgs=null,hRects=null,coldHoldDeadline=0;' +
  // ---- Iteration 46A: 1-frame Skia reset for replaced bottom-nav <svg> ----
  // React hydration can swap the 6 bottom-<nav> <svg> nodes IN PLACE while
  // all 6 stay mounted (`n === 6`), leaving Skia's first paint of the long
  // paths blank for 1-3 frames. Only those freshly replaced nav nodes are
  // queued (JS expando `__museNavSvgFixed`, ZERO data-* writes) and reset
  // inside ONE requestAnimationFrame. No full-document scan, no reset ever
  // runs twice on the same node.
  'var NPMIN=' + NAV_SVG_MIN_PATH_LENGTH.toString() + ';' +
  'var nq=[],nraf=0;' +
  // Bottom-nav geometry, resolved at most ONCE per mutation batch: every
  // added subtree is skipped outright when the page has no fixed bottom nav,
  // so the reset machinery costs nothing on ordinary content churn.
  'var bottomNav=function(){try{' +
  'var vw=window.innerWidth||0,vh=window.innerHeight||0;' +
  'if(vw<=0||vh<=0||!document.querySelectorAll){return null;}' +
  'var navs=document.querySelectorAll("nav");' +
  'for(var n=0;n<navs.length;n++){' +
  'var nr=navs[n].getBoundingClientRect?navs[n].getBoundingClientRect():null;' +
  'if(nr&&nr.top>vh*0.55&&nr.width>vw*0.65){return navs[n];}' +
  '}' +
  '}catch(e){}' +
  'return null;};' +
  'var withinNav=function(el,nav){try{' +
  'var p=el?el.parentNode:null;' +
  'while(p){if(p===nav){return true;}p=p.parentNode;}' +
  '}catch(e){}' +
  'return false;};' +
  'var hasLongPath=function(svg){try{' +
  'var ps=svg.querySelectorAll?svg.querySelectorAll("path"):[];' +
  'for(var i=0;i<ps.length;i++){' +
  'var d=ps[i].getAttribute?ps[i].getAttribute("d"):null;' +
  'if(d&&String(d).length>=NPMIN){return true;}' +
  '}' +
  '}catch(e){}' +
  'return false;};' +
  'var navSvgReady=function(svg){try{' +
  'var r=svg&&svg.getBoundingClientRect?svg.getBoundingClientRect():null;' +
  'return !!(r&&r.width>=GMIN&&r.height>=GMIN);' +
  '}catch(e){return false;}};' +
  'var resetNavSvg=function(svg,measuredReady){try{' +
  'if(!svg||!svg.style||svg.__museNavSvgReset){return false;}' +
  // A queued node may have been detached by SPA navigation before the rAF.
  'if(svg.isConnected===false){return true;}' +
  'if(measuredReady!==true&&!navSvgReady(svg)){return false;}' +
  'svg.__museNavSvgReset=1;' +
  // ONE synchronous display-list record on the freshly replaced page node.
  'svg.style.display="none";void svg.offsetHeight;svg.style.display="";' +
  'return true;' +
  '}catch(e){return false;}};' +
  'var laterReset=function(node){try{' +
  'setTimeout(function(){try{resetNavSvg(node);}catch(e){}},80);' +
  '}catch(e){}};' +
  'var flushNavQueue=function(){try{if(heavyPaused){nraf=0;return;}' +
  'nraf=0;' +
  'var q=nq;nq=[];' +
  'var ready=[];' +
  'for(var i=0;i<q.length;i++){' +
  'var svg=q[i];' +
  'if(!svg||!svg.style||svg.__museNavSvgReset||svg.isConnected===false){continue;}' +
  'if(navSvgReady(svg)){ready.push(svg);continue;}' +
  // Zero-layout insertions get ONE 80 ms follow-up check only.
  'var r=svg&&svg.getBoundingClientRect?svg.getBoundingClientRect():null;' +
  'if(r&&r.width===0){laterReset(svg);}' +
  '}' +
  // Read every candidate before the first style write, forcing at most one
  // layout for this coalesced batch while retaining the one-shot raster reset.
  'for(var j=0;j<ready.length;j++){resetNavSvg(ready[j],true);}' +
  '}catch(e){}};' +
  'var scheduleNavReset=function(){try{' +
  'if(nraf){return;}' +
  'if(typeof requestAnimationFrame!=="function"){flushNavQueue();return;}' +
  'nraf=requestAnimationFrame(flushNavQueue);' +
  '}catch(e){try{flushNavQueue();}catch(e2){}}};' +
  'var queueNavSvg=function(svg){try{' +
  'if(!svg||!svg.style||svg.__museNavSvgFixed||svg.isConnected===false){return;}' +
  'svg.__museNavSvgFixed=1;' +
  'if(nq.indexOf(svg)>=0){return;}' +
  'nq.push(svg);' +
  'scheduleNavReset();' +
  '}catch(e){}};' +
  'var scanNavSvg=function(node,nav){try{' +
  'if(!node||!nav||node.nodeType!==1||node===ov){return;}' +
  'var nm=String(node.nodeName||"").toLowerCase();' +
  // Never walk the whole document from a <html>/<body> replacement.
  'if(nm==="html"||nm==="body"){return;}' +
  // Iteration 50 defence in depth: React hydration can replace a
  // <path>/<circle>/<rect>/... child INSIDE an already-mounted bottom-nav
  // <svg>. The added node is not an <svg> root, so walk up to the nearest
  // enclosing <svg> inside the nav and queue THAT for the one-shot reset.
  // `__museNavSvgFixed` keeps the one-reset-per-node guarantee.
  'if(VEC.indexOf(nm)>=0){' +
  'var vp=node.parentNode;' +
  'while(vp&&vp!==nav){' +
  'if(String(vp.nodeName||"").toLowerCase()==="svg"){' +
  'if(!vp.__museNavSvgFixed&&withinNav(vp,nav)&&hasLongPath(vp)){queueNavSvg(vp);}' +
  'break;' +
  '}' +
  'vp=vp.parentNode;' +
  '}' +
  'return;' +
  '}' +
  'var list=[];' +
  'if(nm==="svg"){list.push(node);}' +
  'var sub=node.querySelectorAll?node.querySelectorAll("svg"):[];' +
  'for(var i=0;i<sub.length;i++){list.push(sub[i]);}' +
  'for(var j=0;j<list.length;j++){' +
  'var svg=list[j];' +
  'if(svg.__museNavSvgFixed||!withinNav(svg,nav)||!hasLongPath(svg)){continue;}' +
  // Parser-inserted SSR icons already paint correctly: record them without
  // an unnecessary reset. Only a LATER (hydration) replacement re-queues.
  'if(document.readyState==="loading"&&shots===null){svg.__museNavSvgFixed=1;}' +
  'else{queueNavSvg(svg);}' +
  '}' +
  '}catch(e){}};' +
  // Iteration 42A: hideOverlay() tears the layer down but KEEPS the cold
  // window armed, so a second hydration collapse is still covered. Only
  // disarm() ends the window (20 s deadline / document.hidden). The first
  // live recovery must never permanently disconnect the observer again.
  'var hideOverlay=function(){try{' +
  'if(ft){clearTimeout(ft);ft=0;}' +
  'if(ov&&ov.parentNode){ov.parentNode.removeChild(ov);}' +
  'ov=null;ovSlots=null;ovHydration=false;hImgs=null;hRects=null;hSlots=null;hNav=null;' +
  '}catch(e){}};' +
  'var disarm=function(){try{' +
  // Iteration 50: permanent disarm also ends the hydration hold (timers +
  // nav-intent listeners) before the generic overlay teardown.
  'endHydrationHold();' +
  'hideOverlay();' +
  'if(wt){clearTimeout(wt);wt=0;}' +
  // Iteration 49D: drop any pending coalesced non-nav check on disarm.
  'if(holdTimer){clearTimeout(holdTimer);holdTimer=0;}' +
  'if(mo){try{mo.disconnect();}catch(e){}mo=null;}' +
  'armed=false;shots=null;nq=[];' +
  'coldHoldDeadline=0;' +
  'try{window.' + NAV_HOLD_SHOTS_WINDOW_KEY + '=0;}catch(e){}' +
  '}catch(e){}};' +
  'var findIcons=function(){try{' +
  'var vw=window.innerWidth||0,vh=window.innerHeight||0;' +
  'if(vw<=0||vh<=0||!document.querySelectorAll){return null;}' +
  'var navs=document.querySelectorAll("nav"),best=null,vis=null;' +
  'for(var n=0;n<navs.length;n++){' +
  'var nr=navs[n].getBoundingClientRect?navs[n].getBoundingClientRect():null;' +
  'if(!nr||!(nr.top>vh*0.55&&nr.width>vw*0.65)){continue;}' +
  'var all=navs[n].querySelectorAll?navs[n].querySelectorAll("svg"):[],icons=[];' +
  'for(var i=0;i<all.length;i++){' +
  'var el=all[i];' +
  'var ir=el.getBoundingClientRect?el.getBoundingClientRect():null;' +
  'if(!ir||ir.width<GMIN||ir.height<GMIN){continue;}' +
  // Iteration 42A: a CSS-hidden icon counts as collapsed, exactly like a
  // 0x0 display:none rect. getComputedStyle only READS page nodes.
  // Iteration 44A: a HALF-FADED icon (computed opacity < 0.5, e.g. the
  // 0.15 hydration fade) also counts as collapsed, and an SVG at
  // display:none is skipped even when its client rect is non-zero.
  'var cs=window.getComputedStyle?window.getComputedStyle(el):null;' +
  'if(cs&&(cs.display==="none"||cs.visibility==="hidden"||cs.opacity==="0")){continue;}' +
  'if(cs&&cs.opacity&&Number(cs.opacity)<0.5){continue;}' +
  'icons.push(el);' +
  '}' +
  // Iteration 44A: remember the best bottom nav even when fewer than HMIN
  // icons survive, so a PARTIAL dropout (6 -> 2) can still be matched per
  // saved slot instead of being ignored.
  'if(!vis||icons.length>vis.length){vis=icons;}' +
  'if(icons.length>=HMIN&&(!best||icons.length>best.length)){best=icons;}' +
  '}' +
  'return best||vis;' +
  '}catch(e){return null;}};' +
  'var clean=function(n){try{' +
  'if(n.removeAttribute){' +
  'var at=n.attributes,drop=[],i;' +
  'if(at){' +
  'for(i=0;i<at.length;i++){if(/^on/i.test(String((at[i]&&at[i].name)||""))){drop.push(at[i].name);}}' +
  'for(i=0;i<drop.length;i++){try{n.removeAttribute(drop[i]);}catch(e){}}' +
  '}' +
  '}' +
  'var kids=n.childNodes||[];' +
  'for(var k=0;k<kids.length;k++){clean(kids[k]);}' +
  '}catch(e){}};' +
  // Iteration 44A: a cloned <svg> may legitimately reference its own
  // <defs>/<mask>/<clipPath>/<linearGradient> content. Internal ids are
  // therefore NOT stripped any more: every id inside clone `idx` is
  // rewritten to `__mgh_<idx>_<id>` and every url(#id) / href="#id"
  // reference is rewritten to match. The DOM stays duplicate-id-free
  // while masks, clips and gradients keep working. Handler attributes
  // are still stripped by clean().
  'var MGHP="__mgh_";' +
  'var rewriteRef=function(el,oldId,pre){try{' +
  'if(!el.getAttribute||!el.setAttribute){return;}' +
  'var names=["clip-path","mask","fill","stroke","filter","style"];' +
  'for(var a=0;a<names.length;a++){' +
  'var v=el.getAttribute(names[a]);' +
  'if(!v){continue;}' +
  'v=String(v);' +
  'if(v.indexOf("#"+oldId)<0){continue;}' +
  'v=v.split("url(#"+oldId+")").join("url(#"+pre+oldId+")");' +
  // CSSOM serializes computed url() values with quotes; rewrite both quote
  // styles too so an inline style copied from getComputedStyle keeps
  // pointing at the prefixed clone-internal id.
  'v=v.split("url(\\"#"+oldId+"\\")").join("url(\\"#"+pre+oldId+"\\")");' +
  'v=v.split("url(\'#"+oldId+"\')").join("url(\'#"+pre+oldId+"\')");' +
  'if(v!==String(el.getAttribute(names[a]))){el.setAttribute(names[a],v);}' +
  '}' +
  'var hs=["href","xlink:href"];' +
  'for(var h=0;h<hs.length;h++){' +
  'var hv=el.getAttribute(hs[h]);' +
  'if(hv&&String(hv)==="#"+oldId){el.setAttribute(hs[h],"#"+pre+oldId);}' +
  '}' +
  '}catch(e){}};' +
  'var prefixIds=function(root,idx){try{' +
  'var pre=MGHP+idx+"_";' +
  'var nodes=[],i;' +
  'if(root.getAttribute&&root.getAttribute("id")){nodes.push(root);}' +
  'var q=root.querySelectorAll?root.querySelectorAll("[id]"):[];' +
  'for(i=0;i<q.length;i++){nodes.push(q[i]);}' +
  'if(!nodes.length){return;}' +
  'var olds=[];' +
  'for(i=0;i<nodes.length;i++){' +
  'var old=String(nodes[i].getAttribute("id")||"");' +
  'if(!old||olds.indexOf(old)>=0){continue;}' +
  'olds.push(old);' +
  'nodes[i].setAttribute("id",pre+old);' +
  '}' +
  'var all=[root];' +
  'var sub=root.querySelectorAll?root.querySelectorAll("*"):[];' +
  'for(i=0;i<sub.length;i++){all.push(sub[i]);}' +
  'for(i=0;i<all.length;i++){' +
  'for(var m=0;m<olds.length;m++){rewriteRef(all[i],olds[m],pre);}' +
  '}' +
  '}catch(e){}};' +
  // Iteration 42A: computed paint is copied onto BOTH the cloned <svg> and
  // each matching child vector element. Tailwind `currentColor` and
  // per-path stroke/fill otherwise inherit from the LIVE tree, so a
  // detached clone would render black/transparent.
  'var VEC="path,circle,rect,line,polyline,polygon";' +
  // Iteration 44A: never copy paint onto <defs>/<mask>/<clipPath>/
  // <pattern>/<symbol> descendants — a computed black fill copied onto a
  // <mask> child would erase the masked glyph.
  'var DEFTAGS="defs,mask,clippath,pattern,symbol";' +
  'var inDefs=function(n,root){try{' +
  'var p=n.parentNode;' +
  'while(p&&p!==root){' +
  'var nm=String(p.nodeName||"").toLowerCase();' +
  'if(DEFTAGS.indexOf(nm)>=0){return true;}' +
  'p=p.parentNode;' +
  '}' +
  '}catch(e){}' +
  'return false;};' +
  'var copyPaint=function(src,dst){try{' +
  'var cs=window.getComputedStyle?window.getComputedStyle(src):null;' +
  'if(!cs){return;}' +
  'if(dst.style){' +
  'if(cs.color){dst.style.color=cs.color;}' +
  // Iteration 44A: never copy a computed url(#...) paint reference onto the
  // clone — it would re-introduce the LIVE id after prefixIds rewrote it.
  'if(cs.fill&&String(cs.fill).indexOf("url(")<0){dst.style.fill=cs.fill;}' +
  'if(cs.stroke&&String(cs.stroke).indexOf("url(")<0){dst.style.stroke=cs.stroke;}' +
  'if(cs.strokeWidth){dst.style.strokeWidth=cs.strokeWidth;}' +
  'if(cs.opacity){dst.style.opacity=cs.opacity;}' +
  '}' +
  'var ok=src.querySelectorAll?src.querySelectorAll(VEC):[];' +
  'var dk=dst.querySelectorAll?dst.querySelectorAll(VEC):[];' +
  'for(var k=0;k<ok.length&&k<dk.length;k++){' +
  'if(inDefs(ok[k],src)||inDefs(dk[k],dst)){continue;}' +
  'var ocs=window.getComputedStyle?window.getComputedStyle(ok[k]):null;' +
  'if(!ocs||!dk[k].style){continue;}' +
  'if(ocs.fill&&String(ocs.fill).indexOf("url(")<0){dk[k].style.fill=ocs.fill;}' +
  'if(ocs.stroke&&String(ocs.stroke).indexOf("url(")<0){dk[k].style.stroke=ocs.stroke;}' +
  'if(ocs.strokeWidth){dk[k].style.strokeWidth=ocs.strokeWidth;}' +
  'if(ocs.strokeLinecap){dk[k].style.strokeLinecap=ocs.strokeLinecap;}' +
  'if(ocs.strokeLinejoin){dk[k].style.strokeLinejoin=ocs.strokeLinejoin;}' +
  'if(ocs.fillRule){dk[k].style.fillRule=ocs.fillRule;}' +
  'if(ocs.clipRule){dk[k].style.clipRule=ocs.clipRule;}' +
  'if(ocs.opacity){dk[k].style.opacity=ocs.opacity;}' +
  '}' +
  '}catch(e){}};' +
  'var snap=function(icons){try{' +
  'var out=[];' +
  // Iteration 46A: the prepared clone is serialized into a pre-decoded
  // <img> data-URL bitmap, which Chromium/ArkWeb rasterizes into a GPU
  // texture BEFORE mountMissing() runs — immune to Skia's inline-SVG
  // path-tessellation drop. The inline clone is only the fallback when
  // XMLSerializer is unavailable.
  'var bitmap=function(c,sh){try{' +
  'if(typeof XMLSerializer!=="function"){return null;}' +
  'c.setAttribute("xmlns","http://www.w3.org/2000/svg");' +
  'if(!c.getAttribute("viewBox")){' +
  'var ow=Number(c.getAttribute("width"))||sh.w;' +
  'var oh=Number(c.getAttribute("height"))||sh.h;' +
  'c.setAttribute("viewBox","0 0 "+ow+" "+oh);' +
  '}' +
  'c.setAttribute("width",String(sh.w));' +
  'c.setAttribute("height",String(sh.h));' +
  'var xml=new XMLSerializer().serializeToString(c);' +
  'if(!xml||String(xml).indexOf("<svg")<0){return null;}' +
  'var img=document.createElement("img");' +
  'img.setAttribute("alt","");' +
  'img.setAttribute("width",String(sh.w));' +
  'img.setAttribute("height",String(sh.h));' +
  'img.src="data:image/svg+xml;charset=utf-8,"+encodeURIComponent(xml);' +
  // Iteration 50: warm the GPU image decode NOW (the rejection is swallowed)
  // so the proactive hydration hold never mounts an undecoded bitmap. A
  // not-yet-decoded <img> would reproduce exactly the one-frame drop the
  // hold exists to prevent.
  'if(typeof img.decode==="function"){' +
  'try{' +
  'var dp=img.decode();' +
  'if(dp&&typeof dp.catch==="function"){dp.catch(function(){});}' +
  '}catch(e){}' +
  '}' +
  'return img;' +
  '}catch(e){return null;}};' +
  'for(var i=0;i<icons.length;i++){' +
  'var s=icons[i],r=s.getBoundingClientRect?s.getBoundingClientRect():null;' +
  'if(!r||r.width<GMIN||r.height<GMIN||!s.cloneNode){continue;}' +
  // Paint is copied first so prefixIds() can rewrite any url(#id) reference
  // the computed-style copy may have serialized into the clone.
  'var c=s.cloneNode(true);clean(c);copyPaint(s,c);prefixIds(c,i);' +
  'var sh={l:r.left,t:r.top,w:r.width,h:r.height};' +
  'var img=bitmap(c,sh);' +
  'out.push({n:img||c,l:sh.l,t:sh.t,w:sh.w,h:sh.h});' +
  // Iteration 50: tag every shot with its long-path signature. Only tagged
  // slots (Feed/Ideas/Goals/Library on muse.ai) are eligible for the
  // proactive hydration hold; Chat/More keep their live rendering.
  'out[out.length-1].long=hasLongPath(s);' +
  '}' +
  'return out.length>=HMIN?out:null;' +
  '}catch(e){return null;}};' +
  // Iteration 44A: per-slot mount. A saved clone is rendered ONLY when no
  // currently-visible full-opacity live icon lies within max(w,h)*0.75 px
  // of its saved center, so surviving slots are never double-drawn and a
  // PARTIAL dropout (e.g. 6 -> 2) mounts exactly the missing glyphs.
  'var mountMissing=function(liveIcons){try{' +
  // IME guard: cloned nav glyphs must never float over the keyboard.
  'if(imeActive){if(ov){hideOverlay();}return;}' +
  // Iteration 50 (R2/R3 live proof): while the proactive hydration layer is
  // mounted it IS the cover — a transient hydration teardown (n < 6, n = 0)
  // must not replace it, or the layer dies mid-window and the pill fade is
  // left naked. The 46A takeover resumes as soon as the hold ends.
  'if(hydrationHoldActive&&ovHydration){return;}' +
  'if(document.hidden||!armed||coldHoldDeadline<=Date.now()||!shots||shots.length<HMIN){return;}' +
  'var root=document.documentElement||document.body;' +
  'if(!root){return;}' +
  'var liv=liveIcons||[],missing=[],sel=[],i,j;' +
  'for(i=0;i<shots.length;i++){' +
  'var shot=shots[i];' +
  'var cx=shot.l+shot.w/2,cy=shot.t+shot.h/2,lim=Math.max(shot.w,shot.h)*0.75,covered=false;' +
  'for(j=0;j<liv.length&&!covered;j++){' +
  'var lr=liv[j].getBoundingClientRect?liv[j].getBoundingClientRect():null;' +
  'if(!lr){continue;}' +
  'var dx=(lr.left+lr.width/2)-cx,dy=(lr.top+lr.height/2)-cy;' +
  'if(Math.sqrt(dx*dx+dy*dy)<=lim){covered=true;}' +
  '}' +
  'if(!covered){missing.push(shot);sel.push(i);}' +
  '}' +
  'if(!missing.length){if(ov){hideOverlay();}return;}' +
  // Same missing set already on screen: keep the existing layer untouched.
  'if(ov&&ovSlots&&ovSlots.length===sel.length){' +
  'var same=true;' +
  'for(i=0;i<sel.length;i++){if(ovSlots[i]!==sel[i]){same=false;break;}}' +
  'if(same){return;}' +
  '}' +
  'hideOverlay();' +
  'var d=document.createElement("div");' +
  'd.id=HOLD_ID;d.setAttribute("aria-hidden","true");' +
  'var st=d.style;' +
  'st.position="fixed";st.left="0";st.top="0";' +
  'st.width="100vw";st.height="100vh";' +
  'st.pointerEvents="none";st.zIndex="2147483646";st.overflow="hidden";' +
  // Iteration 50 live proof (D10/D14): connect the layer FIRST, then create
  // every glyph as a FRESH <img>, append it, and only THEN assign src — an
  // <img> that loads while detached never paints on ArkWeb.
  'root.appendChild(d);ov=d;ovSlots=sel;' +
  'for(i=0;i<missing.length;i++){' +
  'var g=missing[i].n,sh=missing[i];' +
  'if(g&&g.tagName==="IMG"&&g.src){' +
  'var gf=document.createElement("img");gf.setAttribute("alt","");' +
  'gf.style.position="absolute";gf.style.left=sh.l+"px";gf.style.top=sh.t+"px";' +
  'gf.style.width=sh.w+"px";gf.style.height=sh.h+"px";gf.style.pointerEvents="none";' +
  // Iteration 44A: our private clones sit on Skia's safe offscreen raster
  // path explicitly; the page-wide CSS shield only covers live nodes.
  'gf.style.filter="opacity(0.999)";' +
  'd.appendChild(gf);' +
  'gf.src=g.src;g=gf;' +
  '}else if(g&&g.style){' +
  'g.style.position="absolute";g.style.left=sh.l+"px";g.style.top=sh.t+"px";' +
  'g.style.width=sh.w+"px";g.style.height=sh.h+"px";g.style.pointerEvents="none";' +
  'g.style.filter="opacity(0.999)";' +
  'd.appendChild(g);' +
  '}' +
  '}' +
  // Iteration 44A: force exactly ONE synchronous display-list record on OUR
  // private overlay only (display:none -> offsetHeight -> block). Live
  // page nodes are never touched, so page SVGs keep zero forced reads.
  'd.style.display="none";void d.offsetHeight;d.style.display="block";' +
  'window.' + NAV_HOLD_MOUNTS_WINDOW_KEY + '=(Number(window.' +
  NAV_HOLD_MOUNTS_WINDOW_KEY + ')||0)+1;' +
  'ft=setTimeout(hideOverlay,HMAX);' +
  '}catch(e){}};' +
  // ---- Iteration 50: proactive cold-start hydration bitmap hold ----
  // Iter 49A (§A.2–A.7) proved the 7/54 residual ghost frames are a
  // page-owned hydration window: between SSR first paint (f01) and the
  // message-list mount (f05) muse.ai fades a #F3F4F6 pill behind the 6
  // bottom-nav buttons and ArkWeb Skia drops the raster of the 4 LONG-path
  // icons while the DOM keeps n = 6 at opacity 1. findIcons() still returns
  // 6 visible rects and the childList-only observer never sees in-place
  // hydration churn, so #__museNavGlyphHold never mounted. These functions
  // mount the already-shipped PRE-DECODED <img> bitmaps over ONLY the
  // `long === true` slots for the bounded hydration window, without ever
  // hiding or mutating the live <svg> nodes.
  //
  // Instant user-intent cancel: a capture-phase passive pointerdown
  // (touchstart fallback) on the bottom nav ends the hold BEFORE the tap's
  // active-state paints, so tapping Feed/Ideas/Goals/Library during the
  // first seconds can never be masked by a stale bitmap.
  'var onNavIntent=function(ev){try{' +
  'if(!hydrationHoldActive){return;}' +
  'var nav=hNav||bottomNav();' +
  'if(nav&&withinNav(ev&&ev.target,nav)){endHydrationHold();}' +
  '}catch(e){}};' +
  // Once `load` fires, release HLOAD ms later — unless the HCAP deadline
  // (mount + 10,000 ms) already fires sooner; then the hard cap stays.
  'var armLoadTimer=function(){try{' +
  'if(!hydrationHoldActive){return;}' +
  'var cap=hMountedAt+HCAP;' +
  'var deadline=Date.now()+HLOAD;' +
  'if(deadline>=cap){return;}' +
  'if(ht){clearTimeout(ht);ht=0;}' +
  'lt=setTimeout(endHydrationHold,HLOAD);' +
  '}catch(e){}};' +
  'var endHydrationHold=function(){try{' +
  'if(!hydrationHoldActive){hydrationHoldDone=true;return;}' +
  'hydrationHoldActive=false;hydrationHoldDone=true;' +
  'if(ht){clearTimeout(ht);ht=0;}' +
  'if(lt){clearTimeout(lt);lt=0;}' +
  'try{document.removeEventListener("pointerdown",onNavIntent,true);}catch(e){}' +
  'try{document.removeEventListener("touchstart",onNavIntent,true);}catch(e){}' +
  'try{window.removeEventListener("load",armLoadTimer);}catch(e){}' +
  // Only OUR hydration layer is removed here; a mountMissing() layer that
  // took over a real DOM removal is left to its own 3,500 ms failsafe.
  'if(ovHydration&&ov){hideOverlay();}' +
  '}catch(e){}};' +
  // In-place rect re-sync used while the hold is mounted. Iter 50 live
  // forensics (D1): the DCL+300 snapshot can predate the settled page
  // layout (viewport meta + hydration move the fixed nav down by tens of
  // px without any `resize` event), so a proximity gate can never migrate
  // the layer. `snap()` iterates `findIcons()` in DOM (horizontal slot)
  // order, therefore held slot index `hSlots[i]` always maps to
  // `liveIcons[hSlots[i]]`. A > 2 px l/t/w/h shift rewrites ONLY the
  // mounted <img> style and the stored shot rect — the pre-decoded GPU
  // texture stays mounted, so no destroy/remount flicker is possible and
  // a later mountMissing() takeover uses the same fresh geometry.
  'var resyncHydrationHold=function(liveIcons){try{' +
  'if(!hydrationHoldActive||!ovHydration||!ov||!shots||!hImgs||!hRects||!liveIcons){return;}' +
  'if(liveIcons.length<shots.length){return;}' +
  'for(var i=0;i<hImgs.length;i++){' +
  'var idx=hSlots[i],shot=shots[idx],img=hImgs[i],cur=hRects[i];' +
  'if(!shot||!img||!img.style||!cur||idx>=liveIcons.length){continue;}' +
  'var lr=liveIcons[idx].getBoundingClientRect?liveIcons[idx].getBoundingClientRect():null;' +
  'if(!lr||lr.width<GMIN||lr.height<GMIN){continue;}' +
  'if(Math.abs(lr.left-cur.l)>2||Math.abs(lr.top-cur.t)>2||' +
  'Math.abs(lr.width-cur.w)>2||Math.abs(lr.height-cur.h)>2){' +
  'cur.l=lr.left;cur.t=lr.top;cur.w=lr.width;cur.h=lr.height;' +
  'shot.l=lr.left;shot.t=lr.top;shot.w=lr.width;shot.h=lr.height;' +
  'img.style.left=shot.l+"px";img.style.top=shot.t+"px";' +
  'img.style.width=shot.w+"px";img.style.height=shot.h+"px";' +
  '}' +
  '}' +
  '}catch(e){}};' +
  'var mountHydrationHold=function(){try{' +
  'if(imeActive||hydrationHoldActive||hydrationHoldDone||!armed||coldHoldDeadline<=Date.now()){return;}' +
  // Iter 50 live proof (R1/R3): the pill fade can begin BEFORE the window
  // `load` event (hydration starts at document-end; `load` may lag on
  // subresources), so the hold arms at the FIRST snapshot and relies on the
  // load + 4,500 ms release plus the 10,000 ms hard cap.
  'if(document.hidden||!shots||shots.length<HMIN){return;}' +
  'var root=document.documentElement||document.body;' +
  'if(!root){return;}' +
  'var sel=[],i;' +
  // ONLY long-path slots (Feed/Ideas/Goals/Library): never Chat or More.
  'for(i=0;i<shots.length;i++){if(shots[i].long===true){sel.push(i);}}' +
  'if(!sel.length){hydrationHoldDone=true;return;}' +
  'hideOverlay();' +
  'var d=document.createElement("div");' +
  'd.id=HOLD_ID;d.setAttribute("aria-hidden","true");' +
  'var st=d.style;' +
  'st.position="fixed";st.left="0";st.top="0";' +
  'st.width="100vw";st.height="100vh";' +
  'st.pointerEvents="none";st.zIndex="2147483647";st.overflow="hidden";' +
  'st.background="transparent";' +
  // Iteration 50 live proof (D10/D14): an <img> that LOADS while its
  // ancestor is DETACHED never paints when that subtree is appended later
  // on ArkWeb — the reused snap images and the freshly-built-but-detached
  // images stayed invisible, while images appended to an ALREADY-CONNECTED
  // overlay painted immediately. The overlay is therefore connected FIRST
  // and every held glyph is a FRESH <img> appended to it BEFORE its src is
  // assigned, so the load starts on a connected element (data-URL cache
  // hit: decode is instant). No filter, no forced display-list record —
  // the offsetHeight contract stays at exactly the two owned sites.
  'root.appendChild(d);ov=d;ovSlots=sel;ovHydration=true;' +
  // Top-layer promotion (Popover API, guarded; inert fallback) keeps the
  // private layer above any page stacking context.
  'try{' +
  'if(d.showPopover){' +
  'd.setAttribute("popover","manual");' +
  'd.style.border="0";d.style.padding="0";d.style.margin="0";' +
  'd.showPopover();' +
  '}' +
  '}catch(e){}' +
  'var imgs=[],rects=[];' +
  'for(i=0;i<sel.length;i++){' +
  'var shot=shots[sel[i]],g=shot.n;' +
  'if(g&&g.tagName==="IMG"&&g.src){' +
  'var gf=document.createElement("img");gf.setAttribute("alt","");' +
  'gf.style.position="absolute";gf.style.left=shot.l+"px";gf.style.top=shot.t+"px";' +
  'gf.style.width=shot.w+"px";gf.style.height=shot.h+"px";' +
  'gf.style.pointerEvents="none";' +
  'd.appendChild(gf);' +
  'gf.src=g.src;g=gf;' +
  '}else if(g&&g.style){' +
  'g.style.position="absolute";g.style.left=shot.l+"px";g.style.top=shot.t+"px";' +
  'g.style.width=shot.w+"px";g.style.height=shot.h+"px";g.style.pointerEvents="none";' +
  'd.appendChild(g);' +
  '}' +
  'imgs.push(g);' +
  'rects.push({l:shot.l,t:shot.t,w:shot.w,h:shot.h});' +
  '}' +
  // Iteration 50 live proof (R2/D15): a freshly mounted layer is not
  // guaranteed to rasterize until a later paint pass; a pill fade starting
  // < ~4 s after mount then finds the layer empty. Force exactly ONE
  // synchronous display-list record on OUR private overlay
  // (display:none -> offsetWidth -> block). offsetWIDTH (not offsetHeight)
  // keeps the pinned two-site offsetHeight contract untouched, and live
  // page nodes are never read or written.
  'd.style.display="none";void d.offsetWidth;d.style.display="block";' +
  'hSlots=sel;hImgs=imgs;hRects=rects;' +
  'window.' + NAV_HOLD_MOUNTS_WINDOW_KEY + '=(Number(window.' +
  NAV_HOLD_MOUNTS_WINDOW_KEY + ')||0)+1;' +
  'hydrationHoldActive=true;hMountedAt=Date.now();hNav=bottomNav();' +
  'if(hNav){' +
  'document.addEventListener("pointerdown",onNavIntent,{capture:true,passive:true});' +
  'document.addEventListener("touchstart",onNavIntent,{capture:true,passive:true});' +
  '}' +
  'ht=setTimeout(endHydrationHold,HCAP);' +
  'if(document.readyState==="complete"){armLoadTimer();}' +
  'else{window.addEventListener("load",armLoadTimer,{once:true});}' +
  '}catch(e){}};' +
  // Iteration 42A hot-path guard: hydration fires childList records on
  // every React node churn during the cold window, so the >= 5 branch must
  // never re-clone per mutation. `refresh` is true ONLY for the four
  // one-shot prime() samples (DCL / DCL + 300 ms / load / load + 500 ms);
  // observer batches snapshot once (only while shots is null) and then
  // reuse the stored clones. A live recovery HIDES the overlay but keeps
  // the window armed, so a later hydration teardown is still covered.
  // Iteration 44A: ANY live count below the saved clone count (partial
  // dropout included) routes to mountMissing().
  'var pauseHeavy=function(){try{heavyPaused=true;if(pauseTimer){clearTimeout(pauseTimer);}pauseTimer=setTimeout(function(){try{pauseTimer=0;heavyPaused=false;if(nq.length){scheduleNavReset();}if(armed){checkHold(false);}}catch(e){}},220);}catch(e){}};' +
  'var checkHold=function(refresh){try{if(heavyPaused){return;}' +
  'if(imeActive){if(ov){hideOverlay();}return;}' +
  'if(!armed){return;}' +
  'if(document.hidden){disarm();return;}' +
  'var ic=findIcons(),n=ic?ic.length:0;' +
  // Iteration 50 (D1 live proof): keep the stored shot GEOMETRY in lockstep
  // with the live icons on every check. This is a rect-only sync (zero
  // cloning / serialization) so the one-shot primes and mountMissing()
  // always operate on the SETTLED nav position even when the page moved the
  // fixed nav after the snapshot was taken.
  'if(shots&&ic&&n>=shots.length){' +
  'for(var g=0;g<shots.length;g++){' +
  'var gr=ic[g].getBoundingClientRect?ic[g].getBoundingClientRect():null;' +
  'if(!gr||gr.width<GMIN||gr.height<GMIN){continue;}' +
  'var gs=shots[g];' +
  'if(Math.abs(gr.left-gs.l)>2||Math.abs(gr.top-gs.t)>2||' +
  'Math.abs(gr.width-gs.w)>2||Math.abs(gr.height-gs.h)>2){' +
  'gs.l=gr.left;gs.t=gr.top;gs.w=gr.width;gs.h=gr.height;}' +
  '}' +
  '}' +
  'if(n>=HMIN){' +
  'if(shots===null||refresh===true){' +
  // Iteration 50: the one-shot prime() samples always refresh the
  // snapshot (fresh geometry); a mounted hydration hold is never rebuilt,
  // its <img> rects are moved in place by resyncHydrationHold() below.
  'var s=snap(ic);' +
  'if(s){shots=s;' +
  'try{window.' + SVG_TOTAL_WINDOW_KEY + '=document.querySelectorAll?' +
  'document.querySelectorAll("svg").length:n;}catch(e){}}' +
  '}' +
  // Iteration 50: mount the proactive bitmap hold as soon as a snapshot
  // exists (cold start only / visible document only; guarded internally).
  'if(!hydrationHoldDone&&!hydrationHoldActive){mountHydrationHold();}' +
  // A full recovery (n >= shots.length) hides the layer immediately; a
  // partial one (e.g. 5 of 6 live) mounts only the missing slots.
  // Iteration 50: while the hydration hold is ACTIVE it stays the sole
  // cover — the transient hydration teardown (n dips below shots.length,
  // including n = 0) must NOT hand over to mountMissing(), which would
  // destroy the hold mid-window and leave the pill fade naked (R2/R3 live
  // proof). mountMissing() itself declines while the hold layer is mounted;
  // the 46A path resumes the moment the hold ends.
  'if(shots&&shots.length>=HMIN&&n<shots.length){mountMissing(ic);}' +
  'else if(hydrationHoldActive&&ovHydration){resyncHydrationHold(ic);}' +
  'else if(ov){hideOverlay();}' +
  'try{window.' + NAV_HOLD_SHOTS_WINDOW_KEY + '=shots?shots.length:0;}catch(e){}' +
  'return;' +
  '}' +
  'if(shots&&shots.length>=HMIN&&n<shots.length){mountMissing(ic);}' +
  'try{window.' + NAV_HOLD_SHOTS_WINDOW_KEY + '=shots?shots.length:0;}catch(e){}' +
  '}catch(e){}};' +
  'var prime=function(){try{' +
  'window.' + SVG_TOTAL_WINDOW_KEY + '=document.querySelectorAll?' +
  'document.querySelectorAll("svg").length:0;' +
  'checkHold(true);' +
  '}catch(e){}};' +
  // IME guard: while the keyboard is up no snapshot overlay may mount or stay
  // mounted; closing the keyboard resumes the normal bounded hold check.
  'var applyImeState=function(value){try{' +
  'imeActive=value===true;' +
  'if(imeActive){if(hydrationHoldActive){endHydrationHold();}hideOverlay();}' +
  'else{checkHold();}' +
  '}catch(e){}};' +
  'try{window.__museImeStateHook=applyImeState;}catch(e){}' +
  'imeActive=window.__museImeActive===true;' +
  // ---- Iteration 49D: mutation hot-path scoping ----
  // A streaming chat inserts a DOM node per token. `findIcons()` performs
  // querySelectorAll + getBoundingClientRect + getComputedStyle on every
  // bottom-nav <svg>, so it must NOT run synchronously for churn that cannot
  // touch the nav. navProbe() is the cheap gate: it only walks an added or
  // removed subtree looking for <nav>/<svg> (one selector walk), and returns
  // false for ordinary text/paragraph churn.
  'var navProbe=function(node,fromNav){try{' +
  'if(!node||node.nodeType!==1){return false;}' +
  'if(fromNav){return true;}' +
  'if(node.matches&&node.matches("dialog,[role=dialog]")){return false;}' +
  'var nm=String(node.nodeName||"").toLowerCase();' +
  'if(nm==="nav"){return true;}' +
  'if(nm==="svg"||VEC.indexOf(nm)>=0){return false;}' +
  'if(node.querySelector){return !!node.querySelector("nav");}' +
  '}catch(e){}' +
  'return false;};' +
  // Stylesheet changes can affect nav geometry without changing nav nodes.
  // Coalesce those only; ordinary chat DOM churn never schedules layout.
  'var scheduleHoldCheck=function(){try{' +
  'if(holdTimer){return;}' +
  'holdTimer=setTimeout(function(){holdTimer=0;checkHold();},' +
  NAV_HOLD_NONNAV_COALESCE_MS.toString() + ');' +
  '}catch(e){}};' +
  'try{' +
  'if(window.MutationObserver){' +
  'var navMutations=[],navMutationFrame=0;' +
  'var processNavMutations=function(entries){try{if(heavyPaused){return;}' +
  'if(!armed){return;}' +
  'var hit=false,strong=false,nav=null;' +
  'for(var i=0;i<entries.length;i++){' +
  // The observer callback caches one cheap probe result per changed element;
  // the frame phase consumes the metadata instead of probing the same
  // subtree a second time.
  'var entry=entries[i],rec=entry&&entry.record,ad=entry&&entry.added||[],rm=entry&&entry.removed||[],j;' +
  'if(!rec||(!ad.length&&!rm.length)){continue;}' +
  'var owner=rec.target;' +
  'if(owner&&(owner.isContentEditable||owner.tagName==="TEXTAREA"||owner.tagName==="INPUT"||(owner.closest&&owner.closest("dialog,[role=dialog]")))){continue;}' +
  'for(j=0;j<ad.length;j++){var an=ad[j];' +
  'if(an&&an.node&&an.node!==ov){' +
  'if(an.styleHit){hit=true;}' +
  // Iteration 49D: only a mutation that actually touches <nav>/<svg> pays
  // the nav lookup + subtree scan; streaming text churn skips both. The
  // callback already performed this probe and attached the result to `an`.
  'if(an.navHit){' +
  'hit=true;strong=true;' +
  'if(!nav){nav=bottomNav();}' +
  // Iteration 46A: only the nav-touching ADDED subtree is scanned, and only
  // when a bottom nav exists, so a newly replaced nav <svg> is queued for
  // the 1-frame reset. Never a full-document SVG scan.
  'if(nav){try{scanNavSvg(an.node,nav);}catch(e){}}' +
  '}}' +
  '}' +
  'for(j=0;j<rm.length;j++){var rn=rm[j];' +
  'if(rn&&rn.node&&rn.node!==ov){' +
  'if(rn.styleHit){hit=true;}' +
  // A removed subtree that contained <nav>/<svg> is the hydration teardown:
  // mark it strong for the next coalesced frame.
  'if(rn.navHit){strong=true;hit=true;}}' +
  '}' +
  '}' +
  'if(!hit){return;}' +
  // This batch runs in a coalesced frame; MutationObserver never reads layout.
  'if(strong){if(holdTimer){clearTimeout(holdTimer);holdTimer=0;}checkHold();}' +
  'else{scheduleHoldCheck();}' +
  '}catch(e){}};' +
  'mo=new MutationObserver(function(ms){if(!armed||heavyPaused){return;}' +
  'for(var m=0;m<ms.length&&navMutations.length<96;m++){' +
  // Keep the record plus one probe result per changed element. This removes
  // duplicate navProbe/closest work from the requestAnimationFrame phase.
  'var rec=ms[m],ad=[].slice.call(rec.addedNodes||[]),rm=[].slice.call(rec.removedNodes||[]),fromNav=false,fromNavKnown=false,entry={record:rec,fromNav:false,added:[],removed:[],hit:false,strong:false};' +
  'for(var a=0;a<ad.length;a++){var an0=ad[a];if(!an0||an0.nodeType!==1||an0===ov){continue;}if(!fromNavKnown){fromNav=!!(rec.target&&rec.target.closest&&rec.target.closest("nav"));fromNavKnown=true;entry.fromNav=fromNav;}var anStyle=!!(an0.matches&&an0.matches("style,link[rel=stylesheet]")),anNav=navProbe(an0,fromNav);entry.added.push({node:an0,styleHit:anStyle,navHit:anNav});if(anStyle||anNav){entry.hit=true;}if(anNav){entry.strong=true;}}' +
  'for(var r=0;r<rm.length;r++){var rn0=rm[r];if(!rn0||rn0.nodeType!==1||rn0===ov){continue;}if(!fromNavKnown){fromNav=!!(rec.target&&rec.target.closest&&rec.target.closest("nav"));fromNavKnown=true;entry.fromNav=fromNav;}var rnStyle=!!(rn0.matches&&rn0.matches("style,link[rel=stylesheet]")),rnNav=navProbe(rn0,fromNav);entry.removed.push({node:rn0,styleHit:rnStyle,navHit:rnNav});if(rnStyle||rnNav){entry.hit=true;}if(rnNav){entry.strong=true;}}' +
  'if(entry.hit){navMutations.push(entry);}}if(!navMutations.length){return;}' +
  'if(navMutationFrame){return;}navMutationFrame=requestAnimationFrame(function(){' +
  'navMutationFrame=0;var batch=navMutations;navMutations=[];processNavMutations(batch);});});' +
  'mo.observe(document.documentElement||document,{childList:true,subtree:true});' +
  '}' +
  '}catch(e){mo=null;}' +
  'try{' +
  'var onResize=function(){try{pauseHeavy();' +
  'if(!armed){return;}' +
  'var h=window.innerHeight||0;' +
  'if(Math.abs(h-rh)<' + SVG_RESIZE_MIN_DELTA_PX.toString() + '){return;}' +
  // Iteration 42A: the viewport meta / IME / rotation invalidates the saved
  // rects. Hide the layer and drop the stale snapshot, but STAY ARMED so
  // the next DOM sighting re-snapshots at the new viewport.
  'rh=h;hideOverlay();shots=null;' +
  'try{window.' + NAV_HOLD_SHOTS_WINDOW_KEY + '=0;}catch(e){}' +
  '}catch(e){}};' +
  'window.addEventListener("resize",onResize,{passive:true});' +
  'window.addEventListener("focusin",pauseHeavy,{capture:true,passive:true});' +
  'if(window.visualViewport){window.visualViewport.addEventListener("resize",pauseHeavy,{passive:true});}' +
  'document.addEventListener("visibilitychange",function(){try{' +
  'if(document.hidden&&armed){disarm();}' +
  '}catch(e){}});' +
  '}catch(e){}' +
  'if(!document.hidden){' +
  'armed=true;rh=window.innerHeight||0;coldHoldDeadline=Date.now()+HWIN;' +
  'wt=setTimeout(disarm,HWIN);' +
  'if(document.readyState==="loading"){' +
  // iter38a: layout is ready ~300 ms after DCL (dcl300 sample), so a
  // second prime guarantees a snapshot even when the SSR icons were
  // inserted before any layout existed.
  'document.addEventListener("DOMContentLoaded",function(){try{prime();' +
  'setTimeout(prime,300);}catch(e){}},{once:true});' +
  '}else{prime();}' +
  // Iteration 42A: four one-shot primes total (DCL, DCL + 300 ms, load,
  // load + 500 ms). Never a periodic poll.
  'window.addEventListener("load",function(){try{prime();' +
  'setTimeout(prime,500);}catch(e){}},{once:true});' +
  '}' +
  'var retryImage=function(img){try{' +
  'if(!img||!img.dataset||img.dataset.' + ICON_RETRY_DATASET_KEY + '){return;}' +
  'if(!img.complete||img.naturalWidth!==0){return;}' +
  'var src=img.getAttribute("src");' +
  'if(!src){return;}' +
  'img.dataset.' + ICON_RETRY_DATASET_KEY + '="1";' +
  'var absolute=img.src;' +
  'img.src="";img.src=absolute;' +
  '}catch(e){}};' +
  'var onResourceError=function(ev){try{' +
  'var node=ev&&ev.target;' +
  'if(!node||node.tagName!=="IMG"){return;}' +
  'retryImage(node);' +
  '}catch(e){}};' +
  'try{document.addEventListener("error",onResourceError,true);}catch(e){}' +
  'var hintDecoding=function(){try{' +
  'var imgs=document.querySelectorAll("img");' +
  'for(var j=0;j<imgs.length;j++){' +
  'var img=imgs[j];if(img&&!img.getAttribute("decoding")){img.decoding="async";}' +
  '}' +
  '}catch(e){}};' +
  'var scanBroken=function(){try{' +
  'var imgs=document.querySelectorAll("img");' +
  'for(var k=0;k<imgs.length;k++){retryImage(imgs[k]);}' +
  '}catch(e){}};' +
  'var afterLoad=function(){' +
  'setTimeout(function(){try{hintDecoding();scanBroken();}catch(e){}},' +
  ICON_RETRY_SCAN_DELAY_MS.toString() + ');' +
  '};' +
  'if(document.readyState==="complete"){afterLoad();}' +
  'else{window.addEventListener("load",afterLoad,{once:true});}' +
  // ---- Iteration 31A P0-3: bounded idle Next.js chunk prewarm ----
  // muse.ai ships route bundles under /_next/static/chunks/*.js; the first
  // Settings/More open paid ~1.1 s for one. After load + 2500 ms, in an
  // foreground idle slice, warm up to NEXT_CHUNK_PREWARM_MAX unique same-origin chunk
  // URLs that the page already advertises but has NOT loaded yet.
  'var chunkPrewarmStarted=false;var chunkPrewarmReady=false;' +
  'var chunkWarmUrls=[];var chunkWarmIndex=0;var chunkWarmTimer=-1;' +
  'var warmChunk=function(url){try{' +
  'var p=fetch(url,{priority:"low",credentials:"same-origin"});' +
  'if(p&&typeof p.catch==="function"){p.catch(function(){});}' +
  '}catch(e){}};' +
  'var scheduleIdle=function(fn,timeoutMs){try{' +
  'if(window.requestIdleCallback){' +
  'window.requestIdleCallback(fn,{timeout:timeoutMs||' +
  SVG_NUDGE_IDLE_TIMEOUT_MS.toString() + '});return;}' +
  '}catch(e){}' +
  'try{requestAnimationFrame(fn);}catch(e){try{fn();}catch(e2){}}' +
  '};' +
  'var scheduleNextWarm=function(delay){try{' +
  'if(document.hidden||chunkWarmTimer!==-1||chunkWarmIndex>=chunkWarmUrls.length){return;}' +
  'chunkWarmTimer=setTimeout(function(){' +
  'chunkWarmTimer=-1;' +
  'if(document.hidden||chunkWarmIndex>=chunkWarmUrls.length){return;}' +
  'var nextUrl=chunkWarmUrls[chunkWarmIndex++];warmChunk(nextUrl);' +
  'scheduleNextWarm(' + NEXT_CHUNK_PREWARM_STAGGER_MS.toString() + ');' +
  '},delay);' +
  '}catch(e){chunkWarmTimer=-1;}};' +
  'var prewarmNextChunks=function(){try{' +
  'if(chunkPrewarmStarted){return;}' +
  'if(document.hidden){return;}' +
  'if(!/(^|\\.)muse\\.ai$/.test(String(location.hostname||"").toLowerCase())){return;}' +
  'if(typeof fetch!=="function"){return;}' +
  'var origin=String(location.origin||"");' +
  'if(!/^https:\\/\\/[a-z0-9.-]+$/i.test(origin)){return;}' +
  'var chunkPrefix=origin+"/_next/static/chunks/";' +
  // Iteration 49D: Next.js App Router route bundles live in NESTED
  // subdirectories (`/_next/static/chunks/app/feed/page-*.js`,
  // `/_next/static/chunks/pages/...`). Every path SEGMENT stays restricted to
  // the safe chunk charset, and explicit `.`/`..` traversal segments are
  // rejected even though `new URL` already normalizes them away.
  'var chunkPath=/^\\/_next\\/static\\/chunks\\/(?:[A-Za-z0-9._~-]+\\/)*[A-Za-z0-9._~-]+\\.js$/;' +
  'var chunkTraversal=/(^|\\/)\\.\\.?(\\/|$)/;' +
  'var loaded={};' +
  'try{' +
  'var scripts=document.scripts||[];' +
  'for(var i=0;i<scripts.length;i++){' +
  'var src=scripts[i]&&scripts[i].src?String(scripts[i].src):"";' +
  'if(src){loaded[src]=true;}' +
  '}' +
  '}catch(e){}' +
  'var urls=[];var seen={};' +
  'var consider=function(raw){try{' +
  'if(!raw||urls.length>=' + NEXT_CHUNK_PREWARM_MAX.toString() + '){return;}' +
  'var abs="";' +
  'try{abs=new URL(String(raw),location.href).href;}catch(e){return;}' +
  'if(abs.indexOf(chunkPrefix)!==0){return;}' +
  'var path=abs.substring(origin.length);' +
  // Explicit traversal rejection (defense in depth on top of URL normalize).
  'if(chunkTraversal.test(path)){return;}' +
  'if(!chunkPath.test(path)){return;}' +
  'if(loaded[abs]||seen[abs]){return;}' +
  'seen[abs]=true;urls.push(abs);' +
  '}catch(e){}};' +
  'try{' +
  'var links=document.querySelectorAll(\'link[rel="prefetch"],link[rel="preload"],' +
  'link[rel="modulepreload"],link[href*="/_next/static/chunks/"]\');' +
  'for(var l=0;l<links.length&&urls.length<' + NEXT_CHUNK_PREWARM_MAX.toString() + ';l++){' +
  'consider(links[l].href||links[l].getAttribute("href"));}' +
  '}catch(e){}' +
  'try{' +
  'var allScripts=document.querySelectorAll("script");' +
  'for(var t=0;t<allScripts.length&&urls.length<' + NEXT_CHUNK_PREWARM_MAX.toString() + ';t++){' +
  'var el=allScripts[t];' +
  'if(!el||el.src){continue;}' +
  'var text=el.textContent||"";' +
  'if(text.indexOf("/_next/static/chunks/")<0){continue;}' +
  'if(text.indexOf("__NEXT_DATA__")<0&&text.indexOf("self.__next_f")<0){continue;}' +
  'var re=/\\/_next\\/static\\/chunks\\/(?:[A-Za-z0-9._~-]+\\/)*[A-Za-z0-9._~-]+\\.js/g;var match;' +
  'while((match=re.exec(text))&&urls.length<' + NEXT_CHUNK_PREWARM_MAX.toString() + '){' +
  'consider(match[0]);}' +
  '}' +
  '}catch(e){}' +
  'chunkWarmUrls=urls;' +
  'chunkPrewarmStarted=true;' +
  'scheduleNextWarm(0);' +
  '}catch(e){}};' +
  'var armChunkPrewarm=function(){try{' +
  'setTimeout(function(){chunkPrewarmReady=true;' +
  'if(!document.hidden){scheduleIdle(prewarmNextChunks,2000);}},' +
  NEXT_CHUNK_PREWARM_DELAY_MS.toString() + ');' +
  '}catch(e){}};' +
  'try{document.addEventListener("visibilitychange",function(){try{' +
  'if(document.hidden){if(chunkWarmTimer!==-1){clearTimeout(chunkWarmTimer);chunkWarmTimer=-1;}return;}' +
  'if(chunkPrewarmStarted){scheduleNextWarm(0);return;}' +
  'if(chunkPrewarmReady){scheduleIdle(prewarmNextChunks,2000);}' +
  '}catch(e){};});}catch(e){}' +
  'if(document.readyState==="complete"){armChunkPrewarm();}' +
  'else{window.addEventListener("load",armChunkPrewarm,{once:true});}' +
  'window.addEventListener("pagehide",function(){disarm();endHydrationHold();nq=[];navMutations=[];shots=null;if(mediaObserver){mediaObserver.disconnect();mediaObserver=null;}},{once:true});' +
  'return "armed";' +
  '}catch(e){return "error";}})();';

/** Only silent, automatic offscreen videos are eligible; live/user media stay untouched. */
export const OFFSCREEN_MEDIA_PAUSER_JS: string = withDomLifetime([
  '(function(){try{',
  'if(!/(^|\\.)muse\\.ai$/.test(String(location.hostname||"").toLowerCase()))return;',
  'if(!window.IntersectionObserver||!window.MutationObserver)return;',
  'var tracked=new Set(),paused=new Set(),visible=new WeakSet(),userMedia=new WeakSet(),lastTime=new WeakMap(),io=null,mo=null,suspended=false,closed=false;',
  'var protectedSelector="[aria-busy=true],[data-is-streaming=true],[data-streaming=true],[data-status=streaming],[data-message-status=streaming]";',
  'function protectedMedia(v){return !!(v.srcObject||v.duration===Infinity||v.controls||!v.muted||(!v.autoplay&&!v.loop)||userMedia.has(v)||v.closest(protectedSelector)||document.pictureInPictureElement===v||document.fullscreenElement===v||document.activeElement===v);}',
  'function resume(v){if(!paused.delete(v))return;if(v.isConnected===false)return;try{var p=v.play();if(p&&p.catch)p.catch(function(){});}catch(e){}}',
  'function consider(v){if(v.isConnected===false){paused.delete(v);tracked.delete(v);io.unobserve(v);return;}if(document.hidden){if(!protectedMedia(v)&&!v.paused&&!v.ended){paused.add(v);v.pause();}return;}if(visible.has(v)||protectedMedia(v)){resume(v);return;}if(!v.paused&&!v.ended){paused.add(v);v.pause();}}',
  'function add(root){if(!root||root.nodeType!==1)return;var nodes=[];if(root.tagName==="VIDEO")nodes.push(root);var children=root.querySelectorAll?root.querySelectorAll("video"):[];for(var i=0;i<children.length&&nodes.length<128;i++)nodes.push(children[i]);for(var j=0;j<nodes.length&&tracked.size<128;j++){var v=nodes[j];if(!tracked.has(v)){tracked.add(v);visible.add(v);io.observe(v);}}}',
  'io=new IntersectionObserver(function(entries){if(suspended||closed)return;for(var i=0;i<entries.length;i++){var e=entries[i];if(e.isIntersecting)visible.add(e.target);else visible.delete(e.target);consider(e.target);}},{rootMargin:"240px",threshold:0});',
  // Mutation batches only inspect removed subtrees and paused media that are
  // descendants of changed streaming-state attributes. Chat text churn never
  // causes a scan across every tracked video.
  'function forgetRemoved(root){if(!root||root.nodeType!==1)return;for(var v of tracked){if((root===v||(root.contains&&root.contains(v)))&&v.isConnected===false){paused.delete(v);tracked.delete(v);io.unobserve(v);}}}',
  'mo=new MutationObserver(function(records){if(suspended||closed)return;var attributeTargets=new Set();for(var i=0;i<records.length;i++){var r=records[i];if(r.type==="attributes")attributeTargets.add(r.target);else{for(var j=0;j<r.removedNodes.length;j++)forgetRemoved(r.removedNodes[j]);for(var k=0;k<r.addedNodes.length;k++)add(r.addedNodes[k]);}}if(attributeTargets.size){var protectedVideos=new Set();for(var v of paused){for(var target of attributeTargets){if(target===v||(target.contains&&target.contains(v))){protectedVideos.add(v);break;}}}for(var v of protectedVideos)if(protectedMedia(v))resume(v);}});',
  'function start(){add(document.documentElement);mo.observe(document.documentElement,{childList:true,subtree:true,attributes:true,attributeFilter:["aria-busy","data-is-streaming","data-streaming","data-status","data-message-status"]});if(document.hidden)onVisibility();}',
  'function onVisibility(){if(closed)return;if(document.hidden){if(!suspended){suspended=true;mo.disconnect();io.disconnect();visible=new WeakSet();}for(var v of tracked)consider(v);return;}if(suspended){suspended=false;visible=new WeakSet();for(var v of tracked){if(v.isConnected===false){paused.delete(v);tracked.delete(v);continue;}io.observe(v);}if(document.documentElement)mo.observe(document.documentElement,{childList:true,subtree:true,attributes:true,attributeFilter:["aria-busy","data-is-streaming","data-streaming","data-status","data-message-status"]});}}',
  'document.addEventListener("visibilitychange",onVisibility,{passive:true});window.addEventListener("pageshow",onVisibility);',
  'document.addEventListener("pointerdown",function(e){var v=e.target&&e.target.closest?e.target.closest("video"):null;if(v){userMedia.add(v);resume(v);}},{capture:true,passive:true});',
  'document.addEventListener("timeupdate",function(e){var v=e.target;if(!tracked.has(v)||!visible.has(v)||v.autoplay!==true||v.loop!==true||v.muted!==true||v.controls===true)return;var now=Number(v.currentTime);var previous=lastTime.get(v);if(previous!==undefined&&previous>1&&now+0.25<previous&&!protectedMedia(v)){try{v.loop=false;v.pause();}catch(err){}}lastTime.set(v,now);},true);',
  'document.addEventListener("ended",function(e){var v=e.target;if(tracked.has(v)&&visible.has(v)&&v.autoplay===true&&v.loop===true&&v.muted===true&&v.controls!==true&&!protectedMedia(v)){try{v.loop=false;v.pause();}catch(err){}}},true);',
  'document.addEventListener("play",function(e){if(tracked.has(e.target))consider(e.target);},true);',
  // The lifetime wrapper retains listeners for BFCache restoration. A real
  // departure drops owned references without briefly restarting media.
  'window.addEventListener("pagehide",function(event){suspended=true;io.disconnect();mo.disconnect();if(event&&event.persisted)return;closed=true;tracked.clear();paused.clear();});',
  'if(document.documentElement)start();else document.addEventListener("DOMContentLoaded",start,{once:true});',
  '}catch(e){}})();'
].join('\n'), 'media');

export const WEB_BACKGROUND_ACTIVITY_SCRIPT: string = [
  '(function(){try{',
  'if(!/(^|\\.)muse\\.ai$/.test(String(location.hostname||"").toLowerCase()))return;',
  'if(window.__museBackgroundActivityInstalled)return;window.__museBackgroundActivityInstalled=true;',
  'var activeSelector="[aria-busy=true],[data-is-streaming=true],[data-streaming=true],[data-status=streaming],[data-message-status=streaming],button[aria-label*=stop i],button[title*=stop i],button[data-testid*=stop i],[role=button][aria-label*=stop i]";',
  'var sendSelector="button[type=submit],button[data-testid*=send i],button[aria-label*=send i],[role=button][aria-label*=send i]";',
  'var observer=null,reportedKnown=false,reportedBusy=true,pendingSubmission=false,assistantCountAtSubmit=0;',
  'var assistantCount=function(){try{return document.querySelectorAll("[data-message-role=assistant],[data-message-author-role=assistant],[data-role=assistant]").length;}catch(e){return -1;}};',
  'var report=function(busy,known){try{var bridge=window.museNotifyBridge;if(!bridge||typeof bridge.reportWebActivityState!=="function")return;' +
  'busy=busy===true;known=known===true;if(known===reportedKnown&&busy===reportedBusy)return;' +
  'bridge.reportWebActivityState(busy,known);reportedKnown=known;reportedBusy=busy;}catch(e){}};',
  'var reportDownload=function(busy,known){try{var bridge=window.museNotifyBridge;if(!bridge||typeof bridge.reportWebDownloadActivity!=="function")return;' +
  'bridge.reportWebDownloadActivity(busy===true,known===true);}catch(e){}};',
  'var hasActiveMarker=function(){try{return !!document.querySelector(activeSelector);}catch(e){return true;}};',
  'var hasReadySendControl=function(){try{var buttons=document.querySelectorAll(sendSelector);for(var i=0;i<buttons.length;i++){' +
  'if(buttons[i].disabled!==true&&buttons[i].getAttribute("aria-disabled")!=="true")return true;}return false;}catch(e){return false;}};',
  'var inspect=function(){try{if(!document.documentElement||typeof MutationObserver!=="function"){report(true,false);return;}' +
  'if(hasActiveMarker()){report(true,true);return;}' +
  'if(pendingSubmission){var count=assistantCount();if(count>assistantCountAtSubmit&&hasReadySendControl()){pendingSubmission=false;}else{report(true,true);return;}}' +
  'report(false,true);}catch(e){report(true,false);}};',
  'var markSubmission=function(){pendingSubmission=true;assistantCountAtSubmit=assistantCount();report(true,true);};',
  'var targetButton=function(target){try{if(target&&target.nodeType===3)target=target.parentElement;return target&&target.closest?target.closest("button,[role=button]"):null;}catch(e){return null;}};',
  'var isSendButton=function(button){if(!button)return false;try{var label=((button.getAttribute("aria-label")||"")+" "+' +
  '(button.getAttribute("data-testid")||"")+" "+(button.textContent||"")).toLowerCase();' +
  'if(/send|submit|发送|提交/.test(label))return true;var form=button.closest("form");' +
  'return button.type==="submit"&&!!form&&!!form.querySelector("textarea,[contenteditable=true]");}catch(e){return false;}};',
  'var onSubmit=function(event){try{var form=event.target;if(form&&form.querySelector&&form.querySelector("textarea,[contenteditable=true]"))markSubmission();}catch(e){report(true,false);}};',
  'var onClick=function(event){var button=targetButton(event.target);if(isSendButton(button)){markSubmission();return;}' +
  'try{var target=event.target;if(target&&target.nodeType===3)target=target.parentElement;' +
  'if(target&&target.closest&&target.closest("a[download]"))reportDownload(true,true);}catch(e){reportDownload(true,false);}};',
  'var onMutations=function(records){try{var relevant=false;for(var i=0;i<records.length&&!relevant;i++){' +
  'var record=records[i];if(record.type==="attributes"){relevant=true;continue;}' +
  'for(var j=0;j<record.addedNodes.length&&!relevant;j++){var node=record.addedNodes[j];if(node.nodeType===1&&' +
  '(node.matches(activeSelector+","+sendSelector)||(node.querySelector&&node.querySelector(activeSelector+","+sendSelector))))relevant=true;}' +
  'for(var k=0;k<record.removedNodes.length&&!relevant;k++){var removed=record.removedNodes[k];if(removed.nodeType===1&&' +
  '(removed.matches(activeSelector+","+sendSelector)||(removed.querySelector&&removed.querySelector(activeSelector+","+sendSelector))))relevant=true;}}' +
  'if(relevant)inspect();}catch(e){report(true,false);}};',
  'var attach=function(){try{if(!document.documentElement||typeof MutationObserver!=="function"){report(true,false);return;}' +
  'if(observer)observer.disconnect();observer=new MutationObserver(onMutations);observer.observe(document.documentElement,{childList:true,subtree:true,' +
  'attributes:true,attributeFilter:["aria-busy","data-is-streaming","data-streaming","data-status","data-message-status",' +
  '"data-testid","aria-label","title","disabled","aria-disabled"],characterData:false});inspect();}catch(e){report(true,false);}};',
  'document.addEventListener("submit",onSubmit,true);document.addEventListener("click",onClick,true);',
  'window.addEventListener("pagehide",function(){if(observer){observer.disconnect();observer=null;}report(true,false);});',
  'window.addEventListener("pageshow",attach);if(document.readyState==="loading")document.addEventListener("DOMContentLoaded",attach,{once:true});else attach();',
  '}catch(e){try{if(window.museNotifyBridge&&typeof window.museNotifyBridge.reportWebActivityState==="function")' +
  'window.museNotifyBridge.reportWebActivityState(true,false);}catch(ignore){}}})();'
].join('');

// ---------------------------------------------------------------------------
// One-shot numeric-only post-load performance probe (Iteration 15A)
// ---------------------------------------------------------------------------

/** Idempotency flag guarding the perf probe (window property). */
export const WEB_PERF_WINDOW_FLAG: string = '__musePerfProbe';
/**
 * Delay after `load` before the single probe report (ms). MUST stay above
 * ICON_RETRY_SCAN_DELAY_MS so the broken-icon retry has already completed
 * when `broken` is counted.
 */
export const WEB_PERF_PROBE_DELAY_MS: number = 2500;
const WEB_TAP_REPORT_INTERVAL_MS: number = 3000;

/**
 * Passive `[MUSE_PERF]` telemetry for automated Pura 80 benchmarks.
 *
 * One-shot report at `load` + WEB_PERF_PROBE_DELAY_MS:
 * `[MUSE_PERF] imgs=<n> broken=<n> fcp=<ms> lcp=<ms> svgs=<n> nudged=<n>`.
 *
 *  - `imgs` / `broken`: `document.images` count and the broken-icon signature
 *    (`complete && naturalWidth === 0`) after the 1-shot retry completed.
 *  - `fcp`: paint timing entry (`first-contentful-paint`), read from
 *    `performance.getEntriesByType("paint")` with a buffered `paint`
 *    PerformanceObserver as fallback.
 *  - `lcp`: latest buffered `largest-contentful-paint` entry.
 *  - `svgs` / `nudged`: counters published by the ICON_BOOST inline-SVG
 *    nudge (`window.__museSvgTotal` / `window.__museSvgNudgedCount`).
 *  - Iteration 24D: this script is injected through
 *    `runJavaScriptOnDocumentEnd` (`buildDeferredEnhancementScripts`), so
 *    its ~4 KB never sit on the pre-FCP document-start critical path. The
 *    observers still use `buffered:true`, so every paint/LCP entry
 *    recorded before the injection point is recovered; the `load`
 *    listener is registered at document-end, before `load` fires.
 *  - Both observers are passive and callback-only, and are disconnected
 *    inside the one report — there is NO polling and NO DOM observer.
 *  - Unavailable metrics are the numeric sentinel `-1`, never a string.
 *
 * Tap-to-next-rAF latency sampler (passive only): every `pointerup` (or a
 * `click` fallback on engines without PointerEvent) records
 * `performance.now()` and one rAF later publishes the rounded delta into a
 * tiny rolling summary. At most once per 3000 ms — and only after a tap —
 * it logs `[MUSE_PERF] tap=<lastMs> maxTap=<maxMs> taps=<count>` from an
 * idle callback so console IPC stays out of the measured frame.
 *
 * ZERO URLs, page text, prompts, DOM mutation or network requests: the
 * script only reads counts/timings and calls `console.info`. The host side
 * re-validates every line with `sanitizeMusePerfLine()` before it reaches
 * hilog. Muse origins only (scriptRules + hostname guard + idempotency flag).
 */
const WEB_PERF_PROBE_JS_BODY: string =
  '(function(){try{' +
  'if(window.' + WEB_PERF_WINDOW_FLAG + '){return "present";}' +
  'window.' + WEB_PERF_WINDOW_FLAG + '=true;' +
  'var host=String(location.hostname||"").toLowerCase();' +
  'if(!/(^|\\.)muse\\.ai$/.test(host)){return "skip";}' +
  'var lcp=-1;var fcpObserved=-1;' +
  'try{' +
  'if(typeof PerformanceObserver==="function"){' +
  'var po=new PerformanceObserver(function(list){try{' +
  'var entries=list.getEntries();' +
  'for(var i=0;i<entries.length;i++){lcp=entries[i].startTime;}' +
  '}catch(e){}});' +
  'po.observe({type:"largest-contentful-paint",buffered:true});' +
  'window.__musePerfLcpObserver=po;' +
  '}' +
  '}catch(e){}' +
  'try{' +
  'if(typeof PerformanceObserver==="function"){' +
  'var poPaint=new PerformanceObserver(function(list){try{' +
  'var paints=list.getEntries();' +
  'for(var p=0;p<paints.length;p++){' +
  'if(paints[p].name==="first-contentful-paint"){fcpObserved=paints[p].startTime;}' +
  '}' +
  '}catch(e){}});' +
  'poPaint.observe({type:"paint",buffered:true});' +
  'window.__musePerfPaintObserver=poPaint;' +
  '}' +
  '}catch(e){}' +
  'var readCount=function(v){try{' +
  'var n=Number(v);' +
  'if(!isFinite(n)||n<0){return 0;}' +
  'return Math.floor(n);' +
  '}catch(e){return 0;}};' +
  'var report=function(){try{' +
  'try{' +
  'if(window.__musePerfLcpObserver){' +
  'window.__musePerfLcpObserver.disconnect();' +
  'window.__musePerfLcpObserver=null;' +
  '}' +
  '}catch(e){}' +
  'try{' +
  'if(window.__musePerfPaintObserver){' +
  'window.__musePerfPaintObserver.disconnect();' +
  'window.__musePerfPaintObserver=null;' +
  '}' +
  '}catch(e){}' +
  'var imgs=0;var broken=0;' +
  'try{' +
  'var list=document.images||[];' +
  'imgs=list.length;' +
  'for(var i=0;i<list.length;i++){' +
  'try{if(list[i].complete&&list[i].naturalWidth===0){broken++;}}catch(e){}' +
  '}' +
  '}catch(e){}' +
  'var fcp=-1;' +
  'try{' +
  'var paints=performance.getEntriesByType?performance.getEntriesByType("paint"):[];' +
  'for(var j=0;j<paints.length;j++){' +
  'if(paints[j].name==="first-contentful-paint"){fcp=paints[j].startTime;}' +
  '}' +
  '}catch(e){}' +
  'if(fcp<0){fcp=fcpObserved;}' +
  'var svgs=0;var nudged=0;' +
  'try{' +
  'svgs=readCount(window.' + SVG_TOTAL_WINDOW_KEY + ');' +
  'nudged=readCount(window.' + SVG_NUDGED_WINDOW_KEY + ');' +
  '}catch(e){}' +
  // Iteration 50: hydration-hold proof. `holds` counts #__museNavGlyphHold
  // mounts (>= 1 proves the proactive bitmap hold mounted during this cold
  // start) and `shots` is the stored snapshot size (6 on muse.ai).
  'var holds=0;var shots=0;' +
  'try{' +
  'holds=readCount(window.' + NAV_HOLD_MOUNTS_WINDOW_KEY + ');' +
  'shots=readCount(window.' + NAV_HOLD_SHOTS_WINDOW_KEY + ');' +
  '}catch(e){}' +
  'console.info("' + MUSE_PERF_LOG_PREFIX + 'imgs="+imgs+" broken="+broken+' +
  '" fcp="+Math.round(fcp)+" lcp="+Math.round(lcp)+' +
  '" svgs="+svgs+" nudged="+nudged+" holds="+holds+" shots="+shots);' +
  '}catch(e){}};' +
  'var tapCount=0;var tapLast=0;var tapMax=0;var tapReportAt=-Infinity;var tapReportPending=false;' +
  'var tapInterval=' + WEB_TAP_REPORT_INTERVAL_MS.toString() + ';' +
  'var clock=function(){return performance.now?performance.now():Date.now();};' +
  'var reportTap=function(){try{' +
  'tapReportPending=false;tapReportAt=clock();' +
  'console.info("' + MUSE_PERF_LOG_PREFIX + 'tap="+tapLast+' +
  '" maxTap="+tapMax+" taps="+tapCount);' +
  '}catch(e){}};' +
  'var sampleTap=function(){try{' +
  'var t0=clock();' +
  'requestAnimationFrame(function(){try{' +
  'var now=clock();' +
  'var dt=Math.round(now-t0);' +
  'if(!isFinite(dt)||dt<0){dt=0;}' +
  'tapCount++;tapLast=dt;' +
  'if(dt>tapMax){tapMax=dt;}' +
  'if(tapReportPending||now-tapReportAt<tapInterval){return;}' +
  'tapReportPending=true;' +
  'if(typeof window.requestIdleCallback==="function"){' +
  'window.requestIdleCallback(reportTap,{timeout:tapInterval});' +
  '}else{setTimeout(reportTap,0);}' +
  '}catch(e){}});' +
  '}catch(e){}};' +
  'try{' +
  'if(typeof window.PointerEvent==="function"){' +
  'document.addEventListener("pointerup",sampleTap,{capture:true,passive:true});' +
  '}else{' +
  'document.addEventListener("click",sampleTap,{capture:true,passive:true});' +
  '}' +
  '}catch(e){}' +
  'var schedule=function(){setTimeout(report,' +
  WEB_PERF_PROBE_DELAY_MS.toString() + ');};' +
  'if(document.readyState==="complete"){schedule();}' +
  'else{window.addEventListener("load",schedule,{once:true});}' +
  'return "armed";' +
  '}catch(e){return "error";}})();';

/**
 * Build the theme report script bound to a specific bridge callback name.
 * The injected JS calls `window[bridgeName]({dark, background})` only when
 * the callback exists, so pages without the bridge stay untouched.
 */
export function buildThemeReportJs(bridgeName: string): string {
  return THEME_REPORT_TEMPLATE.replace('__MUSE_BRIDGE__', bridgeName);
}

/**
 * Reports `prefers-color-scheme` and the page background color through the
 * default `window.museThemeBridge` callback (safe no-op when absent).
 */
export const THEME_REPORT_JS: string = buildThemeReportJs(THEME_BRIDGE_NAME);

/**
 * Instant-tap / sticky-hover CSS: `touch-action: manipulation` plus a
 * transparent tap highlight on interactive controls, with the hover
 * transition neutralized under `@media (hover: none)`. Pure CSS — no
 * touchend listener and no `pointer-events: none` anywhere near the click
 * chain (see HOVER_FIX_JS_BODY / TOUCH_RESPONSE_CSS).
 */
export const HOVER_FIX_JS: string = HOVER_FIX_JS_BODY;

/**
 * Passive non-cancelable scroll helper; touch/wheel keep their original options. Only defaults root-target
 * (window/document/html/body) scroll listeners to passive when the caller
 * omitted the options object; cancelable touch/wheel listeners remain intact, so
 * SPA chats and virtual lists attaching to their own containers keep their
 * default non-passive behavior.
 */
export const SCROLL_PERF_JS: string = SCROLL_PERF_JS_BODY;

/**
 * Passive icon-CDN preconnect + one-shot broken-icon retry (Muse origins
 * only; see ICON_BOOST_JS_BODY). Idempotent per document via
 * `window.__museIconBoost`, so repeated injections are harmless.
 */
export const ICON_BOOST_JS: string = withDomLifetime(ICON_BOOST_JS_BODY, 'icons');

/**
 * Passive one-shot `[MUSE_PERF]` numeric telemetry probe (Muse origins only;
 * see WEB_PERF_PROBE_JS_BODY). Idempotent per document via
 * `window.__musePerfProbe`.
 */
export const WEB_PERF_PROBE_JS: string = withDomLifetime(WEB_PERF_PROBE_JS_BODY, 'perf');

/**
 * Native notification bridge shim for `window.Notification`.
 *
 * STRICTLY Muse origins only: `https://muse.ai` + `https://*.muse.ai`.
 * Never `'*'` — third-party OAuth/SSO pages must keep the native
 * `window.Notification` untouched. The IIFE additionally re-checks
 * `location.hostname` as defense in depth.
 */
export const WEB_NOTIFICATION_BRIDGE_JS: string = withDomLifetime(WEB_NOTIFICATION_BRIDGE_JS_BODY, 'notifications');

/**
 * Document-start fatal chunk/network marker for Muse pages. A retained page
 * whose gate was cut can log a fatal `ChunkLoadError` / dynamic-import failure;
 * this read-only watcher records it as `window.__museHandoffFatal=1` so the
 * host's epoch-gated probe can allow ONE controlled GET reload after the gate
 * reopens. It never dispatches requests, reloads or reads storage.
 */
export const HANDOFF_PAGE_WATCH_JS: string = [
  '(function(){try{',
  'if(window.__museHandoffWatch)return;window.__museHandoffWatch=1;',
  'if(!/(^|\\.)muse\\.ai$/.test(String(location.hostname||"").toLowerCase()))return;',
  'window.__museHandoffFatal=0;',
  'var fatal=function(){try{window.__museHandoffFatal=1;}catch(e){}};',
  'var chunkMsg=function(text){try{var t=String(text||"").toLowerCase();return t.indexOf("chunkloaderror")>=0||t.indexOf("loading chunk")>=0||t.indexOf("failed to fetch dynamically imported module")>=0||t.indexOf("dynamically imported module")>=0||t.indexOf("importing a module script failed")>=0;}catch(e){return false;}};',
  'var chunkUrl=function(url){try{var u=String(url||"").toLowerCase();return u.indexOf("/_next/static/")>=0||u.indexOf(".js")>=0;}catch(e){return false;}};',
  'try{window.addEventListener("error",function(ev){try{var t=ev&&ev.target;if(t&&t!==window&&t!==document){var tag=String(t.tagName||"").toUpperCase();if((tag==="SCRIPT"||tag==="LINK")&&chunkUrl(t.src||t.href)){fatal();}return;}var err=ev&&ev.error;var name=err&&err.name?String(err.name):"";var msg=(ev&&ev.message?String(ev.message):"")+(err&&err.message?String(err.message):"");if(chunkMsg(name)||chunkMsg(msg)){fatal();}}catch(e){}},true);}catch(e){}',
  'try{window.addEventListener("unhandledrejection",function(ev){try{var r=ev&&ev.reason;var name=r&&r.name?String(r.name):"";var msg=(r&&r.message?String(r.message):"")+String(r||"");if(chunkMsg(name)||chunkMsg(msg)){fatal();}}catch(e){}});}catch(e){}',
  '}catch(e){}})();'
].join('');

/**
 * Hide only Muse's fixed bottom navigation while a web editor owns the IME.
 *
 * The keyboard LIFTS a fixed bottom nav above the visual viewport, so the old
 * `r.top > innerHeight * 0.55` check treated a lifted nav as "not bottom" and
 * restored it on top of the keyboard. The nav is now LOCKED the moment an
 * editable takes focus (or when native IME state arrives), hidden relative to
 * `min(innerHeight, visualViewport.height)`, and never restored while IME is
 * active just because its rect moved. Hydration replacements are re-bound by
 * nav structure; composer ancestors/descendants are always excluded.
 */
export const IME_BOTTOM_NAV_GUARD_JS: string = [
  '(function(){try{if(window.__museImeNavGuard)return;window.__museImeNavGuard=1;',
  'var SEL="nav,[role=tablist],footer,[role=navigation],[role=toolbar]";',
  'var EDITABLE_SEL="input,textarea,select,[contenteditable=true],[role=textbox]";',
  'var INTERACTIVE_SEL="button,[role=button],a[href],[role=tab],[role=link]";',
  'var OVERLAY_SEL="dialog,[role=dialog],[role=alertdialog],[aria-modal=true],[role=menu],[role=listbox]";',
  'var KEYBOARD_INSET_MIN=120;',
  'var VIEWPORT_SHRINK_MIN=100;',
  'var VIEWPORT_RESTORE_TOLERANCE=40;',
  'var active=false,activeEditable=null,locked=[],hiddenList=[],queued=false,peakShrink=false;',
  'var editable=function(el){try{return !!(el&&el.closest&&el.closest(EDITABLE_SEL));}catch(e){return false;}};',
  'var viewport=function(){try{var vw=window.innerWidth||0,vh=window.innerHeight||0,vv=window.visualViewport;var vvh=vv&&typeof vv.height==="number"&&vv.height>0?vv.height:vh;return {vw:vw,vh:vh,vvh:vvh,inset:Math.max(0,vh-vvh),refH:Math.min(vh,vvh)};}catch(e){return {vw:0,vh:0,vvh:0,inset:0,refH:0};}};',
  'var viewportRestored=function(){try{return viewport().inset<=KEYBOARD_INSET_MIN;}catch(e){return true;}};',
  'var focusedEditable=function(){try{var a=document.activeElement;return editable(a)?a:null;}catch(e){return null;}};',
  'var composer=function(el){try{var a=activeEditable||focusedEditable();if(!a)return false;if(el===a)return true;if(el.contains&&el.contains(a))return true;if(a.contains&&a.contains(el))return true;return false;}catch(e){return false;}};',
  'var isDocked=function(el,m){try{var r=el&&el.getBoundingClientRect?el.getBoundingClientRect():null;if(!r||m.vw<=0||m.refH<=0)return false;return r.top>m.refH*0.55&&r.width>m.vw*0.65;}catch(e){return false;}};',
  'var isFixedBar=function(el){try{var cs=window.getComputedStyle?window.getComputedStyle(el):null;var pos=cs&&cs.position?String(cs.position):"";if(pos==="fixed"||pos==="sticky")return true;var inline=String((el&&el.getAttribute&&el.getAttribute("style"))||"").toLowerCase();return inline.indexOf("position:fixed")>=0||inline.indexOf("position: fixed")>=0||inline.indexOf("position:sticky")>=0||inline.indexOf("position: sticky")>=0;}catch(e){return false;}};',
  'var navButtonCount=function(el){try{var b=el&&el.querySelectorAll?el.querySelectorAll(INTERACTIVE_SEL):[];var count=0;for(var i=0;i<b.length;i++){var n=b[i];if(!n||n.disabled===true)continue;count++;}return count;}catch(e){return 0;}};',
  'var isExplicitNav=function(el){try{var tag=String((el&&el.tagName)||"").toLowerCase();if(tag==="nav")return true;return !!(el&&el.matches&&el.matches("nav,[role=tablist],[role=navigation]"));}catch(e){return false;}};',
  'var inOverlay=function(el){try{return !!(el&&el.closest&&el.closest(OVERLAY_SEL));}catch(e){return false;}};',
  'var qualifiesNav=function(el){try{return isExplicitNav(el)||navButtonCount(el)>=4;}catch(e){return false;}};',
  'var hasDetachedLocked=function(){try{for(var i=0;i<locked.length;i++){if(locked[i]&&locked[i].isConnected===false)return true;}return false;}catch(e){return false;}};',
  'var candidates=function(m){var out=[],i;try{var primary=document.querySelectorAll?document.querySelectorAll(SEL):[];for(i=0;i<primary.length;i++){var el=primary[i];if(!el||!el.matches||!el.matches(SEL))continue;if(isDocked(el,m)&&!composer(el)&&!inOverlay(el)&&qualifiesNav(el))out.push(el);}if(!out.length&&(!locked.length||hasDetachedLocked())){var bars=document.querySelectorAll?document.querySelectorAll("div,header,section,ul,aside"):[];for(i=0;i<bars.length;i++){var b=bars[i];if(!b||b.nodeType!==1||out.indexOf(b)>=0)continue;if(!isFixedBar(b)||!isDocked(b,m)||composer(b)||inOverlay(b)||!qualifiesNav(b))continue;out.push(b);}}}catch(e){}return out;};',
  'var hide=function(n){try{if(!n||!n.style)return;if(hiddenList.indexOf(n)<0)hiddenList.push(n);if(n.__museImeNavHidden)return;n.__museImeNavVisibility=n.style.getPropertyValue("visibility");n.__museImeNavPriority=n.style.getPropertyPriority("visibility");n.__museImeNavHidden=1;n.style.setProperty("visibility","hidden","important");}catch(e){}};',
  'var show=function(n){try{var idx=hiddenList.indexOf(n);if(idx>=0)hiddenList.splice(idx,1);if(!n||!n.__museImeNavHidden||!n.style)return;n.style.removeProperty("visibility");if(n.__museImeNavVisibility)n.style.setProperty("visibility",n.__museImeNavVisibility,n.__museImeNavPriority||"");n.__museImeNavHidden=0;}catch(e){}};',
  'var restoreAll=function(){try{var list=hiddenList.slice();for(var i=0;i<list.length;i++){show(list[i]);}hiddenList=[];locked=[];peakShrink=false;}catch(e){}};',
  'var sync=function(){try{var m=viewport();if(m.vw<=0||m.refH<=0)return;var found=candidates(m),i;if(!active)return;for(i=0;i<found.length;i++){var el=found[i];if(locked.indexOf(el)<0)locked.push(el);hide(el);}for(i=locked.length-1;i>=0;i--){var lk=locked[i];if(lk&&lk.isConnected===false){locked.splice(i,1);}else if(lk){hide(lk);}}}catch(e){}};',
  'var notifyIme=function(value){try{window.__museImeActive=value;}catch(e){}try{var hook=window.__museImeStateHook;if(typeof hook==="function"){hook(value);}}catch(e){}};',
  'var setActive=function(value){value=!!value;if(value){if(!active)active=true;sync();}else{active=false;activeEditable=null;peakShrink=false;restoreAll();}notifyIme(active);};window.__museSetImeActive=setActive;',
  'var keyboardDismissed=function(m){try{if(m.vvh<m.vh-VIEWPORT_SHRINK_MIN){peakShrink=true;return false;}if(peakShrink&&(m.vh-m.vvh)<=VIEWPORT_RESTORE_TOLERANCE){peakShrink=false;return true;}return false;}catch(e){return false;}};',
  'var restoreCheck=function(){try{if(!active)return;var m=viewport();if(keyboardDismissed(m)){activeEditable=null;setActive(false);return;}if(focusedEditable())return;if(!viewportRestored())return;activeEditable=null;setActive(false);}catch(e){}};',
  'var onViewportChange=function(){try{if(!active){restoreCheck();return;}var m=viewport();if(keyboardDismissed(m)){activeEditable=null;setActive(false);return;}if(!focusedEditable()&&viewportRestored()){activeEditable=null;setActive(false);return;}sync();}catch(e){}};',
  'var onFocusIn=function(e){try{var target=e&&e.target;if(editable(target)){activeEditable=target;var m=viewport();if(m.vvh<m.vh-VIEWPORT_SHRINK_MIN){peakShrink=true;}setActive(true);}else if(active&&!focusedEditable()&&viewportRestored()){activeEditable=null;setActive(false);}}catch(err){}};',
  'var onFocusOut=function(){setTimeout(function(){try{if(editable(document.activeElement)){activeEditable=document.activeElement;if(active){sync();}else{setActive(true);}return;}if(!viewportRestored()){setTimeout(restoreCheck,120);return;}activeEditable=null;setActive(false);}catch(e){}},0);};',
  'document.addEventListener("focusin",onFocusIn,true);document.addEventListener("focusout",onFocusOut,true);',
  'window.addEventListener("resize",onViewportChange,{passive:true});',
  'if(window.visualViewport&&window.visualViewport.addEventListener){window.visualViewport.addEventListener("resize",onViewportChange,{passive:true});}',
  'if(window.MutationObserver){var root=document.documentElement||document,mo=new MutationObserver(function(){if(root===document&&document.documentElement){mo.disconnect();root=document.documentElement;mo.observe(root,{childList:true,subtree:true});}if(active&&!queued){queued=true;setTimeout(function(){queued=false;sync();},0);}});mo.observe(root,{childList:true,subtree:true});}',
  'try{window.__museImeActive=false;}catch(e){}',
  '}catch(e){}})();'
].join('');

/**
 * ScriptItem shape (component/web.d.ts WEB:3550): { script, scriptRules,
 * urlRegexRules? }. Returns the document-START enhancement set, every entry
 * scoped to the Muse web origins (never an all-pages rule).
 *
 * Iteration 24D: WEB_PERF_PROBE_JS is deliberately NOT in this list. It is
 * non-FCP telemetry and is injected at document-end through
 * `buildDeferredEnhancementScripts()`, keeping ~4 KB off the critical
 * pre-FCP path. ICON_BOOST_JS is dispatched by MuseWebHost after the first
 * contentful paint so its hydration observer cannot delay first paint.
 */
export function buildDefaultEnhancementScripts(): Array<ScriptItem> {
  const scripts: Array<ScriptItem> = [];
  scripts.push({ script: WEB_BACKGROUND_ACTIVITY_SCRIPT, scriptRules: DEFAULT_SCRIPT_RULES.slice() });
  scripts.push({ script: HANDOFF_PAGE_WATCH_JS, scriptRules: DEFAULT_SCRIPT_RULES.slice() });
  scripts.push({ script: THEME_REPORT_JS, scriptRules: DEFAULT_SCRIPT_RULES.slice() });
  scripts.push({ script: HOVER_FIX_JS, scriptRules: DEFAULT_SCRIPT_RULES.slice() });
  scripts.push({ script: SHEET_REPLACEMENT_JS, scriptRules: DEFAULT_SCRIPT_RULES.slice() });
  scripts.push({ script: CHAT_ROUTE_TRANSITION_JS, scriptRules: DEFAULT_SCRIPT_RULES.slice() });
  scripts.push({ script: SCROLL_PERF_JS, scriptRules: DEFAULT_SCRIPT_RULES.slice() });
  scripts.push({ script: WEB_NOTIFICATION_BRIDGE_JS, scriptRules: DEFAULT_SCRIPT_RULES.slice() });
  scripts.push({ script: NOTIFICATION_KEYBOARD_INTENT_JS, scriptRules: DEFAULT_SCRIPT_RULES.slice() });
  scripts.push({ script: IME_BOTTOM_NAV_GUARD_JS, scriptRules: DEFAULT_SCRIPT_RULES.slice() });
  scripts.push({ script: ICON_BOOST_JS, scriptRules: DEFAULT_SCRIPT_RULES.slice() });
  return scripts;
}

/**
 * Document-END enhancement set (Iteration 24D, `iter23b` §2.1): the
 * one-shot `[MUSE_PERF]` probe only. Injected via
 * `runJavaScriptOnDocumentEnd` on the same Muse-only script rules; the
 * probe's buffered PerformanceObservers recover every paint/LCP entry
 * recorded before this point, so moving it later loses no metric.
 */
export function buildDeferredEnhancementScripts(): Array<ScriptItem> {
  const scripts: Array<ScriptItem> = [];
  scripts.push({ script: OFFSCREEN_MEDIA_PAUSER_JS, scriptRules: DEFAULT_SCRIPT_RULES.slice() });
  scripts.push({ script: WEB_PERF_PROBE_JS, scriptRules: DEFAULT_SCRIPT_RULES.slice() });
  return scripts;
}
