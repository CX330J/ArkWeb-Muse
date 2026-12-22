export function buildImeNavigationStateScript(active: boolean): string {
  return '(function(){try{var f=window.__museSetImeActive;if(typeof f==="function"){f(' +
    (active ? 'true' : 'false') + ');}}catch(e){}})();';
}
