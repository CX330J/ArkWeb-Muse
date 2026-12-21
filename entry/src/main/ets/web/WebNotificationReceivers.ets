export const WEB_SIDE_REPLY_RECEIVER: string = [
  'var sideReceiver={accept:function(){return true;}};',
  'window.__museArmSideReceiver=function(){};',
  'window.__museDisposeSideReceivers=function(){};'
].join('\n');
