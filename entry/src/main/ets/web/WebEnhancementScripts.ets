/**
 * WebEnhancementScripts.ets — clean, site-agnostic mobile web enhancements.
 *
 * Zero coupling to ChatGPT/OpenAI/Qwen selectors: every snippet below only
 * relies on standard Web platform APIs. The scripts are injected through
 * `runJavaScriptOnDocumentStart` (array-ordered, since API 15) with
 * `ScriptItem.scriptRules` limiting them to the Muse web origins.
 */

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

const HOVER_FIX_JS_BODY: string =
  '(function(){try{' +
  'var mq=window.matchMedia(\'(hover: none) and (pointer: coarse)\');' +
  'if(!mq||!mq.matches){return;}' +
  'var STYLE_ID=\'muse-sticky-hover-fix\';' +
  'var touched=[];' +
  'var clearHover=function(){for(var i=0;i<touched.length;i++){' +
  'touched[i].removeAttribute(\'data-muse-hover-clear\');}touched.length=0;};' +
  'var ensureStyle=function(){if(document.getElementById(STYLE_ID)){return;}' +
  'var style=document.createElement(\'style\');style.id=STYLE_ID;' +
  'style.textContent=\'[data-muse-hover-clear]{pointer-events:none!important}\';' +
  '(document.head||document.documentElement).appendChild(style);};' +
  'var onTouchEnd=function(ev){try{clearHover();var node=ev.target;' +
  'if(!node||!(node instanceof Element)){return;}' +
  'var cur=node;while(cur&&cur!==document.documentElement){' +
  'if(cur.matches&&cur.matches(\':hover\')){' +
  'cur.setAttribute(\'data-muse-hover-clear\',\'1\');touched.push(cur);}' +
  'cur=cur.parentElement;}' +
  'if(touched.length>0){window.setTimeout(clearHover,120);}}catch(e){}};' +
  'var onTouchStart=function(){clearHover();};' +
  'var attach=function(){try{ensureStyle();' +
  'document.addEventListener(\'touchend\',onTouchEnd,{capture:true,passive:true});' +
  'document.addEventListener(\'touchstart\',onTouchStart,{capture:true,passive:true});' +
  '}catch(e){}};' +
  'if(document.head||document.documentElement){attach();}' +
  'else{document.addEventListener(\'DOMContentLoaded\',attach,{once:true});}' +
  '}catch(e){}})();';

/**
 * `window.Notification` → native HarmonyOS notification bridge.
 *
 * Only activates when the native `museNotifyBridge` JS proxy is present
 * (registered by MuseWebHost). It then:
 *  - reports permission as granted and resolves requestPermission('granted');
 *  - routes `new Notification(title, opts)` into the native publisher;
 *  - watches document.title mutations and, while the page is hidden,
 *    forwards debounced title changes (Muse AI message alerts) as native
 *    notifications — ignoring empty or unchanged titles.
 * The script is site-agnostic and leaves the native Notification untouched
 * when the bridge is missing.
 */
const WEB_NOTIFICATION_BRIDGE_JS_BODY: string =
  '(function(){try{' +
  'var bridge=window.museNotifyBridge;' +
  'if(!bridge||typeof bridge.notify!==\'function\'){return;}' +
  'var notify=function(title,body,tag){try{' +
  'bridge.notify(String(title||\'Muse\'),String(body||\'\'),String(tag||\'\'));' +
  '}catch(e){}};' +
  'var grant=function(cb){try{if(typeof cb===\'function\'){cb(\'granted\');}}catch(e){}' +
  'try{return Promise.resolve(\'granted\');}catch(e){return null;}};' +
  'var MuseNotification=function(title,options){' +
  'var opts=options||{};' +
  'this.title=String(title||\'Muse\');' +
  'this.body=String(opts.body||\'\');' +
  'this.tag=String(opts.tag||\'\');' +
  'this.onclick=null;this.onclose=null;this.onerror=null;' +
  'notify(this.title,this.body,this.tag);' +
  'if(typeof opts.onclick===\'function\'){try{opts.onclick.call(this);}catch(e){}}' +
  '};' +
  'MuseNotification.prototype.close=function(){};' +
  'MuseNotification.prototype.addEventListener=function(){};' +
  'MuseNotification.prototype.removeEventListener=function(){};' +
  'MuseNotification.permission=\'granted\';' +
  'MuseNotification.maxActions=0;' +
  'MuseNotification.requestPermission=function(cb){return grant(cb);};' +
  'try{Object.defineProperty(window,\'Notification\',{' +
  'configurable:true,writable:true,value:MuseNotification});}' +
  'catch(e){window.Notification=MuseNotification;}' +
  'var lastTitle=\'\';var timer=0;' +
  'var check=function(){try{' +
  'var title=String(document.title||\'\').replace(/^\\s+|\\s+$/g,\'\');' +
  'if(title.length===0||title===lastTitle){return;}' +
  'lastTitle=title;' +
  'if(document.hidden===true){notify(title,\'\',\'page-title\');}' +
  '}catch(e){}};' +
  'var schedule=function(){try{' +
  'if(timer){clearTimeout(timer);}' +
  'timer=setTimeout(function(){timer=0;check();},800);' +
  '}catch(e){}};' +
  'var observe=function(){try{' +
  'if(typeof MutationObserver!==\'function\'){return;}' +
  'var target=document.head||document.documentElement;' +
  'if(!target){return;}' +
  'var observer=new MutationObserver(function(){schedule();});' +
  'observer.observe(target,{subtree:true,childList:true,characterData:true});' +
  '}catch(e){}};' +
  'if(document.readyState===\'loading\'){' +
  'document.addEventListener(\'DOMContentLoaded\',observe,{once:true});' +
  '}else{observe();}' +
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
 * Neutralizes sticky `:hover` states on coarse-pointer touch screens by
 * transiently clearing `pointer-events` on the hovered chain after touchend.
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
 * Native notification bridge shim for `window.Notification`. Registered on
 * every page (`scriptRules: ['*']`) because auth/SSO pages also announce
 * completion through the Web Notifications API.
 */
export const WEB_NOTIFICATION_BRIDGE_JS: string = WEB_NOTIFICATION_BRIDGE_JS_BODY;

/**
 * ScriptItem shape (component/web.d.ts WEB:3550): { script, scriptRules,
 * urlRegexRules? }. Returns the default enhancement set scoped to the Muse
 * web origins (plus the all-pages notification bridge).
 */
export function buildDefaultEnhancementScripts(): Array<ScriptItem> {
  const scripts: Array<ScriptItem> = [];
  scripts.push({ script: THEME_REPORT_JS, scriptRules: DEFAULT_SCRIPT_RULES.slice() });
  scripts.push({ script: HOVER_FIX_JS, scriptRules: DEFAULT_SCRIPT_RULES.slice() });
  scripts.push({ script: SCROLL_PERF_JS, scriptRules: DEFAULT_SCRIPT_RULES.slice() });
  scripts.push({ script: WEB_NOTIFICATION_BRIDGE_JS, scriptRules: ['*'] });
  return scripts;
}
