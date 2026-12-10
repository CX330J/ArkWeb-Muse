/**
 * Helpers executed inside the Muse document's notification bridge.
 * Android evidence: JarvisUtils, HatchAiIdentityHandler and
 * HatchChatNotificationManager.toNotificationEvent (19.0.0.18.147).
 * Observe the page's identity response; never send an extra authenticated
 * request or inspect cookies, framework stores, or unrelated response bodies.
 */
import { CHAT_NOTIFICATION_PREVIEW_CHARS } from '../core/notifications/NotificationModels';

/** Lifecycle pushes are constant-size; streaming frames never call native state. */
export function buildNotificationForegroundScript(foreground: boolean): string {
  return '(function(){try{window.__museHostForeground=' + (foreground ? 'true' : 'false')
    + ';window.dispatchEvent(new Event("muse-host-visibility"));}catch(e){}})();';
}

export const WEB_NOTIFICATION_CONTENT_HELPERS: string =
  'var CHAT_PREVIEW_CHARS=' + CHAT_NOTIFICATION_PREVIEW_CHARS.toString() + ';' +
  'var hostForeground=document.hidden===true?false:isForeground();' +
  'var contentBackground=function(){return document.hidden===true||hostForeground===false;};' +
  'window.addEventListener("muse-host-visibility",function(){' +
  'if(typeof window.__museHostForeground==="boolean"){hostForeground=window.__museHostForeground;}});' +
  'document.addEventListener("visibilitychange",function(){' +
  'if(document.hidden!==true){hostForeground=isForeground();}});' +
  'var notificationTargetUrl=function(explicit,sessionId){try{' +
  'var supplied=typeof explicit==="string"?explicit:"";' +
  'if(supplied){var target=new URL(supplied,location.href);' +
  'return target.protocol==="https:"&&/(^|\\.)muse\\.ai$/.test(target.hostname)' +
  '&&!target.username&&!target.password?target.href:"";}' +
  'if(!sessionId||sessionId==="page-title"||sessionId.length>128||/[\\s\\/\\\\]/.test(sessionId)){return "";}' +
  'var current=new URL(location.href);' +
  'var route=/(\\/(?:chat|chats|thread|threads)\\/)[^/]+/;' +
  'if(route.test(current.pathname)){' +
  'current.pathname=current.pathname.replace(route,function(all,prefix){return prefix+encodeURIComponent(sessionId);});' +
  'current.search="";current.hash="";return current.href;}' +
  'var keys=["session_id","thread_id","conversation_id","chat_id","session","thread","conversation","chat"];' +
  'for(var i=0;i<keys.length;i++){if(current.searchParams.has(keys[i])){' +
  'current.searchParams.set(keys[i],sessionId);return current.href;}}' +
  'return "";' +
  '}catch(e){return "";}};' +
  'var cachedAgentName="";' +
  'var rememberIdentity=function(value){try{' +
  'if(!value||typeof value!=="object"||typeof value.name!=="string"){return;}' +
  'cachedAgentName=clampText(value.name,TITLE_MAX_CHARS);' +
  '}catch(e){}};' +
  'var identityUrl=function(value){try{' +
  'var u=new URL(typeof value==="string"?value:value.url,location.href);' +
  'return u.origin===location.origin&&/(^|\\/)identity\\/?$/.test(u.pathname);' +
  '}catch(e){return false;}};' +
  'var installIdentityObserver=function(){try{' +
  'if(typeof window.fetch==="function"){' +
  'var originalFetch=window.fetch;' +
  'window.fetch=function(){' +
  'var observe=identityUrl(arguments[0]);' +
  'var result=originalFetch.apply(this,arguments);' +
  // Do not change the promise or response consumed by the page.
  'if(observe){result.then(function(response){try{' +
  'if(!response.ok||!response.body||!response.clone){return;}' +
  'var declared=Number(response.headers.get("content-length")||0);' +
  'if(declared>65536){return;}' +
  'var reader=response.clone().body.getReader();var size=0;var chunks=[];' +
  'var timer=setTimeout(function(){reader.cancel().catch(function(){});},3000);' +
  'var read=function(){reader.read().then(function(part){' +
  'if(part.done){clearTimeout(timer);try{' +
  'var bytes=new Uint8Array(size);var offset=0;' +
  'for(var i=0;i<chunks.length;i++){bytes.set(chunks[i],offset);offset+=chunks[i].length;}' +
  'rememberIdentity(JSON.parse(new TextDecoder().decode(bytes)));' +
  '}catch(e){}return;}' +
  'size+=part.value.length;' +
  'if(size>65536){clearTimeout(timer);reader.cancel().catch(function(){});return;}' +
  'chunks.push(part.value);read();' +
  '}).catch(function(){clearTimeout(timer);});};read();' +
  '}catch(e){}},function(){});}return result;};}' +
  'if(window.XMLHttpRequest&&window.XMLHttpRequest.prototype){' +
  'var proto=window.XMLHttpRequest.prototype;var originalOpen=proto.open;' +
  'proto.open=function(method,url){' +
  'this.__museIdentityResponse=identityUrl(url);' +
  'return originalOpen.apply(this,arguments);};' +
  'var originalSend=proto.send;' +
  'proto.send=function(){var xhr=this;if(xhr.__museIdentityResponse){' +
  'xhr.addEventListener("load",function(){try{' +
  'if(xhr.status<200||xhr.status>=300){return;}' +
  'if(xhr.responseType==="json"){rememberIdentity(xhr.response);return;}' +
  'if(xhr.responseType===""||xhr.responseType==="text"){' +
  'var text=xhr.responseText;if(text.length<=65536){rememberIdentity(JSON.parse(text));}}' +
  '}catch(e){}},{once:true});}return originalSend.apply(this,arguments);};}' +
  '}catch(e){}};' +
  'installIdentityObserver();' +
  'var resolveAgentName=function(data){try{' +
  'var d=data||{};var identity=d.ai_identity||d.identity;' +
  'var name=typeof d.agent_name==="string"?d.agent_name:' +
  '(typeof d.assistant_name==="string"?d.assistant_name:' +
  '(identity&&typeof identity.name==="string"?identity.name:""));' +
  'return clampText(name,TITLE_MAX_CHARS)||cachedAgentName;' +
  '}catch(e){return cachedAgentName;}};' +
  // Chat extraction deliberately excludes title/name/prompt/tool/thinking.
  'var chatBlocks=function(value,depth){try{' +
  'if((depth||0)>6||value===null||value===undefined){return "";}' +
  'if(typeof value==="string"){return clampText(value,CHAT_PREVIEW_CHARS);}' +
  'if(typeof value!=="object"){return "";}' +
  'if(Array.isArray(value)){var parts=[];var size=0;' +
  'for(var i=0;i<value.length&&i<64&&size<CHAT_PREVIEW_CHARS;i++){' +
  'var part=chatBlocks(value[i],(depth||0)+1);' +
  'if(part){parts.push(part);size+=part.length;}}return clampText(parts.join(" "),CHAT_PREVIEW_CHARS);}' +
  'var type=value.type||value.block_type;' +
  'if(type&&type!=="text"&&type!=="text_block"&&type!=="sub_agent"&&type!=="subagent"){return "";}' +
  'if(typeof value.text==="string"){return clampText(value.text,CHAT_PREVIEW_CHARS);}' +
  'return chatBlocks(value.content,(depth||0)+1);' +
  '}catch(e){return "";}};' +
  'var transcriptPreview=function(value,messageId,strict){try{' +
  'if(typeof value==="string"){if(value.length>65536){return "";}value=JSON.parse(value);}' +
  'if(!value||!Array.isArray(value.messages)){return "";}' +
  'var messages=value.messages;' +
  'for(var i=messages.length-1;i>=0&&i>=messages.length-64;i--){' +
  'var message=messages[i];if(!message||message.role!=="assistant"){continue;}' +
  'if(strict&&messageId&&message.id!==messageId&&message.message_id!==messageId){continue;}' +
  'return chatBlocks(message.content,0);}' +
  'return "";' +
  '}catch(e){return "";}};' +
  'var extractChatText=function(value,messageId){try{' +
  'if(!value||typeof value!=="object"){return "";}' +
  'var transcript=value.transcript||value.transcript_json||value.transcriptJson;' +
  'if(value.override_source==="static_response"||value.overrideSource==="static_response"){' +
  'return transcriptPreview(transcript,messageId,true);}' +
  'var summary=typeof value.summary==="string"?clampText(value.summary,CHAT_PREVIEW_CHARS):"";' +
  'if(summary){return summary;}' +
  'if(transcript){return transcriptPreview(transcript,messageId,false);}' +
  'var message=value.message;' +
  'if(message&&typeof message==="object"){' +
  'if(message.role&&message.role!=="assistant"){return "";}' +
  'return chatBlocks(message.content,0);}' +
  'return chatBlocks(value.content,0)||chatBlocks(value.text,0)' +
  '||chatBlocks(value.body,0)||(typeof message==="string"?clampText(message,CHAT_PREVIEW_CHARS):"");' +
  '}catch(e){return "";}};';
