/** One system-back action against the topmost Muse web sheet. */
export const WEB_SHEET_BACK_JS: string = [
  '(function(){',
  'try{',
  'var sheets=Array.from(document.body.children).filter(function(node){',
  'return node.matches(\'[data-slot="sheet-content"][data-state="open"]\');',
  '});',
  'var sheet=sheets[sheets.length-1];',
  'if(!sheet){return false;}',
  // A departing settings pane retains its header while hidden. Pick the
  // active header's Back instead of letting the stale first match close the sheet.
  'var back=Array.from(sheet.querySelectorAll(\'[data-slot="sheet-header"] :is([aria-label="Back" i],[aria-label^="返回"],[title="Back" i])\')).find(function(node){',
  'return !node.disabled&&node.getClientRects().length&&getComputedStyle(node).visibility==="visible";',
  '});',
  'if(back){',
  'back.click();',
  '}else{',
  'document.dispatchEvent(new KeyboardEvent("keydown",{key:"Escape",code:"Escape",keyCode:27,which:27,bubbles:true,cancelable:true}));',
  'return Array.from(document.body.children).indexOf(sheet)<0||!sheet.matches(\'[data-slot="sheet-content"][data-state="open"]\');',
  '}',
  'return true;',
  '}catch(e){return false;}',
  '})();'
].join('\n');
