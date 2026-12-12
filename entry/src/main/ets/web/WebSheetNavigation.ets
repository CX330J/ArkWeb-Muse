/** One system-back action against the topmost Muse web sheet. */
export const WEB_SHEET_BACK_JS: string = [
  '(function(){',
  'var sheets=Array.from(document.body.children).filter(function(node){',
  'return node.matches(\'[data-slot="sheet-content"][data-state="open"]\');',
  '});',
  'var sheet=sheets[sheets.length-1];',
  'if(!sheet){return false;}',
  'var back=sheet.querySelector(\'[data-slot="sheet-header"] :is([aria-label="Back" i],[aria-label^="返回"],[title="Back" i])\');',
  'if(back&&!back.disabled&&back.getClientRects().length&&getComputedStyle(back).visibility==="visible"){',
  'back.click();',
  '}else{',
  'document.dispatchEvent(new KeyboardEvent("keydown",{key:"Escape",code:"Escape",keyCode:27,which:27,bubbles:true,cancelable:true}));',
  '}',
  'return true;',
  '})();'
].join('\n');
