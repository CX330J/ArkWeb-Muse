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
 * SCROLL-PERF AUDIT (Iteration 3, extended in 24D): no snippet below
 * registers a `scroll` / `mousemove` listener, and no MutationObserver
 * watches `document.body`. The DOM observers are bound directly to
 * `<title>` (subtree, with a non-subtree `<head>` rebind observer and an
 * 800 ms debounce), the inline-SVG repair observer on
 * `document.documentElement` (`attributeFilter: ['d']` + inserted
 * SVG/path elements only; streaming text nodes are rejected with an O(1)
 * `nodeType` check before any DOM query), and the buffered
 * PerformanceObserver pair in the perf probe (paint +
 * largest-contentful-paint), which disconnect inside their single
 * post-load report — they never poll. The inline-SVG repair applies its
 * persistent `filter: opacity(0.999)` synchronously in the observer
 * microtask (before the next paint) and batches display-list resets behind
 * one 120 ms debounce; its scheduled passes are ONLY: one sig-gated pass
 * at DOMContentLoaded +250 ms, one safety forced pass at load +1500 ms,
 * one sig-gated pass at route +250 ms plus one conditional forced pass at
 * +1800 ms (Iteration 31A: skipped when the route produced zero SVG
 * churn), and a single sig-gated pass at click +250 ms (clicks never
 * force a layout). The click, observer and +1800 ms route passes run in a
 * `requestIdleCallback` slice (rAF fallback) and, after cold load, scan
 * only the observer-fed dirty-SVG set instead of the whole document.
 * Every route/click timer is cancellable and generation-gated, so a burst
 * of taps cannot accumulate passes. Iteration
 * 26D adds exactly ONE more pass: a forced repair debounced 220 ms after a
 * viewport-height change of >= 40 px (IME open/close, orientation), because
 * a viewport resize invalidates Skia's display list without mutating any
 * `d` attribute — no other pass would re-record the dropped paths. The
 * resize listener is passive and a <= 40 px delta (scroll, tap, address-bar
 * jitter) never schedules anything. No pass ever runs while
 * `document.hidden` is true, and none runs during scroll/fling. Touch/wheel
 * listeners default to passive on root targets (SCROLL_PERF_JS), and the
 * tap/hover fix is pure injected CSS: zero JS runs on
 * touchstart/touchend, so the tap path never pays a DOM walk, a style
 * recalc or a click-retargeting attribute write.
 */

import {
  SESSION_COOLDOWN_MS,
  TAG_COOLDOWN_MS,
  TITLE_STARTUP_GRACE_MS
} from '../core/notifications/NotificationModels';
import { FB_CONTENT_CDN_ORIGIN, FB_STATIC_CDN_ORIGIN, MUSE_PERF_LOG_PREFIX } from './WebLifecycle';

/** Default script rule list — Muse web origins only. */
export const DEFAULT_SCRIPT_RULES: Array<string> = ['https://muse.ai', 'https://*.muse.ai'];

/** Bridge callback name the theme report JS looks up on `window`. */
export const THEME_BRIDGE_NAME: string = 'museThemeBridge';

const THEME_REPORT_TEMPLATE: string =
  '(function(){try{var BRIDGE=\'__MUSE_BRIDGE__\';' +
  'var media=window.matchMedia(\'(prefers-color-scheme: dark)\');' +
  'var readBg=function(){try{var el=document.body||document.documentElement;' +
  'if(!el){return \'\';}var bg=window.getComputedStyle(el).backgroundColor;' +
  'return bg?bg:\'\';}catch(e){return \'\';}};' +
  'var report=function(){try{var bridge=window[BRIDGE];' +
  'if(typeof bridge!==\'function\'){return;}' +
  'bridge({dark:media.matches,background:readBg()});}catch(e){}};' +
  'if(typeof media.addEventListener===\'function\'){media.addEventListener(\'change\',report);}' +
  'else if(typeof media.addListener===\'function\'){media.addListener(report);}' +
  'document.addEventListener(\'DOMContentLoaded\',report,{once:true});' +
  'window.addEventListener(\'load\',report,{once:true});' +
  'report();}catch(e){}})();';

/**
 * Instant-tap CSS (Iteration 12D, blueprint findings #10).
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
 *    so canvas/gesture surfaces keep their own `touch-action`).
 *  - `-webkit-tap-highlight-color: transparent` removes the native tap
 *    highlight overlay.
 *  - Inside `@media (hover: none)` the hover transitions on those elements
 *    are zeroed, so a post-tap sticky `:hover` state snaps instead of
 *    animating. This is strictly CSS-only: NO `pointer-events: none`, no
 *    attribute mutation, no listener and no layout write on the click chain.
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
const HOVER_FIX_JS_BODY: string =
  '(function(){try{' +
  'var STYLE_ID=\'muse-tap-css\';' +
  'if(document.getElementById(STYLE_ID)){return;}' +
  'var CSS=\'html,body{overscroll-behavior-y:contain;' +
  '-webkit-tap-highlight-color:transparent}\' +' +
  '\'a,button,[role="button"],input,textarea,select,summary,[tabindex]\' +' +
  '\'{touch-action:manipulation;-webkit-tap-highlight-color:transparent}\' +' +
  '\'@media (hover:none){\' +' +
  '\'a:hover,button:hover,[role="button"]:hover,input:hover,textarea:hover,\' +' +
  '\'select:hover,summary:hover,[tabindex]:hover{\' +' +
  '\'transition-duration:0s!important;transition-delay:0s!important}\' +' +
  '\'}\';' +
  'var inject=function(){try{' +
  'var head=document.head||document.documentElement;' +
  'if(!head){return;}' +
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
 *    `delta.message_done`, terminal `task.status`, `approval_request`).
 *    The message handler runs a zero-allocation fast path (size guard →
 *    O(1) marker pre-filter → foreground guard) so streaming frames never
 *    reach `JSON.parse` and, on the ~99 % non-actionable frames, never
 *    cross the JS→native IPC bridge for `isForeground()` either.
 *    Iteration 31F: while `document.hidden === true`, up to
 *    WEB_NOTIFICATION_MAX_ACTIVE_STREAMS streams buffer
 *    WEB_NOTIFICATION_DELTA_BUFFER_CHARS chars of `delta.text_append` text
 *    keyed by session/message, and the terminal frame emits that real
 *    assembled reply (payload text → stream buffer → bounded DOM preview →
 *    neutral fallback). Task events carry the real task name/summary and
 *    approval events the real tool/description instead of fixed stubs. No
 *    message text, prompt or token is ever logged; nothing is parsed,
 *    buffered or forwarded while the page is visible.
 */
const WEB_NOTIFICATION_BRIDGE_JS_BODY: string =
  '(function(){try{' +
  'var host=String(location.hostname||"").toLowerCase();' +
  'if(!/(^|\\.)muse\\.ai$/.test(host)){return;}' +
  'var bridge=window.museNotifyBridge;' +
  'if(!bridge){return;}' +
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
  'if(t.indexOf("\\u2022")>=0||t.indexOf("\\u25cf")>=0||t.indexOf("\\u00b7")>=0' +
  '||t.indexOf("*")>=0){return true;}' +
  'var lower=t.toLowerCase();' +
  'return lower.indexOf("unread")>=0||t.indexOf("新消息")>=0' +
  '||lower.indexOf("new message")>=0;' +
  '}catch(e){return false;}};' +
  // Bounded background-only DOM fallback: the last few assistant/message
  // elements, walking backwards at most DOM_PREVIEW_WALK nodes per selector.
  // The reader refuses to touch the DOM while the page is visible, so
  // foreground browsing pays exactly zero.
  'var DOM_SELECTORS=["[data-message-author-role=\\"assistant\\"]",' +
  '"[data-role=\\"assistant\\"]","[role=\\"listitem\\"]","article","main p"];' +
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
  'var extractLatestDomPreview=function(){try{' +
  'if(document.hidden!==true){return "";}' +
  'if(!document.querySelectorAll){return "";}' +
  'for(var s=0;s<DOM_SELECTORS.length;s++){' +
  'var nodes=document.querySelectorAll(DOM_SELECTORS[s]);' +
  'if(!nodes||nodes.length===0){continue;}' +
  'var last=nodes.length-1;var stop=last-DOM_PREVIEW_WALK+1;' +
  'if(stop<0){stop=0;}' +
  'for(var i=last;i>=stop;i--){' +
  'var text=readDomNodeText(nodes[i]);' +
  'if(text.length>0){return text;}' +
  '}' +
  '}' +
  'return "";' +
  '}catch(e){return "";}};' +
  'var post=function(payload){try{' +
  'if(hasFn("notifyPayload")){try{bridge.notifyPayload(JSON.stringify(payload));return;}catch(e){}}' +
  'if(hasFn("notify")){bridge.notify(safeText(payload.title),safeText(payload.body),safeText(payload.tag));}' +
  '}catch(e){}};' +
  'var buildPayload=function(title,body,tag,options){' +
  'var opts=options||{};' +
  'var data=(opts.data&&typeof opts.data==="object")?opts.data:{};' +
  'var sessionId=safeText(tag||data.sessionId||data.session_id);' +
  'var messageId=safeText(data.messageId||data.message_id);' +
  'var url=safeText(data.url);' +
  'var kind=safeText(data.kind);' +
  'if(kind!=="chat"&&kind!=="task"&&kind!=="approval"&&kind!=="system"){kind="chat";}' +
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
  'title:safeText(title||"Muse"),body:clampRaw(body,MAX_BODY_CHARS),url:url,kind:kind,' +
  'silent:opts.silent===true,unreadCount:unread,timestamp:now,tag:safeText(tag)};' +
  '};' +
  'var MuseNotification=function(title,options){' +
  'var opts=options||{};' +
  'var data0=(opts.data&&typeof opts.data==="object")?opts.data:{};' +
  'this.title=safeText(title||"Muse");' +
  'this.body=safeText(opts.body);' +
  // Iteration 31F: an empty body (the "Muse" stub case) falls back to the
  // bounded background DOM preview; foreground pages never pay a DOM read.
  'if(this.body.length===0){this.body=extractLatestDomPreview();}' +
  'this.tag=safeText(opts.tag);' +
  // Same session key buildPayload() uses: tag || data.sessionId. The native
  // side hashes the PUBLISHED sessionId, so close() must cancel that exact
  // id even when `tag` is empty (P2-APP-22).
  'this.__museSessionId=safeText(opts.tag||data0.sessionId||data0.session_id);' +
  'this.data=opts.data;' +
  'this.silent=opts.silent===true;' +
  'this.onclick=(typeof opts.onclick==="function")?opts.onclick:null;' +
  'this.onclose=null;this.onerror=null;this.__museClosed=false;' +
  'post(buildPayload(this.title,this.body,this.tag,opts));' +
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
  'var titleTag="page-title";' +
  'var lastTitle="";var graceUntil=0;var titleTimer=0;' +
  'var lastTagNotifyAt=0;var lastSessionNotifyAt=0;' +
  'var checkTitle=function(){try{' +
  'var now=Date.now();' +
  'var title=safeText(document.title).replace(/^\\s+|\\s+$/g,"");' +
  'if(title.length===0||title===lastTitle){return;}' +
  'lastTitle=title;' +
  'if(now<graceUntil){return;}' +
  // Iteration 31F: bare "Muse" / page navigation churn never posts. Only an
  // unread count or an explicit unread marker is worth a notification.
  'var unread=parseUnreadCount(title);' +
  'if(unread===0&&!hasUnreadMarker(title)){return;}' +
  'if(isForeground()&&document.hidden!==true){return;}' +
  'if(now-lastTagNotifyAt<' + TAG_COOLDOWN_MS.toString() + '){return;}' +
  'if(now-lastSessionNotifyAt<' + SESSION_COOLDOWN_MS.toString() + '){return;}' +
  'lastTagNotifyAt=now;lastSessionNotifyAt=now;' +
  'var preview=extractLatestDomPreview();' +
  'post(buildPayload(title,preview,titleTag,' +
  '{source:"title",data:{sessionId:titleTag,kind:"chat",unreadCount:unread}}));' +
  '}catch(e){}};' +
  'var scheduleTitleCheck=function(){try{' +
  'if(titleTimer){clearTimeout(titleTimer);}' +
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
  'var relevant=false;records=records||[];' +
  'for(var i=0;i<records.length&&!relevant;i++){' +
  'var rec=records[i];' +
  'if(hasTitleNode(rec.addedNodes)||hasTitleNode(rec.removedNodes)){relevant=true;}}' +
  'if(!relevant){return;}' +
  'bindTitleObserver();bindHeadObserver();scheduleTitleCheck();' +
  '}catch(e){}});' +
  'headObserver.observe(head,{childList:true});' +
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
  'var installWebSocketObserver=function(){try{' +
  'var NativeWS=window.WebSocket;' +
  'if(!NativeWS||NativeWS.__museObserved){return;}' +
  'var readId=function(v){return(typeof v==="string"||typeof v==="number")?String(v):"";};' +
  'var readText=function(v){return typeof v==="string"?v:"";};' +
  'var terminal=function(status){return status==="completed"||status==="failed"' +
  '||status==="errored"||status==="cancelled"||status==="canceled";};' +
  // Iteration 31F: bounded background-only stream buffer. While the page is
  // hidden, delta.text_append text is accumulated per session/message (max
  // MAX_ACTIVE_STREAMS streams, DELTA_BUFFER_CHARS chars each); the terminal
  // frame consumes and clears it. The oldest stream is evicted FIFO.
  'var streamBuffers={};var streamKeys=[];' +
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
  'var bufferDeltaText=function(frame){try{' +
  'var obj=JSON.parse(frame);' +
  'if(!obj||typeof obj!=="object"){return;}' +
  'var eventName=readText(obj.event)||readText(obj.type);' +
  'if(eventName!=="delta.text_append"){return;}' +
  'var payload=(obj.payload&&typeof obj.payload==="object")?obj.payload:obj;' +
  'var text=extractStreamText(payload);' +
  'if(text.length===0){return;}' +
  'var key=readId(payload.session_id)||readId(payload.sessionId)' +
  '||readId(obj.session_id)||readId(obj.sessionId)' +
  '||readId(payload.message_id)||readId(payload.messageId)' +
  '||readId(obj.message_id)||readId(obj.messageId)||"default";' +
  'if(streamBuffers[key]===undefined){' +
  'if(streamKeys.length>=MAX_ACTIVE_STREAMS){' +
  'var oldest=streamKeys.shift();' +
  'if(oldest!==undefined){delete streamBuffers[oldest];}' +
  '}' +
  'streamKeys.push(key);streamBuffers[key]="";' +
  '}' +
  'var merged=streamBuffers[key]+text;' +
  'if(merged.length>DELTA_BUFFER_CHARS){merged=merged.slice(0,DELTA_BUFFER_CHARS);}' +
  'streamBuffers[key]=merged;' +
  '}catch(e){}};' +
  'var handleMessage=function(raw){try{' +
  'if(typeof raw!=="string"||raw.length<12||raw.length>65536){return;}' +
  // O(1) pure-JS pre-filter FIRST: reject token deltas and frames without
  // any actionable marker before crossing the JS→native IPC bridge.
  // Foreground streaming stays EXACTLY as cheap as before: one indexOf and
  // a return — no JSON.parse, no buffer write, no bridge call.
  'if(raw.indexOf("delta.text_append")>=0){' +
  'if(document.hidden===true){bufferDeltaText(raw);}' +
  'return;' +
  '}' +
  'if(raw.indexOf("approval")<0&&raw.indexOf("task.status")<0' +
  '&&raw.indexOf("message.assistant")<0&&raw.indexOf("delta.message_done")<0){return;}' +
  // Only surviving (actionable) frames pay for the native isForeground()
  // probe, and none of them are parsed or notified while the chat is visible.
  'if(isForeground()&&document.hidden!==true){return;}' +
  'var obj=JSON.parse(raw);' +
  'if(!obj||typeof obj!=="object"){return;}' +
  'var eventName=readText(obj.event)||readText(obj.type);' +
  'if(eventName==="delta.text_append"){return;}' +
  'var payload=(obj.payload&&typeof obj.payload==="object")?obj.payload:{};' +
  'var sessionId=readId(payload.session_id)||readId(payload.sessionId)' +
  '||readId(payload.conversation_id)||readId(obj.session_id)||readId(obj.sessionId);' +
  'var messageId=readId(payload.message_id)||readId(payload.messageId)' +
  '||readId(obj.message_id)||readId(obj.messageId);' +
  'var status=readText(payload.status)||readText(obj.status);' +
  'var kind="";var title="";var body="";' +
  'if(eventName==="approval_request"||eventName==="approval.request"){' +
  'kind="approval";' +
  'var approvalTitle=extractText(payload.title);' +
  'var approvalDetail=extractText(payload)||extractText(payload.tool_name)' +
  '||extractText(payload.description)||extractText(payload.prompt)' +
  '||extractText(payload.action);' +
  'if(approvalDetail===approvalTitle){approvalDetail="";}' +
  'title=clampText(approvalTitle,TITLE_MAX_CHARS)||"Muse · 待确认";' +
  'body=clampText(approvalDetail,MAX_BODY_CHARS)||"有操作需要你的确认";' +
  '}else if(eventName==="task.status"){' +
  'if(!terminal(status)){return;}' +
  'kind="task";' +
  'var taskName=extractText(payload.title)||extractText(payload.task_title)' +
  '||extractText(payload.name);' +
  'var taskDetail=extractText(payload.summary)||extractText(payload.result)' +
  '||extractText(payload.message)||extractText(payload.error);' +
  'var statusLabel=status==="completed"?"任务已完成":' +
  '((status==="failed"||status==="errored")?"任务失败":"任务已取消");' +
  'title=taskName?("Muse 任务 · "+taskName.slice(0,TASK_TITLE_MAX_CHARS)):"Muse 任务";' +
  'body=clampText(taskDetail,MAX_BODY_CHARS)||statusLabel;' +
  '}else if(eventName==="message.assistant"||eventName==="delta.message_done"){' +
  'kind="chat";' +
  'var threadTitle=extractText(payload.thread_title)' +
  '||extractText(payload.conversation_title)||extractText(payload.title);' +
  'var replyText=extractText(payload)||extractText(obj);' +
  'if(replyText.length>0&&replyText===threadTitle){replyText="";}' +
  'var buffered=takeStreamBuffer(sessionId||messageId||"default");' +
  'if(replyText.length===0){replyText=buffered;}' +
  'if(replyText.length===0){replyText=extractLatestDomPreview();}' +
  'title=clampText(threadTitle,TITLE_MAX_CHARS)||"Muse · 新回复";' +
  'body=clampText(replyText,MAX_BODY_CHARS)||"收到一条新回复，点击查看详情";' +
  '}else{return;}' +
  'if(isForeground()&&document.hidden!==true){return;}' +
  'var url="";' +
  'try{url=String(location.href||"");}catch(e){url="";}' +
  'var eventId="ws:"+eventName+":"+sessionId+":"+messageId+":"+status;' +
  'post({eventId:eventId,source:"websocket",profileId:"",sessionId:sessionId,' +
  'messageId:messageId,title:title,body:body,url:url,kind:kind,silent:false,' +
  'unreadCount:0,timestamp:Date.now()});' +
  '}catch(e){}};' +
  'var Wrapped=new Proxy(NativeWS,{' +
  'construct:function(target,args){' +
  'var ws=new target(...args);' +
  'try{ws.addEventListener("message",function(ev){handleMessage(ev&&ev.data);});}catch(e){}' +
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
  'if(proto.__musePassivePatch){return;}' +
  'var passiveTypes={touchstart:true,touchmove:true,wheel:true};' +
  'var isRootTarget=function(target){return target===window||target===document' +
  '||target===document.documentElement||target===document.body;};' +
  'var original=proto.addEventListener;' +
  'var patched=function(type,listener,options){try{' +
  'if(passiveTypes[type]&&(options===undefined||options===null)&&isRootTarget(this)){' +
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
 * `<style>` id of the document-start CSS SVG raster shield (Iteration 33B).
 *
 * `svg{filter:opacity(0.999);}` lives in a real stylesheet instead of only
 * inline `svg.style.filter` attributes: React hydration reconciles inline
 * `style` attributes (and may replace `<svg>` nodes) on muse.ai, which wiped
 * the inline filter and made ArkWeb API 26's Skia drop the 6 bottom-tab
 * icons until the next debounced repair pass — the observed startup
 * "appear → vanish → reappear" blink. A stylesheet rule cannot be stripped
 * by hydration. Specificity stays (0,0,1) with NO `!important`, so any
 * page-authored class rule or inline `style="filter:…"` still wins.
 */
export const SVG_SAFE_RASTER_STYLE_ID: string = '__museSvgSafeRaster';

// ---------------------------------------------------------------------------
// Inline-SVG first-paint repair (Iteration 19A, proven in the 18B lab)
// ---------------------------------------------------------------------------

/**
 * Minimum `path.d` attribute length that identifies a complex icon path.
 * 300 catches the microphone capsule, the smiley outer ring, the share arrow
 * AND all five bottom-tab icons (Feed 1910, Ideas 1169, Goals 1923,
 * Library 1472/1306) while staying above trivial ticks/dividers (~200).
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
 */
export const SVG_NUDGE_LOAD_EARLY_MS: number = 250;
/**
 * Delay after `load` for the cold-load SAFETY FORCED pass (ms). This is
 * the ONLY forced pass of the cold-load schedule; hydration mutations
 * after it are repaired by the signature-gated observer instead of a
 * timer grid.
 */
export const SVG_NUDGE_LOAD_LATE_MS: number = 1500;
/**
 * Legacy cold-load delay pins (ms). Iteration 24D reduced the cold-load
 * schedule to SVG_NUDGE_LOAD_EARLY_MS (sig-gated) +
 * SVG_NUDGE_LOAD_LATE_MS (safety forced); the remaining values stay
 * exported because the pinned WebLifecycle contract asserts them and they
 * document the lab-proven timing history.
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
 */
export const SVG_RESIZE_MIN_DELTA_PX: number = 40;
/**
 * Debounce after the last qualifying viewport resize before ONE forced SVG
 * repair pass runs (ms). The IME slide-in produces a burst of resize events;
 * this coalesces them into a single display-list reset once the viewport
 * has settled.
 */
export const SVG_RESIZE_DEBOUNCE_MS: number = 220;
/**
 * Upper bound on the per-route dirty-SVG list (Iteration 31A P0-1). The
 * MutationObserver records changed/inserted SVGs so click/observer passes
 * repair only what changed; if a pathological page mutates more than this
 * many SVGs between passes, the next pass falls back to one full scan.
 */
export const SVG_NUDGE_DIRTY_MAX: number = 128;
/**
 * `requestIdleCallback` timeout for the non-first-paint repair passes
 * (Iteration 31A P0-1). The callback yields to React's 300–700 ms click /
 * route longtasks but is guaranteed to run within 500 ms.
 */
export const SVG_NUDGE_IDLE_TIMEOUT_MS: number = 500;
/**
 * Max unique regional `scontent-*.fbcdn.net` origins learned per document
 * by the passive resource PerformanceObserver (Iteration 31A P0-2).
 */
export const FB_LEARNED_PRENCONNECT_MAX: number = 4;
/**
 * Delay after `load` before the one-shot idle Next.js chunk prewarm (ms,
 * Iteration 31A P0-3). Runs after the icon retry and SVG safety passes.
 */
export const NEXT_CHUNK_PREWARM_DELAY_MS: number = 2500;
/** Max same-origin `/_next/static/chunks/*.js` URLs warmed per document. */
export const NEXT_CHUNK_PREWARM_MAX: number = 4;
/** Stagger between successive chunk warm requests (ms). */
export const NEXT_CHUNK_PREWARM_STAGGER_MS: number = 150;

/**
 * Passive icon warm-up + broken-icon recovery for Muse pages.
 *
 * 1. Injects `<link rel="preconnect" crossorigin>` hints for the two Meta
 *    CDNs behind muse.ai's fixed UI icons/fonts (unless the page already
 *    declared the same preconnect) so the parser can warm sockets while the
 *    document is still streaming.
 * 2. After `load` + ICON_RETRY_SCAN_DELAY_MS, scans `<img>` elements whose
 *    icon raced the proxy start or hit a transient TLS hiccup
 *    (`complete && naturalWidth === 0`) and reloads each ONE time; the
 *    `__museRetried` dataset flag makes the retry non-repeating, and a
 *    capture-phase `error` listener covers icons mounted later by sub-views
 *    (settings / tab panes) without polling.
 * 3. Marks offscreen images `decoding="async"` (only when the page did not
 *    choose a decoding hint) so decode work never blocks paint.
 * 4. Iteration 19A (empirically proven in the 18B lab, options B1 + B2a):
 *    every inline `<svg>` whose `<path d>` is at least
 *    SVG_NUDGE_MIN_PATH_LENGTH chars is repaired through a TRUE
 *    display-list reset — `display:none` → one forced synchronous layout →
 *    restore the exact previous display value. That destroys and re-records
 *    the SVG paint display list (the retired 16A compositor-only transform
 *    could not). In addition, a persistent `filter: opacity(0.999)` routes
 *    every later raster through Skia's offscreen image-filter path, which
 *    does not drop the long paths; a page-owned inline filter is never
 *    overwritten. Each SVG stores a hash of its path data in
 *    `__museSvgSig`, so a React route change that rewrites the paths
 *    re-triggers the repair.
 *
 *    Iteration 24D fluidity rewrite (P0-1 + P2-3) — cold-load safety is
 *    unchanged in effect, but the pass grid is gone:
 *    - Cold load: ONE sig-gated pass at DOMContentLoaded + 250 ms plus ONE
 *      safety forced pass at load + 1500 ms. The Pura 80 hydration LCP
 *      (~6.7 s) and every later icon mutation are covered by the
 *      signature-gated observer, not by timers.
 *    - Route changes: ONE sig-gated pass at +250 ms plus ONE safety forced
 *      pass at +1800 ms (muse.ai replaces route content 2–3 s after the
 *      tap). Previously 5 timers, 3 of them forced full-document reflows.
 *    - Passive clicks: ONE sig-gated pass at +250 ms and ZERO forced
 *      passes. A click no longer pays a full-document
 *      `display:none` → `offsetHeight` reflow.
 *    - Route/click timers live in cancellable arrays (`routeTimers` /
 *      `clickTimers`) and are generation-gated (`routeGen` / `clickGen`),
 *      so EVERY pending timer is cancelled on the next event — previously
 *      only the first timer was stored and passes 2–5 could never be
 *      cancelled, accumulating across rapid taps.
 *    - `nudgeComplexSvgs()` returns immediately while `document.hidden`
 *      (never burn forced layouts in a background document), and the
 *      complexity check + signature hash come from ONE
 *      `inspectSvgPaths()` path walk per SVG instead of two
 *      `querySelectorAll("path")` walks.
 *
 *    A targeted MutationObserver on `document.documentElement` watches ONLY
 *    `d` attribute rewrites and inserted `<svg>`/`<path>` nodes (never
 *    `document.body`, never characterData). Streaming chat tokens are
 *    rejected with an O(1) `nodeType !== 1` check before any DOM query, so
 *    token streaming never triggers a scan. On a `d` rewrite the observer
 *    walks up to the owning `<svg>`, applies the filter synchronously in
 *    its microtask (before the next paint), then schedules ONE debounced
 *    (+120 ms) SIG-GATED reset. Inserted subtrees keep the O(1)
 *    `querySelector("svg")` early-exit guard, but once a nested SVG is
 *    found EVERY nested `<svg>` is stamped before the next paint
 *    (Iteration 27B) — sibling icons such as the composer's `+` and mic
 *    are all covered, not just the first one. That is sufficient for
 *    100 % of new and changed SVGs — a brand-new SVG has an empty stored
 *    signature and a rewritten `<path d>` hashes differently — while
 *    already-stamped unchanged icons never force a reflow. No transform,
 *    no `will-change`, no scroll listener.
 *
 *    Iteration 26D adds a strictly gated viewport-resize repair: opening or
 *    closing the soft keyboard resizes the WebView viewport, which
 *    invalidates Skia's display list for complex SVGs (the composer mic's
 *    top capsule went missing) WITHOUT mutating any `<path d>` — so neither
 *    the signature gate nor the observer could see it. A passive `resize`
 *    listener compares `window.innerHeight` against the last sample and
 *    only when the delta is >= SVG_RESIZE_MIN_DELTA_PX (40 px: IME
 *    open/close or orientation — never scroll, tap or address-bar jitter)
 *    does it schedule ONE SVG_RESIZE_DEBOUNCE_MS (220 ms) debounced
 *    `runSvgNudge(true)` pass. `nudgeComplexSvgs` keeps its own
 *    `document.hidden` guard, so a background resize stays free.
 *
 *    Iteration 27B closes the two short-path escapes the 24D/26D passes
 *    left open (Pura 80 v11: the composer mic capsule dropped on IME open):
 *    - The childList observer now stamps EVERY nested `<svg>` of an
 *      inserted subtree. Iteration 24D stamped only the FIRST `<svg>`, so
 *      the composer's sibling mic icon next to the `+` icon never received
 *      the persistent filter.
 *    - The debounced viewport-resize pass repairs EVERY visible `<svg>`,
 *      including short-path icons like the mic whose `<path d>` is below
 *      SVG_NUDGE_MIN_PATH_LENGTH (the 26D forced pass was still
 *      signature-gated by `inspectSvgPaths`, which returns "" for short
 *      paths). Short SVGs join the SAME single batched
 *      display:none → offsetHeight → restore reset.
 *    Both escapes are insertion-only / resize-only: cold-load, route,
 *    click and observer passes keep the complex-path signature gate, so
 *    ordinary browsing pays zero extra reflow work.
 *
 *    Iteration 31A (iter30c P0-1 / P0-2 / P0-3) keeps every safety pass
 *    above but removes its per-tap cost and longtask collisions:
 *    - The MutationObserver feeds a bounded dirty-SVG list (changed `d`
 *      attributes plus inserted SVG/path owners). Once the forced
 *      cold-load pass closes (`coldLoadDone`), non-forced passes inspect
 *      ONLY that list — a click in a 50-message chat no longer walks every
 *      SVG. Full-document scans remain only for the initial cold load,
 *      forced passes and the includeShort IME-resize pass.
 *    - `routeSawSvgChange` is reset on every route schedule and set by any
 *      observer-visible SVG mutation; the +1800 ms route pass SKIPS the
 *      forced full-document reflow when the route produced zero SVG churn
 *      and runs one dirty/sig-gated pass instead (usually a no-op).
 *    - The click +250 ms, observer +120 ms and route +1800 ms passes run
 *      inside `requestIdleCallback({timeout:500})` (rAF fallback), so SVG
 *      display-list repair yields to React's 300–700 ms click/route
 *      longtasks instead of piling onto the same frame.
 *    - A buffered resource PerformanceObserver learns up to 4 unique
 *      regional `scontent-*.fbcdn.net` origins and injects one validated
 *      preconnect per origin (strict credential-free origin capture), so
 *      an exit drifting from iad6 to iad3/dfw/ord/sjc still gets its media
 *      CDN warm on first sight.
 *    - After load + 2500 ms, one idle pass warms up to 4 unique
 *      same-origin `/_next/static/chunks/*.js` URLs advertised by the page
 *      (prefetch/preload/modulepreload links or __NEXT_DATA__ /
 *      self.__next_f inline payloads) with staggered low-priority
 *      same-origin fetches; failures are swallowed and nothing is mutated.
 *
 *    Iteration 33B adds a document-start CSS raster shield that makes the
 *    inline-filter repairs unnecessary for hydration churn: right after the
 *    hostname guard, `<style id="__museSvgSafeRaster">` carrying
 *    `svg{filter:opacity(0.999);}` (no `!important`, specificity 0,0,1) is
 *    appended to `document.documentElement` (head fallback) BEFORE first
 *    paint. React hydration reconciles inline `style` attributes — which
 *    stripped the 19A inline `svg.style.filter` and made the 6 bottom-tab
 *    icons vanish until the next pass — but it cannot strip a stylesheet
 *    rule, so the safe Skia raster path survives SSR → hydration → route
 *    transitions with zero blink. `ensureSvgRasterStyle()` is idempotent and
 *    re-runs on DOMContentLoaded and at the start of every nudge pass, so
 *    even a head reconciliation that removes the node is repaired at once.
 *    Every 19A/24D/26D/27B/31A pass above stays intact (defense in depth).
 *
 * The only layout mutation is the synchronous display:none → restore inside
 * one task (no paint occurs in between, so nothing flickers and hit-testing
 * is unchanged after the task). No click is forged and no request is
 * duplicated beyond the single retry. The scriptRules list limits injection
 * to the Muse origins and the IIFE re-checks `location.hostname`, so
 * `fp_selftest.html` (resource://) and third-party SSO pages never run it.
 */
const ICON_BOOST_JS_BODY: string =
  '(function(){try{' +
  'if(window.' + ICON_BOOST_WINDOW_FLAG + '){return "present";}' +
  'window.' + ICON_BOOST_WINDOW_FLAG + '=true;' +
  'var host=String(location.hostname||"").toLowerCase();' +
  'if(!/(^|\\.)muse\\.ai$/.test(host)){return "skip";}' +
  // ---- Iteration 33B: document-start CSS SVG raster shield ----
  // A persistent stylesheet rule (NOT an inline svg.style.filter) keeps
  // every <svg> on Skia's offscreen image-filter raster path from pixel #0.
  // React hydration reconciles inline `style` attributes and can replace
  // <svg> nodes, which stripped the 19A inline filter and made the 6
  // bottom-tab icons vanish until the next repair pass. A CSS rule cannot
  // be stripped by hydration. Specificity is the lowest possible (0,0,1)
  // with NO !important, so page-authored class rules and inline filters
  // still override it. The <style> is appended to document.documentElement
  // (outside Next.js' reconciled <head>/<body> trees; a <style> there is
  // valid HTML5 and applies document-wide in Chromium/Blink); head is the
  // fallback when documentElement does not exist yet. ensureSvgRasterStyle
  // is idempotent (getElementById guard) and is re-run on DOMContentLoaded
  // and at the start of every nudge pass, so an aggressive head
  // reconciliation that removes the node is repaired immediately.
  'var SVG_STYLE_ID="' + SVG_SAFE_RASTER_STYLE_ID + '";' +
  'var SVG_RASTER_CSS="svg{filter:opacity(0.999);}";' +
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
  'var head=document.head||document.documentElement;' +
  'var origins=["' + FB_STATIC_CDN_ORIGIN + '","' + FB_CONTENT_CDN_ORIGIN + '"];' +
  'var addPreconnect=function(origin){try{' +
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
  'for(var i=0;i<origins.length;i++){addPreconnect(origins[i]);}' +
  // ---- Iteration 31A P0-2: session-learned regional media preconnect ----
  // Muse images/videos are served from per-exit regional hosts (observed:
  // scontent-iad6-1.xx.fbcdn.net, 1,180.5 ms cold TCP+TLS). The fixed list
  // above only covers the generic names, so a passive buffered resource
  // PerformanceObserver learns up to FB_LEARNED_PRENCONNECT_MAX unique
  // `scontent-*.fbcdn.net` origins and injects ONE preconnect per origin
  // (addPreconnect dedupes). The credential-free origin capture plus the
  // strict /^https:\/\/[a-z0-9.-]+\.fbcdn\.net$/i check reject paths,
  // queries, ports, userinfo and lookalike suffixes. The observer
  // disconnects as soon as the cap is reached.
  'var FB_ORIGIN_RE=/^https:\\/\\/[a-z0-9.-]+\\.fbcdn\\.net$/i;' +
  'var FB_RESOURCE_RE=/^(https:\\/\\/[a-z0-9.-]+\\.fbcdn\\.net)(?:[\\/?#]|$)/i;' +
  'var learnedOrigins={};var learnedCount=0;var mediaObserver=null;' +
  'var learnFbOrigin=function(rawUrl){try{' +
  'if(learnedCount>=' + FB_LEARNED_PRENCONNECT_MAX.toString() + '){return;}' +
  'var match=FB_RESOURCE_RE.exec(String(rawUrl||""));' +
  'if(!match){return;}' +
  'var origin=String(match[1]||"").toLowerCase();' +
  'if(!FB_ORIGIN_RE.test(origin)){return;}' +
  // static.xx / scontent.xx are already preconnected above; only regional
  // metro hosts are worth a learned hint.
  'if(origin.indexOf("https://scontent-")!==0){return;}' +
  'if(learnedOrigins[origin]){return;}' +
  'learnedOrigins[origin]=true;learnedCount++;' +
  'addPreconnect(origin);' +
  'if(learnedCount>=' + FB_LEARNED_PRENCONNECT_MAX.toString() + '&&mediaObserver){' +
  'try{mediaObserver.disconnect();}catch(e){}mediaObserver=null;}' +
  '}catch(e){}};' +
  'try{' +
  'if(typeof PerformanceObserver==="function"){' +
  'mediaObserver=new PerformanceObserver(function(list){try{' +
  'var entries=list.getEntries();' +
  'for(var i=0;i<entries.length&&learnedCount<' + FB_LEARNED_PRENCONNECT_MAX.toString() + ';i++){' +
  'learnFbOrigin(entries[i].name);}' +
  '}catch(e){}});' +
  'mediaObserver.observe({type:"resource",buffered:true});' +
  '}' +
  '}catch(e){mediaObserver=null;}' +
  // ---- Inline-SVG first-paint repair (Iteration 19A / lab B1 + B2a) ----
  // ArkWeb API 26's Skia first paint can drop complex inline
  // <svg><path d="..."> payloads. A compositor-only transform (16A) could
  // not restore them, so this pass (B1) destroys and re-records the SVG
  // display list: hide every stale candidate, force ONE synchronous layout,
  // then restore the exact previous display value. The path hash stored in
  // __museSvgSig re-arms the repair whenever React rewrites the paths on a
  // route switch. In addition (B2a), a persistent filter:opacity(0.999)
  // routes later rasters through Skia's offscreen image-filter path, which
  // does not drop the long paths; it is applied synchronously from the
  // MutationObserver microtask (before the next paint), so even the FIRST
  // paint of a re-rendered tab-bar icon takes the safe raster path.
  'var svgNudged=0;' +
  'window.' + SVG_TOTAL_WINDOW_KEY + '=0;' +
  'window.' + SVG_NUDGED_WINDOW_KEY + '=0;' +
  // Iteration 31A P0-1: dirty-set tracking. The observer feeds every
  // changed/inserted <svg> into a bounded list; after cold load a
  // non-forced pass repairs ONLY those SVGs (O(changed)) instead of
  // re-walking every SVG in a long chat. `routeSawSvgChange` records
  // whether the current route produced any SVG churn at all, so the
  // +1800 ms route timer can skip its forced full-document reflow.
  'var dirtySvgs=[];var dirtyOverflow=false;var coldLoadDone=false;' +
  'var routeSawSvgChange=false;' +
  'var markSvgDirty=function(svg){try{' +
  'if(!svg){return;}' +
  'for(var i=0;i<dirtySvgs.length;i++){if(dirtySvgs[i]===svg){return;}}' +
  'if(dirtySvgs.length>=' + SVG_NUDGE_DIRTY_MAX.toString() + '){dirtyOverflow=true;return;}' +
  'dirtySvgs.push(svg);' +
  '}catch(e){}};' +
  'var hasComplexPath=function(svg){try{' +
  'var paths=svg.querySelectorAll?svg.querySelectorAll("path"):null;' +
  'if(!paths){return false;}' +
  'for(var i=0;i<paths.length;i++){' +
  'var d=paths[i].getAttribute?paths[i].getAttribute("d"):null;' +
  'if(d&&d.length>=' + SVG_NUDGE_MIN_PATH_LENGTH.toString() + '){return true;}' +
  '}' +
  '}catch(e){}return false;};' +
  // Iteration 24D P2-3: ONE path walk yields both the complexity verdict
  // and the full signature (the old code ran querySelectorAll("path")
  // twice per SVG). Returns "" when no path is complex, so callers treat
  // "" as "not a candidate".
  'var inspectSvgPaths=function(svg){try{' +
  'var paths=svg.querySelectorAll?svg.querySelectorAll("path"):null;' +
  'if(!paths||paths.length===0){return "";}' +
  'var complex=false;var sig=paths.length+":";' +
  'for(var i=0;i<paths.length;i++){' +
  'var d=paths[i].getAttribute?paths[i].getAttribute("d"):"";' +
  'd=d||"";' +
  'if(d.length>=' + SVG_NUDGE_MIN_PATH_LENGTH.toString() + '){complex=true;}' +
  'var h=0;' +
  'for(var c=0;c<d.length;c++){h=((h<<5)-h+d.charCodeAt(c))|0;}' +
  'sig+=d.length+"."+h+";";' +
  '}' +
  'return complex?sig:"";' +
  '}catch(e){return "";}};' +
  // Legacy alias: the pinned WebLifecycle contract asserts the
  // `svgSignature` token; the single-walk implementation is inspectSvgPaths.
  'var svgSignature=inspectSvgPaths;' +
  'var readSvgSig=function(svg){try{' +
  'if(svg.dataset&&svg.dataset["' + SVG_NUDGE_SIG_KEY + '"]){' +
  'return svg.dataset["' + SVG_NUDGE_SIG_KEY + '"];}' +
  '}catch(e){}' +
  'try{return svg["' + SVG_NUDGE_SIG_KEY + '"]||"";}catch(e){return "";}};' +
  'var writeSvgSig=function(svg,sig){try{' +
  'if(svg.dataset){svg.dataset["' + SVG_NUDGE_SIG_KEY + '"]=sig;return;}' +
  '}catch(e){}' +
  'try{svg["' + SVG_NUDGE_SIG_KEY + '"]=sig;}catch(e){}};' +
  // Iter 19A B2a: persistent `filter: opacity(0.999)` makes Skia rasterize
  // the SVG through the offscreen image-filter path instead of the direct
  // path-tessellation path that drops long <path> data on first paint.
  // Existing page-owned filters win. Called synchronously from the
  // MutationObserver microtask so the very next paint is already safe.
  // Iteration 27B: includeShort=true stamps EVERY inserted sibling icon
  // (the composer mic's short path included); the complex-path gate stays
  // for every other caller (attribute rewrites / normal passes).
  'var applySvgFilterTo=function(svg,includeShort){try{' +
  'if(!svg){return;}' +
  'if(includeShort!==true&&!hasComplexPath(svg)){return;}' +
  'var st=svg["style"];' +
  'if(st&&!st.filter){st.filter="opacity(0.999)";}' +
  '}catch(e){}};' +
  'var nudgeComplexSvgs=function(force,includeShort){try{' +
  // Iteration 33B: restore the CSS shield if anything removed it; the
  // getElementById guard makes this a no-op on the normal path.
  'ensureSvgRasterStyle();' +
  // Iteration 24D P0-1: a hidden document never pays a forced layout.
  'if(document.hidden){return;}' +
  'if(!document.querySelectorAll){return;}' +
  // Iteration 31A P0-1: after cold load, non-forced passes scan ONLY the
  // observer-fed dirty set. A full-document scan survives ONLY for the
  // initial cold load, a forced pass and the includeShort IME-resize pass;
  // a full scan also resets the dirty set because every SVG was just
  // inspected. An empty dirty set makes the pass a true no-op (0 layouts).
  'var svgs=null;var dirtyPass=false;' +
  'if(force!==true&&includeShort!==true&&coldLoadDone&&!dirtyOverflow){' +
  'if(dirtySvgs.length===0){return;}' +
  'svgs=dirtySvgs;dirtySvgs=[];dirtyPass=true;' +
  '}else{' +
  'svgs=document.querySelectorAll("svg");' +
  'dirtySvgs=[];dirtyOverflow=false;' +
  '}' +
  'if(!svgs){return;}' +
  'if(!dirtyPass){window.' + SVG_TOTAL_WINDOW_KEY + '=svgs.length;}' +
  'var batch=[];' +
  'for(var i=0;i<svgs.length;i++){' +
  'var svg=svgs[i];' +
  'if(!svg){continue;}' +
  // A removed React node cannot paint; skip it before any path walk.
  'if(svg.isConnected===false){continue;}' +
  'var sig=inspectSvgPaths(svg);' +
  // Iteration 27B: the viewport-resize pass (includeShort=true) also
  // repairs short-path icons (<300 chars, <rect>/<circle>/<line>) that
  // inspectSvgPaths reports as "". They carry no signature to compare,
  // so they simply join the ONE batched display-list reset.
  'if(sig.length===0){' +
  'if(includeShort!==true){continue;}' +
  '}else{' +
  'if(!force&&sig===readSvgSig(svg)){continue;}' +
  'writeSvgSig(svg,sig);' +
  '}' +
  'var prevDisplay="";' +
  'try{prevDisplay=(svg["style"]&&svg["style"].display)?svg["style"].display:"";}catch(e){}' +
  'batch.push({el:svg,display:prevDisplay});' +
  '}' +
  'if(batch.length===0){return;}' +
  'for(var j=0;j<batch.length;j++){try{batch[j].el["style"].display="none";}catch(e){}}' +
  'void document.documentElement.offsetHeight;' +
  'for(var k=0;k<batch.length;k++){' +
  'try{batch[k].el["style"].display=batch[k].display;}catch(e){}}' +
  'for(var k2=0;k2<batch.length;k2++){try{' +
  'var stf=batch[k2].el["style"];' +
  'if(stf&&!stf.filter){stf.filter="opacity(0.999)";}' +
  '}catch(e){}}' +
  'for(var m=0;m<batch.length;m++){try{' +
  'if(!batch[m].el.__museSvgDone){batch[m].el.__museSvgDone=1;svgNudged++;}' +
  '}catch(e){}}' +
  'window.' + SVG_NUDGED_WINDOW_KEY + '=svgNudged;' +
  '}catch(e){}};' +
  'var runSvgNudge=function(force,includeShort){try{' +
  'nudgeComplexSvgs(force===true,includeShort===true);}catch(e){}};' +
  // Iteration 24D P0-1: generation-gated, fully cancellable timer arrays.
  // clearAll() cancels EVERY pending pass of that kind on the next event;
  // the old code stored only timer #1, so passes 2–5 could never be
  // cancelled and accumulated across rapid taps.
  'var routeGen=0;var clickGen=0;' +
  'var routeTimers=[];var clickTimers=[];' +
  'var clearAll=function(arr){try{' +
  'for(var i=0;i<arr.length;i++){clearTimeout(arr[i]);}' +
  '}catch(e){}arr.length=0;};' +
  // Iteration 31A P0-1: non-first-paint passes yield to React's 300–700 ms
  // click/route longtasks. requestIdleCallback runs the repair in the first
  // idle slice (or after the 500 ms timeout); engines without it fall back
  // to rAF. First-paint cold-load passes stay direct.
  'var scheduleIdle=function(fn,timeoutMs){try{' +
  'if(window.requestIdleCallback){' +
  'window.requestIdleCallback(fn,{timeout:timeoutMs||' +
  SVG_NUDGE_IDLE_TIMEOUT_MS.toString() + '});return;}' +
  '}catch(e){}' +
  'try{requestAnimationFrame(fn);}catch(e){try{fn();}catch(e2){}}' +
  '};' +
  'var scheduleRouteNudge=function(){try{' +
  'clearAll(routeTimers);' +
  // Iteration 31A P0-1: a new route starts with zero observed SVG churn.
  'routeSawSvgChange=false;' +
  'var gen=++routeGen;' +
  'routeTimers.push(setTimeout(function(){if(gen!==routeGen){return;}' +
  'runSvgNudge(false);},' + SVG_NUDGE_ROUTE_DELAY_MS.toString() + '));' +
  'routeTimers.push(setTimeout(function(){if(gen!==routeGen){return;}' +
  // Zero SVG churn during the route means the 24D forced full-document
  // reflow would repair nothing: run one dirty/sig-gated pass instead
  // (usually a true no-op) and keep the frame for React's route render.
  'if(!routeSawSvgChange){scheduleIdle(function(){runSvgNudge(false);});return;}' +
  'scheduleIdle(function(){runSvgNudge(true);});},' +
  SVG_NUDGE_SETTLE_DELAY_MS.toString() + '));' +
  '}catch(e){}};' +
  'var scheduleClickNudge=function(){try{' +
  'clearAll(clickTimers);' +
  'var gen=++clickGen;' +
  'clickTimers.push(setTimeout(function(){if(gen!==clickGen){return;}' +
  'scheduleIdle(function(){runSvgNudge(false);});},' +
  SVG_NUDGE_CLICK_DELAY_MS.toString() + '));' +
  '}catch(e){}};' +
  // Cold-load schedule: ONE sig-gated pass after DOMContentLoaded and ONE
  // safety forced pass after load. Later hydration mutations are covered
  // by the signature-gated observer, not by a timer grid.
  'var armInitialNudge=function(){try{' +
  'setTimeout(function(){runSvgNudge(false);},' + SVG_NUDGE_LOAD_EARLY_MS.toString() + ');' +
  '}catch(e){}};' +
  'var armSafetyNudge=function(){try{' +
  // Iteration 31A P0-1: the one forced cold-load pass also closes the
  // cold-load window — from here on non-forced passes use the dirty set.
  'setTimeout(function(){runSvgNudge(true);coldLoadDone=true;},' +
  SVG_NUDGE_LOAD_LATE_MS.toString() + ');' +
  '}catch(e){}};' +
  'try{window.addEventListener("popstate",scheduleRouteNudge,{passive:true});}catch(e){}' +
  'try{' +
  'var wrapHistory=function(name){try{' +
  'var original=history[name];' +
  'if(typeof original!=="function"||original.__museSvgWrapped){return;}' +
  'var patched=function(){' +
  'var result=original.apply(this,arguments);' +
  'scheduleRouteNudge();' +
  'return result;' +
  '};' +
  'try{Object.defineProperty(patched,"__museSvgWrapped",{value:true});}' +
  'catch(e){patched.__museSvgWrapped=true;}' +
  'history[name]=patched;' +
  '}catch(e){}};' +
  'wrapHistory("pushState");wrapHistory("replaceState");' +
  '}catch(e){}' +
  'try{document.addEventListener("click",scheduleClickNudge,' +
  '{capture:true,passive:true});}catch(e){}' +
  // Iteration 26D: opening/closing the IME resizes the WebView viewport and
  // invalidates Skia's display list for complex SVGs WITHOUT rewriting any
  // <path d> — the signature gate and the observer would never see it. A
  // passive resize listener repairs once, debounced, ONLY when the height
  // delta is >= 40px (IME open/close / orientation change): scrolling,
  // tapping and address-bar micro-jitter never move innerHeight that far.
  // nudgeComplexSvgs keeps its own document.hidden guard.
  'var lastResizeH=window.innerHeight||0;var resizeTimer=0;' +
  'var onViewportResize=function(){try{' +
  'var curH=window.innerHeight||0;' +
  'if(Math.abs(curH-lastResizeH)<' + SVG_RESIZE_MIN_DELTA_PX.toString() + '){return;}' +
  'lastResizeH=curH;' +
  'if(resizeTimer){clearTimeout(resizeTimer);}' +
  'resizeTimer=setTimeout(function(){resizeTimer=0;runSvgNudge(true,true);},' +
  SVG_RESIZE_DEBOUNCE_MS.toString() + ');' +
  '}catch(e){}};' +
  'try{window.addEventListener("resize",onViewportResize,{passive:true});}catch(e){}' +
  // Mutation-driven repair: muse.ai's SPA can rewrite tab-bar path data at
  // ANY time after a route change (observed 2-9 s after the tap), and it
  // can mount new SVG icons at any time. A timer grid alone can miss that
  // window, so a targeted observer watches ONLY `d` attribute changes and
  // newly inserted SVG/path nodes on document.documentElement (never
  // body). Streaming chat appends text nodes continuously: those are
  // rejected with one O(1) nodeType check BEFORE any DOM query, so token
  // streaming costs zero scans. Our own repair only touches style/expando,
  // never `d`, so it never re-triggers this observer.
  //
  // Iteration 24D: the observer's scheduled pass is SIG-GATED. A brand-new
  // SVG has an empty stored signature and a rewritten <path d> hashes
  // differently, so runSvgNudge(false) still repairs 100% of new AND
  // changed SVGs — while already-stamped unchanged icons never pay a
  // forced full-document reflow.
  'try{' +
  'if(window.MutationObserver){' +
  'var observerNudgeTimer=0;' +
  'var scheduleObserverNudge=function(){try{' +
  'if(observerNudgeTimer){clearTimeout(observerNudgeTimer);}' +
  'observerNudgeTimer=setTimeout(function(){observerNudgeTimer=0;' +
  'scheduleIdle(function(){requestAnimationFrame(function(){requestAnimationFrame(function(){' +
  'runSvgNudge(false);});});});},' + SVG_NUDGE_OBSERVER_DEBOUNCE_MS.toString() + ');' +
  '}catch(e){}};' +
  'var nearestSvg=function(node){try{' +
  'var n=node;' +
  'while(n&&n.nodeType===1){' +
  'var t=n.tagName?String(n.tagName).toLowerCase():"";' +
  'if(t==="svg"){return n;}' +
  'n=n.parentNode;' +
  '}' +
  '}catch(e){}return null;};' +
  'var svgObserver=new MutationObserver(function(muts){try{' +
  'var relevant=false;' +
  'for(var i=0;i<muts.length;i++){var mu=muts[i];' +
  'if(mu.type==="attributes"){' +
  'var host=nearestSvg(mu.target);' +
  'if(host){applySvgFilterTo(host);markSvgDirty(host);routeSawSvgChange=true;}' +
  'relevant=true;continue;}' +
  'var nodes=mu.addedNodes||[];' +
  'for(var j=0;j<nodes.length;j++){var nd=nodes[j];' +
  'if(!nd||nd.nodeType!==1){continue;}' +
  'var tag=nd.tagName?String(nd.tagName).toLowerCase():"";' +
  'if(tag==="svg"){applySvgFilterTo(nd,true);markSvgDirty(nd);' +
  'routeSawSvgChange=true;relevant=true;}' +
  'else if(tag==="path"){var owner=nearestSvg(nd);' +
  'if(owner){applySvgFilterTo(owner);markSvgDirty(owner);}' +
  'routeSawSvgChange=true;relevant=true;}' +
  'else{' +
  // Iteration 27B: keep the 24D O(1) early-exit guard at the FIRST nested
  // <svg> (non-icon subtrees still allocate nothing), but once one exists
  // stamp EVERY nested <svg> — the composer row inserts the `+` icon and
  // the sibling mic icon together, and the 24D "first only" loop left the
  // mic without the persistent filter, so its top capsule vanished on the
  // first post-IME paint. getElementsByTagName stays as the fallback for
  // engines without querySelector.
  'var first=nd.querySelector?nd.querySelector("svg"):' +
  '(nd.getElementsByTagName?nd.getElementsByTagName("svg")[0]:null);' +
  'if(first){' +
  'var nested=nd.querySelectorAll?nd.querySelectorAll("svg"):' +
  '(nd.getElementsByTagName?nd.getElementsByTagName("svg"):[]);' +
  'for(var s=0;s<nested.length;s++){applySvgFilterTo(nested[s],true);}' +
  'for(var s2=0;s2<nested.length;s2++){markSvgDirty(nested[s2]);}' +
  'routeSawSvgChange=true;' +
  'relevant=true;' +
  '}' +
  '}' +
  '}' +
  '}' +
  'if(relevant){scheduleObserverNudge();}' +
  '}catch(e){}});' +
  'svgObserver.observe(document.documentElement||document,{subtree:true,' +
  'childList:true,attributes:true,attributeFilter:["d"]});' +
  '}' +
  '}catch(e){}' +
  'if(document.readyState==="loading"||document.readyState==="interactive"){' +
  'document.addEventListener("DOMContentLoaded",armInitialNudge,{once:true});' +
  '}else{armInitialNudge();}' +
  'if(document.readyState==="complete"){armSafetyNudge();}' +
  'else{window.addEventListener("load",armSafetyNudge,{once:true});}' +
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
  'var vw=window.innerWidth||0;var vh=window.innerHeight||0;' +
  'for(var j=0;j<imgs.length;j++){' +
  'var img=imgs[j];' +
  'try{' +
  'if(!img||img.getAttribute("decoding")){continue;}' +
  'var rect=img.getBoundingClientRect?img.getBoundingClientRect():null;' +
  'if(!rect){continue;}' +
  'if(rect.bottom<0||rect.top>vh||rect.right<0||rect.left>vw){img.decoding="async";}' +
  '}catch(e){}' +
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
  // idle slice, warm up to NEXT_CHUNK_PREWARM_MAX unique same-origin chunk
  // URLs that the page already advertises (link prefetch/preload/
  // modulepreload or inline __NEXT_DATA__ / self.__next_f payloads) but
  // has NOT loaded yet. Every URL is re-validated against location.origin
  // plus the strict /_next/static/chunks/<name>.js path, fetches are
  // staggered NEXT_CHUNK_PREWARM_STAGGER_MS apart with priority:"low" and
  // credentials:"same-origin", failures are swallowed, no DOM state is
  // mutated and the pass can run only ONCE per document.
  'var chunkPrewarmStarted=false;' +
  'var warmChunk=function(url){try{' +
  'var p=fetch(url,{priority:"low",credentials:"same-origin"});' +
  'if(p&&typeof p.catch==="function"){p.catch(function(){});}' +
  '}catch(e){}};' +
  'var prewarmNextChunks=function(){try{' +
  'if(chunkPrewarmStarted){return;}' +
  'if(document.hidden){return;}' +
  'if(!/(^|\\.)muse\\.ai$/.test(String(location.hostname||"").toLowerCase())){return;}' +
  'if(typeof fetch!=="function"){return;}' +
  'chunkPrewarmStarted=true;' +
  'var origin=String(location.origin||"");' +
  'if(!/^https:\\/\\/[a-z0-9.-]+$/i.test(origin)){return;}' +
  'var chunkPrefix=origin+"/_next/static/chunks/";' +
  'var chunkPath=/^\\/_next\\/static\\/chunks\\/[A-Za-z0-9._~-]+\\.js$/;' +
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
  'if(!chunkPath.test(abs.substring(origin.length))){return;}' +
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
  'var re=/\\/_next\\/static\\/chunks\\/[A-Za-z0-9._~-]+\\.js/g;var match;' +
  'while((match=re.exec(text))&&urls.length<' + NEXT_CHUNK_PREWARM_MAX.toString() + '){' +
  'consider(match[0]);}' +
  '}' +
  '}catch(e){}' +
  'var scheduleWarm=function(u,delay){setTimeout(function(){warmChunk(u);},delay);};' +
  'for(var w=0;w<urls.length;w++){' +
  'scheduleWarm(urls[w],w*' + NEXT_CHUNK_PREWARM_STAGGER_MS.toString() + ');}' +
  '}catch(e){}};' +
  'var armChunkPrewarm=function(){try{' +
  'setTimeout(function(){scheduleIdle(prewarmNextChunks,2000);},' +
  NEXT_CHUNK_PREWARM_DELAY_MS.toString() + ');' +
  '}catch(e){}};' +
  'if(document.readyState==="complete"){armChunkPrewarm();}' +
  'else{window.addEventListener("load",armChunkPrewarm,{once:true});}' +
  'return "armed";' +
  '}catch(e){return "error";}})();';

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
 * it logs `[MUSE_PERF] tap=<lastMs> maxTap=<maxMs> taps=<count>`. Zero DOM
 * reads/writes, zero layout reads and no timer while the page is idle.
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
  'console.info("' + MUSE_PERF_LOG_PREFIX + 'imgs="+imgs+" broken="+broken+' +
  '" fcp="+Math.round(fcp)+" lcp="+Math.round(lcp)+' +
  '" svgs="+svgs+" nudged="+nudged);' +
  '}catch(e){}};' +
  // Passive tap-to-next-rAF sampler. No DOM access, no layout read, no
  // idle timer: emission rides the same rAF that measured the sample and
  // is rate-limited to one line per 3000 ms.
  'var tapCount=0;var tapLast=0;var tapMax=0;var tapReportAt=0;' +
  'var reportTap=function(){try{' +
  'if(tapCount<=0){return;}' +
  'var now=Date.now();' +
  'if(tapReportAt>0&&(now-tapReportAt)<3000){return;}' +
  'tapReportAt=now;' +
  'console.info("' + MUSE_PERF_LOG_PREFIX + 'tap="+tapLast+' +
  '" maxTap="+tapMax+" taps="+tapCount);' +
  '}catch(e){}};' +
  'var sampleTap=function(){try{' +
  'var t0=performance.now?performance.now():Date.now();' +
  'requestAnimationFrame(function(){try{' +
  'var now=performance.now?performance.now():Date.now();' +
  'var dt=Math.round(now-t0);' +
  'if(!isFinite(dt)||dt<0){dt=0;}' +
  'tapCount++;tapLast=dt;' +
  'if(dt>tapMax){tapMax=dt;}' +
  'reportTap();' +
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
 * transparent tap highlight on interactive elements, with the hover
 * transition neutralized under `@media (hover: none)`. Pure CSS — no
 * touchend listener and no `pointer-events: none` anywhere near the click
 * chain (see HOVER_FIX_JS_BODY).
 */
export const HOVER_FIX_JS: string = HOVER_FIX_JS_BODY;

/**
 * Passive touch/wheel smoothness helper. Only defaults root-target
 * (window/document/html/body) listeners to passive when the caller omitted
 * the options object — mirrors Chromium's own passive-by-default scope, so
 * SPA chats and virtual lists attaching to their own containers keep their
 * default non-passive behavior.
 */
export const SCROLL_PERF_JS: string = SCROLL_PERF_JS_BODY;

/**
 * Passive icon-CDN preconnect + one-shot broken-icon retry (Muse origins
 * only; see ICON_BOOST_JS_BODY). Idempotent per document via
 * `window.__museIconBoost`, so repeated injections are harmless.
 */
export const ICON_BOOST_JS: string = ICON_BOOST_JS_BODY;

/**
 * Passive one-shot `[MUSE_PERF]` numeric telemetry probe (Muse origins only;
 * see WEB_PERF_PROBE_JS_BODY). Idempotent per document via
 * `window.__musePerfProbe`.
 */
export const WEB_PERF_PROBE_JS: string = WEB_PERF_PROBE_JS_BODY;

/**
 * Native notification bridge shim for `window.Notification`.
 *
 * STRICTLY Muse origins only: `https://muse.ai` + `https://*.muse.ai`.
 * Never `'*'` — third-party OAuth/SSO pages must keep the native
 * `window.Notification` untouched. The IIFE additionally re-checks
 * `location.hostname` as defense in depth.
 */
export const WEB_NOTIFICATION_BRIDGE_JS: string = WEB_NOTIFICATION_BRIDGE_JS_BODY;

/**
 * ScriptItem shape (component/web.d.ts WEB:3550): { script, scriptRules,
 * urlRegexRules? }. Returns the document-START enhancement set, every entry
 * scoped to the Muse web origins (never an all-pages rule).
 *
 * Iteration 24D: WEB_PERF_PROBE_JS is deliberately NOT in this list. It is
 * non-FCP telemetry and is injected at document-end through
 * `buildDeferredEnhancementScripts()`, keeping ~4 KB off the critical
 * pre-FCP path. ICON_BOOST_JS stays here: its cold-load icon repair must
 * run before the first paint.
 */
export function buildDefaultEnhancementScripts(): Array<ScriptItem> {
  const scripts: Array<ScriptItem> = [];
  scripts.push({ script: THEME_REPORT_JS, scriptRules: DEFAULT_SCRIPT_RULES.slice() });
  scripts.push({ script: HOVER_FIX_JS, scriptRules: DEFAULT_SCRIPT_RULES.slice() });
  scripts.push({ script: SCROLL_PERF_JS, scriptRules: DEFAULT_SCRIPT_RULES.slice() });
  scripts.push({ script: WEB_NOTIFICATION_BRIDGE_JS, scriptRules: DEFAULT_SCRIPT_RULES.slice() });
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
  scripts.push({ script: WEB_PERF_PROBE_JS, scriptRules: DEFAULT_SCRIPT_RULES.slice() });
  return scripts;
}
