chrome.runtime.onInstalled.addListener(async ({ reason }) => {
  await chrome.storage.local.set({ installed: reason, clicks: 0 });
  chrome.action.setBadgeText({ text: 'ok' });
  chrome.action.setBadgeBackgroundColor({ color: '#1a7f37' });
});

chrome.runtime.onMessage.addListener((message, sender, sendResponse) => {
  if (message.type !== 'ping') return;
  chrome.storage.local.get(['installed']).then(({ installed }) => {
    sendResponse({ pong: true, installed, tab: sender.tab && sender.tab.url });
  });
  return true;  // answering later
});
