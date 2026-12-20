# NeatSafari architecture (v0.1.0)

This document describes what is implemented in this repository. It deliberately
separates verified static/unit-test facts from the still-pending Safari acceptance
test.

## Why this design

Safari's Web Extension implementation does not support blocking webRequest,
BlockingResponse, or webRequestBlocking, and it cannot cancel a response after
seeing its Content-Type. A Chrome-style "observe the request and redirect it"
extension therefore cannot be ported as-is. NeatSafari uses three complementary
mechanisms instead:

1. content-script click interception for links that look like downloads;
2. explicit context-menu and popup enqueue actions; and
3. an opt-in, short-lived, exact-host HTTPS inspection lease for links whose URL
   has no download-looking suffix but whose response turns out to be a download.

The third mechanism is local. It needs no Pipe, Surge, Network Extension
entitlement, helper daemon, remote server, or App Store distribution.

## Components

| Component | File(s) | Role |
|---|---|---|
| Safari Web Extension | extension/manifest.json, background.js, content.js, popup.*, _locales/* | Click detection, context menus, popup, cookie collection, native-message calls |
| Safari app extension | extension/Sources/SafariWebExtensionHandler.swift | Receives SFExtensionMessageKey dictionaries and calls the app's loopback ControlServer |
| App model | App/Sources/AppModel.swift | State machine, v1 control handlers, lease lifetime, CA trust flags, log ring |
| Control server | App/Sources/ControlServer.swift | HTTP/1.1 JSON on 127.0.0.1, random per-process bearer token |
| Download manager | App/Sources/DownloadManager.swift | URLSession downloads, saved records, cancel/remove, ~/Downloads destination |
| Local CA | App/Sources/CertificateAuthority.swift | Local RSA CA, per-host leaf certificates, keychain trust install/remove |
| Inspection proxy | App/Sources/TinyHTTPSProxy.swift, TLSChannel.swift | HTTP CONNECT proxy, blind relays, lease-scoped TLS termination, header classification |
| System proxy | App/Sources/SystemProxyController.swift | networksetup snapshot, admin apply/restore, detached watchdog |
| Core | Sources/NeatSafariCore | Download response classifier, filename parser/sanitizer, lease store, proxy parsing, shared constants |

## Control and message path

The Safari Web Extension cannot call a native message handler directly from a
content script. Content scripts call chrome.runtime.sendMessage; background.js
calls chrome.runtime.sendNativeMessage("NeatSafari", {kind:"api", request, body}).
The SafariWebExtensionHandler reads NSExtensionItem.userInfo[SFExtensionMessageKey]
and performs a loopback HTTP request to the running app:

- GET/POST /v1/state - enhancedEnabled, caTrusted, proxyPort, controlPort, leaseTTL,
  leases (id, host, expiresAt, expiresIn), activeDownloads, downloadCount, version.
- POST /v1/enqueue - url plus optional cookieHeader, referrer, userAgent, filename,
  contentLength. Returns ok, id, filename.
- POST /v1/lease - url. Requires enhancedEnabled. Returns ok, host, id, expiresAt,
  expiresIn, or an error such as enhanced_disabled, invalid_url, unsupported_host.
- POST /v1/ui/open - brings the app to the front / opens its window.

Every control request except the unauthenticated health response requires
Authorization: Bearer <token>. The token is 32 random bytes per app launch and is
written together with port/pid/version to control.json with mode 0600 in the App
Group container (otherwise the development fallback described below). The token is
not placed in the Safari extension bundle or any web page.

Extension messages: neat:state, neat:enqueue, neat:lease, neat:openApp. The
background state cache is 750 ms; content.js refreshes it on pointerdown,
visibilitychange, and load.

## Basic click flow

1. content.js listens in the capture phase at document_start. It accepts only an
   trusted (isTrusted) left-click with no modifiers on an http(s) anchor in
   the same tab, not the current URL. A link qualifies if its path extension is in
   DownloadPolicies.likelyExtensions (zip, dmg, pkg, tar, gz, 7z, rar, iso, img,
   exe, msi, apk, xz, bz2, tbz2, mp4, mkv, mov, avi, webm, mp3, flac, pdf) or it has
   a download attribute.
2. content.js calls preventDefault and stopPropagation, then sends neat:enqueue.
   background.js adds cookieHeader from chrome.cookies.getAll for the URL and sends
   a native enqueue message.
3. AppModel.handleEnqueue validates http/https and host, cleans CR/LF out of
   Cookie, Referer, and User-Agent, sanitizes filename, and calls
   DownloadManager.enqueue. If the message fails, content.js falls back to setting
   location.href to the original URL.
4. DownloadManager uses an ephemeral URLSession with connectionProxyDictionary
   deliberately empty (so native downloads do not recurse through the system
   proxy). It issues a GET with the supplied Cookie, Referer, User-Agent and
   default Safari UA if none was supplied. Destination is ~/Downloads with a
   unique filename. Records are saved as downloads.json in the app data directory.

No response body is read by the proxy or classification code. The actual download
is fetched fresh by the native app.

## Enhanced HTML-leased flow

Enhanced mode is off by default. AppModel.setEnhanced(true) first requires trusted
local CA (installing its certificate with admin approval if needed), restores any
leftover proxy snapshot, calls SystemProxyController.apply(port), then marks
enhancedEnabled.

1. content.js sees a same-tab http(s) link that did not match the suffix rules and
   whose anchor has no inline onclick. When the cached state says enhancedEnabled,
   it calls preventDefault, sends neat:lease, and on success sets location.href to
   the target URL.
2. AppModel.handleLease validates the URL and an ASCII-only host of letters, digits,
   dot, and hyphen (IDN is refused in v1), issues an 8-second LeaseStore entry for
   the lowercased hostname, calls TinyHTTPSProxy.invalidateTunnels(forHost:) so
   existing blind CONNECT relays to the host are closed, logs the host, and
   returns the lease.
3. Safari opens a CONNECT to the system proxy (127.0.0.1:random proxyPort).
   Without an active lease for that hostname the proxy performs a blind byte relay.
   With a lease it completes TLS itself with a leaf certificate for the hostname,
   reads one HTTP/1.1 request, and requires GET or HEAD (otherwise 405).
4. A request is eligible for header classification when it is a top-level
   navigation: Sec-Fetch-Dest is document, iframe, or frame, or Accept contains
   text/html. Non-navigation requests are relayed and do not consume a lease.
   The proxy opens TLS to the origin (trust evaluated against the system trust
   store and hostname), sends an HTTP/1.1 request, and reads status/headers.
   ALPN is explicitly http/1.1; TLS 1.2 is the minimum.
5. DownloadPolicies.isDownloadResponse classifies without reading a response body:
   Content-Disposition containing attachment; an empty Content-Type with a
   download-like URL suffix; many explicit binary/media types plus a URL suffix;
   or compressed/diskimage content types. HTML, JSON, CSS, JS, text and other
   inline types are not downloads even when the URL ends in .zip.
6. On a candidate the proxy copies Cookie, User-Agent, Referer, Origin,
   Accept-Language, Authorization, and Accept to the native request (as present),
   queues a DownloadManager download, consumes the lease, and returns HTTP/1.1 204
   No Content with Connection: close to Safari. The original page load is replaced
   by the native download; the native downloader fetches the bytes directly.
   If the candidate callback returns false (fail-open), the original response is
   relayed to Safari.
7. If the response is a non-download, the original response is relayed. A 3xx on
   a navigation can keep a lease on the same host or move it to another ASCII
   host; certain flows consume it at the end. Non-navigation requests do not
   consume the lease.

Lease TTL: 8 seconds. Leases are keyed by host, not port or URL. One lease can
cover more than one request within the window; the "one-shot" name refers to the
bounded interaction, not a guarantee of one packet. When a lease starts, existing
blind tunnels for that host are shut down so Safari reconnects into inspection.
After the TTL no new lease-gated TLS interception occurs. Existing sockets may
finish naturally.

## Certificate lifecycle

CertificateAuthority uses the system or Homebrew OpenSSL executable, creates a
2048-bit RSA CA (CN "NeatSafari Local HTTPS CA", 10 years) under the app data
directory's CA/ subdirectory (directory 0700, private key 0600), and creates a
7-day leaf certificate whose SAN is the leased hostname. Leaf identities are
cached in memory for about six days. CA files never leave the Mac.

Install trust uses an administrator osascript:

    security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain <cert>

It is a System keychain trust setting, not a user-wide or per-app setting. Remove
trust uses security delete-certificate -c "NeatSafari Local HTTPS CA"
/Library/Keychains/System.keychain. AppModel prevents certificate removal while
Enhanced mode is still enabled. The helper prompts may take the form of a standard
macOS administrator-password dialog; no password is stored by NeatSafari.

## System proxy lifecycle

SystemProxyController runs /usr/sbin/networksetup -listallnetworkservices, skips
the asterisk-prefixed disabled services and legend, and captures web proxy,
secure web proxy, enabled flags, authenticated flag, and bypass domains for every
remaining service. Snapshot JSON (mode 0600) is at system-proxy-snapshot.json in
the app data directory. Credentials are not stored.

apply(port:):

1. refuses if a snapshot already exists;
2. saves a snapshot;
3. writes a restore AppleScript and a detached /bin/sh watchdog that polls the app
   PID each second and, if the app disappears, invokes an admin osascript restore;
4. runs an admin osascript that sets both web and secure web proxies to
   127.0.0.1:<port> and enables them for every captured service.

restore() uses admin osascript to restore the original enabled flags, servers and
ports (authenticated proxy credentials are not restored), stops the watchdog, and
removes the snapshot. Bypass domains and PAC/SOCKS settings are not modified. At
app launch AppModel.start() restores any leftover snapshot; normal termination
restores it too. The crash watchdog is best effort because an admin prompt may
not be answerable when the app is gone.

All of these operations modify real system state. The repository tests and the
CI workflow do not run them. Use Enhanced mode only in a controlled environment
and turn it off before quitting for normal use.

## Data locations and permissions

- Signed build: files in the App Group container for
  TEAMID.com.neatsafari.shared (control descriptor, CA, downloads.json, logs).
- Unsigned/development fallback: ~/Library/Application Support/NeatSafari.
  This fallback cannot be read by a sandboxed extension, so it is for compilation
  and unit testing, not a working Safari installation.
- extension/manifest.json requests nativeMessaging, cookies, contextMenus, and
  host permissions for all URLs. It reads cookies only to pass them to the local
  native download request. There is no analytics, telemetry, or remote update
  call in this repository.
- The main app is not sandboxed; the extension has app-sandbox and
  network.client plus the App Group. The app uses osascript admin prompts and
  networksetup/security. Developer ID signing and notarization are the
  distribution requirements (not part of the debug build).

## Security notes and known gaps

- While Enhanced mode is on, the system proxy applies to every enabled network
  service on the Mac. Other apps that obey the system proxy will also use the
  loopback proxy. Only the exact hostname with an active lease is decrypted.
- Certificate pinning, mTLS-only origins, QUIC-only origins, and non-HTTP/1.1
  protocols can fail or bypass inspection. The first probe is a navigation with
  GET or HEAD; sites with side effects or one-time download URLs can behave
  differently on the native re-fetch.
- The inspection proxy is reachable by local processes on loopback (it must accept
  Safari's CONNECT). It has no per-client authentication; the lease gate is the
  access-control mechanism. The JSON control API, which can enqueue and lease, is
  bearer-token protected.
- Enhanced mode's snapshot does not preserve PAC, SOCKS, or authenticated proxy
  settings. Do not enable it on networks that depend on those.
- Crash restoration can fail if the admin prompt is dismissed. Check System
  Settings > Network > Details > Proxies if needed.
- No download resume, chunked accelerated download, scheduler, video sniffing, or
  HLS support exists in v1. It is one URLSession download per enqueue.

## Manual acceptance checklist for a signed build

1. Run swift test and python3 scripts/check_localizations.py.
2. Build and install a signed app with a real team; enable the Safari extension.
3. With Enhanced mode off, click a ZIP link: Safari must not show a download; the
   app's Downloads tab must show it; the checksum must match the server's file.
4. Check cookies and Referer on a gated URL.
5. Turn on Enhanced mode, click a Content-Disposition: attachment link with no
   extension: Safari must show the page replaced/204, the app receives the
   download, and no loopback WebSocket is involved.
6. Click a normal HTML link during Enhanced mode: page loads normally.
7. Watch Settings > Network > Details > Proxies and verify they are restored after
   toggling off and on normal quit.
8. Run many downloads and confirm the app does not leak descriptors (the original
   NeatDownloadManager had a Too many open files crash; NeatSafari uses URLSession
   and closes its short-lived sockets, but this has not yet had a long soak test).
9. Check the four UI languages in the app and extension popup.

## Explicit non-goals for v1

Chrome-compatible blocking webRequest, transparent interception without an active
lease, Safari's own downloads list integration, App Store distribution, original
NeatDownloadManager protocol compatibility, or a replacement for the original app.
