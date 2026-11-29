const banner = document.createElement('div');
banner.id = 'search-ext-banner';
banner.textContent = greeting + ' · asking the background…';
document.body.prepend(banner);
document.documentElement.dataset.searchExt = 'content';

(async () => {
  const lines = [greeting];
  try {
    const answer = await chrome.runtime.sendMessage({ type: 'ping' });
    lines.push('background: ' + (answer && answer.pong ? 'pong (' + answer.installed + ', ' + answer.tab + ')' : 'no answer'));
  } catch (e) {
    lines.push('background: ' + e.message);
  }
  try {
    await fetch('https://example.org/', { mode: 'no-cors' });
    lines.push('network rule: NOT blocked');
  } catch (e) {
    lines.push('network rule: blocked');
  }
  const { clicks } = await chrome.storage.local.get({ clicks: 0 });
  lines.push('storage: clicks=' + clicks);
  banner.textContent = lines.join(' · ');
  document.documentElement.dataset.searchExt = 'done';
})();
