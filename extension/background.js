'use strict';

// Safari sends runtime.sendNativeMessage() to this Web Extension's containing
// app extension handler. The app ID is ignored by Safari but required by Chrome.
const api = globalThis.browser || globalThis.chrome;
const NATIVE_APP = 'NeatSafari';
const STATE_CACHE_MS = 750;

let stateCache = { value: null, at: 0 };
let lastStateError = null;

function t(key, fallback) {
  try {
    return api.i18n.getMessage(key) || fallback;
  } catch (_) {
    return fallback;
  }
}

function ignoreLastError() {
  try {
    if (api.runtime.lastError) return api.runtime.lastError.message;
  } catch (_) {}
  return '';
}

function normalizeHTTPUrl(value) {
  try {
    const u = new URL(value);
    if (u.protocol !== 'http:' && u.protocol !== 'https:') return null;
    if (!u.hostname) return null;
    u.hash = '';
    return u;
  } catch (_) {
    return null;
  }
}

async function sendNative(request, body) {
  try {
    const reply = await api.runtime.sendNativeMessage(NATIVE_APP, {
      kind: 'api',
      request,
      body: body || {}
    });
    if (reply && typeof reply === 'object') return reply;
    return { ok: false, error: 'native_empty_reply' };
  } catch (error) {
    return {
      ok: false,
      error: 'native_unavailable',
      detail: String(error && error.message ? error.message : error)
    };
  }
}

function normalizeState(reply) {
  if (reply && reply.ok === true) {
    return {
      ok: true,
      appRunning: true,
      enhancedEnabled: reply.enhancedEnabled === true,
      leaseTTL: Number(reply.leaseTTL) || 8
    };
  }
  const error = reply && typeof reply.error === 'string' ? reply.error : 'app_unreachable';
  lastStateError = error;
  return { ok: false, appRunning: false, enhancedEnabled: false, error };
}

async function getState(force) {
  if (!force && stateCache.value && Date.now() - stateCache.at < STATE_CACHE_MS) {
    return stateCache.value;
  }
  const reply = await sendNative('state', {});
  const state = normalizeState(reply);
  stateCache = { value: state, at: Date.now() };
  return state;
}

async function collectCookieHeader(url) {
  try {
    if (!api.cookies || typeof api.cookies.getAll !== 'function') return '';
    const cookies = await api.cookies.getAll({ url });
    return (cookies || [])
      .filter((cookie) => cookie && cookie.name)
      .map((cookie) => cookie.name + '=' + (cookie.value || ''))
      .join('; ');
  } catch (error) {
    console.warn('[NeatSafari] cookies unavailable', error);
    return '';
  }
}

async function enqueueUrl(url, options) {
  const opts = options || {};
  const parsed = normalizeHTTPUrl(url);
  if (!parsed) return { ok: false, error: 'invalid_url' };
  const cookieHeader = await collectCookieHeader(parsed.href);
  const body = {
    url: parsed.href,
    referrer: opts.referrer || '',
    userAgent: opts.userAgent || '',
    cookieHeader
  };
  if (opts.filename) body.filename = String(opts.filename);
  if (Number.isFinite(Number(opts.contentLength)) && Number(opts.contentLength) >= 0) {
    body.contentLength = Number(opts.contentLength);
  }
  return sendNative('enqueue', body);
}

function setupContextMenus() {
  api.contextMenus.removeAll(() => {
    ignoreLastError();
    api.contextMenus.create({
      id: 'neat-download-link',
      title: t('menuDownloadLink', 'Download link with NeatSafari'),
      contexts: ['link']
    }, () => ignoreLastError());
    api.contextMenus.create({
      id: 'neat-download-page',
      title: t('menuDownloadPage', 'Download this page with NeatSafari'),
      contexts: ['page']
    }, () => ignoreLastError());
  });
}

api.runtime.onInstalled.addListener(setupContextMenus);

api.contextMenus.onClicked.addListener((info, tab) => {
  let url = null;
  let referrer = '';
  if (info.menuItemId === 'neat-download-link') {
    url = info.linkUrl || null;
    referrer = tab && tab.url ? tab.url : '';
  } else if (info.menuItemId === 'neat-download-page') {
    url = info.pageUrl || (tab && tab.url) || null;
  }
  if (!url) return;
  enqueueUrl(url, { referrer, userAgent: navigator.userAgent }).then((reply) => {
    markBadge(reply && reply.ok === true ? 'OK' : '!');
  });
});

let badgeTimer = null;
function markBadge(text) {
  try {
    if (!api.action || !api.action.setBadgeText) return;
    api.action.setBadgeText({ text });
    if (api.action.setBadgeBackgroundColor) {
      api.action.setBadgeBackgroundColor({ color: text === 'OK' ? '#12805c' : '#c83f3f' });
    }
    if (badgeTimer) clearTimeout(badgeTimer);
    badgeTimer = setTimeout(() => {
      try { api.action.setBadgeText({ text: '' }); } catch (_) {}
    }, 2400);
  } catch (_) {}
}

async function handleMessage(message, sender) {
  switch (message.type) {
    case 'neat:state':
      return getState(true);
    case 'neat:enqueue':
      return enqueueUrl(message.url, {
        referrer: message.referrer || (sender.tab && sender.tab.url) || '',
        userAgent: message.userAgent || '',
        filename: message.filename || '',
        contentLength: message.contentLength
      });
    case 'neat:lease':
      return sendNative('lease', { url: message.url });
    case 'neat:openApp':
      return sendNative('open', {});
    default:
      return { ok: false, error: 'unknown_message' };
  }
}

api.runtime.onMessage.addListener((message, sender, sendResponse) => {
  if (!message || typeof message.type !== 'string' || !message.type.startsWith('neat:')) {
    return false;
  }
  handleMessage(message, sender).then(
    (reply) => sendResponse(reply),
    (error) => sendResponse({ ok: false, error: 'unexpected_error', detail: String(error) })
  );
  return true;
});
