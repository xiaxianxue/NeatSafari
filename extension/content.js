(() => {
  'use strict';

  const api = globalThis.browser || globalThis.chrome;
  if (!api || !api.runtime) return;

  const DOWNLOAD_EXT = /\.(zip|dmg|pkg|tar|gz|7z|rar|iso|img|exe|msi|apk|xz|bz2|tbz2|mp4|mkv|mov|avi|webm|mp3|flac|pdf)$/i;
  let state = { enhancedEnabled: false, appRunning: false };
  let statePending = null;
  let lastStateRequest = 0;

  function askState(force) {
    if (statePending) return statePending;
    statePending = api.runtime.sendMessage({ type: 'neat:state', force: force !== false })
      .then((reply) => {
        if (reply && reply.ok === true) {
          state = { enhancedEnabled: reply.enhancedEnabled === true, appRunning: true };
        } else {
          state = { enhancedEnabled: false, appRunning: false };
        }
        return state;
      })
      .catch(() => {
        state = { enhancedEnabled: false, appRunning: false };
        return state;
      })
      .finally(() => { statePending = null; });
    return statePending;
  }

  function candidateFromEvent(event) {
    if (!event.isTrusted || event.defaultPrevented || event.button !== 0) return null;
    if (event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return null;
    const target = event.target;
    if (!(target instanceof Element)) return null;
    const anchor = target.closest('a[href]');
    if (!anchor) return null;
    const rawHref = anchor.getAttribute('href') || '';
    if (!rawHref || rawHref.charAt(0) === '#' || /^\s*javascript:/i.test(rawHref)) return null;
    const targetAttr = (anchor.getAttribute('target') || '').toLowerCase();
    if (targetAttr && targetAttr !== '_self') return null;

    let u;
    try { u = new URL(anchor.href, location.href); } catch (_) { return null; }
    if (u.protocol !== 'http:' && u.protocol !== 'https:') return null;
    const withoutHash = u.href.split('#')[0];
    if (withoutHash === location.href.split('#')[0]) return null;
    u.hash = '';
    return { anchor, url: u.href, pathname: u.pathname };
  }

  function looksLikeDownload(anchor, url) {
    return anchor.hasAttribute('download') || DOWNLOAD_EXT.test(new URL(url).pathname);
  }

  document.addEventListener('click', (event) => {
    const candidate = candidateFromEvent(event);
    if (!candidate) return;
    const url = candidate.url;
    const likely = looksLikeDownload(candidate.anchor, url);

    if (likely) {
      event.preventDefault();
      event.stopPropagation();
      const message = {
        type: 'neat:enqueue',
        url,
        referrer: location.href,
        userAgent: navigator.userAgent,
        filename: candidate.anchor.getAttribute('download') || ''
      };
      api.runtime.sendMessage(message).then((reply) => {
        if (!reply || reply.ok !== true) location.href = url;
      }).catch(() => { location.href = url; });
      return;
    }

    // Enhanced HTTPS is opt-in. For ordinary links we only capture clicks while
    // the app reports it is on. Sites that use their own click handlers are left
    // alone: a plain anchor with no inline onclick is our conservative target.
    if (!state.enhancedEnabled) return;
    if (candidate.anchor.hasAttribute('onclick')) return;
    event.preventDefault();
    event.stopPropagation();
    api.runtime.sendMessage({ type: 'neat:lease', url }).then(() => {
      location.href = url;
    }).catch(() => { location.href = url; });
  }, true);

  // pointerdown fires before click, so this refresh normally lands before the
  // click is processed. It lets the app's toggle take effect without reloading.
  document.addEventListener('pointerdown', () => {
    const now = Date.now();
    if (now - lastStateRequest > 500) {
      lastStateRequest = now;
      void askState(true);
    }
  }, { capture: true, passive: true });

  document.addEventListener('visibilitychange', () => {
    if (!document.hidden) void askState(true);
  });

  void askState(true);
})();
