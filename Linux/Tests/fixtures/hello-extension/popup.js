const show = async () => {
  const { clicks } = await chrome.storage.local.get({ clicks: 0 });
  const [tab] = await chrome.tabs.query({ active: true });
  document.getElementById('count').textContent = clicks + ' clicks · ' + (tab ? tab.title : 'no tab');
};
document.getElementById('more').onclick = async () => {
  const { clicks } = await chrome.storage.local.get({ clicks: 0 });
  await chrome.storage.local.set({ clicks: clicks + 1 });
  show();
};
show();
