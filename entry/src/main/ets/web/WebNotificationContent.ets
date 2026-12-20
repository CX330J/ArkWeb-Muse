/**
 * Helpers executed inside the Muse document's notification bridge.
 * Android evidence: JarvisUtils, HatchAiIdentityHandler and
 * HatchChatNotificationManager.toNotificationEvent (19.0.0.18.147).
 * Observe the page's identity response; never send an extra authenticated
 * request or inspect cookies, framework stores, or unrelated response bodies.
 */
import { CHAT_NOTIFICATION_PREVIEW_CHARS } from '../core/notifications/NotificationModels';

/** Compare one active transcript across the foreground/background boundary. */
export const WEB_UNREAD_REPLY_HELPERS: string = [
  "var replyBaseline=null;",
  "var replyBackground=false;",
  "var titleProtocolReply=null;",
  "var chatLog=function(){return document.querySelector('[role=\"log\"]');};",
  "var replyCursor=function(log){",
  "  if(!log){return null;}",
  "  var turns=log.querySelectorAll('[data-message-role=\"user\"],[data-message-role=\"assistant\"],[data-message-author-role=\"user\"],[data-message-author-role=\"assistant\"],[data-role=\"user\"],[data-role=\"assistant\"]');",
  "  if(!turns.length){return null;}",
  "  var el=turns[turns.length-1];",
  "  var role=el.getAttribute(\"data-message-role\")||el.getAttribute(\"data-message-author-role\")||el.getAttribute(\"data-role\");",
  "  return {node:el,assistant:role===\"assistant\"};",
  "};",
  "var renderedReply=function(turn){",
  "  if(!turn||!turn.assistant){return \"\";}",
  "  var body=(turn.node.querySelector&&turn.node.querySelector('[data-hatch-assistant-message-body]'))||turn.node;",
  "  var blocks=body.querySelectorAll(\"p,li\");",
  "  if(!blocks.length){return readDomNodeText(body);}",
  "  var parts=[];",
  "  for(var i=0;i<blocks.length&&parts.join(\" \").length<CHAT_PREVIEW_CHARS;i++){",
  "    var block=blocks[i];",
  "    if(block.querySelector(\"p,li\")||block.closest('button,form,details,[aria-hidden=\"true\"],[data-role=\"tool\"]')){continue;}",
  "    var part=readDomNodeText(block);",
  "    if(part){parts.push(part);}",
  "  }",
  "  return clampText(parts.join(\" \"),CHAT_PREVIEW_CHARS);",
  "};",
  "var snapshotReply=function(){",
  "  try{",
  "    var log=chatLog(),turn=replyCursor(log);",
  "    return turn?{href:String(location.href),log:log,node:turn.node,text:renderedReply(turn)}:null;",
  "  }catch(e){return null;}",
  "};",
  "var replyBaselineStale=function(before){try{return !before||before.href!==String(location.href)||chatLog()!==before.log||before.log.isConnected===false||!before.log.contains(before.node);}catch(e){return true;}};",
  "var trackReplyVisibility=function(){",
  "  var background=contentBackground();",
  "  if(background&&(!replyBackground||replyBaselineStale(replyBaseline))){replyBaseline=snapshotReply();}",
  "  if(!background){replyBaseline=null;titleProtocolReply=null;}",
  "  replyBackground=background;",
  "};",
  "window.addEventListener(\"muse-host-visibility\",trackReplyVisibility);",
  "document.addEventListener(\"visibilitychange\",trackReplyVisibility);",
  "var freshTitleReply=function(){",
  "  var before=replyBaseline;",
  "  if(!before){return \"\";}",
  "  if(!contentBackground()||before.href!==String(location.href)||chatLog()!==before.log||before.log.isConnected===false||!before.log.contains(before.node)){replyBaseline=null;return \"\";}",
  "  var turn=replyCursor(before.log);",
  "  if(!turn||!turn.assistant){return \"\";}",
  "  var text=renderedReply(turn);",
  "  if(turn.node===before.node){",
  "    return text.length>before.text.length&&text.indexOf(before.text)===0?text:\"\";",
  "  }",
  "  return (before.node.compareDocumentPosition(turn.node)&4)!==0?text:\"\";",
  "};",
  "var titleAgentName=function(title){",
  "  var match=title.replace(/^\\s*[（(\\[]\\s*\\d+\\s*[）)\\]]\\s*/,\"\").match(/^(?:chat|聊天)\\s*[-–—|·]\\s*(.+)$/i);",
  "  return cachedAgentName||(match?clampText(match[1],TITLE_MAX_CHARS):\"\");",
  "};"
].join('\n');

/** Watch the active reply only in the background. A submitted-text digest can
 * correlate the first turn when a new side chat replaces its initial document. */
export const WEB_BACKGROUND_REPLY_OBSERVER: string = [
  "var pendingKey=\"__museNotifyPendingTurn\";",
  "var lastSendEditor=null,lastSendValue=\"\",lastSendAt=0,lastSendTimer=0,registeredSubmissions=[],submissionTimer=0,submissionAttempts=0;",
  "var captureVersion=0,latestCapture=null,submissionGeneration=0;",
  "var samePendingIntent=function(a,b){return !!a&&!!b&&a.salt===b.salt&&a.at===b.at&&a.digest===b.digest&&a.before===b.before&&a.session===b.session;};",
  "var lastSubmittedUser=function(log){var users=log&&log.querySelectorAll('[data-message-role=\"user\"]');return users&&users.length?users[users.length-1]:null;};",
  "var submissionText=function(user){if(!user){return \"\";}var paragraphs=user.querySelectorAll(\"p\");return paragraphs.length?Array.from(paragraphs,function(p){return p.textContent||\"\";}).join(\" \"):user.textContent||\"\";};",
  "var currentReplySession=function(){try{var log=chatLog(),session=log&&log.getAttribute(\"data-session-id\");if(session){return session;}var route=new URL(location.href),match=route.pathname.match(/\\/(?:chats?|threads?)\\/([^/]+)/);if(match){return decodeURIComponent(match[1]);}var keys=[\"session_id\",\"thread_id\",\"conversation_id\",\"chat_id\",\"session\",\"thread\",\"conversation\",\"chat\"];for(var i=0;i<keys.length;i++){var value=route.searchParams.get(keys[i]);if(value){return value;}}return mainChatPage()?mainReplySession:\"\";}catch(e){return \"\";}};",
  "var registerSubmission=function(session,intent){if(!session||!intent){return;}var key=JSON.stringify([session,intent.salt]);if(registeredSubmissions.indexOf(key)>=0){return;}registeredSubmissions.push(key);if(registeredSubmissions.length>16){registeredSubmissions.shift();}var request=\"send:\"+intent.salt;post({eventId:request,source:\"dom\",sessionId:session,messageId:\"\",kind:\"chat\",replyPending:true,url:String(location.href),timestamp:intent.at});if(typeof window.__museArmSideReceiver===\"function\"){window.__museArmSideReceiver(session,request,intent.at);}};",
  "var domObserver=null, mountObserver=null, replyTimer=0, replyDeadline=0;",
  "var mountTimer=0,mountAttempts=0;",
  "var deliveredId=\"\",deliveredBody=\"\",deliveredHref=\"\",deliveredAt=0;",
  "var idOf=function(el){return el?el.getAttribute(\"data-message-id\")||\"\":\"\";};",
  "var recentIntent=function(){",
  "  try{var item=JSON.parse(sessionStorage.getItem(pendingKey)||\"null\");",
  "    if(item&&(Date.now()-item.at<0||Date.now()-item.at>=120000)){sessionStorage.removeItem(pendingKey);return null;}",
  "    if(item&&latestCapture&&(item.salt!==latestCapture.salt||item.at!==latestCapture.at)){return null;}",
  "    return item;",
  "  }catch(e){return null;}",
  "};",
  "var fingerprintText=async function(text){",
  "  var normalized=text.replace(/\\s+/g,\" \").trim();",
  "  var digest=await crypto.subtle.digest(\"SHA-256\",new TextEncoder().encode(normalized));",
  "  return Array.from(new Uint8Array(digest),function(v){return v.toString(16).padStart(2,\"0\");}).join(\"\");",
  "};",
  "var captureSend=async function(event){",
  "  try{",
  "    if(!event.isTrusted){return;}",
  "    var target=event.target;",
  "    if(event.type===\"keydown\"&&(event.key!==\"Enter\"||event.shiftKey||event.isComposing||!target||target.tagName!==\"TEXTAREA\")){return;}",
  "    if(event.type===\"pointerdown\"){",
  "      var button=target&&target.closest?target.closest('button,[role=\"button\"]'):null;",
  "      if(!button||!/(?:\\bsend\\b|发送)/i.test(button.getAttribute(\"aria-label\")||button.title||\"\")){return;}",
  "    }",
  "    if(!document.querySelector||(!chatLog()&&!document.querySelector('[class*=\"hatch-chat-\"]'))){return;}",
  "    var form=target&&target.closest?target.closest(\"form\"):null;",
  "    var editor=form?form.querySelector(\"textarea\"):document.querySelector(\"textarea\");",
  "    if(!editor||!editor.value||(event.type===\"keydown\"&&target!==editor)){return;}",
  "    var now=Date.now();if(lastSendEditor===editor&&lastSendValue===editor.value&&now-lastSendAt<700){return;}lastSendEditor=editor;lastSendValue=editor.value;lastSendAt=now;if(lastSendTimer){clearTimeout(lastSendTimer);}lastSendTimer=setTimeout(function(){lastSendEditor=null;lastSendValue=\"\";lastSendTimer=0;},700);",
  "    var log=chatLog();",
  "    var previous=log&&log.querySelectorAll('[data-message-role=\"assistant\"][data-message-id]');",
  "    var before=previous&&previous.length?idOf(previous[previous.length-1]):\"\";",
  "    var salt=String(crypto.getRandomValues(new Uint32Array(1))[0]);",
  "    var session=currentReplySession(),intent={salt:salt,before:before,at:now};",
  "    var version=++captureVersion;latestCapture={salt:salt,at:now};submissionGeneration++;submissionAttempts=0;",
  "    if(submissionTimer){clearTimeout(submissionTimer);submissionTimer=0;}",
  "    if(session){registerSubmission(session,intent);}",
  "    var digest=await fingerprintText(salt+' '+editor.value);",
  "    if(version!==captureVersion){return;}",
  "    sessionStorage.setItem(pendingKey,JSON.stringify({salt:salt,digest:digest,before:before,at:now,session:session}));",
  "    submissionAttempts=0;bindPendingSubmission();",
  "    setTimeout(function(){recentIntent();},120100);",
  "  }catch(e){}",
  "};",
  "document.addEventListener(\"pointerdown\",captureSend,{capture:true,passive:true});",
  "document.addEventListener(\"keydown\",captureSend,{capture:true,passive:true});",
  "document.addEventListener(\"submit\",captureSend,{capture:true,passive:true});",
  "var bindPendingSubmission=async function(){",
  "  var generation=++submissionGeneration;",
  "  try{",
  "    if(submissionTimer){clearTimeout(submissionTimer);submissionTimer=0;}",
  "    var pending=recentIntent();if(!pending){return;}",
  "    var href=String(location.href),session=currentReplySession(),log=chatLog();",
  "    if(pending.session&&pending.session!==session){return;}",
  "    if(session&&pending.session===session){registerSubmission(session,pending);return;}",
  "    var user=lastSubmittedUser(log),sent=submissionText(user);",
  "    if(session&&user&&sent){",
  "      var digest=await fingerprintText(pending.salt+' '+sent);",
  "      if(generation!==submissionGeneration||!samePendingIntent(pending,recentIntent())){return;}",
  "      if(digest===pending.digest&&String(location.href)===href&&currentReplySession()===session&&chatLog()===log&&log.isConnected!==false&&lastSubmittedUser(log)===user&&submissionText(user)===sent){registerSubmission(session,pending);return;}",
  "    }",
  "    if(generation===submissionGeneration&&samePendingIntent(pending,recentIntent())&&submissionAttempts++<20){submissionTimer=setTimeout(bindPendingSubmission,500);}",
  "  }catch(e){}",
  "};",
  "if(document.readyState===\"loading\"){document.addEventListener(\"DOMContentLoaded\",bindPendingSubmission,{once:true});}else{bindPendingSubmission();}",
  "var followsSubmission=async function(log,turn,id){",
  "  var pending=recentIntent();",
  "  if(!pending||pending.before===id||(pending.session&&pending.session!==currentReplySession())){return null;}",
  "  var user=lastSubmittedUser(log);",
  "  if(!user||(user.compareDocumentPosition(turn.node)&4)===0){return null;}",
  "  var sent=submissionText(user);",
  "  if(!sent||await fingerprintText(pending.salt+' '+sent)!==pending.digest){return null;}",
  "  return {intent:pending,user:user,text:sent};",
  "};",
  "var publishRenderedReply=async function(){",
  "  try{",
  "    if(!contentBackground()){return;}",
  "    var href=String(location.href),log=chatLog(),turn=replyCursor(log),replySession=currentReplySession();",
  "    if(!turn||!turn.assistant){return;}",
  "    var id=idOf(turn.node);",
  "    if(!id){return;}",
  "    var body=renderedReply(turn);",
  "    if(!body||(id===deliveredId&&body===deliveredBody&&href===deliveredHref)){return;}",
  "    var matched=null;",
  "    if((deliveredId!==id||deliveredHref!==href)&&!freshTitleReply()){matched=await followsSubmission(log,turn,id);if(!matched){return;}}",
  "    if(!contentBackground()||String(location.href)!==href||chatLog()!==log||log.isConnected===false||!log.contains(turn.node)||currentReplySession()!==replySession){return;}",
  "    var latestTurn=replyCursor(log);",
  "    if(!latestTurn||!latestTurn.assistant||latestTurn.node!==turn.node||idOf(latestTurn.node)!==id){return;}",
  "    if(matched&&(!samePendingIntent(matched.intent,recentIntent())||lastSubmittedUser(log)!==matched.user||submissionText(matched.user)!==matched.text)){return;}",
  "    body=renderedReply(latestTurn);",
  "    if(!body||(id===deliveredId&&body===deliveredBody&&href===deliveredHref)){return;}",
  "    var route=new URL(href);",
  "    var match=route.pathname.match(/\\/(?:chats?|threads?)\\/([^/]+)\\/?$/);",
  "    var session=replySession||(match?match[1]:\"page-title\");",
  "    var name=titleAgentName(document.title||\"\");",
  "    var payload=buildPayload(name||\"Muse\",body,session,{source:\"dom\",data:{kind:\"chat\",sessionId:session,messageId:id,url:href,agent_name:name}});",
  "    if(mainChatPage()&&mainReplySession&&session===mainReplySession){payload.mainConversation=true;payload.url=new URL(\"/\",href).href;}",
  "    payload.contentStage=deliveredId===id&&deliveredHref===href?\"final\":\"preview\";",
  "    if(matched){registerSubmission(replySession,matched.intent);}",
  "    post(payload);",
  "    deliveredId=id;deliveredBody=body;deliveredHref=href;deliveredAt=Date.now();",
  "    if(matched&&samePendingIntent(matched.intent,recentIntent())){sessionStorage.removeItem(pendingKey);}",
  "  }catch(e){}",
  "};",
  "var queueReplyCheck=function(){",
  "  if(!contentBackground()){return;}",
  "  if(watchedLog&&watchedLog.isConnected===false){attachReplyLog();return;}",
  "  var now=Date.now();",
  "  if(!replyDeadline){replyDeadline=now+2000;}",
  "  if(replyTimer){clearTimeout(replyTimer);}",
  "  replyTimer=setTimeout(function(){replyTimer=0;replyDeadline=0;publishRenderedReply();},Math.max(0,Math.min(420,replyDeadline-now)));",
  "};",
  "var watchedLog=null,mountAncestors=[];",
  "var releaseReplyWatchers=function(){",
  "  if(domObserver){try{domObserver.disconnect();}catch(e){}domObserver=null;}",
  "  if(mountObserver){try{mountObserver.disconnect();}catch(e){}mountObserver=null;}",
  "  mountAncestors=[];watchedLog=null;",
  "};",
  "var bindMountObserver=function(log){",
  "  if(mountObserver){try{mountObserver.disconnect();}catch(e){}mountObserver=null;}",
  "  mountAncestors=[];",
  "  if(typeof MutationObserver!==\"function\"){return;}",
  "  var p=log.parentElement;",
  "  if(!p){return;}",
  "  mountObserver=new MutationObserver(function(){",
  "    if(!log.isConnected){attachReplyLog();return;}",
  "    var cur=log.parentElement,seen=0,fresh=true;",
  "    while(cur){if(mountAncestors.indexOf(cur)<0){fresh=false;break;}seen++;cur=cur.parentElement;}",
  "    if(!fresh||seen!==mountAncestors.length){bindMountObserver(log);}",
  "  });",
  "  while(p){mountAncestors.push(p);try{mountObserver.observe(p,{childList:true});}catch(e){}p=p.parentElement;}",
  "};",
  "var attachReplyLog=function(){",
  "  var log=chatLog();",
  "  if(!log||(log===watchedLog&&log.isConnected===false)){",
  "    releaseReplyWatchers();",
  "    if(document.documentElement&&!mountTimer&&mountAttempts<10){",
  "      mountAttempts++;mountTimer=setTimeout(function(){mountTimer=0;if(contentBackground()){attachReplyLog();}},Math.min(2000,mountAttempts*250));",
  "    }return;",
  "  }",
  "  if(log===watchedLog){return;}",
  "  mountAttempts=0;if(mountTimer){clearTimeout(mountTimer);mountTimer=0;}",
  "  releaseReplyWatchers();",
  "  watchedLog=log;",
  "  domObserver=new MutationObserver(queueReplyCheck);",
  "  domObserver.observe(log,{childList:true,subtree:true,characterData:true});",
  "  bindMountObserver(log);",
  "  queueReplyCheck();",
  "};",
  "var watchBackgroundReply=function(){",
  "  try{",
  "    if(!contentBackground()){",
  "      if(replyTimer){clearTimeout(replyTimer);}replyTimer=0;replyDeadline=0;",
  "      releaseReplyWatchers();",
  "      if(mountTimer){clearTimeout(mountTimer);mountTimer=0;}mountAttempts=0;",
  "      return;",
  "    }",
  "    attachReplyLog();",
  "  }catch(e){}",
  "};",
  "window.addEventListener(\"muse-host-visibility\",watchBackgroundReply);",
  "window.__museCheckLocalReply=function(){",
  "  if(isForeground()){return 3;}",
  "  if(!contentBackground()){window.__museHostForeground=false;window.dispatchEvent(new Event('muse-host-visibility'));}",
  "  var log=chatLog(),turn=replyCursor(log);",
  "  var mask=10+(document.hidden?1:0)+(log?2:0)+(turn?4:0)+(turn&&turn.assistant?8:0)+(turn&&idOf(turn.node)?16:0)+(turn&&renderedReply(turn)?32:0)+(recentIntent()?64:0)+(deliveredId?128:0);",
  "  if(turn&&turn.assistant){publishRenderedReply();}",
  "  return mask;",
  "};",
  "document.addEventListener(\"visibilitychange\",watchBackgroundReply);",
  "if(document.readyState===\"loading\"){document.addEventListener(\"DOMContentLoaded\",watchBackgroundReply,{once:true});}",
  "else{watchBackgroundReply();}"
].join('\n');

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
  'var current=new URL(supplied||location.href,location.href);' +
  'if(current.protocol!=="https:"||!/(^|\\.)muse\\.ai$/.test(current.hostname)' +
  '||current.username||current.password){return "";}' +
  'if(!sessionId||sessionId==="page-title"||sessionId.length>128||/[\\s\\/\\\\]/.test(sessionId)){return supplied?current.href:"";}' +
  'var route=/(\\/(?:chat|chats|thread|threads)\\/)[^/]+/;' +
  'if(route.test(current.pathname)){' +
  'current.pathname=current.pathname.replace(route,function(all,prefix){return prefix+encodeURIComponent(sessionId);});' +
  'current.search="";current.hash="";return current.href;}' +
  'var keys=["session_id","thread_id","conversation_id","chat_id","session","thread","conversation","chat"];' +
  'for(var i=0;i<keys.length;i++){if(current.searchParams.has(keys[i])){' +
  'current.searchParams.set(keys[i],sessionId);return current.href;}}' +
  // Muse opens side chats at /thread/:sessionId, including when the main chat is /.
  'current.pathname="/thread/"+encodeURIComponent(sessionId);' +
  'current.search="";current.hash="";return current.href;' +
  '}catch(e){return "";}};' +
  'var mainReplySession="";' +
  'var mainChatPage=function(){try{var u=new URL(location.href);return /^\\/(?:chat\\/?)?$/.test(u.pathname)&&!u.search&&!u.hash;}catch(e){return false;}};' +
  'var mainProtocolReply=function(payload){var context=payload&&payload.chat_context;return !!payload&&payload.is_thread===false&&!!context&&context.originating_channel==="main";};' +
  'var rememberMainSession=function(payload){if(mainProtocolReply(payload)&&typeof payload.session_id==="string"&&/^[A-Za-z0-9_-]{1,128}$/.test(payload.session_id)){mainReplySession=payload.session_id;}};' +
  'var viewingSession=function(session,main){try{' +
  'if(main&&mainChatPage()){return true;}' +
  'if(!session){return false;}var log=document.querySelector&&document.querySelector("[role=log]");' +
  'var current=log&&log.getAttribute("data-session-id");' +
  'if(current){return current===session;}var route=new URL(location.href);' +
  'var match=route.pathname.match(/\\/(?:chats?|threads?)\\/([^/]+)/);' +
  'if(match){return decodeURIComponent(match[1])===session;}' +
  'var keys=["session_id","thread_id","conversation_id","chat_id","session","thread","conversation","chat"];' +
  'for(var i=0;i<keys.length;i++){if(route.searchParams.has(keys[i])){return route.searchParams.get(keys[i])===session;}}' +
  'return false;}catch(e){return false;}};' +
  'var cachedAgentName="";' +
  "var topicBySession=new Map(),primaryTopic=\"\",primaryKey=\"\";" +
  "var topicText=function(v){return typeof v===\"string\"?clampText(v,48):\"\";};" +
  "var validTopicKey=function(v){return typeof v===\"string\"&&/^[A-Za-z0-9_~.-]{1,128}$/.test(v);};" +
  "var rememberTopic=function(row,fromList){" +
  " if(!row||typeof row!==\"object\"||row.archived){return;}" +
  " var id=row.session_id||row.sessionId||row.thread_id||\"\";" +
  " var root=row.is_primary===true||row.isPrimary===true||(row.is_primary!==false&&row.is_thread===false&&fromList);" +
  " var title=topicText(row.session_title||row.thread_title||row.conversation_title||(fromList?row.title:\"\"));" +
  " if(!title||(!root&&!validTopicKey(id))){return;}" +
  " if(root){primaryTopic=title;primaryKey=id;if(id){mainReplySession=id;}}" +
  " if(validTopicKey(id)){topicBySession.delete(id);topicBySession.set(id,title);if(topicBySession.size>128){topicBySession.delete(topicBySession.keys().next().value);}}" +
  "};" +
  "var rememberTopics=function(v){try{" +
  " if(!v||typeof v!==\"object\"||Array.isArray(v)){return;}" +
  " var list=v.sessions||(v.payload&&v.payload.sessions)||(v.result&&v.result.sessions)||(v.data&&v.data.sessions);" +
  " if(Array.isArray(list)){for(var j=0;j<list.length&&j<256;j++){var item=list[j];if(item&&(typeof item.is_primary===\"boolean\"||typeof item.is_thread===\"boolean\"||item.session_id)){rememberTopic(item,true);}}}" +
  " var p=v.payload||v;if(p.session&&typeof p.session===\"object\"){rememberTopic(p.session,true);}" +
  " if(p.session_id&&(p.session_title||p.thread_title||p.conversation_title)){rememberTopic(p,false);}" +
  " if(v.event===\"session.updated\"||v.event===\"session.created\"||v.event===\"session.renamed\"){rememberTopic(p,true);}" +
  "}catch(ignore){}};" +
  "var replyTopic=function(p){try{" +
  " var id=p.sessionId||\"\",main=p.mainConversation===true||id===\"main\"||!!(id&&(id===mainReplySession||id===primaryKey));" +
  " if(validTopicKey(id)&&topicBySession.has(id)){return topicBySession.get(id);}" +
  " if(main&&primaryTopic&&(!primaryKey||!id||id===\"main\"||id===primaryKey)){return primaryTopic;}" +
  " if(!viewingSession(id,main)){return \"\";}" +
  " var log=document.querySelector(\"[role=log]\"),name=log&&log.getAttribute(\"data-session-title\");" +
  " if(!name){var t=document.querySelector(\"[data-session-title],[data-hatch-chat-title],[data-testid=thread-title],[data-testid=conversation-title],main header h1,header [role=heading]\");if(t){name=t.getAttribute(\"data-session-title\")||t.textContent;}}" +
  " name=topicText(name);" +
  " if(!name&&!main){name=topicText(String(document.title||\"\").replace(/^\\s*[(（]\\d+[)）]\\s*/,\"\").replace(/\\s*[-–—|·]\\s*Muse$/i,\"\"));}" +
  " if(!name||name===cachedAgentName||/^(?:Muse(?: Web)?|chat|聊天|主页|新聊天|new chat)$/i.test(name)){return \"\";}" +
  " return name;" +
  "}catch(ignore){return \"\";}};" +
  'var rememberIdentity=function(value){try{' +
  'if(!value||typeof value!=="object"||typeof value.name!=="string"){return;}' +
  'cachedAgentName=clampText(value.name,TITLE_MAX_CHARS);' +
  '}catch(e){}};' +
  'var identityUrl=function(value){try{' +
  'var raw=typeof value==="string"?value:(value&&typeof value.url==="string"?value.url:"");' +
  // Cheap substring gate: the pathname regex requires the literal segment,
  // so ordinary fetch/XHR calls skip URL construction entirely.
  'if(raw.indexOf("identity")<0){return false;}' +
  'var u=new URL(raw,location.href);' +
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
