'use strict';

const api = globalThis.browser || globalThis.chrome;
const appState = document.getElementById('app-state');
const enhancedState = document.getElementById('enhanced-state');
const messageEl = document.getElementById('message');
const refreshButton = document.getElementById('refresh');
const downloadPageButton = document.getElementById('download-page');
const downloadUrlButton = document.getElementById('download-url');
const openAppButton = document.getElementById('open-app');
const urlInput = document.getElementById('url');
let latest = null;

function t(key, fallback) {
  try { return api.i18n.getMessage(key) || fallback; } catch (_) { return fallback; }
}

function showMessage(text, bad) {
  messageEl.hidden = !text;
  messageEl.textContent = text || '';
  messageEl.classList.toggle('bad', !!bad);
}

function applyState(state) {
  latest = state || { ok: false, appRunning: false, enhancedEnabled: false };
  if (latest.appRunning) {
    appState.textContent = t('popupAppRunning', 'NeatSafari is running.');
    appState.className = 'status running';
  } else {
    appState.textContent = t('popupAppNotRunning', 'NeatSafari is not running. Open the app first.');
    appState.className = 'status stopped';
  }
  if (!latest.appRunning) {
    enhancedState.textContent = t('popupEnhancedOff', 'Enhanced HTTPS: off');
  } else if (latest.enhancedEnabled) {
    enhancedState.textContent = t('popupEnhancedOn', 'Enhanced HTTPS: on for this session');
  } else {
    enhancedState.textContent = t('popupEnhancedOff', 'Enhanced HTTPS: off');
  }
  const enabled = !!latest.appRunning;
  downloadPageButton.disabled = !enabled;
  downloadUrlButton.disabled = !enabled;
  openAppButton.disabled = !enabled;
}

async function refresh() {
  refreshButton.disabled = true;
  try {
    const state = await api.runtime.sendMessage({ type: 'neat:state', force: true });
    applyState(state);
  } catch (error) {
    applyState({ ok: false, appRunning: false, enhancedEnabled: false });
    showMessage(t('popupUnavailable', 'The native app did not respond.'), true);
  } finally {
    refreshButton.disabled = false;
  }
}

function failureText(reply) {
  const error = reply && reply.error ? reply.error : 'unknown_error';
  if (error === 'native_unavailable' || error === 'app_unreachable' || error === 'native_empty_reply') {
    return t('popupUnavailable', 'The native app did not respond. Is NeatSafari running?');
  }
  if (error === 'invalid_url') return t('popupInvalidUrl', 'Enter an http or https URL.');
  return t('popupRequestFailed', 'Request failed:') + ' ' + error;
}

async function enqueue(url, filename) {
  showMessage('');
  const reply = await api.runtime.sendMessage({
    type: 'neat:enqueue',
    url,
    filename: filename || '',
    referrer: '',
    userAgent: navigator.userAgent
  }).catch(() => null);
  if (reply && reply.ok === true) {
    showMessage(t('popupEnqueued', 'Download started:') + ' ' + (reply.filename || url), false);
  } else {
    showMessage(failureText(reply), true);
  }
}

refreshButton.addEventListener('click', refresh);
downloadPageButton.addEventListener('click', async () => {
  const tabs = await api.tabs.query({ active: true, currentWindow: true });
  const tab = tabs && tabs[0];
  if (tab && tab.url) await enqueue(tab.url, '');
});
downloadUrlButton.addEventListener('click', async () => {
  const raw = (urlInput.value || '').trim();
  let parsed;
  try { parsed = new URL(raw); } catch (_) { parsed = null; }
  if (!parsed || (parsed.protocol !== 'http:' && parsed.protocol !== 'https:')) {
    showMessage(t('popupInvalidUrl', 'Enter an http or https URL.'), true);
    return;
  }
  await enqueue(parsed.href, '');
  urlInput.value = '';
});
urlInput.addEventListener('keydown', (event) => {
  if (event.key === 'Enter') downloadUrlButton.click();
});
openAppButton.addEventListener('click', async () => {
  const reply = await api.runtime.sendMessage({ type: 'neat:openApp' }).catch(() => null);
  if (reply && reply.ok === true) window.close();
  else showMessage(failureText(reply), true);
});

refresh();
