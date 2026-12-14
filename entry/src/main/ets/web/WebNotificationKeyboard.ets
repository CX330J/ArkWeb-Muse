// A trusted editor activation releases notification-only IME suppression in the main document.
export const NOTIFICATION_KEYBOARD_INTENT_JS: string =
  '(function(){' +
  'if(window!==window.top||window.__museBlurNoticeEditor){return;}' +
  'var waiting=true,armed=false;' +
  'function editor(node){' +
  'if(!(node instanceof HTMLElement)){return false;}' +
  'if(node instanceof HTMLLabelElement){return editor(node.control);}' +
  'if(node instanceof HTMLTextAreaElement){return !node.disabled&&!node.readOnly;}' +
  'if(node instanceof HTMLInputElement){return !node.disabled&&!node.readOnly&&' +
  '/^(text|search|url|tel|email|password|number)$/.test(node.type);}' +
  'return node.isContentEditable;' +
  '}' +
  'function release(){' +
  'var bridge=window.museNotifyBridge;' +
  'if(!bridge||typeof bridge.allowNotificationKeyboard!=="function"){return;}' +
  'bridge.allowNotificationKeyboard();waiting=false;disarm();' +
  '}' +
  'function activate(event){' +
  'if(waiting&&event.isTrusted&&event.composedPath().some(editor)){release();}' +
  '}' +
  'function onKey(event){' +
  'if(waiting&&event.isTrusted&&event.key==="Tab"){release();}' +
  '}' +
  'function disarm(){' +
  'if(!armed){return;}armed=false;' +
  'window.removeEventListener("pointerdown",activate,true);' +
  'window.removeEventListener("click",activate,true);' +
  'window.removeEventListener("keydown",onKey,true);' +
  '}' +
  'function arm(){' +
  'if(armed){return;}armed=true;' +
  'window.addEventListener("pointerdown",activate,{capture:true,passive:true});' +
  'window.addEventListener("click",activate,{capture:true,passive:true});' +
  'window.addEventListener("keydown",onKey,{capture:true,passive:true});' +
  '}' +
  'arm();' +
  'window.__museBlurNoticeEditor=function(){' +
  'waiting=true;arm();var active=document.activeElement;' +
  'while(active&&active.shadowRoot&&active.shadowRoot.activeElement){active=active.shadowRoot.activeElement;}' +
  'if(editor(active)){active.blur();}' +
  '};' +
  '})();';

export const BLUR_NOTIFICATION_EDITOR_JS: string =
  '(function(){var bridge=window.museNotifyBridge;' +
  'if(bridge&&typeof bridge.isNotificationKeyboardDeferred==="function"&&bridge.isNotificationKeyboardDeferred()' +
  '&&typeof window.__museBlurNoticeEditor==="function"){window.__museBlurNoticeEditor();}})();';
